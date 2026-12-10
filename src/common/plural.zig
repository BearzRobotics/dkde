// SPDX-License-Identifier: GPL-2.0-or-later
//! Which plural form a language uses for a number: the C expression in a
//! catalog's `Plural-Forms:` header, such as `n != 1` or
//! `n%10==1 && n%100!=11 ? 0 : n != 0 ? 1 : 2`.

const std = @import("std");

/// Deeper nesting than any language's rule; a catalog cannot exhaust the stack.
const max_depth = 32;

/// The value of `expression` for `n`; null if it is not a valid expression.
pub fn eval(expression: []const u8, n: u64) ?u64 {
    var p: Parser = .{ .text = expression, .n = n };
    const value = p.conditional() orelse return null;
    p.space();
    return if (p.at == p.text.len) value else null;
}

/// The form for `n` according to a catalog header; null if the header gives none.
pub fn formOf(header: []const u8, n: u64) ?u64 {
    const key = "Plural-Forms:";
    const from = std.mem.indexOf(u8, header, key) orelse return null;
    const line = header[from + key.len ..];
    const end = std.mem.indexOfScalar(u8, line, '\n') orelse line.len;
    var fields = std.mem.splitScalar(u8, line[0..end], ';');
    while (fields.next()) |field| {
        const trimmed = std.mem.trim(u8, field, " \t\r");
        if (std.mem.startsWith(u8, trimmed, "plural=")) return eval(trimmed["plural=".len..], n);
    }
    return null;
}

const Parser = struct {
    text: []const u8,
    at: usize = 0,
    n: u64,
    depth: u32 = 0,

    fn space(self: *Parser) void {
        while (self.at < self.text.len and (self.text[self.at] == ' ' or self.text[self.at] == '\t')) self.at += 1;
    }

    fn take(self: *Parser, token: []const u8) bool {
        self.space();
        if (!std.mem.startsWith(u8, self.text[self.at..], token)) return false;
        self.at += token.len;
        return true;
    }

    fn conditional(self: *Parser) ?u64 {
        self.depth += 1;
        defer self.depth -= 1;
        if (self.depth > max_depth) return null;
        const test_value = self.binary(0) orelse return null;
        if (!self.take("?")) return test_value;
        const yes = self.conditional() orelse return null;
        if (!self.take(":")) return null;
        const no = self.conditional() orelse return null;
        return if (test_value != 0) yes else no;
    }

    /// Operators from loosest to tightest; longer ones are tried first.
    const levels = [_][]const []const u8{
        &.{"||"},          &.{"&&"},     &.{ "==", "!=" },
        &.{ "<=", ">=", "<", ">" },      &.{ "+", "-" },
        &.{ "*", "/", "%" },
    };

    fn binary(self: *Parser, comptime level: usize) ?u64 {
        if (level == levels.len) return self.unary();
        var left = self.binary(level + 1) orelse return null;
        again: while (true) {
            inline for (levels[level]) |op| {
                if (self.take(op)) {
                    const right = self.binary(level + 1) orelse return null;
                    left = apply(op, left, right);
                    continue :again;
                }
            }
            return left;
        }
    }

    fn apply(comptime op: []const u8, a: u64, b: u64) u64 {
        const eq = std.mem.eql;
        if (comptime eq(u8, op, "||")) return @intFromBool(a != 0 or b != 0);
        if (comptime eq(u8, op, "&&")) return @intFromBool(a != 0 and b != 0);
        if (comptime eq(u8, op, "==")) return @intFromBool(a == b);
        if (comptime eq(u8, op, "!=")) return @intFromBool(a != b);
        if (comptime eq(u8, op, "<=")) return @intFromBool(a <= b);
        if (comptime eq(u8, op, ">=")) return @intFromBool(a >= b);
        if (comptime eq(u8, op, "<")) return @intFromBool(a < b);
        if (comptime eq(u8, op, ">")) return @intFromBool(a > b);
        if (comptime eq(u8, op, "+")) return a +% b;
        if (comptime eq(u8, op, "-")) return a -% b;
        if (comptime eq(u8, op, "*")) return a *% b;
        if (comptime eq(u8, op, "/")) return if (b == 0) 0 else a / b;
        return if (b == 0) 0 else a % b;
    }

    fn unary(self: *Parser) ?u64 {
        self.depth += 1;
        defer self.depth -= 1;
        if (self.depth > max_depth) return null;
        if (self.take("!")) return @intFromBool((self.unary() orelse return null) == 0);
        if (self.take("(")) {
            const value = self.conditional() orelse return null;
            return if (self.take(")")) value else null;
        }
        if (self.take("n")) return self.n;
        const start = self.at;
        while (self.at < self.text.len and std.ascii.isDigit(self.text[self.at])) self.at += 1;
        return std.fmt.parseInt(u64, self.text[start..self.at], 10) catch null;
    }
};

test "the rules languages use" {
    try std.testing.expectEqual(1, eval("n != 1", 0).?);
    try std.testing.expectEqual(0, eval("n != 1", 1).?);
    try std.testing.expectEqual(0, eval("n > 1", 1).?);
    const russian = "n%10==1 && n%100!=11 ? 0 : n%10>=2 && n%10<=4 && (n%100<10 || n%100>=20) ? 1 : 2";
    for ([_][2]u64{ .{ 1, 0 }, .{ 2, 1 }, .{ 5, 2 }, .{ 11, 2 }, .{ 21, 0 }, .{ 22, 1 }, .{ 12, 2 } }) |c| {
        try std.testing.expectEqual(c[1], eval(russian, c[0]).?);
    }
    try std.testing.expectEqual(2, formOf("Content-Type: x\nPlural-Forms: nplurals=3; plural=n==1 ? 0 : n==0 ? 1 : 2;\n", 7).?);
}

test "a broken rule is refused" {
    for ([_][]const u8{ "", "n +", "(n", "n ? 1", "x", "n n" }) |bad| try std.testing.expectEqual(null, eval(bad, 3));
    const parens: [100]u8 = @splat('(');
    const nots: [100]u8 = @splat('!');
    try std.testing.expectEqual(null, eval(parens ++ "n", 1));
    try std.testing.expectEqual(null, eval(nots ++ "n", 1));
    try std.testing.expectEqual(0, eval("n/0", 5).?);
    try std.testing.expectEqual(null, formOf("Content-Type: x\n", 1));
}
