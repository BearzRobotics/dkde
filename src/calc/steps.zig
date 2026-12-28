// SPDX-License-Identifier: GPL-2.0-or-later
//! Show your work: the steps to an answer, written the way you would on paper.
//!
//! Each step is a line of mathematics and a short note about what was done to get
//! there ("Brackets first: 4 − 1 = 3"). The kinds of entry that have steps:
//!   * arithmetic: brackets, powers, multiplication and division, then addition and
//!     subtraction, one operation at a time, fractions over a common denominator;
//!   * equations: linear (collect, move, divide), quadratic (factor or formula);
//!   * expanding and factoring polynomials;
//!   * derivatives, and two linear equations in two unknowns.
//! `explain` returns null for an entry that has none.

const std = @import("std");
const num = @import("num.zig");
const eval = @import("eval.zig");
const symbolic = @import("symbolic.zig");
const algebra = @import("algebra.zig");
const calculus = @import("calculus.zig");
const simplify = @import("simplify.zig");
const integral = @import("integral.zig");
const ode = @import("ode.zig");
const series = @import("series.zig");
const laplace = @import("laplace.zig");
const Number = num.Number;
const Big = std.math.big.int.Managed;

pub const Error = eval.Error;

pub const Step = struct {
    /// What was done, in a few words ("Add 2 and 3").
    note: []const u8,
    /// The line of mathematics after it.
    math: []const u8,
};

pub const Ctx = struct {
    a: std.mem.Allocator,
    session: *eval.Session,
    mode: eval.Mode,
};

// ---- numbers as text ----------------------------------------------------------------------------

fn bigText(a: std.mem.Allocator, b: Big) ![]u8 {
    return b.toString(a, 10, .lower) catch return error.OutOfMemory;
}

/// Decimals are written as decimals only when the entry used a decimal point.
threadlocal var prefer_decimals: bool = false;

/// 5, −3, 7/12; 0.75 when the entry was written with decimals.
pub fn numText(a: std.mem.Allocator, x: Number) Error![]u8 {
    if (!x.isExact()) return num.format(a, x, .{ .decimals = 10 });
    const negative = x.isNegative();
    const mag = if (negative) try num.neg(a, x) else x;
    const sign: []const u8 = if (negative) "−" else "";
    if (mag.exact.den.bitCountAbs() == 1) return std.fmt.allocPrint(a, "{s}{s}", .{ sign, try bigText(a, mag.exact.num) });
    // Terminates when the denominator has only the factors 2 and 5.
    var d = try mag.exact.den.clone();
    var two = try Big.initSet(a, 2);
    var five = try Big.initSet(a, 5);
    var q = try Big.init(a);
    var r = try Big.init(a);
    while (true) {
        try q.divTrunc(&r, &d, &two);
        if (!r.eqlZero()) break;
        d = try q.clone();
    }
    while (true) {
        try q.divTrunc(&r, &d, &five);
        if (!r.eqlZero()) break;
        d = try q.clone();
    }
    _ = &two;
    _ = &five;
    if (d.bitCountAbs() == 1 and prefer_decimals) {
        const dec = try num.format(a, mag, .{ .decimals = 30 });
        return std.fmt.allocPrint(a, "{s}{s}", .{ sign, dec });
    }
    return std.fmt.allocPrint(a, "{s}{s}/{s}", .{ sign, try bigText(a, mag.exact.num), try bigText(a, mag.exact.den) });
}

/// Whether to work x and y as fractions. Both must be exact: next to a
/// fraction there may be a result that is not, such as sin(1).
fn asFractions(x: Number, y: Number) bool {
    return x == .exact and y == .exact and (isFraction(x) or isFraction(y));
}

fn isFraction(x: Number) bool {
    return x.isExact() and x.exact.den.bitCountAbs() != 1;
}

// ---- an expression tree for stepping ------------------------------------------------------------------

const N = union(enum) {
    num: Number,
    /// Text already written (an exact form, an intermediate line), and how tightly it binds.
    raw: struct { text: []const u8, prec: u8 },
    neg: *N,
    bin: struct { op: u8, l: *N, r: *N },
    fact: *N,
    pct: *N,
    call: struct { name: []const u8, arg: *N },
    /// An expanded polynomial, written in full.
    poly: algebra.Poly,
};

fn mk(a: std.mem.Allocator, n: N) Error!*N {
    const p = try a.create(N);
    p.* = n;
    return p;
}

threadlocal var allow_letters: bool = false;

fn fromNode(a: std.mem.Allocator, n: *const eval.Node) Error!?*N {
    switch (n.*) {
        .number => |v| {
            if (!v.isExact()) return null;
            return try mk(a, .{ .num = v });
        },
        .name => |nm| {
            if (!allow_letters) return null;
            return try mk(a, .{ .raw = .{ .text = nm.text, .prec = 7 } });
        },
        .unary => |u| {
            const x = (try fromNode(a, u.arg)) orelse return null;
            return switch (u.op) {
                .neg => if (x.* == .num) try mk(a, .{ .num = try num.neg(a, x.num) }) else try mk(a, .{ .neg = x }),
                .fact => try mk(a, .{ .fact = x }),
                .pct => try mk(a, .{ .pct = x }),
                .bnot => null,
            };
        },
        .binary => |b| {
            const l = (try fromNode(a, b.l)) orelse return null;
            const r = (try fromNode(a, b.r)) orelse return null;
            // 1/2 is the fraction one half, not a division to work out (when it is in lowest terms).
            if (b.op == .div and l.* == .num and r.* == .num and l.num.isInteger() and r.num.isInteger() and !r.num.isZero()) {
                const q = try num.div(a, l.num, r.num);
                if (q.exact.num.eql(l.num.exact.num) and q.exact.den.eql(r.num.exact.num)) return try mk(a, .{ .num = q });
            }
            const op: u8 = switch (b.op) {
                .add => '+',
                .sub => '-',
                .mul => '*',
                .div => '/',
                .pow => '^',
                .mod => '%',
                else => return null,
            };
            return try mk(a, .{ .bin = .{ .op = op, .l = l, .r = r } });
        },
        .call => |c| {
            if (c.args.len != 1) return null;
            const x = (try fromNode(a, c.args[0])) orelse return null;
            return try mk(a, .{ .call = .{ .name = c.name, .arg = x } });
        },
    }
}

/// A letter, or a power of one (x, x²).
fn startsWithLetter(n: *const N) bool {
    return switch (n.*) {
        .raw => |r| r.prec == 7 and r.text.len > 0 and std.ascii.isAlphabetic(r.text[0]),
        .bin => |b| b.op == '^' and startsWithLetter(b.l),
        else => false,
    };
}

fn precOf(n: *const N) u8 {
    return switch (n.*) {
        .num => |v| if (v.isNegative() or isFraction(v)) 3 else 7,
        .raw => |r| r.prec,
        .neg => 3,
        .bin => |b| switch (b.op) {
            '+', '-' => 1,
            '*', '/', '%' => 2,
            else => 4,
        },
        .fact, .pct => 5,
        .call => 6,
        .poly => |p| if (p.terms.len > 1) 1 else 7,
    };
}

/// The expression as text, with brackets where the order needs them.
fn write(a: std.mem.Allocator, n: *const N) Error![]const u8 {
    return writePrec(a, n, 0, false);
}

fn wrap(a: std.mem.Allocator, text: []const u8, need: bool) ![]const u8 {
    return if (need) std.fmt.allocPrint(a, "({s})", .{text}) else text;
}

fn writePrec(a: std.mem.Allocator, n: *const N, outer: u8, right: bool) Error![]const u8 {
    switch (n.*) {
        .num => |v| {
            const t = try numText(a, v);
            // A negative number after an operator, or under a power, is bracketed.
            const need = (v.isNegative() and (outer > 0 and (right or outer >= 4))) or (isFraction(v) and outer >= 4);
            return wrap(a, t, need);
        },
        .raw => |r| return wrap(a, r.text, r.prec < outer),
        .poly => |p| return wrap(a, try algebra.text(a, p), precOf(n) < outer),
        .neg => |x| {
            const inner = try writePrec(a, x, 3, false);
            return wrap(a, try std.fmt.allocPrint(a, "−{s}", .{inner}), outer > 3 or (outer > 0 and right));
        },
        .bin => |b| {
            const p = precOf(n);
            switch (b.op) {
                '+', '-' => {
                    const l = try writePrec(a, b.l, p, false);
                    const r = try writePrec(a, b.r, p + 1, true);
                    return wrap(a, try std.fmt.allocPrint(a, "{s} {s} {s}", .{ l, if (b.op == '+') "+" else "−", r }), outer > p);
                },
                '*', '%' => {
                    const l = try writePrec(a, b.l, p, false);
                    const r = try writePrec(a, b.r, p + 1, true);
                    // (x + 1)(x + 2): two brackets side by side.
                    if (b.op == '*' and precOf(b.l) < p and precOf(b.r) < p and b.l.* != .raw and b.r.* != .raw) {
                        return wrap(a, try std.fmt.allocPrint(a, "{s}{s}", .{ l, r }), outer > p);
                    }
                    // 2x, 3(x + 1): a number in front of a letter or a bracket is written without a sign.
                    if (b.op == '*' and b.l.* == .num and !isFraction(b.l.num) and !b.l.num.isNegative() and
                        (startsWithLetter(b.r) or (b.r.* == .bin and precOf(b.r) < p)))
                    {
                        return wrap(a, try std.fmt.allocPrint(a, "{s}{s}", .{ l, r }), outer > p);
                    }
                    return wrap(a, try std.fmt.allocPrint(a, "{s} {s} {s}", .{ l, if (b.op == '*') "×" else "mod", r }), outer > p);
                },
                '/' => {
                    const l = try writePrec(a, b.l, p + 1, false);
                    const r = try writePrec(a, b.r, p + 1, true);
                    return wrap(a, try std.fmt.allocPrint(a, "{s}/{s}", .{ l, r }), outer > p);
                },
                else => {
                    const l = try writePrec(a, b.l, p + 1, false);
                    const r = try writePrec(a, b.r, p, true);
                    return wrap(a, try writeSuperscript(a, l, r, b.r), outer > p);
                },
            }
        },
        .fact => |x| return std.fmt.allocPrint(a, "{s}!", .{try writePrec(a, x, 6, false)}),
        .pct => |x| return std.fmt.allocPrint(a, "{s}%", .{try writePrec(a, x, 6, false)}),
        .call => |c| {
            const inner = try write(a, c.arg);
            if (std.mem.eql(u8, c.name, "logic_not")) return std.fmt.allocPrint(a, "not {s}", .{try wrap(a, inner, precOf(c.arg) < 7)});
            if (std.mem.eql(u8, c.name, "sqrt")) return std.fmt.allocPrint(a, "√{s}", .{try wrap(a, inner, precOf(c.arg) < 7)});
            return std.fmt.allocPrint(a, "{s}({s})", .{ c.name, inner });
        },
    }
}

const sup_digits = [_][]const u8{ "⁰", "¹", "²", "³", "⁴", "⁵", "⁶", "⁷", "⁸", "⁹" };

/// 3² for small whole exponents, 3^(1/2) otherwise.
fn writeSuperscript(a: std.mem.Allocator, base: []const u8, exp_text: []const u8, exp: *const N) ![]const u8 {
    if (exp.* == .num and exp.num.isExact() and exp.num.isInteger() and !exp.num.isNegative()) {
        if (num.intValue(exp.num)) |k| if (k >= 0 and k < 100) {
            var out: std.ArrayList(u8) = .empty;
            try out.appendSlice(a, base);
            var buf: [8]u8 = undefined;
            const s = std.fmt.bufPrint(&buf, "{d}", .{k}) catch "";
            for (s) |c| try out.appendSlice(a, sup_digits[c - '0']);
            return out.items;
        };
    }
    return std.fmt.allocPrint(a, "{s}^{s}", .{ base, exp_text });
}

// ---- choosing the next operation ----------------------------------------------------------------------------

fn isNumber(n: *const N) bool {
    return n.* == .num;
}

/// An operation whose operands are all numbers: it can be worked out now.
fn ready(n: *const N) bool {
    return switch (n.*) {
        .bin => |b| isNumber(b.l) and isNumber(b.r),
        .neg => |x| isNumber(x),
        .fact => |x| isNumber(x),
        .pct => |x| isNumber(x),
        .call => |c| isNumber(c.arg),
        else => false,
    };
}

const Pick = struct { node: *const N, rank: u32 };

/// How early an operation goes: inside more brackets first, then powers and functions, then
/// multiplication and division, then addition and subtraction; on a tie, the leftmost.
fn rankOf(n: *const N, brackets: u32) u32 {
    const op_rank: u32 = switch (n.*) {
        .call, .fact, .pct => 4,
        .neg => 3,
        .bin => |b| switch (b.op) {
            '^' => 4,
            '*', '/', '%' => 2,
            else => 1,
        },
        else => 0,
    };
    return brackets * 10 + op_rank;
}

fn findNext(n: *const N, brackets: u32, parent_prec: u8, best: *?Pick) void {
    const p = precOf(n);
    const inside = brackets + @as(u32, if (parent_prec > p and parent_prec != 0 and n.* != .num) 1 else 0);
    if (ready(n)) {
        const r = rankOf(n, inside);
        if (best.* == null or r > best.*.?.rank) best.* = .{ .node = n, .rank = r };
        return;
    }
    switch (n.*) {
        .bin => |b| {
            findNext(b.l, inside, p, best);
            findNext(b.r, inside, p, best);
        },
        .neg => |x| findNext(x, inside, p, best),
        .fact => |x| findNext(x, inside, p, best),
        .pct => |x| findNext(x, inside, p, best),
        .call => |c| findNext(c.arg, inside, p, best),
        else => {},
    }
}

fn replace(a: std.mem.Allocator, n: *const N, target: *const N, with: *N) Error!*N {
    if (n == target) return with;
    switch (n.*) {
        .bin => |b| return mk(a, .{ .bin = .{ .op = b.op, .l = try replace(a, b.l, target, with), .r = try replace(a, b.r, target, with) } }),
        .neg => |x| return mk(a, .{ .neg = try replace(a, x, target, with) }),
        .fact => |x| return mk(a, .{ .fact = try replace(a, x, target, with) }),
        .pct => |x| return mk(a, .{ .pct = try replace(a, x, target, with) }),
        .call => |c| return mk(a, .{ .call = .{ .name = c.name, .arg = try replace(a, c.arg, target, with) } }),
        else => return @constCast(n),
    }
}

// ---- working out one operation ----------------------------------------------------------------------------------

const Between = struct { note: []const u8, text: []const u8 };

const Done = struct {
    /// The number the operation comes to (null when it has no number: an irrational root).
    value: ?Number,
    /// What it was, for the note: "Add 2 + 3 = 5".
    note: []const u8,
    /// Lines before the result, each the operation in another form (common denominators).
    between: []const Between = &.{},
};

fn lcmBig(a: std.mem.Allocator, x: Big, y: Big) Error!Big {
    var g = try Big.init(a);
    try g.ensureCapacity(@max(x.len(), y.len()) + 1); // the stdlib gcd copies into g without growing it
    try g.gcd(&x, &y);
    var q = try Big.init(a);
    var r = try Big.init(a);
    try q.divTrunc(&r, &x, &g);
    var out = try Big.init(a);
    try out.mul(&q, &y);
    return out;
}

fn intNumber(a: std.mem.Allocator, b: Big) Error!Number {
    return .{ .exact = .{ .num = b, .den = try Big.initSet(a, 1) } };
}

/// The fraction n/d with a given denominator (for a common denominator).
fn overDenominator(a: std.mem.Allocator, x: Number, d: Big) Error![]u8 {
    var scaled = try Big.init(a);
    var q = try Big.init(a);
    var r = try Big.init(a);
    try q.divTrunc(&r, &d, &x.exact.den);
    try scaled.mul(&x.exact.num, &q);
    const negative = !scaled.isPositive() and !scaled.eqlZero();
    scaled.abs();
    return std.fmt.allocPrint(a, "{s}{s}/{s}", .{ if (negative) "−" else "", try bigText(a, scaled), try bigText(a, d) });
}

fn isSquare(a: std.mem.Allocator, x: Number) Error!?Number {
    if (x.isNegative()) return null;
    return num.root(a, x, 2);
}

fn work(ctx: Ctx, n: *const N) Error!Done {
    const a = ctx.a;
    switch (n.*) {
        .neg => |x| {
            const v = try num.neg(a, x.num);
            return .{ .value = v, .note = try std.fmt.allocPrint(a, "Negate {s}", .{try numText(a, x.num)}) };
        },
        .fact => |x| {
            const v = try num.factorial(a, x.num);
            return .{ .value = v, .note = try std.fmt.allocPrint(a, "{s}! = {s}", .{ try numText(a, x.num), try numText(a, v) }) };
        },
        .pct => |x| {
            const v = try num.div(a, x.num, try num.fromInt(a, 100));
            return .{ .value = v, .note = try std.fmt.allocPrint(a, "{s}% means {s} ÷ 100", .{ try numText(a, x.num), try numText(a, x.num) }) };
        },
        .call => |c| return workFunction(ctx, c.name, c.arg.num),
        .bin => |b| return workBinary(ctx, b.op, b.l.num, b.r.num),
        else => return error.Domain,
    }
}

fn workFunction(ctx: Ctx, name: []const u8, x: Number) Error!Done {
    const a = ctx.a;
    if (std.mem.eql(u8, name, "sqrt")) {
        if (x.isNegative()) return error.Domain;
        if (try isSquare(a, x)) |r| {
            return .{ .value = r, .note = try std.fmt.allocPrint(a, "√{s} = {s}, because {s}² = {s}", .{ try numText(a, x), try numText(a, r), try numText(a, r), try numText(a, x) }) };
        }
        return .{ .value = null, .note = try std.fmt.allocPrint(a, "√{s} is not a whole square: it stays a root", .{try numText(a, x)}) };
    }
    // Any other function: the value (exact when the exact form is a fraction).
    var parse_problem: eval.Problem = .{};
    const node = try eval.parseExpr(a, try std.fmt.allocPrint(a, "{s}({s})", .{ name, try numText(a, x) }), ctx.mode, &parse_problem);
    var problem: eval.Problem = .{};
    var ev: eval.Eval = .{ .a = a, .session = ctx.session, .mode = ctx.mode, .problem = &problem };
    if (symbolic.evaluate(.{ .a = a, .session = ctx.session, .mode = ctx.mode }, node) catch null) |sym| {
        if (sym.isRational()) {
            const v: Number = if (sym.terms.len == 0) try num.fromInt(a, 0) else sym.terms[0].c;
            return .{ .value = v, .note = try std.fmt.allocPrint(a, "{s}({s}) = {s}", .{ name, try numText(a, x), try numText(a, v) }) };
        }
    }
    const v = try ev.eval(node, null);
    return .{ .value = v, .note = try std.fmt.allocPrint(a, "{s}({s}) ≈ {s}", .{ name, try numText(a, x), try numText(a, v) }) };
}

fn workBinary(ctx: Ctx, op: u8, x: Number, y: Number) Error!Done {
    const a = ctx.a;
    const xt = try numText(a, x);
    const yt = try numText(a, y);
    switch (op) {
        '+', '-' => {
            const plus = op == '+';
            const v = if (plus) try num.add(a, x, y) else try num.sub(a, x, y);
            const verb: []const u8 = if (plus) "Add" else "Subtract";
            var between: std.ArrayList(Between) = .empty;
            if (asFractions(x, y)) {
                const d = try lcmBig(a, x.exact.den, y.exact.den);
                if (!x.exact.den.eql(y.exact.den)) {
                    try between.append(a, .{
                        .note = try std.fmt.allocPrint(a, "Write both over the common denominator {s}", .{try bigText(a, d)}),
                        .text = try std.fmt.allocPrint(a, "{s} {s} {s}", .{ try overDenominator(a, x, d), if (plus) "+" else "−", try overDenominator(a, y, d) }),
                    });
                }
                var top = try Big.init(a);
                var xs = try Big.init(a);
                var ys = try Big.init(a);
                var qq = try Big.init(a);
                var rr = try Big.init(a);
                try qq.divTrunc(&rr, &d, &x.exact.den);
                try xs.mul(&x.exact.num, &qq);
                try qq.divTrunc(&rr, &d, &y.exact.den);
                try ys.mul(&y.exact.num, &qq);
                if (plus) try top.add(&xs, &ys) else try top.sub(&xs, &ys);
                const t_neg = !top.isPositive() and !top.eqlZero();
                top.abs();
                const combined = try std.fmt.allocPrint(a, "{s}{s}/{s}", .{ if (t_neg) "−" else "", try bigText(a, top), try bigText(a, d) });
                const result_text = try numText(a, v);
                if (!std.mem.eql(u8, combined, result_text)) {
                    try between.append(a, .{ .note = try std.fmt.allocPrint(a, "{s} the numerators, keep the denominator {s}", .{ verb, try bigText(a, d) }), .text = combined });
                    return .{ .value = v, .note = try std.fmt.allocPrint(a, "Reduce {s} to lowest terms", .{combined}), .between = between.items };
                }
                return .{ .value = v, .note = try std.fmt.allocPrint(a, "{s} the numerators, keep the denominator {s}", .{ verb, try bigText(a, d) }), .between = between.items };
            }
            return .{ .value = v, .note = try std.fmt.allocPrint(a, "{s} {s} {s} {s}", .{ verb, if (plus) xt else yt, if (plus) "and" else "from", if (plus) yt else xt }) };
        },
        '*' => {
            const v = try num.mul(a, x, y);
            var between: std.ArrayList(Between) = .empty;
            if (asFractions(x, y)) {
                const xn = try intNumber(a, x.exact.num);
                const yn = try intNumber(a, y.exact.num);
                const dn = try num.mul(a, try intNumber(a, x.exact.den), try intNumber(a, y.exact.den));
                const raw = try std.fmt.allocPrint(a, "{s}/{s}", .{ try numText(a, try num.mul(a, xn, yn)), try numText(a, dn) });
                if (!std.mem.eql(u8, raw, try numText(a, v))) {
                    try between.append(a, .{ .note = "Multiply the numerators and multiply the denominators", .text = raw });
                    return .{ .value = v, .note = try std.fmt.allocPrint(a, "Reduce {s} to lowest terms", .{raw}), .between = between.items };
                }
                return .{ .value = v, .note = "Multiply the numerators and multiply the denominators" };
            }
            return .{ .value = v, .note = try std.fmt.allocPrint(a, "Multiply {s} × {s}", .{ xt, yt }) };
        },
        '/' => {
            if (y.isZero()) return error.DivisionByZero;
            const v = try num.div(a, x, y);
            var between: std.ArrayList(Between) = .empty;
            if (asFractions(x, y)) {
                // Dividing by a fraction: multiply by its reciprocal.
                const recip = try num.div(a, try num.fromInt(a, 1), y);
                try between.append(a, .{
                    .note = "Dividing by a fraction is multiplying by its reciprocal",
                    .text = try std.fmt.allocPrint(a, "{s} × {s}", .{ try wrapFraction(a, x), try wrapFraction(a, recip) }),
                });
                return .{ .value = v, .note = try std.fmt.allocPrint(a, "Multiply {s} × {s}", .{ try wrapFraction(a, x), try wrapFraction(a, recip) }), .between = between.items };
            }
            return .{ .value = v, .note = try std.fmt.allocPrint(a, "Divide {s} ÷ {s}", .{ xt, yt }) };
        },
        '^' => {
            const v = try num.pow(a, x, y);
            if (!v.isExact()) return error.Domain;
            const word: []const u8 = if (num.intValue(y) == 2) "Square" else if (num.intValue(y) == 3) "Cube" else "Raise";
            if (num.intValue(y)) |k| if (k >= 2 and k <= 6 and x.isExact() and x.isInteger()) {
                var repeated: std.ArrayList(u8) = .empty;
                var i: i64 = 0;
                while (i < k) : (i += 1) {
                    if (i > 0) try repeated.appendSlice(a, " × ");
                    try repeated.appendSlice(a, try wrapNeg(a, x));
                }
                var between: std.ArrayList(Between) = .empty;
                try between.append(a, .{ .note = try std.fmt.allocPrint(a, "{s}: write the multiplication out", .{word}), .text = repeated.items });
                return .{ .value = v, .note = try std.fmt.allocPrint(a, "Multiply: {s} to the power {s} is {s}", .{ xt, yt, try numText(a, v) }), .between = between.items };
            };
            return .{ .value = v, .note = try std.fmt.allocPrint(a, "{s} {s} to the power {s}", .{ word, xt, yt }) };
        },
        '%' => {
            const v = try num.mod(a, x, y);
            return .{ .value = v, .note = try std.fmt.allocPrint(a, "{s} mod {s}: the remainder", .{ xt, yt }) };
        },
        else => return error.Domain,
    }
}

fn wrapFraction(a: std.mem.Allocator, x: Number) ![]const u8 {
    const t = try numText(a, x);
    return if (isFraction(x) or x.isNegative()) std.fmt.allocPrint(a, "({s})", .{t}) else t;
}

fn wrapNeg(a: std.mem.Allocator, x: Number) ![]const u8 {
    const t = try numText(a, x);
    return if (x.isNegative()) std.fmt.allocPrint(a, "({s})", .{t}) else t;
}

// ---- arithmetic ------------------------------------------------------------------------------------------------------

const max_steps = 60;

/// The steps of an expression with no letters.
fn arithmetic(ctx: Ctx, root_node: *const eval.Node) Error!?[]Step {
    const a = ctx.a;
    const tree = (try fromNode(a, root_node)) orelse return null;
    var steps: std.ArrayList(Step) = .empty;
    try steps.append(a, .{ .note = "Start", .math = try write(a, tree) });
    try arithmeticLoop(ctx, tree, "", &steps);
    return steps.items;
}

/// One operation at a time until a number is left; each line starts with `prefix` ("A = ").
fn arithmeticLoop(ctx: Ctx, tree0: *N, prefix: []const u8, steps: *std.ArrayList(Step)) Error!void {
    const a = ctx.a;
    var tree = tree0;
    var guard: usize = 0;
    while (tree.* != .num and guard < max_steps) : (guard += 1) {
        var best: ?Pick = null;
        findNext(tree, 0, 0, &best);
        const pick = best orelse break;
        const done = try work(ctx, pick.node);
        const value = done.value orelse {
            try steps.append(a, .{ .note = done.note, .math = try std.fmt.allocPrint(a, "{s}{s}", .{ prefix, try write(a, tree) }) });
            break;
        };
        const bracketed = pick.rank >= 10;
        const note = if (bracketed) try std.fmt.allocPrint(a, "Brackets first: {s}", .{done.note}) else done.note;
        // Intermediate forms of the same operation (common denominators), then the result.
        for (done.between) |line| {
            const raw = try mk(a, .{ .raw = .{ .text = line.text, .prec = precOf(pick.node) } });
            try steps.append(a, .{ .note = line.note, .math = try std.fmt.allocPrint(a, "{s}{s}", .{ prefix, try write(a, try replace(a, tree, pick.node, raw)) }) });
        }
        const result = try mk(a, .{ .num = value });
        tree = try replace(a, tree, pick.node, result);
        try steps.append(a, .{ .note = note, .math = try std.fmt.allocPrint(a, "{s}{s}", .{ prefix, try write(a, tree) }) });
    }
}

/// The values of the letters that have one put into the expression (V = l × w × h with l, w and h known).
fn substituteKnown(ctx: Ctx, n: *const N) Error!*N {
    const a = ctx.a;
    switch (n.*) {
        .raw => |r| {
            if (r.prec == 7 and ctx.session.vars.get(r.text) != null) {
                const v = try ctx.session.vars.get(r.text).?.load(a);
                if (v.isExact()) return mk(a, .{ .num = v });
            }
            return @constCast(n);
        },
        .bin => |b| return mk(a, .{ .bin = .{ .op = b.op, .l = try substituteKnown(ctx, b.l), .r = try substituteKnown(ctx, b.r) } }),
        .neg => |x| return mk(a, .{ .neg = try substituteKnown(ctx, x) }),
        .fact => |x| return mk(a, .{ .fact = try substituteKnown(ctx, x) }),
        .pct => |x| return mk(a, .{ .pct = try substituteKnown(ctx, x) }),
        .call => |c| return mk(a, .{ .call = .{ .name = c.name, .arg = try substituteKnown(ctx, c.arg) } }),
        else => return @constCast(n),
    }
}

/// A formula with its numbers put in: "A = 2(2·5 + 2·25 + 5·25)". The letter alone on one side is
/// not solved for: the other side is worked out by hand, line by line.
fn formulaSteps(ctx: Ctx, l: *const eval.Node, r: *const eval.Node) Error!?[]Step {
    const a = ctx.a;
    var target: []const u8 = "";
    var rhs: *const eval.Node = r;
    var reversed = false;
    if (l.* == .name and ctx.session.vars.get(l.name.text) == null and !eval.isConstant(l.name.text)) {
        target = l.name.text;
    } else if (r.* == .name and ctx.session.vars.get(r.name.text) == null and !eval.isConstant(r.name.text)) {
        target = r.name.text;
        rhs = l;
        reversed = true;
    } else return null;
    allow_letters = true;
    defer allow_letters = false;
    const tree0 = (try fromNode(a, rhs)) orelse return null;
    const tree = try substituteKnown(ctx, tree0);
    if (hasLetters(tree)) return null;
    if (tree.* == .num) return null;
    var steps: std.ArrayList(Step) = .empty;
    const prefix = try std.fmt.allocPrint(a, "{s} = ", .{target});
    const shown0 = try write(a, tree0);
    try steps.append(a, .{ .note = "Start", .math = if (reversed) try std.fmt.allocPrint(a, "{s} = {s}", .{ shown0, target }) else try std.fmt.allocPrint(a, "{s}{s}", .{ prefix, shown0 }) });
    const shown1 = try write(a, tree);
    if (!std.mem.eql(u8, shown0, shown1)) try steps.append(a, .{ .note = "Put in the values", .math = try std.fmt.allocPrint(a, "{s}{s}", .{ prefix, shown1 }) });
    try arithmeticLoop(ctx, tree, prefix, &steps);
    if (steps.items.len <= 1) return null;
    return steps.items;
}

// ---- equations ---------------------------------------------------------------------------------------------------------------

fn push(a: std.mem.Allocator, list: *std.ArrayList(Step), note: []const u8, math: []const u8) Error!void {
    try list.append(a, .{ .note = note, .math = math });
}

fn eqText(a: std.mem.Allocator, l: []const u8, r: []const u8) Error![]const u8 {
    return std.fmt.allocPrint(a, "{s} = {s}", .{ l, r });
}

fn polyOf(a: std.mem.Allocator, c: []const Number, name: []const u8) Error![]const u8 {
    return algebra.text(a, try algebra.fromDense(a, c, name));
}

fn coefAt(a: std.mem.Allocator, c: []const Number, i: usize) Error!Number {
    if (i < c.len) return c[i];
    return num.fromInt(a, 0);
}

/// "+ 3" or "− 3x": a term to add to both sides, written with its sign.
fn withSign(a: std.mem.Allocator, term: []const u8, negative: bool) Error![]const u8 {
    return std.fmt.allocPrint(a, "{s} {s}", .{ if (negative) "−" else "+", term });
}

fn absNumber(a: std.mem.Allocator, x: Number) Error!Number {
    return if (x.isNegative()) num.neg(a, x) else x;
}

fn linearEquation(ctx: Ctx, start: []const u8, cl: []const Number, cr: []const Number, name: []const u8) Error![]Step {
    const a = ctx.a;
    var steps: std.ArrayList(Step) = .empty;
    try push(a, &steps, "Start", start);
    // Combined form of each side.
    var a1 = try coefAt(a, cl, 1);
    var b1 = try coefAt(a, cl, 0);
    var a2 = try coefAt(a, cr, 1);
    var b2 = try coefAt(a, cr, 0);
    var lc = [_]Number{ b1, a1 };
    var rc = [_]Number{ b2, a2 };
    var lt = try polyOf(a, &lc, name);
    var rt = try polyOf(a, &rc, name);
    const combined = try eqText(a, lt, rt);
    if (!std.mem.eql(u8, combined, start)) try push(a, &steps, "Expand the brackets and combine like terms on each side", combined);
    // The letter on both sides: subtract the right one from both.
    if (!a2.isZero()) {
        const term = try polyOf(a, &[_]Number{ try num.fromInt(a, 0), try absNumber(a, a2) }, name);
        const sign = try withSign(a, term, !a2.isNegative());
        try push(a, &steps, try std.fmt.allocPrint(a, "{s} {s} {s} both sides", .{ if (a2.isNegative()) "Add" else "Subtract", term, if (a2.isNegative()) "to" else "from" }), try eqText(a, try std.fmt.allocPrint(a, "{s} {s}", .{ lt, sign }), try std.fmt.allocPrint(a, "{s} {s}", .{ rt, sign })));
        a1 = try num.sub(a, a1, a2);
        a2 = try num.fromInt(a, 0);
        lc = .{ b1, a1 };
        rc = .{ b2, a2 };
        lt = try polyOf(a, &lc, name);
        rt = try polyOf(a, &rc, name);
        try push(a, &steps, "Simplify", try eqText(a, lt, rt));
    }
    // The letter has gone: the equation is always true, or never.
    if (a1.isZero()) {
        const same = (try num.order(a, b1, b2)) == .eq;
        try push(a, &steps, if (same) "Both sides are the same: true for every value" else "The two sides can never be equal: no value works", try eqText(a, try numText(a, b1), try numText(a, b2)));
        return steps.items;
    }
    // The constant on the left: move it across.
    if (!b1.isZero()) {
        const abs_b = try absNumber(a, b1);
        const sign = try withSign(a, try numText(a, abs_b), !b1.isNegative());
        try push(a, &steps, try std.fmt.allocPrint(a, "{s} {s} {s} both sides", .{ if (b1.isNegative()) "Add" else "Subtract", try numText(a, abs_b), if (b1.isNegative()) "to" else "from" }), try eqText(a, try std.fmt.allocPrint(a, "{s} {s}", .{ lt, sign }), try std.fmt.allocPrint(a, "{s} {s}", .{ rt, sign })));
        b2 = try num.sub(a, b2, b1);
        b1 = try num.fromInt(a, 0);
        lc = .{ b1, a1 };
        rc = .{ b2, a2 };
        lt = try polyOf(a, &lc, name);
        rt = try polyOf(a, &rc, name);
        try push(a, &steps, "Simplify", try eqText(a, lt, rt));
    }
    if (a1.isZero()) {
        const text = if (b2.isZero()) "Both sides are 0: true for every value" else "0 equals a number that is not 0: no value works";
        try push(a, &steps, text, if (b2.isZero()) "0 = 0" else try eqText(a, "0", try numText(a, b2)));
        return steps.items;
    }
    // A fraction in front of the letter: multiply by its reciprocal.
    if (isFraction(a1)) {
        const recip = try num.div(a, try num.fromInt(a, 1), a1);
        const rec_text = try wrapFraction(a, recip);
        const rhs = try numText(a, b2);
        try push(a, &steps, try std.fmt.allocPrint(a, "Multiply both sides by {s}, the reciprocal of {s}", .{ try numText(a, recip), try numText(a, a1) }), try eqText(a, try std.fmt.allocPrint(a, "{s}({s})", .{ rec_text, lt }), try std.fmt.allocPrint(a, "{s}({s})", .{ rec_text, rhs })));
        const answer0 = try eqText(a, name, try numText(a, try num.div(a, b2, a1)));
        try push(a, &steps, "Simplify", answer0);
        return steps.items;
    }
    // Divide by the coefficient.
    if (!num.isOneNumber(a1)) {
        const at = try numText(a, a1);
        const wrapped = if (a1.isNegative() or isFraction(a1)) try std.fmt.allocPrint(a, "({s})", .{at}) else at;
        const rhs = try numText(a, b2);
        const rhs_w = if (b2.isNegative() or isFraction(b2)) try std.fmt.allocPrint(a, "({s})", .{rhs}) else rhs;
        try push(a, &steps, try std.fmt.allocPrint(a, "Divide both sides by {s}", .{at}), try eqText(a, try std.fmt.allocPrint(a, "{s}/{s}", .{ lt, wrapped }), try std.fmt.allocPrint(a, "{s}/{s}", .{ rhs_w, wrapped })));
    }
    const x = try num.div(a, b2, a1);
    const answer = try eqText(a, name, try numText(a, x));
    if (steps.items.len > 0 and std.mem.eql(u8, steps.items[steps.items.len - 1].math, answer)) return steps.items;
    try push(a, &steps, if (num.isOneNumber(a1)) "The letter is alone" else "Simplify", answer);
    return steps.items;
}

/// The squares inside a whole number: 72 = 6² × 2.
fn radicalText(a: std.mem.Allocator, n: u64) Error!?[]const u8 {
    var sq: u64 = 1;
    var rest = n;
    var p: u64 = 2;
    // Squares of larger primes are not looked for: the steps do without.
    while (p * p <= rest and p <= 1_000_000) : (p += 1) {
        while (rest % (p * p) == 0) {
            rest /= p * p;
            sq *= p;
        }
    }
    if (sq == 1) return null;
    if (rest == 1) return try std.fmt.allocPrint(a, "√{d} = √({d} × {d}) = {d}", .{ n, sq * sq, rest, sq });
    return try std.fmt.allocPrint(a, "√{d} = √({d} × {d}) = {d}√{d}", .{ n, sq * sq, rest, sq, rest });
}

fn linearFactorText(a: std.mem.Allocator, f: []const Number, name: []const u8) Error![]const u8 {
    return std.fmt.allocPrint(a, "({s})", .{try polyOf(a, f, name)});
}

/// A whole number with a proper minus sign.
fn iText(a: std.mem.Allocator, v: i64) Error![]const u8 {
    return std.fmt.allocPrint(a, "{s}{d}", .{ if (v < 0) "−" else "", @abs(v) });
}

/// The same, in brackets when negative: (−3).
fn iWrap(a: std.mem.Allocator, v: i64) Error![]const u8 {
    return if (v < 0) std.fmt.allocPrint(a, "({s})", .{try iText(a, v)}) else iText(a, v);
}

fn gcdInt(x: i64, y: i64) i64 {
    return @intCast(std.math.gcd(@as(u64, @intCast(@abs(x))), @as(u64, @intCast(@abs(y)))));
}

/// "Find two numbers that multiply to c and add to b" (and the grouping method when a is not 1):
/// the steps up to the point where the brackets are known. False if no whole numbers work.
fn factorByNumbers(ctx: Ctx, steps: *std.ArrayList(Step), c: []const Number, name: []const u8, equals_zero: bool) Error!bool {
    const tail: []const u8 = if (equals_zero) " = 0" else "";
    const a = ctx.a;
    const qa = num.intValue(c[2]) orelse return false;
    const qb = num.intValue(c[1]) orelse return false;
    const qc = num.intValue(c[0]) orelse return false;
    // Finding two numbers by hand is for small ones, and their products must fit.
    for ([_]i64{ qa, qb, qc }) |q| if (@abs(q) > 1_000_000_000) return false;
    const A = try numText(a, c[2]);
    const B = try numText(a, c[1]);
    const C = try numText(a, c[0]);
    // Find the two numbers.
    const ac = qa * qc;
    var m: i64 = 0;
    var n: i64 = 0;
    const divs = (try algebra.divisors(a, try num.fromInt(a, ac))) orelse return false;
    var found = false;
    outer: for (divs) |d| {
        var sign: i64 = 1;
        while (sign >= -1) : (sign -= 2) {
            const mm = sign * @as(i64, @intCast(d));
            if (@rem(ac, mm) != 0) continue;
            const nn = @divExact(ac, mm);
            if (mm + nn == qb) {
                if (mm <= nn) {
                    m = mm;
                    n = nn;
                } else {
                    m = nn;
                    n = mm;
                }
                found = true;
                break :outer;
            }
        }
    }
    if (!found) return false;
    if (qa == 1) {
        try push(a, steps, try std.fmt.allocPrint(a, "Find two numbers that multiply to {s} and add to {s}: {s} and {s}", .{ C, B, try iText(a, m), try iText(a, n) }), try std.fmt.allocPrint(a, "{s} × {s} = {s},   {s} + {s} = {s}", .{ try iWrap(a, m), try iWrap(a, n), try iText(a, qc), try iWrap(a, m), try iWrap(a, n), try iText(a, qb) }));
    } else {
        try push(a, steps, try std.fmt.allocPrint(a, "Multiply {s} and {s}: {s}. Find two numbers that multiply to {s} and add to {s}: {s} and {s}", .{ A, C, try iText(a, ac), try iText(a, ac), B, try iText(a, m), try iText(a, n) }), try std.fmt.allocPrint(a, "{s} × {s} = {s},   {s} + {s} = {s}", .{ try iWrap(a, m), try iWrap(a, n), try iText(a, ac), try iWrap(a, m), try iWrap(a, n), try iText(a, qb) }));
        // Split the middle term, group in pairs, take out what each pair shares.
        var pair = [2]i64{ m, n };
        var attempt: usize = 0;
        while (attempt < 2) : (attempt += 1) {
            const first = pair[0];
            const second = pair[1];
            const g1 = gcdInt(qa, first);
            const in1a = @divExact(qa, g1);
            const in1b = @divExact(first, g1);
            // The second pair, n x + c, must be g2 times the same bracket.
            if (in1a == 0 or @rem(second, in1a) != 0 or @divExact(second, in1a) * in1b != qc) {
                pair = .{ n, m };
                continue;
            }
            const g2 = @divExact(second, in1a);
            const sq_term = try termStr(a, qa, 2, name, true);
            try push(a, steps, "Split the middle term", try std.fmt.allocPrint(a, "{s}{s}{s}{s}{s}", .{ sq_term, try termStr(a, first, 1, name, false), try termStr(a, second, 1, name, false), try termStr(a, qc, 0, name, false), tail }));
            try push(a, steps, "Group the terms in pairs", try std.fmt.allocPrint(a, "({s}{s}) + ({s}{s}){s}", .{ sq_term, try termStr(a, first, 1, name, false), try termStr(a, second, 1, name, true), try termStr(a, qc, 0, name, false), tail }));
            const bracket = try polyOf(a, &[_]Number{ try num.fromInt(a, in1b), try num.fromInt(a, in1a) }, name);
            const g1x = try polyOf(a, &[_]Number{ try num.fromInt(a, 0), try num.fromInt(a, g1) }, name);
            const g2_mag: i64 = @intCast(@abs(g2));
            try push(a, steps, "Take out what each pair shares", try std.fmt.allocPrint(a, "{s}({s}) {s} {d}({s}){s}", .{ g1x, bracket, if (g2 < 0) "−" else "+", g2_mag, bracket, tail }));
            const outer_factor = try polyOf(a, &[_]Number{ try num.fromInt(a, g2), try num.fromInt(a, g1) }, name);
            try push(a, steps, try std.fmt.allocPrint(a, "Take out the common bracket ({s})", .{bracket}), try std.fmt.allocPrint(a, "({s})({s}){s}", .{ outer_factor, bracket, tail }));
            break;
        }
    }

    return true;
}

fn quadraticEquation(ctx: Ctx, start: []const u8, diff: []const Number, name: []const u8) Error![]Step {
    const a = ctx.a;
    var steps: std.ArrayList(Step) = .empty;
    try push(a, &steps, "Start", start);
    var c = try a.dupe(Number, algebra.trimmed(diff));
    const standard = try eqText(a, try polyOf(a, c, name), "0");
    const pure_square = c.len == 3 and c[1].isZero() and !c[0].isZero();
    if (!pure_square and !std.mem.eql(u8, standard, start)) try push(a, &steps, "Move everything to one side and combine like terms", standard);
    // Whole-number coefficients with a positive leading one.
    const pr = try algebra.primitive(a, c);
    if (!num.isOneNumber(pr.content)) {
        const k = pr.content;
        const note = if (k.isInteger() and !k.isNegative())
            try std.fmt.allocPrint(a, "Divide both sides by {s} (every coefficient has that factor)", .{try numText(a, k)})
        else if (k.isInteger())
            try std.fmt.allocPrint(a, "Divide both sides by {s}", .{try numText(a, k)})
        else
            try std.fmt.allocPrint(a, "Multiply both sides by {s} to clear the fractions", .{try numText(a, try num.div(a, try num.fromInt(a, 1), k))});
        c = pr.prim;
        try push(a, &steps, note, try eqText(a, try polyOf(a, c, name), "0"));
    }
    const qa = num.intValue(c[2]) orelse return steps.items;
    const qb = num.intValue(c[1]) orelse return steps.items;
    const qc = num.intValue(c[0]) orelse return steps.items;
    const A = try numText(a, c[2]);
    const B = try numText(a, c[1]);
    const C = try numText(a, c[0]);
    // c = 0: take the letter out.
    if (qc == 0) {
        const inner = try polyOf(a, &[_]Number{ c[1], c[2] }, name);
        try push(a, &steps, "Factor out the common letter", try std.fmt.allocPrint(a, "{s}({s}) = 0", .{ name, inner }));
        const r2 = try num.div(a, try num.neg(a, c[1]), c[2]);
        try push(a, &steps, "A product is zero when one factor is zero", try std.fmt.allocPrint(a, "{s} = 0   or   {s} = 0", .{ name, inner }));
        try push(a, &steps, "Solve each", try std.fmt.allocPrint(a, "{s} = 0   or   {s} = {s}", .{ name, name, try numText(a, r2) }));
        return steps.items;
    }
    // b = 0: a square.
    if (qb == 0) {
        const rhs = try num.div(a, try num.neg(a, c[0]), c[2]);
        // Said only when something moves: for x² = 2 the equation already reads so.
        const moved = try eqText(a, try polyOf(a, &[_]Number{ try num.fromInt(a, 0), try num.fromInt(a, 0), c[2] }, name), try numText(a, try num.neg(a, c[0])));
        if (steps.items.len == 0 or !std.mem.eql(u8, steps.items[steps.items.len - 1].math, moved)) {
            try push(a, &steps, try std.fmt.allocPrint(a, "Move {s} to the other side", .{C}), moved);
        }
        if (!num.isOneNumber(c[2])) try push(a, &steps, try std.fmt.allocPrint(a, "Divide both sides by {s}", .{A}), try eqText(a, try std.fmt.allocPrint(a, "{s}²", .{name}), try numText(a, rhs)));
        const sym = try symbolic.rational(a, rhs);
        if (rhs.isNegative()) {
            const pos = try symbolic.rational(a, try num.neg(a, rhs));
            const root = (try symbolic.sqrt(a, pos)) orelse return steps.items;
            try push(a, &steps, "A square is never negative: the roots are not real. Take the square root of both sides", try eqText(a, name, try std.fmt.allocPrint(a, "±{s}i", .{try symbolic.format(a, root)})));
            return steps.items;
        }
        const root = (try symbolic.sqrt(a, sym)) orelse return steps.items;
        try push(a, &steps, "Take the square root of both sides (both signs)", try eqText(a, name, try std.fmt.allocPrint(a, "±√{s}", .{try wrapFraction(a, rhs)})));
        if (rhs.isExact() and rhs.isInteger() and num.intValue(rhs) != null) {
            if (try radicalText(a, @intCast(num.intValue(rhs).?))) |rt| try push(a, &steps, "Simplify the root", rt);
        }
        try push(a, &steps, "The two solutions", try eqText(a, name, try std.fmt.allocPrint(a, "±{s}", .{try symbolic.format(a, root)})));
        return steps.items;
    }
    // Whole-number factors?
    const fac = try algebra.factorDense(a, c);
    var linear_factors: usize = 0;
    var total_mult: u32 = 0;
    for (fac.factors) |f| {
        if (algebra.degree(f.coefs) == 1) linear_factors += 1;
        total_mult += f.mult * @as(u32, @intCast(algebra.degree(f.coefs)));
    }
    if (linear_factors == fac.factors.len and total_mult == 2) {
        if (!try factorByNumbers(ctx, &steps, c, name, true)) return steps.items;
        // The factored form, then each factor to zero.
        var product: std.ArrayList(u8) = .empty;
        var zeros: std.ArrayList(u8) = .empty;
        var answers: std.ArrayList(u8) = .empty;
        for (fac.factors) |f| {
            const ft = try linearFactorText(a, f.coefs, name);
            const r1 = try num.div(a, try num.neg(a, f.coefs[0]), f.coefs[1]);
            try product.appendSlice(a, ft);
            if (f.mult > 1) try product.appendSlice(a, "²");
            if (zeros.items.len > 0) try zeros.appendSlice(a, "   or   ");
            try zeros.print(a, "{s} = 0", .{try polyOf(a, f.coefs, name)});
            if (answers.items.len > 0) try answers.appendSlice(a, "   or   ");
            try answers.print(a, "{s} = {s}", .{ name, try numText(a, r1) });
        }
        if (qa == 1) try push(a, &steps, "Write it as a product of brackets", try std.fmt.allocPrint(a, "{s} = 0", .{product.items}));
        try push(a, &steps, "A product is zero when one factor is zero", zeros.items);
        try push(a, &steps, "Solve each", answers.items);
        return steps.items;
    }
    // The quadratic formula.
    try push(a, &steps, "No whole-number factors work: use the quadratic formula", try std.fmt.allocPrint(a, "{s} = (−b ± √(b² − 4ac)) / (2a)", .{name}));
    try push(a, &steps, try std.fmt.allocPrint(a, "Here a = {s}, b = {s}, c = {s}", .{ A, B, C }), try std.fmt.allocPrint(a, "{s} = (−({s}) ± √(({s})² − 4({s})({s}))) / (2({s}))", .{ name, B, B, A, C, A }));
    const disc = try num.sub(a, try num.mul(a, c[1], c[1]), try num.mul(a, try num.fromInt(a, 4), try num.mul(a, c[2], c[0])));
    const dt = try numText(a, disc);
    try push(a, &steps, "Work out what is under the root (the discriminant)", try std.fmt.allocPrint(a, "({s})² − 4({s})({s}) = {s}", .{ B, A, C, dt }));
    const neg_b = try numText(a, try num.neg(a, c[1]));
    const two_a = try numText(a, try num.mul(a, try num.fromInt(a, 2), c[2]));
    if (disc.isNegative()) {
        const mag = try num.neg(a, disc);
        try push(a, &steps, "The discriminant is negative: there is no real root, the roots are complex (i = √−1)", try std.fmt.allocPrint(a, "{s} = ({s} ± √({s})) / {s}", .{ name, neg_b, dt, two_a }));
        if (num.intValue(mag)) |mv| if (try radicalText(a, @intCast(mv))) |rt| try push(a, &steps, "Simplify the root of the positive part, and put i in front", rt);
    } else {
        try push(a, &steps, "Put the numbers in", try std.fmt.allocPrint(a, "{s} = ({s} ± √{s}) / {s}", .{ name, neg_b, dt, two_a }));
        if (num.intValue(disc)) |dv| if (try radicalText(a, @intCast(dv))) |rt| try push(a, &steps, "Simplify the root", rt);
    }
    if (try algebra.solveDense(a, c)) |sol| {
        var out: std.ArrayList(u8) = .empty;
        const all = [_][]algebra.Root{ sol.real, sol.complex };
        for (all) |group| for (group) |r| {
            if (out.items.len > 0) try out.appendSlice(a, "   or   ");
            try out.print(a, "{s} = {s}", .{ name, try algebra.rootText(a, r) });
        };
        try push(a, &steps, "The two solutions", out.items);
        if (sol.real.len == 2) {
            const v1 = try symbolic.toNumber(a, sol.real[0].re);
            const v2 = try symbolic.toNumber(a, sol.real[1].re);
            try push(a, &steps, "As decimals", try std.fmt.allocPrint(a, "{s} ≈ {s}   or   {s} ≈ {s}", .{ name, try num.format(a, v1, .{ .decimals = 6 }), name, try num.format(a, v2, .{ .decimals = 6 }) }));
        }
    }
    return steps.items;
}

/// A term of a polynomial with its sign: "6x²", " − 9x", " + 2". The first term has no plus.
fn termStr(a: std.mem.Allocator, v: i64, power: u8, name: []const u8, first: bool) Error![]const u8 {
    const mag: u64 = @abs(v);
    var body: std.ArrayList(u8) = .empty;
    if (power == 0) {
        try body.print(a, "{d}", .{mag});
    } else {
        if (mag != 1) try body.print(a, "{d}", .{mag});
        try body.appendSlice(a, name);
        if (power > 1) try body.appendSlice(a, try sup(a, power));
    }
    if (first) return std.fmt.allocPrint(a, "{s}{s}", .{ if (v < 0) "−" else "", body.items });
    return std.fmt.allocPrint(a, " {s} {s}", .{ if (v < 0) "−" else "+", body.items });
}

/// Equations in one letter: linear and quadratic.
fn equation(ctx: Ctx, l: *const eval.Node, r: *const eval.Node) Error!?[]Step {
    const a = ctx.a;
    // A formula with the numbers put in is worked out, not solved.
    if (try formulaSteps(ctx, l, r)) |f| return f;
    const actx: algebra.Ctx = .{ .a = a, .session = ctx.session };
    const pl = (try algebra.fromNode(actx, l)) orelse return null;
    const pr = (try algebra.fromNode(actx, r)) orelse return null;
    const diff = try algebra.sub(a, pl, pr);
    const name = algebra.onlyVar(diff) orelse algebra.onlyVar(pl) orelse algebra.onlyVar(pr) orelse return null;
    const cl = (try algebra.dense(a, pl, name)) orelse return null;
    const cr = (try algebra.dense(a, pr, name)) orelse return null;
    const cd = (try algebra.dense(a, diff, name)) orelse return null;
    const deg = algebra.degree(cd);
    allow_letters = true;
    defer allow_letters = false;
    const ln = (try fromNode(a, l)) orelse return null;
    const rn = (try fromNode(a, r)) orelse return null;
    const start = try eqText(a, try write(a, ln), try write(a, rn));
    if (deg <= 1) return try linearEquation(ctx, start, cl, cr, name);
    if (deg == 2) return try quadraticEquation(ctx, start, cd, name);
    return null;
}

// ---- expanding ----------------------------------------------------------------------------------------------------------------

fn polyOfN(ctx: Ctx, n: *const N) Error!?algebra.Poly {
    const a = ctx.a;
    switch (n.*) {
        .num => |v| return try algebra.constant(a, v),
        .raw => |r| {
            if (r.prec == 7 and r.text.len > 0 and std.ascii.isAlphabetic(r.text[0])) return try algebra.variable(a, r.text);
            return null;
        },
        .poly => |p| return p,
        .neg => |x| {
            const p = (try polyOfN(ctx, x)) orelse return null;
            return try algebra.scale(a, p, try num.fromInt(a, -1));
        },
        .bin => |b| {
            const l = (try polyOfN(ctx, b.l)) orelse return null;
            const r = (try polyOfN(ctx, b.r)) orelse return null;
            switch (b.op) {
                '+' => return try algebra.add(a, l, r),
                '-' => return try algebra.sub(a, l, r),
                '*' => return try algebra.mul(a, l, r),
                '^' => {
                    if (b.r.* != .num or !b.r.num.isInteger() or b.r.num.isNegative()) return null;
                    const k = num.intValue(b.r.num) orelse return null;
                    return try algebra.powInt(a, l, @intCast(k));
                },
                else => return null,
            }
        },
        else => return null,
    }
}

fn termCount(p: algebra.Poly) usize {
    return p.terms.len;
}

/// A node that is a product with a sum in it, or a power of a sum.
fn expandable(ctx: Ctx, n: *const N) Error!bool {
    if (n.* != .bin) return false;
    const b = n.bin;
    if (b.op == '*') {
        const l = (try polyOfN(ctx, b.l)) orelse return false;
        const r = (try polyOfN(ctx, b.r)) orelse return false;
        return termCount(l) > 1 or termCount(r) > 1;
    }
    if (b.op == '^' and b.r.* == .num and b.r.num.isInteger() and !b.r.num.isNegative()) {
        const k = num.intValue(b.r.num) orelse return false;
        const base = (try polyOfN(ctx, b.l)) orelse return false;
        // Written out, (x + 1)^2000 is a few thousand pages of lines (and (x + 1)^100000000 never ends): past
        // this, the power is expanded in one step, by the polynomial arithmetic, which has its own limit.
        const t: i64 = @intCast(termCount(base));
        return k >= 2 and t > 1 and k <= 100 and k * t * t <= 400;
    }
    return false;
}

/// The innermost expandable node, leftmost first.
fn findExpandable(ctx: Ctx, n: *const N) Error!?*const N {
    switch (n.*) {
        .bin => |b| {
            if (try findExpandable(ctx, b.l)) |t| return t;
            if (try findExpandable(ctx, b.r)) |t| return t;
        },
        .neg => |x| if (try findExpandable(ctx, x)) |t| return t,
        else => {},
    }
    if (try expandable(ctx, n)) return n;
    return null;
}

fn singleTerm(a: std.mem.Allocator, vars: []const []const u8, t: algebra.PTerm) Error!algebra.Poly {
    const items = try a.alloc(algebra.PTerm, 1);
    items[0] = t;
    return .{ .vars = vars, .terms = items };
}

/// 2x or −3: one term of a polynomial as text.
fn oneTermText(a: std.mem.Allocator, vars: []const []const u8, t: algebra.PTerm) Error![]const u8 {
    return algebra.text(a, try singleTerm(a, vars, t));
}

/// Every term of the first times every term of the second, as written on paper.
fn distributionRows(ctx: Ctx, steps: *std.ArrayList(Step), x: algebra.Poly, y: algebra.Poly, context: ?struct { tree: *const N, target: *const N }) Error!algebra.Poly {
    const a = ctx.a;
    const xo = try algebra.orderedTerms(a, x);
    const yo = try algebra.orderedTerms(a, y);
    var dist: std.ArrayList(u8) = .empty;
    var unmerged: std.ArrayList(u8) = .empty;
    var first = true;
    for (xo.terms) |s| for (yo.terms) |t| {
        const sw = try oneTermText(a, xo.vars, s);
        const tw = try oneTermText(a, yo.vars, t);
        const sb = if (s.c.isNegative()) try std.fmt.allocPrint(a, "({s})", .{sw}) else sw;
        const tb = if (t.c.isNegative()) try std.fmt.allocPrint(a, "({s})", .{tw}) else tw;
        if (!first) try dist.appendSlice(a, " + ");
        try dist.print(a, "{s} × {s}", .{ sb, tb });
        // The product of the two single terms.
        const prod = try algebra.mul(a, try singleTerm(a, xo.vars, s), try singleTerm(a, yo.vars, t));
        const pt = try algebra.text(a, prod);
        if (first) {
            try unmerged.appendSlice(a, pt);
        } else if (std.mem.startsWith(u8, pt, "−")) {
            try unmerged.print(a, " − {s}", .{pt[3..]});
        } else try unmerged.print(a, " + {s}", .{pt});
        first = false;
    };
    const merged = try algebra.mul(a, x, y);
    const merged_text = try algebra.text(a, merged);
    const rows = [_]struct { note: []const u8, text: []const u8 }{
        .{ .note = "Multiply every term of the first bracket by every term of the second", .text = dist.items },
        .{ .note = "Work out each product", .text = unmerged.items },
    };
    for (rows) |r| {
        const shown = if (context) |c| blk: {
            const raw = try mk(a, .{ .raw = .{ .text = r.text, .prec = 1 } });
            break :blk try write(a, try replace(a, c.tree, c.target, raw));
        } else r.text;
        try push(a, steps, r.note, shown);
    }
    if (!std.mem.eql(u8, merged_text, unmerged.items)) {
        const shown = if (context) |c| try write(a, try replace(a, c.tree, c.target, try mk(a, .{ .poly = merged }))) else merged_text;
        try push(a, steps, "Combine like terms", shown);
    }
    return merged;
}

/// Expands one product or power inside the expression and returns the expression with the
/// result put in its place.
fn expandOne(ctx: Ctx, steps: *std.ArrayList(Step), tree: *N, target: *const N) Error!*N {
    const a = ctx.a;
    const b = target.bin;
    if (b.op == '*') {
        const l = (try polyOfN(ctx, b.l)).?;
        const r = (try polyOfN(ctx, b.r)).?;
        const result = try distributionRows(ctx, steps, l, r, .{ .tree = tree, .target = target });
        return replace(a, tree, target, try mk(a, .{ .poly = result }));
    }
    // A power: write it out as a product, then multiply from the left.
    const base = (try polyOfN(ctx, b.l)).?;
    const k: usize = @intCast(num.intValue(b.r.num).?);
    const base_text = try algebra.text(a, base);
    var product: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < k) : (i += 1) try product.print(a, "({s})", .{base_text});
    const raw = try mk(a, .{ .raw = .{ .text = product.items, .prec = 2 } });
    try push(a, steps, "Write the power as a product of brackets", try write(a, try replace(a, tree, target, raw)));
    var acc = base;
    i = 1;
    while (i < k) : (i += 1) {
        const last = i + 1 == k;
        acc = try distributionRows(ctx, steps, acc, base, null);
        _ = last;
    }
    const final = try mk(a, .{ .poly = acc });
    const replaced = try replace(a, tree, target, final);
    if (!std.mem.eql(u8, try write(a, replaced), steps.items[steps.items.len - 1].math)) try push(a, steps, "Put the result back", try write(a, replaced));
    return replaced;
}

fn hasLetters(n: *const N) bool {
    return switch (n.*) {
        .raw => |r| r.prec == 7 and r.text.len > 0 and std.ascii.isAlphabetic(r.text[0]),
        .bin => |b| hasLetters(b.l) or hasLetters(b.r),
        .neg => |x| hasLetters(x),
        .fact, .pct => |x| hasLetters(x),
        .call => |c| hasLetters(c.arg),
        else => false,
    };
}

/// Steps for an expression with letters: expand each product and power, then combine like terms.
fn expansion(ctx: Ctx, node: *const eval.Node) Error!?[]Step {
    const a = ctx.a;
    allow_letters = true;
    defer allow_letters = false;
    var tree = (try fromNode(a, node)) orelse return null;
    if (!hasLetters(tree)) return null;
    var steps: std.ArrayList(Step) = .empty;
    try push(a, &steps, "Start", try write(a, tree));
    var guard: usize = 0;
    while (guard < 12) : (guard += 1) {
        const target = (try findExpandable(ctx, tree)) orelse break;
        tree = try expandOne(ctx, &steps, tree, target);
    }
    // Whatever is left: combine like terms.
    const total = (try polyOfN(ctx, tree)) orelse return null;
    const final_text = try algebra.text(a, total);
    if (!std.mem.eql(u8, final_text, steps.items[steps.items.len - 1].math)) {
        try push(a, &steps, "Combine like terms", final_text);
    }
    if (steps.items.len <= 1) return null;
    return steps.items;
}

// ---- factoring ------------------------------------------------------------------------------------------------------------------

fn intSqrt(v: i64) ?i64 {
    if (v < 0) return null;
    const r: i64 = @intFromFloat(@floor(@sqrt(@as(f64, @floatFromInt(v)))));
    var k = if (r > 0) r - 1 else 0;
    while (k <= r + 1) : (k += 1) if (k * k == v) return k;
    return null;
}

/// x² for a plain letter, (2x)² otherwise.
fn squareOf(a: std.mem.Allocator, text: []const u8, plain: bool) Error![]const u8 {
    return if (plain) std.fmt.allocPrint(a, "{s}²", .{text}) else std.fmt.allocPrint(a, "({s})²", .{text});
}

/// The steps that turn a polynomial into factors.
fn factorSteps(ctx: Ctx, inner: []const u8) Error!?[]Step {
    const a = ctx.a;
    var problem: eval.Problem = .{};
    const node = eval.parseExpr(a, inner, ctx.mode, &problem) catch return null;
    const actx: algebra.Ctx = .{ .a = a, .session = ctx.session };
    const poly = (try algebra.fromNode(actx, node)) orelse return null;
    const name = algebra.onlyVar(poly) orelse return null;
    const coefs = (try algebra.dense(a, poly, name)) orelse return null;
    var steps: std.ArrayList(Step) = .empty;
    allow_letters = true;
    const written = if (try fromNode(a, node)) |t| try write(a, t) else inner;
    allow_letters = false;
    try push(a, &steps, "Start", written);
    const standard = try polyOf(a, coefs, name);
    if (!std.mem.eql(u8, standard, written)) try push(a, &steps, "Write it in standard form", standard);
    const d0 = algebra.degree(coefs);
    if (d0 == 0) return null;
    // The common factor: the number and the lowest power of the letter.
    var low: usize = 0;
    while (low < coefs.len and coefs[low].isZero()) low += 1;
    const pr = try algebra.primitive(a, coefs);
    var rest: []const Number = pr.prim;
    var taken: std.ArrayList(u8) = .empty;
    if (!num.isOneNumber(pr.content)) {
        if (pr.content.isNegative() and num.isOneNumber(try num.neg(a, pr.content))) {
            try taken.appendSlice(a, "−");
        } else try taken.appendSlice(a, try numText(a, pr.content));
    }
    if (low > 0) {
        try taken.appendSlice(a, name);
        if (low > 1) try taken.appendSlice(a, try sup(a, @intCast(low)));
        rest = rest[low..];
    }
    if (taken.items.len > 0) {
        const inside = try polyOf(a, rest, name);
        const wrapped = if (rest.len > 1) try std.fmt.allocPrint(a, "({s})", .{inside}) else inside;
        try push(a, &steps, try std.fmt.allocPrint(a, "Take out the common factor {s}", .{taken.items}), try std.fmt.allocPrint(a, "{s}{s}", .{ taken.items, wrapped }));
    }
    var current = try a.dupe(Number, algebra.trimmed(rest));
    // Higher degrees: rational roots, one at a time.
    var found_roots: std.ArrayList(Number) = .empty;
    while (algebra.degree(current) >= 3) {
        const pr2 = try algebra.primitive(a, current);
        const p_divs = (try algebra.divisors(a, pr2.prim[0])) orelse break;
        const q_divs = (try algebra.divisors(a, pr2.prim[pr2.prim.len - 1])) orelse break;
        var tried: std.ArrayList(u8) = .empty;
        var root: ?Number = null;
        search: for (q_divs) |q| for (p_divs) |pd| {
            if (std.math.gcd(pd, q) != 1) continue;
            var sign: i64 = 1;
            while (sign >= -1) : (sign -= 2) {
                const r = try num.div(a, try num.fromInt(a, sign * @as(i64, @intCast(pd))), try num.fromInt(a, @as(i64, @intCast(q))));
                const v = try algebra.evalAt(a, current, r);
                if (tried.items.len > 0) try tried.appendSlice(a, ",   ");
                try tried.print(a, "p({s}) = {s}", .{ try numText(a, r), try numText(a, v) });
                if (v.isZero()) {
                    root = r;
                    break :search;
                }
                if (tried.items.len > 200) break :search;
            }
        };
        const r = root orelse break;
        try push(a, &steps, "Try the possible roots: whole-number factors of the constant over factors of the leading coefficient", tried.items);
        const lin = try a.alloc(Number, 2);
        lin[0] = try num.neg(a, r);
        lin[1] = try num.fromInt(a, 1);
        const lp = try algebra.primitive(a, lin);
        const quotient = try algebra.divmod(a, current, lp.prim);
        const q_text = try polyOf(a, quotient.q, name);
        try push(a, &steps, try std.fmt.allocPrint(a, "p({s}) = 0, so ({s}) is a factor. Divide p by it", .{ try numText(a, r), try polyOf(a, lp.prim, name) }), try std.fmt.allocPrint(a, "{s} = ({s})({s})", .{ try polyOf(a, current, name), try polyOf(a, lp.prim, name), q_text }));
        try found_roots.append(a, r);
        current = try a.dupe(Number, algebra.trimmed(quotient.q));
    }
    // A quadratic is left: a pattern, or two numbers.
    if (algebra.degree(current) == 2) {
        const pr3 = try algebra.primitive(a, current);
        const c = pr3.prim;
        const qa = num.intValue(c[2]) orelse 0;
        const qb = num.intValue(c[1]) orelse 0;
        const qc = num.intValue(c[0]) orelse 0;
        if (qb == 0 and qc < 0 and intSqrt(qa) != null and intSqrt(-qc) != null) {
            const sa = intSqrt(qa).?;
            const sc = intSqrt(-qc).?;
            const first = try polyOf(a, &[_]Number{ try num.fromInt(a, 0), try num.fromInt(a, sa) }, name);
            try push(a, &steps, "Difference of two squares: a² − b² = (a − b)(a + b)", try std.fmt.allocPrint(a, "{s} − {d}²", .{ try squareOf(a, first, sa == 1), sc }));
            try push(a, &steps, "Write it as (a − b)(a + b)", try std.fmt.allocPrint(a, "({s} − {d})({s} + {d})", .{ first, sc, first, sc }));
        } else if (qa > 0 and qc > 0 and intSqrt(qa) != null and intSqrt(qc) != null and @as(i128, qb) * qb == 4 * @as(i128, qa) * qc) {
            const sa = intSqrt(qa).?;
            const sc = intSqrt(qc).?;
            const first = try polyOf(a, &[_]Number{ try num.fromInt(a, 0), try num.fromInt(a, sa) }, name);
            const sign: []const u8 = if (qb < 0) "−" else "+";
            try push(a, &steps, "Perfect square: a² ± 2ab + b² = (a ± b)²", try std.fmt.allocPrint(a, "{s} {s} 2({s})({d}) + {d}²", .{ try squareOf(a, first, sa == 1), sign, first, sc, sc }));
            try push(a, &steps, "Write it as a square", try std.fmt.allocPrint(a, "({s} {s} {d})²", .{ first, sign, sc }));
        } else if (qb != 0 and qc != 0) {
            if (!try factorByNumbers(ctx, &steps, c, name, false)) {
                try push(a, &steps, "No whole numbers work: this quadratic does not factor over the whole numbers", try polyOf(a, c, name));
            }
        }
    }
    // The answer.
    const answer = (try algebra.factor(actx, node)) orelse return null;
    if (steps.items.len == 1 or (steps.items.len == 2 and std.mem.eql(u8, steps.items[1].note, "Write it in standard form"))) {
        try push(a, &steps, "No whole-number factors: it does not factor any further", answer);
        return steps.items;
    }
    if (!std.mem.eql(u8, steps.items[steps.items.len - 1].math, answer)) try push(a, &steps, "Factored form", answer);
    return steps.items;
}

// ---- derivatives -----------------------------------------------------------------------------------------------------------------

const Term = struct { negative: bool, node: *const eval.Node };

fn collectTerms(a: std.mem.Allocator, n: *const eval.Node, negative: bool, out: *std.ArrayList(Term)) Error!void {
    switch (n.*) {
        .binary => |b| switch (b.op) {
            .add => {
                try collectTerms(a, b.l, negative, out);
                try collectTerms(a, b.r, negative, out);
                return;
            },
            .sub => {
                try collectTerms(a, b.l, negative, out);
                try collectTerms(a, b.r, !negative, out);
                return;
            },
            else => {},
        },
        .unary => |u| if (u.op == .neg) return collectTerms(a, u.arg, !negative, out),
        else => {},
    }
    try out.append(a, .{ .negative = negative, .node = n });
}

const Rule = enum { constant, power, constant_multiple, product, quotient, chain, basic };

fn ruleOf(n: *const eval.Node, x: []const u8) Rule {
    if (!calculus.uses(n, x)) return .constant;
    switch (n.*) {
        .name => return .power,
        .binary => |b| switch (b.op) {
            .mul => {
                const lu = calculus.uses(b.l, x);
                const ru = calculus.uses(b.r, x);
                if (lu and ru) return .product;
                return .constant_multiple;
            },
            .div => return if (calculus.uses(b.r, x)) .quotient else .constant_multiple,
            .pow => {
                if (calculus.uses(b.r, x)) return .basic;
                return if (b.l.* == .name) .power else .chain;
            },
            else => return .basic,
        },
        .call => |c| {
            if (c.args.len == 1 and c.args[0].* == .name) return .basic;
            return .chain;
        },
        else => return .basic,
    }
}

fn derivText(ctx: Ctx, ev: *eval.Eval, n: *const eval.Node, x: []const u8) Error![]const u8 {
    const d = try calculus.derivative(ctx.a, ev, n, x);
    return simplify.simplify(ctx.a, ev, d);
}

fn nodeText(ctx: Ctx, ev: *eval.Eval, n: *const eval.Node) Error![]const u8 {
    return simplify.print(ctx.a, ev, n);
}

fn wrapIfSum(a: std.mem.Allocator, t: []const u8) Error![]const u8 {
    return if (std.mem.indexOfAny(u8, t, "+−") != null and t.len > 0 and !std.mem.startsWith(u8, t, "(")) std.fmt.allocPrint(a, "({s})", .{t}) else t;
}

fn derivativeSteps(ctx: Ctx, expr: []const u8, x: []const u8) Error!?[]Step {
    // In the angle unit in use, as the answer is.
    const a = ctx.a;
    var problem: eval.Problem = .{};
    const node = eval.parseExpr(a, expr, ctx.mode, &problem) catch return null;
    var ev: eval.Eval = .{ .a = a, .session = ctx.session, .mode = ctx.mode, .problem = &problem };
    var steps: std.ArrayList(Step) = .empty;
    const shown = try nodeText(ctx, &ev, node);
    const start: []const u8 = if (!eval.mentionsAngles(expr)) "Start" else switch (ctx.mode.angle) {
        .radians => "Start (angles in radians)",
        .degrees => "Start (angles in degrees: differentiating a trigonometric function brings in π/180)",
        .gradians => "Start (angles in gradians: differentiating a trigonometric function brings in π/200)",
    };
    try push(a, &steps, start, try std.fmt.allocPrint(a, "d/d{s} [ {s} ]", .{ x, shown }));
    var terms: std.ArrayList(Term) = .empty;
    try collectTerms(a, node, false, &terms);
    if (terms.items.len > 1) {
        var line: std.ArrayList(u8) = .empty;
        for (terms.items, 0..) |t, i| {
            if (i == 0) {
                if (t.negative) try line.appendSlice(a, "−");
            } else try line.appendSlice(a, if (t.negative) " − " else " + ");
            try line.print(a, "d/d{s}[{s}]", .{ x, try nodeText(ctx, &ev, t.node) });
        }
        try push(a, &steps, "Sum rule: differentiate each term on its own", line.items);
    }
    // Simple terms in one line; the others one step each.
    var simple: std.ArrayList(u8) = .empty;
    var any_power = false;
    for (terms.items) |t| {
        const rule = ruleOf(t.node, x);
        const tt = try nodeText(ctx, &ev, t.node);
        const result = try derivText(ctx, &ev, t.node, x);
        switch (rule) {
            .constant, .power, .constant_multiple => {
                if (rule != .constant) any_power = true;
                if (simple.items.len > 0) try simple.appendSlice(a, ",   ");
                try simple.print(a, "d/d{s}[{s}] = {s}", .{ x, tt, result });
            },
            .product => {
                const b = t.node.binary;
                const f = try nodeText(ctx, &ev, b.l);
                const g = try nodeText(ctx, &ev, b.r);
                const fp = try derivText(ctx, &ev, b.l, x);
                const gp = try derivText(ctx, &ev, b.r, x);
                try push(a, &steps, "Product rule: (f·g)' = f'·g + f·g'", try std.fmt.allocPrint(a, "f = {s},  g = {s},  f' = {s},  g' = {s}", .{ f, g, fp, gp }));
                try push(a, &steps, "Put the pieces in", try std.fmt.allocPrint(a, "d/d{s}[{s}] = ({s})({s}) + ({s})({s})", .{ x, tt, fp, g, f, gp }));
            },
            .quotient => {
                const b = t.node.binary;
                const f = try nodeText(ctx, &ev, b.l);
                const g = try nodeText(ctx, &ev, b.r);
                const fp = try derivText(ctx, &ev, b.l, x);
                const gp = try derivText(ctx, &ev, b.r, x);
                try push(a, &steps, "Quotient rule: (f/g)' = (f'·g − f·g') / g²", try std.fmt.allocPrint(a, "f = {s},  g = {s},  f' = {s},  g' = {s}", .{ f, g, fp, gp }));
                try push(a, &steps, "Put the pieces in", try std.fmt.allocPrint(a, "d/d{s}[{s}] = (({s})({s}) − ({s})({s})) / ({s})²", .{ x, tt, fp, g, f, gp, g }));
            },
            .chain, .basic => {
                const inner_text: ?[]const u8 = switch (t.node.*) {
                    .call => |c| try nodeText(ctx, &ev, c.args[0]),
                    .binary => |b| try nodeText(ctx, &ev, b.l),
                    else => null,
                };
                if (rule == .chain and inner_text != null) {
                    const inner_node: *const eval.Node = switch (t.node.*) {
                        .call => |c| c.args[0],
                        .binary => |b| b.l,
                        else => t.node,
                    };
                    const ip = try derivText(ctx, &ev, inner_node, x);
                    try push(a, &steps, "Chain rule: differentiate the outside, then multiply by the derivative of the inside", try std.fmt.allocPrint(a, "inside = {s},  its derivative = {s}", .{ inner_text.?, ip }));
                    try push(a, &steps, "Put the pieces in", try std.fmt.allocPrint(a, "d/d{s}[{s}] = {s}", .{ x, tt, result }));
                } else {
                    try push(a, &steps, "Use the known derivative", try std.fmt.allocPrint(a, "d/d{s}[{s}] = {s}", .{ x, tt, result }));
                }
            },
        }
    }
    if (simple.items.len > 0) {
        const note: []const u8 = if (any_power)
            "Power rule: d/dx[xⁿ] = n·xⁿ⁻¹. A constant factor stays; the derivative of a constant is 0"
        else
            "The derivative of a constant is 0";
        // Put the power-rule line before the others when it came first.
        try steps.insert(a, if (terms.items.len > 1) 2 else 1, .{ .note = note, .math = simple.items });
    }
    const total = try derivText(ctx, &ev, node, x);
    if (steps.items.len <= 1) return null;
    if (!std.mem.endsWith(u8, steps.items[steps.items.len - 1].math, total)) try push(a, &steps, "Put the terms together and simplify", try std.fmt.allocPrint(a, "d/d{s}[{s}] = {s}", .{ x, shown, total }));
    return steps.items;
}

// ---- integrals -----------------------------------------------------------------------------------------------------------------

/// Is this term a polynomial in x with a letter only to the power (c·xⁿ)?
fn isPowerTerm(ctx: Ctx, n: *const eval.Node, x: []const u8) bool {
    _ = x;
    const a = ctx.a;
    const actx: algebra.Ctx = .{ .a = a, .session = ctx.session };
    const p = (algebra.fromNode(actx, n) catch return false) orelse return false;
    return p.terms.len == 1;
}

/// "∫ 3x² dx = 3·∫ x² dx = 3·x³/3 = x³": the power rule shown in its pieces.
fn powerRuleLine(ctx: Ctx, n: *const eval.Node, x: []const u8, tt: []const u8, result: []const u8) Error!?[]const u8 {
    const a = ctx.a;
    const p = (algebra.fromNode(.{ .a = a, .session = ctx.session }, n) catch return null) orelse return null;
    if (p.terms.len != 1) return null;
    const t = p.terms[0];
    var e: ?u32 = null;
    for (t.exps, 0..) |ex, i| {
        if (ex == 0) continue;
        if (!std.mem.eql(u8, p.vars[i], x) or e != null) return null;
        e = @intCast(ex);
    }
    const power = e orelse return null;
    if (power == 1 and num.isOneNumber(t.c)) return null;
    const up = try std.fmt.allocPrint(a, "{s}{s}", .{ x, if (power == 1) "" else try sup(a, power) });
    const next = try std.fmt.allocPrint(a, "{s}{s}", .{ x, try sup(a, power + 1) });
    const ctext = try numText(a, t.c);
    const one = num.isOneNumber(t.c);
    const m1 = std.mem.eql(u8, ctext, "-1") or std.mem.eql(u8, ctext, "−1");
    if (one) return try std.fmt.allocPrint(a, "∫ {s} d{s} = {s}/{d} = {s}", .{ up, x, next, power + 1, result });
    if (m1) return try std.fmt.allocPrint(a, "∫ {s} d{s} = −∫ {s} d{s} = −{s}/{d} = {s}", .{ tt, x, up, x, next, power + 1, result });
    return try std.fmt.allocPrint(a, "∫ {s} d{s} = {s}·∫ {s} d{s} = {s}·{s}/{d} = {s}", .{ tt, x, ctext, up, x, ctext, next, power + 1, result });
}

fn integralSteps(ctx_in: Ctx, expr: []const u8, x: []const u8) Error!?[]Step {
    var ctx = ctx_in;
    ctx.mode.angle = .radians;
    const a = ctx.a;
    var problem: eval.Problem = .{};
    const node = eval.parseExpr(a, expr, ctx.mode, &problem) catch return null;
    var ev: eval.Eval = .{ .a = a, .session = ctx.session, .mode = ctx.mode, .problem = &problem };
    const whole = (try integral.antiderivative(&ev, node, x)) orelse return null;
    const shown = try nodeText(ctx, &ev, node);
    var steps: std.ArrayList(Step) = .empty;
    try push(a, &steps, "Start (angles in radians)", try std.fmt.allocPrint(a, "∫ {s} d{s}", .{ shown, x }));
    var terms: std.ArrayList(Term) = .empty;
    try collectTerms(a, node, false, &terms);
    if (terms.items.len > 1) {
        var line: std.ArrayList(u8) = .empty;
        for (terms.items, 0..) |t, i| {
            if (i == 0) {
                if (t.negative) try line.appendSlice(a, "−");
            } else try line.appendSlice(a, if (t.negative) " − " else " + ");
            try line.print(a, "∫ {s} d{s}", .{ try nodeText(ctx, &ev, t.node), x });
        }
        try push(a, &steps, "Sum rule: integrate each term on its own", line.items);
    }
    var simple: std.ArrayList(u8) = .empty;
    for (terms.items) |t| {
        const tt = try nodeText(ctx, &ev, t.node);
        const found = (try integral.antiderivative(&ev, t.node, x)) orelse continue;
        const result = try simplify.simplify(a, &ev, found);
        if (!calculus.uses(t.node, x)) {
            if (simple.items.len > 0) try simple.appendSlice(a, ",   ");
            try simple.print(a, "∫ {s} d{s} = {s}", .{ tt, x, result });
            continue;
        }
        if (isPowerTerm(ctx, t.node, x)) {
            if (simple.items.len > 0) try simple.appendSlice(a, ",   ");
            if (try powerRuleLine(ctx, t.node, x, tt, result)) |line| {
                try simple.appendSlice(a, line);
            } else try simple.print(a, "∫ {s} d{s} = {s}", .{ tt, x, result });
            continue;
        }
        // A product with a polynomial: integration by parts.
        if (t.node.* == .binary and t.node.binary.op == .mul and calculus.uses(t.node.binary.l, x) and calculus.uses(t.node.binary.r, x)) {
            const b = t.node.binary;
            const l_poly = isPowerTerm(ctx, b.l, x) or (algebra.fromNode(.{ .a = a, .session = ctx.session }, b.l) catch null) != null;
            const u_node = if (l_poly) b.l else b.r;
            const dv_node = if (l_poly) b.r else b.l;
            const u_text = try nodeText(ctx, &ev, u_node);
            const dv_text = try nodeText(ctx, &ev, dv_node);
            const du = try derivText(ctx, &ev, u_node, x);
            const vv = (try integral.antiderivative(&ev, dv_node, x)) orelse continue;
            const v_text = try simplify.simplify(a, &ev, vv);
            try push(a, &steps, "Integration by parts: ∫ u dv = u·v − ∫ v du", try std.fmt.allocPrint(a, "u = {s},   dv = {s} d{s}\ndu = {s} d{s},   v = {s}", .{ u_text, dv_text, x, du, x, v_text }));
            try push(a, &steps, "Put them in", try std.fmt.allocPrint(a, "∫ {s} d{s} = ({s})({s}) − ∫ ({s})({s}) d{s}", .{ tt, x, u_text, v_text, v_text, du, x }));
            try push(a, &steps, "Work out what is left, and simplify", try std.fmt.allocPrint(a, "∫ {s} d{s} = {s}", .{ tt, x, result }));
            continue;
        }
        // A function of ax + b: substitute.
        if (t.node.* == .call) {
            const c = t.node.call;
            if (c.args.len == 1 and c.args[0].* != .name) {
                try push(a, &steps, "Substitute u = (inside); the inside is linear, so dx = du divided by its slope", try std.fmt.allocPrint(a, "u = {s}", .{try nodeText(ctx, &ev, c.args[0])}));
                try push(a, &steps, "Integrate the outside function, then divide by the slope", try std.fmt.allocPrint(a, "∫ {s} d{s} = {s}", .{ tt, x, result }));
                continue;
            }
        }
        if (simple.items.len > 0) try simple.appendSlice(a, ",   ");
        try simple.print(a, "∫ {s} d{s} = {s}", .{ tt, x, result });
    }
    if (simple.items.len > 0) {
        try steps.insert(a, if (terms.items.len > 1) 2 else 1, .{
            .note = "Power rule: ∫xⁿ dx = xⁿ⁺¹/(n+1); a constant factor stays; ∫ c dx = c·x; and the known integrals (sin, cos, eˣ, 1/x …)",
            .math = simple.items,
        });
    }
    const total = try simplify.simplify(a, &ev, whole);
    const answer = try std.fmt.allocPrint(a, "∫ {s} d{s} = {s} + C", .{ shown, x, total });
    if (!std.mem.endsWith(u8, steps.items[steps.items.len - 1].math, total)) try push(a, &steps, "Put the terms together and add the constant of integration C", answer);
    if (steps.items.len <= 1) return null;
    return steps.items;
}

// ---- two equations in two unknowns ---------------------------------------------------------------------------------------------------

/// "2x − 3y", with the zero terms left out.
fn lin2(a: std.mem.Allocator, ca: Number, cb: Number, n1: []const u8, n2: []const u8) Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    const pairs = [_]struct { c: Number, n: []const u8 }{ .{ .c = ca, .n = n1 }, .{ .c = cb, .n = n2 } };
    for (pairs) |p| {
        if (p.c.isZero()) continue;
        const neg_c = p.c.isNegative();
        const mag = if (neg_c) try num.neg(a, p.c) else p.c;
        if (out.items.len == 0) {
            if (neg_c) try out.appendSlice(a, "−");
        } else try out.appendSlice(a, if (neg_c) " − " else " + ");
        if (!num.isOneNumber(mag)) try out.appendSlice(a, if (isFraction(mag)) try std.fmt.allocPrint(a, "({s})", .{try numText(a, mag)}) else try numText(a, mag));
        try out.appendSlice(a, p.n);
    }
    if (out.items.len == 0) try out.appendSlice(a, "0");
    return out.items;
}

const Linear2 = struct { a: Number, b: Number, c: Number };

fn linear2(ctx: Ctx, part: []const u8, n1: []const u8, n2: []const u8) Error!?Linear2 {
    const a = ctx.a;
    var problem: eval.Problem = .{};
    const st = eval.parse(a, part, ctx.mode, &problem) catch return null;
    if (st != .equation) return null;
    const actx: algebra.Ctx = .{ .a = a, .session = ctx.session };
    const pl = (try algebra.fromNode(actx, st.equation.l)) orelse return null;
    const pr = (try algebra.fromNode(actx, st.equation.r)) orelse return null;
    const diff = try algebra.sub(a, pl, pr);
    var out: Linear2 = .{ .a = try num.fromInt(a, 0), .b = try num.fromInt(a, 0), .c = try num.fromInt(a, 0) };
    for (diff.terms) |t| {
        var total: usize = 0;
        var which: ?usize = null;
        for (t.exps, 0..) |e, i| if (e != 0) {
            total += e;
            which = i;
        };
        if (total > 1) return null;
        if (which) |w| {
            if (std.mem.eql(u8, diff.vars[w], n1)) out.a = t.c else if (std.mem.eql(u8, diff.vars[w], n2)) out.b = t.c else return null;
        } else out.c = try num.neg(a, t.c);
    }
    return out;
}

fn systemSteps(ctx: Ctx, text: []const u8) Error!?[]Step {
    const a = ctx.a;
    const parts = try eval.splitTop(a, text, ';');
    if (parts.len != 2) return null;
    // The two letters.
    var problem: eval.Problem = .{};
    var names: std.ArrayList([]const u8) = .empty;
    for (parts) |part| {
        const st = eval.parse(a, part, ctx.mode, &problem) catch return null;
        if (st != .equation) return null;
        const actx: algebra.Ctx = .{ .a = a, .session = ctx.session };
        const pl = (try algebra.fromNode(actx, st.equation.l)) orelse return null;
        const pr = (try algebra.fromNode(actx, st.equation.r)) orelse return null;
        for ([_]algebra.Poly{ pl, pr }) |poly| for (poly.vars, 0..) |v, vi| {
            var used = false;
            for (poly.terms) |t| if (t.exps[vi] != 0) {
                used = true;
            };
            if (!used) continue;
            var have = false;
            for (names.items) |nm| if (std.mem.eql(u8, nm, v)) {
                have = true;
            };
            if (!have) try names.append(a, v);
        };
    }
    if (names.items.len != 2) return null;
    std.mem.sort([]const u8, names.items, {}, struct {
        fn lt(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.lt);
    const n1 = names.items[0];
    const n2 = names.items[1];
    const e1 = (try linear2(ctx, parts[0], n1, n2)) orelse return null;
    const e2 = (try linear2(ctx, parts[1], n1, n2)) orelse return null;
    var steps: std.ArrayList(Step) = .empty;
    const eq1 = try eqText(a, try lin2(a, e1.a, e1.b, n1, n2), try numText(a, e1.c));
    const eq2 = try eqText(a, try lin2(a, e2.a, e2.b, n1, n2), try numText(a, e2.c));
    try push(a, &steps, "Start", try std.fmt.allocPrint(a, "{s}\n{s}", .{ eq1, eq2 }));
    // Eliminate the second letter.
    const det = try num.sub(a, try num.mul(a, e1.a, e2.b), try num.mul(a, e2.a, e1.b));
    if (det.isZero()) {
        try push(a, &steps, "The two equations are multiples of each other, or can never both hold: there is no single solution", try std.fmt.allocPrint(a, "{s}\n{s}", .{ eq1, eq2 }));
        return steps.items;
    }
    // One equation holds only the first letter: it is solved by itself, and its
    // value put into the other. (There is nothing to eliminate, and matching
    // the coefficients would mean multiplying by zero.)
    if (e1.b.isZero() or e2.b.isZero()) {
        const first = e1.b.isZero();
        const alone = if (first) e1 else e2;
        const other = if (first) e2 else e1;
        const xv = try num.div(a, alone.c, alone.a);
        try push(a, &steps, if (first) "The first equation holds only one letter: solve it" else "The second equation holds only one letter: solve it", try eqText(a, n1, try numText(a, xv)));
        const part_x = try num.mul(a, other.a, xv);
        const rest = try num.sub(a, other.c, part_x);
        try push(a, &steps, try std.fmt.allocPrint(a, "Put {s} = {s} into the other equation and move the number across", .{ n1, try numText(a, xv) }), try eqText(a, try lin2(a, try num.fromInt(a, 0), other.b, n1, n2), try numText(a, rest)));
        const yv = try num.div(a, rest, other.b);
        if (!num.isOneNumber(other.b)) try push(a, &steps, try std.fmt.allocPrint(a, "Divide both sides by {s}", .{try numText(a, other.b)}), try eqText(a, n2, try numText(a, yv)));
        const lhs = try num.add(a, part_x, try num.mul(a, other.b, yv));
        try push(a, &steps, "Check in the other equation", try checkText(a, lhs, other.c));
        try push(a, &steps, "The solution", try std.fmt.allocPrint(a, "{s} = {s},   {s} = {s}", .{ n1, try numText(a, xv), n2, try numText(a, yv) }));
        return steps.items;
    }
    var s1 = e1;
    var s2 = e2;
    var how: []const u8 = "";
    var subtract = true;
    if ((try num.order(a, e1.b, e2.b)) == .eq) {
        how = "The coefficients of the second letter are the same: subtract the equations";
    } else if ((try num.order(a, e1.b, try num.neg(a, e2.b))) == .eq) {
        how = "The coefficients of the second letter are opposites: add the equations";
        subtract = false;
    } else {
        // Make the coefficients of the second letter equal.
        const k1 = e2.b;
        const k2 = e1.b;
        s1 = .{ .a = try num.mul(a, e1.a, k1), .b = try num.mul(a, e1.b, k1), .c = try num.mul(a, e1.c, k1) };
        s2 = .{ .a = try num.mul(a, e2.a, k2), .b = try num.mul(a, e2.b, k2), .c = try num.mul(a, e2.c, k2) };
        try push(a, &steps, try std.fmt.allocPrint(a, "Multiply the first equation by {s} and the second by {s}, so that the {s} terms match", .{ try numText(a, k1), try numText(a, k2), n2 }), try std.fmt.allocPrint(a, "{s}\n{s}", .{ try eqText(a, try lin2(a, s1.a, s1.b, n1, n2), try numText(a, s1.c)), try eqText(a, try lin2(a, s2.a, s2.b, n1, n2), try numText(a, s2.c)) }));
        how = "Subtract the second equation from the first";
        if ((try num.order(a, s1.b, try num.neg(a, s2.b))) == .eq) {
            how = "The coefficients are opposites: add the equations";
            subtract = false;
        }
    }
    const xa = if (subtract) try num.sub(a, s1.a, s2.a) else try num.add(a, s1.a, s2.a);
    const xc = if (subtract) try num.sub(a, s1.c, s2.c) else try num.add(a, s1.c, s2.c);
    try push(a, &steps, how, try eqText(a, try lin2(a, xa, try num.fromInt(a, 0), n1, n2), try numText(a, xc)));
    if (xa.isZero()) return steps.items;
    const xv = try num.div(a, xc, xa);
    if (!num.isOneNumber(xa)) try push(a, &steps, try std.fmt.allocPrint(a, "Divide both sides by {s}", .{try numText(a, xa)}), try eqText(a, n1, try numText(a, xv)));
    // Back into the first equation.
    const xt = try wrapNeg(a, xv);
    const put = try std.fmt.allocPrint(a, "{s}{s}{s}{s}", .{
        if (e1.a.isZero()) "" else try std.fmt.allocPrint(a, "{s}{s}", .{ if (num.isOneNumber(e1.a)) "" else try numText(a, e1.a), if (num.isOneNumber(e1.a)) xt else try std.fmt.allocPrint(a, "({s})", .{try numText(a, xv)}) }),
        if (e1.b.isZero() or e1.a.isZero()) "" else if (e1.b.isNegative()) " − " else " + ",
        if (e1.b.isZero()) "" else (if (e1.a.isZero() and e1.b.isNegative()) "−" else ""),
        if (e1.b.isZero()) "" else try std.fmt.allocPrint(a, "{s}{s}", .{ if (num.isOneNumber(try absNumber(a, e1.b))) "" else try numText(a, try absNumber(a, e1.b)), n2 }),
    });
    try push(a, &steps, try std.fmt.allocPrint(a, "Put {s} = {s} into the first equation", .{ n1, try numText(a, xv) }), try eqText(a, put, try numText(a, e1.c)));
    const rest = try num.sub(a, e1.c, try num.mul(a, e1.a, xv));
    try push(a, &steps, "Simplify", try eqText(a, try lin2(a, try num.fromInt(a, 0), e1.b, n1, n2), try numText(a, rest)));
    const yv = try num.div(a, rest, e1.b);
    if (!num.isOneNumber(e1.b)) try push(a, &steps, try std.fmt.allocPrint(a, "Divide both sides by {s}", .{try numText(a, e1.b)}), try eqText(a, n2, try numText(a, yv)));
    // Check in the second equation.
    const lhs2 = try num.add(a, try num.mul(a, e2.a, xv), try num.mul(a, e2.b, yv));
    try push(a, &steps, "Check in the second equation", try checkText(a, lhs2, e2.c));
    try push(a, &steps, "The solution", try std.fmt.allocPrint(a, "{s} = {s},   {s} = {s}", .{ n1, try numText(a, xv), n2, try numText(a, yv) }));
    return steps.items;
}

/// The two sides of a check, ticked only when they are the same.
fn checkText(a: std.mem.Allocator, left: Number, right: Number) Error![]const u8 {
    const same = (try num.order(a, left, right)) == .eq;
    return std.fmt.allocPrint(a, "{s} {s} {s}  {s}", .{ try numText(a, left), if (same) "=" else "≠", try numText(a, right), if (same) "✓" else "✗" });
}

// ---- the entry point -------------------------------------------------------------------------------------------------------

/// The steps for an entry, or null when there are none (a number already, no steps worth showing, or a
/// kind of entry this does not cover).
fn dsolveSteps(ctx: Ctx, inner: []const u8) Error!?[]Step {
    const a = ctx.a;
    const found = (try ode.steps(a, ctx.session, inner)) orelse return null;
    const out = try a.alloc(Step, found.len);
    for (found, 0..) |l, i| out[i] = .{ .note = l.note, .math = l.math };
    return out;
}

fn sup(a: std.mem.Allocator, n: u32) Error![]const u8 {
    const digits = [_][]const u8{ "⁰", "¹", "²", "³", "⁴", "⁵", "⁶", "⁷", "⁸", "⁹" };
    var buf: [12]u8 = undefined;
    const t = std.fmt.bufPrint(&buf, "{d}", .{n}) catch unreachable;
    var out: std.ArrayList(u8) = .empty;
    for (t) |d| try out.appendSlice(a, digits[d - '0']);
    return out.items;
}

fn taylorSteps(ctx_in: Ctx, inner: []const u8) Error!?[]Step {
    var ctx = ctx_in;
    ctx.mode.angle = .radians;
    const a = ctx.a;
    const args = try eval.splitTop(a, inner, ',');
    if (args.len < 2 or args.len > 4) return null;
    var problem: eval.Problem = .{};
    var ev: eval.Eval = .{ .a = a, .session = ctx.session, .mode = ctx.mode, .problem = &problem };
    const node = eval.parseExpr(a, std.mem.trim(u8, args[0], " "), ctx.mode, &problem) catch return null;
    const x = std.mem.trim(u8, args[1], " ");
    const point = if (args.len >= 3) ev.eval(try eval.parseExpr(a, args[2], ctx.mode, &problem), null) catch return null else try num.fromInt(a, 0);
    const order: usize = if (args.len == 4) std.math.cast(usize, num.intValue(ev.eval(try eval.parseExpr(a, args[3], ctx.mode, &problem), null) catch return null) orelse return null) orelse return null else 5;
    if (order > 12) return null;
    const final = (try series.taylorText(&ev, node, x, point, order)) orelse return null;
    var steps: std.ArrayList(Step) = .empty;
    const at_text = try numText(a, point);
    try push(a, &steps, "Start (angles in radians)", try std.fmt.allocPrint(a, "Taylor series of {s} about {s} = {s}, up to the power {d}", .{ try nodeText(ctx, &ev, node), x, at_text, order }));
    try push(a, &steps, "Taylor's formula", try std.fmt.allocPrint(a, "f(x) = Σ f⁽ᵏ⁾({s})/k! · ({s} − {s})ᵏ", .{ at_text, x, at_text }));
    if (series.of(&ev, node, x, point, order + 1)) |sr| {
        var line: std.ArrayList(u8) = .empty;
        var fact = try num.fromInt(a, 1);
        var p = sr.lo;
        for (sr.c, 0..) |c, i| {
            defer p += 1;
            if (p < 0 or p > @as(i32, @intCast(order))) continue;
            if (p > 0) fact = try num.mul(a, fact, try num.fromInt(a, @as(i64, p)));
            _ = i;
            if (line.items.len > 0) try line.appendSlice(a, ",   ");
            const prime: []const u8 = switch (p) {
                0 => "",
                1 => "′",
                2 => "″",
                else => "⁽ᵏ⁾",
            };
            if (p > 2) {
                try line.print(a, "f⁽{s}⁾({s}) = {s}", .{ try sup(a, @intCast(p)), at_text, try numText(a, try num.mul(a, c, fact)) });
            } else try line.print(a, "f{s}({s}) = {s}", .{ prime, at_text, try numText(a, try num.mul(a, c, fact)) });
        }
        try push(a, &steps, "The derivatives at the point (a quotient is expanded part by part)", line.items);
    } else |_| {}
    try push(a, &steps, "Divide each by k! and put the terms together", final);
    return steps.items;
}

fn laplaceSteps(ctx_in: Ctx, inner: []const u8, forward: bool) Error!?[]Step {
    var ctx = ctx_in;
    ctx.mode.angle = .radians;
    const a = ctx.a;
    const args = try eval.splitTop(a, inner, ',');
    if (args.len < 1 or args.len > 2) return null;
    const letter = if (args.len == 2) std.mem.trim(u8, args[1], " ") else if (forward) "t" else "s";
    var problem: eval.Problem = .{};
    var ev: eval.Eval = .{ .a = a, .session = ctx.session, .mode = ctx.mode, .problem = &problem };
    const node = eval.parseExpr(a, std.mem.trim(u8, args[0], " "), ctx.mode, &problem) catch return null;
    var steps: std.ArrayList(Step) = .empty;
    const shown = try nodeText(ctx, &ev, node);
    if (!forward) {
        const found = (try laplace.inverseSteps(&ev, node, letter)) orelse return null;
        try push(a, &steps, "Start", try std.fmt.allocPrint(a, "L⁻¹{{ {s} }}", .{shown}));
        for (found) |l| try push(a, &steps, l.note, l.math);
        return steps.items;
    }
    var terms: std.ArrayList(laplace.Term) = .empty;
    try laplace.collect(a, node, false, &terms);
    try push(a, &steps, "Start", try std.fmt.allocPrint(a, "L{{ {s} }}", .{shown}));
    if (terms.items.len > 1) {
        var line: std.ArrayList(u8) = .empty;
        for (terms.items, 0..) |t, i| {
            if (i == 0) {
                if (t.negative) try line.appendSlice(a, "−");
            } else try line.appendSlice(a, if (t.negative) " − " else " + ");
            try line.print(a, "L{{ {s} }}", .{try nodeText(ctx, &ev, t.node)});
        }
        try push(a, &steps, "Linearity: transform each term on its own", line.items);
    }
    for (terms.items) |t| {
        const r = (try laplace.termRule(&ev, t.node, letter)) orelse return null;
        try push(a, &steps, r.rule, try std.fmt.allocPrint(a, "L{{ {s} }} = {s}", .{ try nodeText(ctx, &ev, t.node), r.result }));
    }
    const total = (try laplace.laplaceText(&ev, node, letter)) orelse return null;
    if (terms.items.len > 1) try push(a, &steps, "Add the terms over a common denominator", total);
    return steps.items;
}

/// How many expand( and simplify( may wrap an entry whose steps are shown (the answer allows 16 too).
const max_wrappers = 16;

pub fn explain(ctx: Ctx, text_in: []const u8) Error!?[]Step {
    const a = ctx.a;
    prefer_decimals = std.mem.indexOfScalar(u8, text_in, '.') != null;
    // expand(…) and simplify(…): the steps of what is inside. Taken off in a loop, so that a pasted
    // "expand(expand(expand(…" cannot run the stack out.
    var text = text_in;
    var wrappers: usize = 0;
    while (eval.unwrapCall(text, "expand") orelse eval.unwrapCall(text, "simplify")) |inner| {
        wrappers += 1;
        if (wrappers > max_wrappers) return null;
        text = inner;
    }
    if (eval.unwrapCall(text, "factor")) |inner| return try factorSteps(ctx, inner);
    inline for (.{ "integral", "integrate" }) |word| {
        if (eval.unwrapCall(text, word)) |inner| {
            const parts = try eval.splitTop(a, inner, ',');
            if (parts.len == 1 or parts.len == 2) {
                const x = if (parts.len == 2) std.mem.trim(u8, parts[1], " ") else "x";
                return try integralSteps(ctx, std.mem.trim(u8, parts[0], " "), x);
            }
        }
    }
    if (eval.unwrapCall(text, "dsolve")) |inner| return try dsolveSteps(ctx, inner);
    if (eval.unwrapCall(text, "taylor")) |inner| return try taylorSteps(ctx, inner);
    if (eval.unwrapCall(text, "laplace")) |inner| return try laplaceSteps(ctx, inner, true);
    inline for (.{ "ilaplace", "invlaplace" }) |word| {
        if (eval.unwrapCall(text, word)) |inner| return try laplaceSteps(ctx, inner, false);
    }
    if (eval.unwrapCall(text, "diff")) |inner| {
        const parts = try eval.splitTop(a, inner, ',');
        if (parts.len >= 1 and parts.len <= 2) {
            const x = if (parts.len == 2) std.mem.trim(u8, parts[1], " ") else "x";
            return try derivativeSteps(ctx, std.mem.trim(u8, parts[0], " "), x);
        }
    }
    if (std.mem.indexOfScalar(u8, text, ';') != null) return try systemSteps(ctx, text);
    var problem: eval.Problem = .{};
    const st = eval.parse(a, text, ctx.mode, &problem) catch return null;
    switch (st) {
        .expr => |n| {
            if (try expansion(ctx, n)) |letters| return letters;
            const steps = (try arithmetic(ctx, n)) orelse return null;
            if (steps.len <= 1) return null;
            return steps;
        },
        .equation => |eq| return try equation(ctx, eq.l, eq.r),
    }
}

// ---- tests ----------------------------------------------------------------------------------------------------------------

fn lines(want: []const []const u8, source: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var session: eval.Session = .{ .gpa = std.testing.allocator };
    defer session.deinit();
    const steps = (try explain(.{ .a = a, .session = &session, .mode = .{} }, source)) orelse {
        std.debug.print("no steps for {s}\n", .{source});
        return error.TestUnexpectedResult;
    };
    var got: std.ArrayList([]const u8) = .empty;
    for (steps) |s| try got.append(a, s.math);
    if (got.items.len != want.len) {
        for (got.items) |g| std.debug.print("  {s}\n", .{g});
        return error.TestExpectedEqual;
    }
    for (want, got.items) |w, g| try std.testing.expectEqualStrings(w, g);
}

/// The notes (the sentences) of the steps, one per line, not the maths.
fn notes(want: []const []const u8, source: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var session: eval.Session = .{ .gpa = std.testing.allocator };
    defer session.deinit();
    const steps = (try explain(.{ .a = a, .session = &session, .mode = .{} }, source)) orelse return error.TestUnexpectedResult;
    var got: std.ArrayList([]const u8) = .empty;
    for (steps) |s| try got.append(a, s.note);
    if (got.items.len != want.len) {
        for (got.items) |g| std.debug.print("  {s}\n", .{g});
        return error.TestExpectedEqual;
    }
    for (want, got.items) |w, g| try std.testing.expectEqualStrings(w, g);
}

test "the notes name what each step does" {
    try notes(&.{ "Start", "Multiply 2 × 3" }, "2*3");
    try notes(&.{ "Start", "Divide 12 ÷ 4" }, "12/4");
    try notes(&.{ "Start", "Subtract −2 from 3" }, "3 - (-2)");
    try notes(&.{ "Start", "√16 = 4, because 4² = 16" }, "sqrt(16)");
    try notes(&.{ "Start", "Subtract 3 from both sides", "Simplify", "Divide both sides by 2", "Simplify" }, "2x+3 = 11");
    // x² = 2 needs no "move": it already reads that way. x² − 2 = 0 does.
    try notes(&.{ "Start", "Take the square root of both sides (both signs)", "The two solutions" }, "x^2 = 2");
}

test "a subtraction is described with its operands the right way round" {
    try notes(&.{ "Start", "Subtract 4 from 10" }, "10-4");
    try notes(&.{ "Start", "Subtract 9 from 7" }, "7-9");
    try notes(&.{ "Start", "Add 2 and 3" }, "2+3");
    try notes(&.{ "Start", "Write both over the common denominator 6", "Subtract the numerators, keep the denominator 6" }, "1/2 - 1/3");
}

test "order of operations, one operation at a time" {
    try lines(&.{ "2 + 3 × (4 − 1)²", "2 + 3 × 3²", "2 + 3 × 3 × 3", "2 + 3 × 9", "2 + 27", "29" }, "2 + 3*(4-1)^2");
    try lines(&.{ "10 − 2 × 3", "10 − 6", "4" }, "10 - 2*3");
    try lines(&.{ "2 × 3 + 4 × 5", "6 + 4 × 5", "6 + 20", "26" }, "2*3 + 4*5");
}

test "fractions over a common denominator" {
    try lines(&.{ "1/2 + 1/3", "3/6 + 2/6", "5/6" }, "1/2 + 1/3");
    try lines(&.{ "(2/3 × 3)/4", "(6/3)/4", "2/4", "1/2" }, "2/3 * 3/4");
}

test "negative numbers and powers" {
    try lines(&.{ "3 − (−2)", "5" }, "3 - (-2)");
    try lines(&.{ "(−2)² + 1", "(−2) × (−2) + 1", "4 + 1", "5" }, "(-2)^2 + 1");
}

test "roots and functions" {
    try lines(&.{ "√16 + 2", "4 + 2", "6" }, "sqrt(16) + 2");
}

test "a linear equation" {
    try lines(&.{
        "2x + 3 = 11",
        "2x + 3 − 3 = 11 − 3",
        "2x = 8",
        "2x/2 = 8/2",
        "x = 4",
    }, "2x + 3 = 11");
    try lines(&.{
        "5x − 2 = 3x + 8",
        "5x − 2 − 3x = 3x + 8 − 3x",
        "2x − 2 = 8",
        "2x − 2 + 2 = 8 + 2",
        "2x = 10",
        "2x/2 = 10/2",
        "x = 5",
    }, "5x - 2 = 3x + 8");
    try lines(&.{
        "3(x + 1) = 2x + 7",
        "3x + 3 = 2x + 7",
        "3x + 3 − 2x = 2x + 7 − 2x",
        "x + 3 = 7",
        "x + 3 − 3 = 7 − 3",
        "x = 4",
    }, "3(x+1) = 2x + 7");
}

test "a quadratic equation, factored" {
    try lines(&.{
        "x² − 5x + 6 = 0",
        "(−3) × (−2) = 6,   (−3) + (−2) = −5",
        "(x − 2)(x − 3) = 0",
        "x − 2 = 0   or   x − 3 = 0",
        "x = 2   or   x = 3",
    }, "x^2 - 5x + 6 = 0");
}

test "expanding" {
    try lines(&.{
        "(x + 2)(x + 3)",
        "x × x + x × 3 + 2 × x + 2 × 3",
        "x² + 3x + 2x + 6",
        "x² + 5x + 6",
    }, "(x+2)(x+3)");
    try lines(&.{
        "(x + y)²",
        "(x + y)(x + y)",
        "x × x + x × y + y × x + y × y",
        "x² + x·y + x·y + y²",
        "x² + 2x·y + y²",
    }, "(x+y)^2");
    try lines(&.{ "3x + 2x − 5 + 1", "5x − 4" }, "3x + 2x - 5 + 1");
}

test "factoring" {
    try lines(&.{
        "x² − 9",
        "x² − 3²",
        "(x − 3)(x + 3)",
    }, "factor(x^2-9)");
    try lines(&.{
        "x³ − 5x² + 3x + 9",
        "p(1) = 8,   p(−1) = 0",
        "x³ − 5x² + 3x + 9 = (x + 1)(x² − 6x + 9)",
        "x² − 2(x)(3) + 3²",
        "(x − 3)²",
        "(x + 1)(x − 3)²",
    }, "factor(x^3-5x^2+3x+9)");
    try lines(&.{ "2x² + 4x", "2x(x + 2)" }, "factor(2x^2+4x)");
    try lines(&.{ "x² + 1", "x² + 1" }, "factor(x^2+1)");
}

test "two equations" {
    try lines(&.{
        "x + y = 5\nx − y = 1",
        "2x = 6",
        "x = 3",
        "3 + y = 5",
        "y = 2",
        "1 = 1  ✓",
        "x = 3,   y = 2",
    }, "x + y = 5; x - y = 1");
}

test "steps for differential equations, series and transforms" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var session: eval.Session = .{ .gpa = std.testing.allocator };
    defer session.deinit();
    for ([_][]const u8{ "dsolve(y' = 2y, y(0) = 3)", "dsolve(y'' + 3y' + 2y = 0, y(0) = 1, y'(0) = 0)", "taylor(exp(x), x, 0, 3)", "laplace(3t^2 - 2sin(t), t)", "ilaplace((2s+1)/((s-1)^2*(s+2)), s)" }) |src| {
        const st = (try explain(.{ .a = a, .session = &session, .mode = .{} }, src)) orelse return error.TestUnexpectedResult;
        if (std.c.getenv("STEPS_PRINT") != null) {
            std.debug.print("=== {s}\n", .{src});
            for (st) |l| std.debug.print("  [{s}]\n      {s}\n", .{ l.note, l.math });
        }
        try std.testing.expect(st.len >= 3);
    }
}

test "derivatives" {
    try lines(&.{
        "d/dx [ 3x² + 2x + 1 ]",
        "d/dx[3x²] + d/dx[2x] + d/dx[1]",
        "d/dx[3x²] = 6x,   d/dx[2x] = 2,   d/dx[1] = 0",
        "d/dx[3x² + 2x + 1] = 6x + 2",
    }, "diff(3x^2 + 2x + 1, x)");
}

test "a formula with numbers in it is worked out by hand" {
    try lines(&.{
        "A = 2(2 × 5 + 2 × 25 + 5 × 25)",
        "A = 2(10 + 2 × 25 + 5 × 25)",
        "A = 2(10 + 50 + 5 × 25)",
        "A = 2(10 + 50 + 125)",
        "A = 2(60 + 125)",
        "A = 2 × 185",
        "A = 370",
    }, "A = 2(2·5 + 2·25 + 5·25)");
}

test "the steps of a long run of expand( and of a huge power are bounded" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var session: eval.Session = .{ .gpa = std.testing.allocator };
    defer session.deinit();
    const ctx: Ctx = .{ .a = a, .session = &session, .mode = .{} };
    var deep: std.ArrayList(u8) = .empty;
    for (0..20_000) |_| try deep.appendSlice(a, "expand(");
    try deep.appendSlice(a, "x+1");
    for (0..20_000) |_| try deep.append(a, ')');
    try std.testing.expect((try explain(ctx, deep.items)) == null);
    // Four levels are as good as one.
    try std.testing.expect((try explain(ctx, "expand(simplify(expand((x+1)(x+2))))")) != null);
    // (x + 1)^2000 is not written out a line at a time.
    try std.testing.expectError(error.TooLarge, explain(ctx, "(x+1)^2000"));
}

test "zz print" {
    if (std.c.getenv("STEPS_PRINT") == null) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var session: eval.Session = .{ .gpa = std.testing.allocator };
    defer session.deinit();
    const list = [_][]const u8{ "integral(3x^2 + 2x + 1, x)", "integral(x*exp(x), x)", "integral(sin(2x), x)", "A = 2(2·5 + 2·25 + 5·25)", "V = 3*4*5", "x + y = 5; x - y = 1", "2x + 3y = 12; x - y = 1", "x + 2y = 5; 3x - 2y = 3", "diff(3x^2 + 2x + 1, x)", "diff(x*sin(x), x)", "diff(sin(2x), x)", "diff((x+1)/(x-1), x)", "diff(x^3 - 4x, x)", "diff(sqrt(x), x)", "factor(x^3-5x^2+3x+9)", "factor(x^2-9)", "factor(4x^2-25)", "factor(x^2+6x+9)", "factor(2x^2+4x)", "factor(6x^2-7x-3)", "factor(x^3-x)", "factor(x^2+1)", "factor(x^3-6x^2+11x-6)", "(x+2)(x+3)", "(x+1)^3", "(2x-1)(x+4)", "2(x+3) + 4", "(x+y)^2", "(x-1)(x+1)", "3x + 2x - 5 + 1", "(x+1)(x+2)(x+3)", "6x^2 - 7x - 3 = 0", "x^2 = 2", "x^2 = 72", "x^2 - x - 1 = 0", "x^2 + x + 1 = 0", "2x^2 - 2x - 12 = 0", "x^2 + 4x = 0", "x^2 = -9", "x^2 - 6x + 9 = 0", "(x+1)^2 = 4", "x/2 + 1/3 = 5/6", "2x + 3 = 2x + 5", "3x - 1 = 3x - 1" };
    for (list) |src| {
        std.debug.print("\n=== {s}\n", .{src});
        const steps = (try explain(.{ .a = a, .session = &session, .mode = .{} }, src)) orelse {
            std.debug.print("  (no steps)\n", .{});
            continue;
        };
        for (steps) |st| std.debug.print("  [{s}]\n      {s}\n", .{ st.note, st.math });
    }
}
