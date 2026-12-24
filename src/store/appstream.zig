// SPDX-License-Identifier: GPL-2.0-or-later
//! Flatpak's appstream data: what `flatpak remote-ls` does not say about an app (the long description, who
//! makes it, its license, home page, categories and a screenshot). The file is large (tens of megabytes) and
//! comes from the remote, so it is read off the main thread by a small scanner that only takes the parts
//! named here and never trusts the text: what does not fit the expected shape is skipped.

const std = @import("std");
const backend = @import("backend.zig");
const apk = @import("apk.zig");

/// One app's extra facts. The strings live in the `Catalog`'s arena.
pub const Info = struct {
    developer: []const u8 = "",
    license: []const u8 = "",
    homepage: []const u8 = "",
    description: []const u8 = "",
    /// The address of a picture of the app, only ever on `screenshot_prefix`.
    screenshot: []const u8 = "",
    category: ?backend.Category = null,
};

/// Pictures are fetched from Flathub's own media server and nowhere else: the address is remote data.
pub const screenshot_prefix = "https://dl.flathub.org/";

/// The longest description kept, in bytes.
const description_max = 3000;

pub const Catalog = struct {
    arena: std.heap.ArenaAllocator,
    apps: std.StringHashMapUnmanaged(Info) = .empty,

    pub fn deinit(self: *Catalog) void {
        self.arena.deinit();
    }

    pub fn get(self: *const Catalog, id: []const u8) ?Info {
        return self.apps.get(id);
    }
};

/// The text between `<tag ...>` and `</tag>` for the first such element in `text` that has no `xml:lang`
/// attribute (the untranslated one), and `attribute`, when given, exactly.
fn element(text: []const u8, comptime tag: []const u8, attribute: ?[]const u8) ?[]const u8 {
    var at: usize = 0;
    while (std.mem.findPos(u8, text, at, "<" ++ tag)) |start| {
        const after = start + 1 + tag.len;
        at = after;
        if (after >= text.len or (text[after] != '>' and text[after] != ' ')) continue;
        const close = std.mem.findScalarPos(u8, text, after, '>') orelse return null;
        const attributes = text[after..close];
        if (std.mem.find(u8, attributes, "xml:lang") != null) continue;
        if (attribute) |want| if (std.mem.find(u8, attributes, want) == null) continue;
        if (std.mem.endsWith(u8, attributes, "/")) continue;
        const end = std.mem.findPos(u8, text, close, "</" ++ tag ++ ">") orelse return null;
        return text[close + 1 .. end];
    }
    return null;
}

/// Appends `text` with XML entities decoded and every run of white space as one space.
fn appendText(out: *std.ArrayList(u8), a: std.mem.Allocator, text: []const u8) !void {
    var i: usize = 0;
    while (i < text.len) {
        const c = text[i];
        if (std.ascii.isWhitespace(c)) {
            if (out.items.len > 0 and out.items[out.items.len - 1] != ' ' and out.items[out.items.len - 1] != '\n') try out.append(a, ' ');
            i += 1;
            continue;
        }
        if (c == '&') if (std.mem.findScalarPos(u8, text, i, ';')) |end| if (end - i <= 10) {
            const name = text[i + 1 .. end];
            const code: ?u21 = if (std.mem.eql(u8, name, "amp")) '&' else if (std.mem.eql(u8, name, "lt")) '<' else if (std.mem.eql(u8, name, "gt")) '>' else if (std.mem.eql(u8, name, "quot")) '"' else if (std.mem.eql(u8, name, "apos")) '\'' else if (std.mem.startsWith(u8, name, "#x"))
                std.fmt.parseInt(u21, name[2..], 16) catch null
            else if (std.mem.startsWith(u8, name, "#"))
                std.fmt.parseInt(u21, name[1..], 10) catch null
            else
                null;
            if (code) |point| {
                var bytes: [4]u8 = undefined;
                // A zero would end the text early wherever it is shown.
                const n: usize = if (point == 0) 0 else std.unicode.utf8Encode(point, &bytes) catch 0;
                try out.appendSlice(a, bytes[0..n]);
                i = end + 1;
                continue;
            }
        };
        if (c != 0) try out.append(a, c);
        i += 1;
    }
}

/// A description's paragraphs and list items as plain lines; other markup is dropped.
fn plain(a: std.mem.Allocator, xml: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var at: usize = 0;
    while (at < xml.len and out.items.len < description_max) {
        const open = std.mem.findScalarPos(u8, xml, at, '<') orelse xml.len;
        try appendText(&out, a, xml[at..open]);
        if (open == xml.len) break;
        const close = std.mem.findScalarPos(u8, xml, open, '>') orelse break;
        const tag = xml[open + 1 .. close];
        const block = std.mem.eql(u8, tag, "p") or std.mem.eql(u8, tag, "/p") or std.mem.eql(u8, tag, "ul") or std.mem.eql(u8, tag, "/ul") or std.mem.eql(u8, tag, "ol") or std.mem.eql(u8, tag, "/ol");
        const item = std.mem.eql(u8, tag, "li");
        if (block or item) {
            while (out.items.len > 0 and (out.items[out.items.len - 1] == ' ' or out.items[out.items.len - 1] == '\n')) _ = out.pop();
            if (out.items.len > 0) {
                try out.append(a, '\n');
                if (!item) try out.append(a, '\n');
            }
            if (item) try out.appendSlice(a, "\u{2022} ");
        }
        at = close + 1;
    }
    var n = @min(out.items.len, description_max);
    while (n > 0 and n < out.items.len and (out.items[n] & 0xC0) == 0x80) n -= 1;
    return std.mem.trim(u8, out.items[0..n], " \n");
}

fn simple(a: std.mem.Allocator, text: []const u8, max: usize) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var n = @min(text.len, max);
    while (n > 0 and n < text.len and (text[n] & 0xC0) == 0x80) n -= 1;
    try appendText(&out, a, text[0..n]);
    return std.mem.trim(u8, out.items, " ");
}

/// The default screenshot's picture: a thumbnail of about 624 wide when there is one.
fn screenshotOf(component: []const u8) ?[]const u8 {
    const shot = element(component, "screenshot", "type=\"default\"") orelse element(component, "screenshot", null) orelse return null;
    var best: ?[]const u8 = null;
    var best_distance: u32 = std.math.maxInt(u32);
    var at: usize = 0;
    while (std.mem.findPos(u8, shot, at, "<image ")) |start| {
        const close = std.mem.findScalarPos(u8, shot, start, '>') orelse break;
        const end = std.mem.findPos(u8, shot, close, "</image>") orelse break;
        at = end;
        const attributes = shot[start..close];
        const url = std.mem.trim(u8, shot[close + 1 .. end], " \r\n\t");
        if (!std.mem.startsWith(u8, url, screenshot_prefix) or url.len > 400) continue;
        const key = "width=\"";
        const width = if (std.mem.find(u8, attributes, key)) |w| blk: {
            const rest = attributes[w + key.len ..];
            break :blk std.fmt.parseInt(u32, rest[0 .. std.mem.findScalar(u8, rest, '"') orelse 0], 10) catch 0;
        } else 0;
        const distance = if (width > 624) width - 624 else 624 - width;
        if (distance < best_distance) {
            best = url;
            best_distance = distance;
        }
    }
    return best;
}

/// Reads one `<component>` into `catalog` under its application ID.
fn readComponent(catalog: *Catalog, text: []const u8) !void {
    const a = catalog.arena.allocator();
    // The bundle names the Flatpak ("app/ID/arch/branch"); the component's own id may carry ".desktop".
    const id = if (element(text, "bundle", "flatpak")) |ref| blk: {
        var parts = std.mem.splitScalar(u8, ref, '/');
        if (!std.mem.eql(u8, parts.next() orelse "", "app")) return;
        break :blk parts.next() orelse return;
    } else element(text, "id", null) orelse return;
    if (id.len == 0 or id.len > 255) return;

    var info: Info = .{};
    if (element(text, "developer", null)) |d| {
        if (element(d, "name", null)) |n| info.developer = try simple(a, n, 120);
    } else if (element(text, "developer_name", null)) |n| info.developer = try simple(a, n, 120);
    if (element(text, "project_license", null)) |l| info.license = try simple(a, l, 120);
    if (element(text, "url", "type=\"homepage\"")) |u| {
        const url = std.mem.trim(u8, u, " \r\n\t");
        if ((std.mem.startsWith(u8, url, "https://") or std.mem.startsWith(u8, url, "http://")) and url.len <= 300) info.homepage = try simple(a, url, 300);
    }
    if (element(text, "description", null)) |d| info.description = try plain(a, d);
    if (screenshotOf(text)) |url| info.screenshot = try a.dupe(u8, url);
    if (element(text, "categories", null)) |list| {
        var names: [16][]const u8 = undefined;
        var n: usize = 0;
        var at: usize = 0;
        while (n < names.len) {
            const start = std.mem.findPos(u8, list, at, "<category>") orelse break;
            const end = std.mem.findPos(u8, list, start, "</category>") orelse break;
            names[n] = list[start + "<category>".len .. end];
            n += 1;
            at = end;
        }
        info.category = apk.categoryOf(names[0..n]);
    }
    try catalog.apps.put(a, try a.dupe(u8, id), info);
}

/// The catalog in `xml` (the whole appstream.xml). `gpa` must be usable from the thread that calls this.
pub fn parse(gpa: std.mem.Allocator, xml: []const u8) !Catalog {
    var catalog: Catalog = .{ .arena = .init(gpa) };
    errdefer catalog.deinit();
    var at: usize = 0;
    while (std.mem.findPos(u8, xml, at, "<component")) |start| {
        // "<components" is the whole file's element.
        const after = start + "<component".len;
        if (after >= xml.len) break;
        if (xml[after] != ' ' and xml[after] != '>') {
            at = after;
            continue;
        }
        const end = std.mem.findPos(u8, xml, start, "</component>") orelse break;
        try readComponent(&catalog, xml[start..end]);
        at = end;
    }
    return catalog;
}

test "an app's facts are read, untranslated" {
    const xml =
        \\<?xml version="1.0"?>
        \\<components version="0.8">
        \\  <component type="desktop-application">
        \\    <id>org.x.App.desktop</id>
        \\    <name>App</name>
        \\    <project_license>MIT</project_license>
        \\    <description xml:lang="pl"><p>Po polsku</p></description>
        \\    <description>
        \\      <p>Draws &amp; paints &#x2014; fast.</p>
        \\      <ul><li>One</li>
        \\          <li>Two</li></ul>
        \\    </description>
        \\    <developer><name>Some  One</name></developer>
        \\    <url type="bugtracker">https://bugs.example</url>
        \\    <url type="homepage">https://example.org/</url>
        \\    <categories><category>Utility</category><category>Graphics</category></categories>
        \\    <screenshots><screenshot type="default">
        \\      <image type="source" width="1900">https://dl.flathub.org/a.png</image>
        \\      <image type="thumbnail" width="624">https://dl.flathub.org/b.png</image>
        \\    </screenshot></screenshots>
        \\    <bundle type="flatpak">app/org.x.App/x86_64/stable</bundle>
        \\  </component>
        \\  <component><id>org.y</id><description><p>cut off
        \\</components>
    ;
    var catalog = try parse(std.testing.allocator, xml);
    defer catalog.deinit();
    const got = catalog.get("org.x.App").?;
    try std.testing.expectEqualStrings("MIT", got.license);
    try std.testing.expectEqualStrings("Some One", got.developer);
    try std.testing.expectEqualStrings("https://example.org/", got.homepage);
    try std.testing.expectEqualStrings("Draws & paints \u{2014} fast.\n\u{2022} One\n\u{2022} Two", got.description);
    try std.testing.expectEqualStrings("https://dl.flathub.org/b.png", got.screenshot);
    try std.testing.expectEqual(@as(?backend.Category, .utilities), got.category);
    try std.testing.expect(catalog.get("org.y") == null);
}

test "a picture from anywhere else is not taken" {
    try std.testing.expect(screenshotOf("<screenshot><image width=\"624\">https://evil.example/a.png</image></screenshot>") == null);
    try std.testing.expect(screenshotOf("<screenshot><image width=\"624\">file:///etc/passwd</image></screenshot>") == null);
}
