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
    for (s.app_id) |c| if (c == '"' or c == '\\' or c == '\n') return false;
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

fn isRulesHeader(line: []const u8) bool {
    return std.mem.eql(u8, std.mem.trim(u8, line, " \t\r"), "[[rules]]");
}

/// Removes the `index`th (0-based) `[[rules]]` block, with its lines up to the next table.
pub fn remove(gpa: std.mem.Allocator, text: []const u8, index: usize) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var seen: usize = 0;
    var skipping = false;
    var it = std.mem.splitScalar(u8, text, '\n');
    var first = true;
    while (it.next()) |line| {
        if (isHeader(line)) {
            skipping = isRulesHeader(line) and seen == index;
            if (isRulesHeader(line)) seen += 1;
        }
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

test "valid needs a program and something to say" {
    try std.testing.expect(!valid(.{ .app_id = "" }));
    try std.testing.expect(!valid(.{ .app_id = "x" }));
    try std.testing.expect(valid(.{ .app_id = "x", .width = 300 }));
    try std.testing.expect(!valid(.{ .app_id = "a\"b", .width = 300 }));
}
