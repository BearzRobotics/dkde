//! Text edits for the `[[rules]]` blocks of compositor.toml, so the Windows page can add and
//! remove per-program rules without touching anything else in the file. Pure: no GTK.

const std = @import("std");

pub const Spec = struct {
    app_id: []const u8,
    width: ?i32 = null,
    height: ?i32 = null,
    /// "center", "top-left", "top", "top-right", "left", "right", "bottom-left", "bottom" or "bottom-right"; empty keeps the default placement.
    position: []const u8 = "",
    x: ?i32 = null,
    y: ?i32 = null,
    maximized: bool = false,
    workspace: ?u8 = null, // 1-based, as people count desktops
};

/// A rule has to name a program and say at least one thing about it.
pub fn valid(s: Spec) bool {
    if (std.mem.trim(u8, s.app_id, " \t").len == 0) return false;
    // Written inside a basic string: a quote, a backslash or any control character (a tab is fine) would break it.
    for (s.app_id) |c| if (c == '"' or c == '\\' or (c < 0x20 and c != '\t') or c == 0x7f) return false;
    return s.width != null or s.height != null or s.position.len > 0 or s.x != null or s.y != null or s.maximized or s.workspace != null;
}

/// Appends a `[[rules]]` block to `text`. Returns a new string; free it.
pub fn append(gpa: std.mem.Allocator, text: []const u8, s: Spec) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, text);
    if (text.len > 0 and text[text.len - 1] != '\n') try out.append(gpa, '\n');
    if (text.len > 0) try out.append(gpa, '\n');
    try out.print(gpa, "[[rules]]\napp_id = \"{s}\"\nfloating = true\n", .{std.mem.trim(u8, s.app_id, " \t")});
    if (s.maximized) try out.appendSlice(gpa, "maximized = true\n");
    if (s.position.len > 0) try out.print(gpa, "position = \"{s}\"\n", .{s.position});
    if (s.x) |v| try out.print(gpa, "x = {d}\n", .{v});
    if (s.y) |v| try out.print(gpa, "y = {d}\n", .{v});
    if (s.width) |v| try out.print(gpa, "width = {d}\n", .{v});
    if (s.height) |v| try out.print(gpa, "height = {d}\n", .{v});
    if (s.workspace) |v| try out.print(gpa, "workspace = {d}\n", .{v - 1}); // the file counts from 0
    return out.toOwnedSlice(gpa);
}

fn isHeader(line: []const u8) bool {
    const t = std.mem.trim(u8, line, " \t\r");
    return t.len > 0 and t[0] == '[';
}

/// `[[rules]]`, also with blanks inside the brackets or a comment after them.
fn isRulesHeader(line: []const u8) bool {
    var rest = std.mem.trim(u8, line[0 .. std.mem.indexOfScalar(u8, line, '#') orelse line.len], " \t\r");
    for ([_][]const u8{ "[[", "rules", "]]" }) |part| {
        rest = std.mem.trimStart(u8, rest, " \t");
        if (!std.mem.startsWith(u8, rest, part)) return false;
        rest = rest[part.len..];
    }
    return rest.len == 0;
}

/// Whether `line` sets what a rule matches by.
fn namesProgram(line: []const u8) bool {
    const t = std.mem.trimStart(u8, line, " \t");
    for ([_][]const u8{ "app_id", "title" }) |key| {
        if (std.mem.startsWith(u8, t, key) and std.mem.startsWith(u8, std.mem.trimStart(u8, t[key.len..], " \t"), "=")) return true;
    }
    return false;
}

/// The line number of the header of the `index`th rule, counted as the compositor's parser counts
/// them: a block with neither app_id nor title is not one.
fn ruleHeaderLine(text: []const u8, index: usize) ?usize {
    var it = std.mem.splitScalar(u8, text, '\n');
    var number: usize = 0;
    var header: ?usize = null;
    var seen: usize = 0;
    while (it.next()) |line| : (number += 1) {
        if (isHeader(line)) {
            header = if (isRulesHeader(line)) number else null;
        } else if (header != null and namesProgram(line)) {
            if (seen == index) return header;
            seen += 1;
            header = null;
        }
    }
    return null;
}

/// Removes the `index`th (0-based) rule's `[[rules]]` block, with its lines up to the next table.
pub fn remove(gpa: std.mem.Allocator, text: []const u8, index: usize) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    const target = ruleHeaderLine(text, index);
    var number: usize = 0;
    var skipping = false;
    var it = std.mem.splitScalar(u8, text, '\n');
    var first = true;
    while (it.next()) |line| : (number += 1) {
        if (isHeader(line)) skipping = target == number;
        if (skipping) continue;
        if (!first) try out.append(gpa, '\n');
        first = false;
        try out.appendSlice(gpa, line);
    }
    return out.toOwnedSlice(gpa);
}

test "append writes a block the compositor reads" {
    const a = std.testing.allocator;
    const out = try append(a, "[windows]\nplacement = \"smart\"\n", .{ .app_id = "dkde-calc", .width = 500, .height = 700, .position = "center", .workspace = 2 });
    defer a.free(out);
    try std.testing.expectEqualStrings(
        "[windows]\nplacement = \"smart\"\n\n[[rules]]\napp_id = \"dkde-calc\"\nfloating = true\nposition = \"center\"\nwidth = 500\nheight = 700\nworkspace = 1\n",
        out,
    );
}

test "remove takes out one block only" {
    const a = std.testing.allocator;
    const text = "[[rules]]\napp_id = \"a\"\nwidth = 1\n\n[[rules]]\napp_id = \"b\"\nwidth = 2\n\n[effects]\nx = 1\n";
    const out = try remove(a, text, 0);
    defer a.free(out);
    try std.testing.expectEqualStrings("[[rules]]\napp_id = \"b\"\nwidth = 2\n\n[effects]\nx = 1\n", out);
    const out2 = try remove(a, text, 1);
    defer a.free(out2);
    try std.testing.expectEqualStrings("[[rules]]\napp_id = \"a\"\nwidth = 1\n\n[effects]\nx = 1\n", out2);
}

test "remove counts rules as the compositor does" {
    const a = std.testing.allocator;
    const text = "[[rules]]\nwidth = 9\n[[rules]] # games\napp_id = \"a\"\n[[ rules ]]\ntitle=\"b\"\n";
    const first = try remove(a, text, 0);
    defer a.free(first);
    try std.testing.expectEqualStrings("[[rules]]\nwidth = 9\n[[ rules ]]\ntitle=\"b\"\n", first);
    const second = try remove(a, text, 1);
    defer a.free(second);
    try std.testing.expectEqualStrings("[[rules]]\nwidth = 9\n[[rules]] # games\napp_id = \"a\"", second);
}

test "valid needs a program and something to say" {
    try std.testing.expect(!valid(.{ .app_id = "" }));
    try std.testing.expect(!valid(.{ .app_id = "x" }));
    try std.testing.expect(valid(.{ .app_id = "x", .width = 300 }));
    try std.testing.expect(!valid(.{ .app_id = "a\"b", .width = 300 }));
    try std.testing.expect(!valid(.{ .app_id = "a\rb", .width = 300 }));
    try std.testing.expect(!valid(.{ .app_id = "a\x01b", .width = 300 }));
}
