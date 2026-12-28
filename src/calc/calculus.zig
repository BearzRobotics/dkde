// SPDX-License-Identifier: GPL-2.0-or-later
//! Calculus for the calculator:
//!
//!   diff(f, x)           the derivative of f by x, as a formula (by the rules
//!                        of differentiation, then tidied)
//!   diff(f, x, n)        the n-th derivative
//!   diff(f, x, n, a)     the n-th derivative's value at x = a
//!   integral(f, x, a, b) the definite integral from a to b (numerically, to
//!                        about 12 digits; exact when it is a simple fraction)
//!   limit(f, x, a)       the limit as x goes to a (a may be inf or -inf)
//!   sum(f, k, m, n)      f summed for k = m … n, exactly
//!   prod(f, k, m, n)     the product, exactly
//!
//! There is no symbolic integration: that needs a computer algebra system.

const std = @import("std");
const bigreal = @import("bigreal.zig");
const num = @import("num.zig");
const eval = @import("eval.zig");
const Node = eval.Node;
const Error = eval.Error;

pub fn mk(a: std.mem.Allocator, n: Node) Error!*Node {
    const p = try a.create(Node);
    p.* = n;
    return p;
}

pub fn int(a: std.mem.Allocator, v: i64) Error!*Node {
    return mk(a, .{ .number = try num.fromInt(a, v) });
}

pub fn bin(a: std.mem.Allocator, op: eval.Op, l: *Node, r: *Node) Error!*Node {
    return mk(a, .{ .binary = .{ .op = op, .l = l, .r = r } });
}

pub fn call1(a: std.mem.Allocator, name: []const u8, arg: *Node) Error!*Node {
    const args = try a.alloc(*Node, 1);
    args[0] = arg;
    return mk(a, .{ .call = .{ .name = name, .args = args, .pos = 0 } });
}

pub fn neg(a: std.mem.Allocator, n: *Node) Error!*Node {
    return mk(a, .{ .unary = .{ .op = .neg, .arg = n } });
}

/// Whether `n` depends on `x`.
pub fn uses(n: *const Node, x: []const u8) bool {
    return switch (n.*) {
        .number => false,
        .name => |nm| std.mem.eql(u8, nm.text, x),
        .unary => |u| uses(u.arg, x),
        .binary => |b| uses(b.l, x) or uses(b.r, x),
        .call => |c| for (c.args) |arg| {
            if (uses(arg, x)) break true;
        } else false,
    };
}

/// A copy of `n` with `x` replaced by `value`.
pub fn substitute(a: std.mem.Allocator, n: *const Node, x: []const u8, value: *Node) Error!*Node {
    return switch (n.*) {
        .number => @constCast(n),
        .name => |nm| if (std.mem.eql(u8, nm.text, x)) value else @constCast(n),
        .unary => |u| mk(a, .{ .unary = .{ .op = u.op, .arg = try substitute(a, u.arg, x, value) } }),
        .binary => |b| bin(a, b.op, try substitute(a, b.l, x, value), try substitute(a, b.r, x, value)),
        .call => |c| blk: {
            var args = try a.alloc(*Node, c.args.len);
            for (c.args, 0..) |arg, i| args[i] = try substitute(a, arg, x, value);
            break :blk mk(a, .{ .call = .{ .name = c.name, .args = args, .pos = c.pos } });
        },
    };
}

/// `substitute` for several names at once. One after another, a value that
/// mentions a later name would have that replaced too: f(x, y) with y and x put
/// in would end as f(x, x).
fn substituteAll(a: std.mem.Allocator, n: *const Node, names: []const []const u8, values: []const *Node) Error!*Node {
    return switch (n.*) {
        .number => @constCast(n),
        .name => |nm| for (names, values) |x, value| {
            if (std.mem.eql(u8, nm.text, x)) break value;
        } else @constCast(n),
        .unary => |u| mk(a, .{ .unary = .{ .op = u.op, .arg = try substituteAll(a, u.arg, names, values) } }),
        .binary => |b| bin(a, b.op, try substituteAll(a, b.l, names, values), try substituteAll(a, b.r, names, values)),
        .call => |c| blk: {
            var args = try a.alloc(*Node, c.args.len);
            for (c.args, 0..) |arg, i| args[i] = try substituteAll(a, arg, names, values);
            break :blk mk(a, .{ .call = .{ .name = c.name, .args = args, .pos = c.pos } });
        },
    };
}

/// What lets a high derivative be taken without running out of memory. A derivative shares subtrees with
/// what it came from, and again with every further one: walked as a tree it grows exponentially with the
/// order. With a memo each shared part is worked once, terms that are plainly 0 or factors that are
/// plainly 1 are left out, and the work is bounded.
pub const Memo = struct {
    a: std.mem.Allocator,
    derivatives: std.AutoHashMapUnmanaged(*const Node, *Node) = .empty,
    depends: std.AutoHashMapUnmanaged(*const Node, bool) = .empty,
    /// Parts that may still be differentiated.
    budget: *u32,

    /// `uses`, remembered per part.
    pub fn uses(self: *Memo, n: *const Node, x: []const u8) Error!bool {
        if (self.depends.get(n)) |known| return known;
        const found = switch (n.*) {
            .number => false,
            .name => |nm| std.mem.eql(u8, nm.text, x),
            .unary => |u| try self.uses(u.arg, x),
            .binary => |b| try self.uses(b.l, x) or try self.uses(b.r, x),
            .call => |c| for (c.args) |arg| {
                if (try self.uses(arg, x)) break true;
            } else false,
        };
        try self.depends.put(self.a, n, found);
        return found;
    }
};

fn isNumber(n: *const Node, comptime which: enum { zero, one }, a: std.mem.Allocator) Error!bool {
    if (n.* != .number) return false;
    return switch (which) {
        .zero => n.number.isZero(),
        .one => n.number.isExact() and (try num.sub(a, n.number, try num.fromInt(a, 1))).isZero(),
    };
}

/// `bin`, leaving out what a memoised derivative need not carry.
fn join(memo: ?*Memo, a: std.mem.Allocator, op: eval.Op, l: *Node, r: *Node) Error!*Node {
    if (memo != null) switch (op) {
        .mul => {
            if (try isNumber(l, .zero, a)) return l;
            if (try isNumber(r, .zero, a)) return r;
            if (try isNumber(l, .one, a)) return r;
            if (try isNumber(r, .one, a)) return l;
        },
        .add => {
            if (try isNumber(l, .zero, a)) return r;
            if (try isNumber(r, .zero, a)) return l;
        },
        .sub => if (try isNumber(r, .zero, a)) return l,
        .div => if (try isNumber(l, .zero, a)) return l,
        else => {},
    };
    return bin(a, op, l, r);
}

/// The derivative of `n` by `x`, as a tree (not tidied).
pub fn derivative(a: std.mem.Allocator, ev: *eval.Eval, n: *const Node, x: []const u8) Error!*Node {
    return differentiate(a, ev, n, x, null);
}

/// `derivative` for repeated use: see `Memo`. The result is meant to be evaluated part by part.
pub fn differentiate(a: std.mem.Allocator, ev: *eval.Eval, n: *const Node, x: []const u8, memo: ?*Memo) Error!*Node {
    const m = memo orelse return differentiateOne(a, ev, n, x, null);
    if (m.derivatives.get(n)) |done| return done;
    if (m.budget.* == 0) return error.TooLarge;
    m.budget.* -= 1;
    const result = try differentiateOne(a, ev, n, x, m);
    try m.derivatives.put(m.a, n, result);
    return result;
}

fn differentiateOne(a: std.mem.Allocator, ev: *eval.Eval, n: *const Node, x: []const u8, memo: ?*Memo) Error!*Node {
    // Counts against the time limit and the Cancel button when the caller has set `eval.ticker`.
    try eval.countStep();
    if (!(if (memo) |m| try m.uses(n, x) else uses(n, x))) return int(a, 0);
    switch (n.*) {
        .number => return int(a, 0),
        .name => return int(a, 1),
        .unary => |u| switch (u.op) {
            .neg => return neg(a, try differentiate(a, ev, u.arg, x, memo)),
            .pct => return join(memo, a, .div, try differentiate(a, ev, u.arg, x, memo), try int(a, 100)),
            else => return error.Domain,
        },
        .binary => |b| {
            const du = try differentiate(a, ev, b.l, x, memo);
            const dv = try differentiate(a, ev, b.r, x, memo);
            switch (b.op) {
                .add => return join(memo, a, .add, du, dv),
                .sub => return join(memo, a, .sub, du, dv),
                // (uv)' = u'v + uv'
                .mul => return join(memo, a, .add, try join(memo, a, .mul, du, b.r), try join(memo, a, .mul, b.l, dv)),
                // (u/v)' = (u'v − uv') / v²
                .div => return join(memo, a, .div, try join(memo, a, .sub, try join(memo, a, .mul, du, b.r), try join(memo, a, .mul, b.l, dv)), try join(memo, a, .pow, b.r, try int(a, 2))),
                .pow => {
                    if (!(if (memo) |m| try m.uses(b.r, x) else uses(b.r, x))) {
                        // (u^n)' = n·u^(n−1)·u'
                        return join(memo, a, .mul, try join(memo, a, .mul, b.r, try join(memo, a, .pow, b.l, try join(memo, a, .sub, b.r, try int(a, 1)))), du);
                    }
                    if (!(if (memo) |m| try m.uses(b.l, x) else uses(b.l, x))) {
                        // (c^v)' = c^v·ln(c)·v'
                        return join(memo, a, .mul, try join(memo, a, .mul, @constCast(n), try call1(a, "ln", b.l)), dv);
                    }
                    // (u^v)' = u^v·(v'·ln(u) + v·u'/u)
                    const inner = try join(memo, a, .add, try join(memo, a, .mul, dv, try call1(a, "ln", b.l)), try join(memo, a, .div, try join(memo, a, .mul, b.r, du), b.l));
                    return join(memo, a, .mul, @constCast(n), inner);
                },
                .add_pct => return join(memo, a, .add, du, try join(memo, a, .div, try join(memo, a, .add, try join(memo, a, .mul, du, b.r), try join(memo, a, .mul, b.l, dv)), try int(a, 100))),
                .sub_pct => return join(memo, a, .sub, du, try join(memo, a, .div, try join(memo, a, .add, try join(memo, a, .mul, du, b.r), try join(memo, a, .mul, b.l, dv)), try int(a, 100))),
                else => return error.Domain,
            }
        },
        .call => |c| return callDerivative(a, ev, c.name, c.args, x, memo),
    }
}

/// The factor trigonometric functions gain in degrees (π/180) or gradians.
fn angleFactor(a: std.mem.Allocator, ev: *eval.Eval) Error!?*Node {
    return switch (ev.mode.angle) {
        .radians => null,
        .degrees => try bin(a, .div, try mk(a, .{ .name = .{ .text = "π", .pos = 0 } }), try int(a, 180)),
        .gradians => try bin(a, .div, try mk(a, .{ .name = .{ .text = "π", .pos = 0 } }), try int(a, 200)),
    };
}

fn callDerivative(a: std.mem.Allocator, ev: *eval.Eval, name: []const u8, args: []const *Node, x: []const u8, memo: ?*Memo) Error!*Node {
    // A function of one's own: its body with the arguments put in.
    if (ev.session.funcs.get(name)) |f| {
        if (f.params.len != args.len) return error.WrongArguments;
        // f(x) = x·f(x − 1) puts its own body back at every step: the same limit as calling it.
        if (ev.depth >= 64) return error.Recursion;
        ev.depth += 1;
        defer ev.depth -= 1;
        var p: eval.Problem = .{};
        const parsed = try eval.parseExpr(a, f.body, ev.mode, &p);
        const body = try substituteAll(a, parsed, f.params, args);
        return differentiate(a, ev, body, x, memo);
    }
    if (args.len != 1) return error.Domain;
    const u = args[0];
    const du = try differentiate(a, ev, u, x, memo);
    const eql = std.mem.eql;
    const f = name;
    // Chain rule: f(u)' = f'(u)·u'.
    const outer: *Node = blk: {
        if (eql(u8, f, "sin") or eql(u8, f, "cos") or eql(u8, f, "tan")) {
            const d = if (eql(u8, f, "sin"))
                try call1(a, "cos", u)
            else if (eql(u8, f, "cos"))
                try neg(a, try call1(a, "sin", u))
            else
                try bin(a, .div, try int(a, 1), try bin(a, .pow, try call1(a, "cos", u), try int(a, 2)));
            break :blk if (try angleFactor(a, ev)) |k| try bin(a, .mul, k, d) else d;
        }
        if (eql(u8, f, "asin") or eql(u8, f, "acos") or eql(u8, f, "atan")) {
            const one = try int(a, 1);
            const u_sq = try bin(a, .pow, u, try int(a, 2));
            var d = if (eql(u8, f, "atan"))
                try bin(a, .div, one, try bin(a, .add, one, u_sq))
            else
                try bin(a, .div, one, try call1(a, "sqrt", try bin(a, .sub, one, u_sq)));
            if (eql(u8, f, "acos")) d = try neg(a, d);
            break :blk if (try angleFactor(a, ev)) |k| try bin(a, .div, d, k) else d;
        }
        if (eql(u8, f, "sinh")) break :blk try call1(a, "cosh", u);
        if (eql(u8, f, "cosh")) break :blk try call1(a, "sinh", u);
        if (eql(u8, f, "tanh")) break :blk try bin(a, .div, try int(a, 1), try bin(a, .pow, try call1(a, "cosh", u), try int(a, 2)));
        if (eql(u8, f, "exp")) break :blk try call1(a, "exp", u);
        if (eql(u8, f, "ln")) break :blk try bin(a, .div, try int(a, 1), u);
        if (eql(u8, f, "log") or eql(u8, f, "log10")) break :blk try bin(a, .div, try int(a, 1), try bin(a, .mul, u, try call1(a, "ln", try int(a, 10))));
        if (eql(u8, f, "log2")) break :blk try bin(a, .div, try int(a, 1), try bin(a, .mul, u, try call1(a, "ln", try int(a, 2))));
        if (eql(u8, f, "sqrt")) break :blk try bin(a, .div, try int(a, 1), try bin(a, .mul, try int(a, 2), try call1(a, "sqrt", u)));
        if (eql(u8, f, "cbrt")) break :blk try bin(a, .div, try int(a, 1), try bin(a, .mul, try int(a, 3), try bin(a, .pow, try call1(a, "cbrt", u), try int(a, 2))));
        if (eql(u8, f, "abs")) break :blk try call1(a, "sign", u);
        return error.Domain;
    };
    return join(memo, a, .mul, outer, du);
}

/// Replaces diff(f, x) with the derivative's tree, and diff(f, x, a) with
/// it at x = a, everywhere in `n`.
pub fn expand(a: std.mem.Allocator, ev: *eval.Eval, n: *Node) Error!*Node {
    const outer = eval.ticker;
    eval.ticker = ev;
    defer eval.ticker = outer;
    return expandNode(a, ev, n);
}

fn expandNode(a: std.mem.Allocator, ev: *eval.Eval, n: *Node) Error!*Node {
    switch (n.*) {
        .number, .name => return n,
        .unary => |u| return mk(a, .{ .unary = .{ .op = u.op, .arg = try expandNode(a, ev, u.arg) } }),
        .binary => |b| return bin(a, b.op, try expandNode(a, ev, b.l), try expandNode(a, ev, b.r)),
        .call => |c| {
            var args = try a.alloc(*Node, c.args.len);
            for (c.args, 0..) |arg, i| args[i] = try expandNode(a, ev, arg);
            if (std.ascii.eqlIgnoreCase(c.name, "diff") or std.ascii.eqlIgnoreCase(c.name, "derivative")) {
                if (args.len < 2 or args.len > 4 or args[1].* != .name) {
                    ev.problem.* = .{ .pos = c.pos, .name = c.name };
                    return error.WrongArguments;
                }
                const x = args[1].name.text;
                // diff(f, x, order, point), the order as Qalculate reads it.
                var order: i64 = 1;
                if (args.len >= 3) {
                    const o = try ev.eval(args[2], null);
                    order = num.intValue(o) orelse return error.Domain;
                    if (order < 0 or order > 20) return error.Domain;
                }
                var d = args[0];
                var k: i64 = 0;
                while (k < order) : (k += 1) d = try derivative(a, ev, d, x);
                return if (args.len == 4) substitute(a, d, x, args[3]) else d;
            }
            return mk(a, .{ .call = .{ .name = c.name, .args = args, .pos = c.pos } });
        },
    }
}

/// Whether `n` has a call to diff anywhere (so it must be expanded first).
pub fn hasDiff(n: *const Node) bool {
    return switch (n.*) {
        .number, .name => false,
        .unary => |u| hasDiff(u.arg),
        .binary => |b| hasDiff(b.l) or hasDiff(b.r),
        .call => |c| std.ascii.eqlIgnoreCase(c.name, "diff") or std.ascii.eqlIgnoreCase(c.name, "derivative") or for (c.args) |arg| {
            if (hasDiff(arg)) break true;
        } else false,
    };
}

// ---- numbers ----------------------------------------------------------------------

pub const Integral = struct {
    value: f64,
    /// An estimate of how far `value` may be off.
    uncertainty: f64,
};

/// The definite integral of f(x) from lo to hi, by adaptive Gauss–Kronrod
/// (7 and 15 points) on many pieces, always refining the least certain one.
/// Error when it does not settle (a pole inside).
pub fn integrate(ev: *eval.Eval, f: *const Node, x: []const u8, lo: f64, hi: f64) Error!Integral {
    if (lo == hi) return .{ .value = 0, .uncertainty = 0 };
    if (!std.math.isFinite(lo) or !std.math.isFinite(hi)) return error.Domain;
    if (lo > hi) {
        const back = try integrate(ev, f, x, hi, lo);
        return .{ .value = -back.value, .uncertainty = back.uncertainty };
    }
    // An integrand that grows like 1/x (or faster) toward an end has no finite integral.
    if (blowsUp(ev, f, x, lo, hi) or blowsUp(ev, f, x, hi, lo)) return error.Domain;

    var cuts: [160]f64 = undefined;
    var n_cuts: usize = 0;
    const width = hi - lo;
    // Even pieces, so that a narrow peak is not stepped over.
    const even = 128;
    for (0..even + 1) |i| {
        cuts[n_cuts] = lo + width * (@as(f64, @floatFromInt(i)) / even);
        n_cuts += 1;
    }
    cuts[even] = hi;
    // Over a wide range, what happens near 0 is a sliver of it.
    for ([_]f64{ -100, -10, -1, 0, 1, 10, 100 }) |at| if (at > lo and at < hi) {
        cuts[n_cuts] = at;
        n_cuts += 1;
    };
    std.mem.sort(f64, cuts[0..n_cuts], {}, std.sort.asc(f64));

    var pieces: std.ArrayList(Piece) = .empty;
    for (cuts[0 .. n_cuts - 1], cuts[1..n_cuts]) |a, b| {
        if (a == b) continue;
        try pieces.append(ev.a, measure(ev, f, x, a, b) orelse return error.Domain);
    }
    var splits: usize = 0;
    while (true) : (splits += 1) {
        var value: f64 = 0;
        var uncertainty: f64 = 0;
        var size: f64 = 0;
        var worst: ?usize = null;
        for (pieces.items, 0..) |piece, i| {
            value += piece.value;
            uncertainty += piece.uncertainty;
            size += piece.size;
            if (!piece.last and (worst == null or piece.uncertainty > pieces.items[worst.?].uncertainty)) worst = i;
        }
        // Measured against the size of what is added up, so that an integral
        // that comes to 0 settles like any other.
        const done = uncertainty <= 1e-13 * size or worst == null or splits == 3000;
        if (done) {
            if (!(uncertainty <= 1e-7 * size)) return error.Domain;
            return .{ .value = if (@abs(value) <= @max(uncertainty, 1e-14 * size)) 0 else value, .uncertainty = uncertainty };
        }
        const piece = pieces.items[worst.?];
        const middle = piece.a + (piece.b - piece.a) / 2;
        const halves = if (middle > piece.a and middle < piece.b) .{
            measure(ev, f, x, piece.a, middle),
            measure(ev, f, x, middle, piece.b),
        } else .{ @as(?Piece, null), @as(?Piece, null) };
        // Too narrow to cut (or a point falls on the end it closes in on): as
        // good as it gets.
        if (halves[0] == null or halves[1] == null) {
            pieces.items[worst.?].last = true;
            continue;
        }
        pieces.items[worst.?] = halves[0].?;
        try pieces.append(ev.a, halves[1].?);
    }
}

const Piece = struct { a: f64, b: f64, value: f64, uncertainty: f64, size: f64, last: bool = false };

/// Does f grow at least like 1/distance as x closes in on `end` (coming from `other`)?
fn blowsUp(ev: *eval.Eval, f: *const Node, x: []const u8, end: f64, other: f64) bool {
    const w = other - end;
    const near = ev.float(f, x, end + w * 1e-6);
    const mid = ev.float(f, x, end + w * 1e-4);
    if (!std.math.isFinite(near) and !std.math.isFinite(mid)) return false;
    if (!std.math.isFinite(near)) return true;
    return @abs(near) > 1e3 and @abs(near) >= 90 * @abs(mid);
}

const kronrod_x = [_]f64{ 0.991455371120812639, 0.949107912342758525, 0.864864423359769073, 0.741531185599394440, 0.586087235467691130, 0.405845151377397167, 0.207784955007898468, 0.0 };
const kronrod_w = [_]f64{ 0.022935322010529225, 0.063092092629978553, 0.104790010322250184, 0.140653259715525919, 0.169004726639267903, 0.190350578064785410, 0.204432940075298892, 0.209482141084727828 };
const gauss_w = [_]f64{ 0.129484966168869693, 0.279705391489276668, 0.381830050505118945, 0.417959183673469388 };

/// The two rules on one piece; null where f has no value.
fn measure(ev: *eval.Eval, f: *const Node, x: []const u8, a: f64, b: f64) ?Piece {
    const c = (a + b) / 2;
    const h = (b - a) / 2;
    var k: f64 = 0;
    var g: f64 = 0;
    var size: f64 = 0;
    for (kronrod_x, 0..) |xi, i| {
        const f1 = ev.float(f, x, c + h * xi);
        if (!std.math.isFinite(f1)) return null;
        if (i == kronrod_x.len - 1) {
            // The middle point is shared by both rules.
            k += kronrod_w[i] * f1;
            g += gauss_w[3] * f1;
            size += kronrod_w[i] * @abs(f1);
            continue;
        }
        const f2 = ev.float(f, x, c - h * xi);
        if (!std.math.isFinite(f2)) return null;
        k += kronrod_w[i] * (f1 + f2);
        size += kronrod_w[i] * (@abs(f1) + @abs(f2));
        // The 7-point Gauss rule uses every other Kronrod point.
        if (i % 2 == 1) g += gauss_w[i / 2] * (f1 + f2);
    }
    return .{ .a = a, .b = b, .value = k * h, .uncertainty = @abs((k - g) * h), .size = size * h };
}

/// The limit of f(x) as x goes to `at` (from both sides; `at` may be ±∞).
/// Domain when no limit is found.
pub fn limit(ev: *eval.Eval, f: *const Node, x: []const u8, at: f64) Error!f64 {
    if (std.math.isInf(at)) return switch (approach(ev, f, x, 0, if (at > 0) 1 else -1, true)) {
        .value => |v| v,
        else => error.Domain,
    };
    // Being defined there does not make that the limit: floor and sign jump.
    const direct = ev.float(f, x, at);
    var found: [2]?f64 = .{ null, null };
    for ([_]f64{ -1, 1 }, 0..) |dir, i| switch (approach(ev, f, x, at, dir, false)) {
        .value => |v| found[i] = v,
        // A side outside the function's domain (ln x for x < 0) leaves the other.
        .outside => {},
        // Too slow to settle (a cube root at 0), but heading for the value there.
        .unsettled => found[i] = if (std.math.isFinite(direct) and closesIn(ev, f, x, at, dir, direct)) direct else return error.Domain,
    };
    const left = found[0] orelse return found[1] orelse if (std.math.isFinite(direct)) direct else error.Domain;
    const right = found[1] orelse return left;
    if (left == right) return left;
    if (!std.math.isFinite(left) or !std.math.isFinite(right)) return error.Domain;
    if (@abs(left - right) > 1e-5 * @max(1, @abs(left))) return error.Domain;
    return (left + right) / 2;
}

/// Whether f gets steadily nearer `target` as x closes in on `at`.
fn closesIn(ev: *eval.Eval, f: *const Node, x: []const u8, at: f64, dir: f64, target: f64) bool {
    var last: f64 = std.math.inf(f64);
    for ([_]f64{ 1e-3, 1e-6, 1e-9, 1e-12 }) |h| {
        const off = @abs(ev.float(f, x, at + dir * h * @max(1, @abs(at))) - target);
        if (!(off < last or off == 0)) return false;
        last = off;
    }
    return last <= 1e-2 * @max(1, @abs(target));
}

/// f at a point, in high precision where it can be: near a limit, ordinary
/// numbers lose everything to cancellation ((1 − cos x⁴)/x⁸ comes out 0).
fn precise(ev: *eval.Eval, f: *const Node, x: []const u8, point: f64) f64 {
    const real = bigreal.fromF64(ev.a, point) catch return ev.float(f, x, point);
    const bind: eval.Binding = .{ .name = x, .value = .{ .big = real } };
    const v = ev.eval(f, &bind) catch return ev.float(f, x, point);
    return v.toFloat();
}

const Side = union(enum) { value: f64, outside, unsettled };

/// f at points closing in on `at` from one side (at + dir·h, or dir/h for
/// infinity, h = 10⁻²… 10⁻⁹), extrapolated as h → 0. A value is given only
/// when the estimates agree with each other.
fn approach(ev: *eval.Eval, f: *const Node, x: []const u8, at: f64, dir: f64, infinite: bool) Side {
    var values: [8]f64 = undefined;
    var h: f64 = 1e-2;
    var defined: usize = 0;
    for (&values) |*v| {
        const point = if (infinite) dir / h else at + dir * h * @max(1, @abs(at));
        v.* = precise(ev, f, x, point);
        if (std.math.isFinite(v.*)) defined += 1;
        h /= 10;
    }
    if (defined == 0) return .outside;
    if (defined < values.len) return .unsettled;
    // Growing without bound: always the same way, and not slowing down.
    const up = values[7] > values[6];
    var growing = true;
    for (1..values.len) |i| {
        const step = values[i] - values[i - 1];
        if (step == 0 or (step > 0) != up) growing = false;
        if (i >= 5 and !(@abs(step) >= 0.9 * @abs(values[i - 1] - values[i - 2]))) growing = false;
    }
    if (growing and @abs(values[7] - values[6]) > 1e-3 and (values[7] > 0) == up)
        return .{ .value = if (up) std.math.inf(f64) else -std.math.inf(f64) };
    // Richardson: the error shrinks tenfold per step, so v + (v − prev)/9.
    var estimates: [7]f64 = undefined;
    for (values[1..], 0..) |v, i| estimates[i] = v + (v - values[i]) / 9;
    // The first place where three agree, then on while they agree ever better.
    // Beyond that, rounding may take over.
    var i: usize = 2;
    while (i < estimates.len) : (i += 1) {
        const tolerance = 1e-6 * @max(1, @abs(estimates[i]));
        if (@abs(estimates[i] - estimates[i - 1]) > tolerance or @abs(estimates[i - 1] - estimates[i - 2]) > 10 * tolerance) continue;
        var best = i;
        while (best + 1 < estimates.len and @abs(estimates[best + 1] - estimates[best]) <= @abs(estimates[best] - estimates[best - 1])) best += 1;
        return .{ .value = estimates[best] };
    }
    return .unsettled;
}

// ---- tests ------------------------------------------------------------------------

const Fix = struct {
    arena: std.heap.ArenaAllocator,
    session: eval.Session,
    problem: eval.Problem = .{},

    fn init() Fix {
        return .{ .arena = .init(std.testing.allocator), .session = .{ .gpa = std.testing.allocator } };
    }

    fn deinit(self: *Fix) void {
        self.session.deinit();
        self.arena.deinit();
    }

    fn out(self: *Fix, text: []const u8, angle: eval.Angle) ![]const u8 {
        const a = self.arena.allocator();
        const o = try eval.run(a, &self.session, text, .{ .angle = angle }, &self.problem);
        return switch (o) {
            .value => |v| num.format(a, v, .{ .decimals = 8 }),
            .simplified => |s| s,
            .assigned => |x| num.format(a, x.value, .{ .decimals = 8 }),
            .symbolic => |x| num.format(a, x.value, .{ .decimals = 8 }),
            else => "?",
        };
    }
};

test "derivatives" {
    var f = Fix.init();
    defer f.deinit();
    try std.testing.expectEqualStrings("2x", try f.out("diff(x², x)", .radians));
    try std.testing.expectEqualStrings("3x² + 2", try f.out("diff(x³ + 2x + 1, x)", .radians));
    try std.testing.expectEqualStrings("cos(x)", try f.out("diff(sin(x), x)", .radians));
    try std.testing.expectEqualStrings("1/x", try f.out("diff(ln(x), x)", .radians));
    try std.testing.expectEqualStrings("12", try f.out("diff(x³, x, 1, 2)", .radians));
    try std.testing.expectEqualStrings("0.5", try f.out("diff(sqrt(x), x, 1, 1)", .radians));
    // In degrees the derivative carries π/180.
    try std.testing.expectEqualStrings("0.01745329", try f.out("diff(sin(x), x, 1, 0)", .degrees));
    _ = try f.out("g(t) = t²", .radians);
    try std.testing.expectEqualStrings("6", try f.out("diff(g(x), x, 1, 3)", .radians));
    // The third argument is the order, as in Qalculate: diff(x³, x, 2) is 6x.
    try std.testing.expectEqualStrings("6x", try f.out("diff(x³, x, 2)", .radians));
    try std.testing.expectEqualStrings("6", try f.out("diff(x³, x, 3)", .radians));
    try std.testing.expectEqualStrings("12", try f.out("diff(x³, x, 2, 2)", .radians));
    try std.testing.expectEqualStrings("−sin(x)", try f.out("diff(sin(x), x, 2)", .radians));
}

test "integrals, limits, sums" {
    var f = Fix.init();
    defer f.deinit();
    try std.testing.expectEqualStrings("9", try f.out("integral(x², x, 0, 3)", .radians));
    try std.testing.expectEqualStrings("2", try f.out("integral(sin(x), x, 0, π)", .radians));
    try std.testing.expectEqualStrings("0.74682413", try f.out("integral(e^(-x²), x, 0, 1)", .radians));
    try std.testing.expectEqualStrings("1", try f.out("limit(sin(x)/x, x, 0)", .radians));
    try std.testing.expectEqualStrings("2.71828183", try f.out("limit((1 + 1/n)^n, n, inf)", .radians));
    try std.testing.expectEqualStrings("0", try f.out("limit(x ln(x), x, 0)", .radians));
    try std.testing.expectEqualStrings("0", try f.out("limit(1/x, x, inf)", .radians));
    try std.testing.expectError(error.Domain, f.out("integral(1/x, x, 0, 1)", .radians));
    try std.testing.expectEqualStrings("2", try f.out("integral(1/sqrt(x), x, 0, 1)", .radians));
    try std.testing.expectEqualStrings("x can be any number (both sides are always equal)", try f.out("x^2 = x^2", .radians));
    try std.testing.expectEqualStrings("385", try f.out("sum(k², k, 1, 10)", .radians));
    try std.testing.expectEqualStrings("120", try f.out("prod(k, k, 1, 5)", .radians));
    try std.testing.expectEqualStrings("0.99", try f.out("sum(1/(k(k+1)), k, 1, 99)", .radians));
    try std.testing.expectEqualStrings("6", try f.out("sum(1, 2, 3)", .radians));
}

test "an equation that holds on a stretch, or everywhere but a point, says so" {
    var f = Fix.init();
    defer f.deinit();
    try std.testing.expectEqualStrings("x ≥ 0", try f.out("abs(x) = x", .radians));
    try std.testing.expectEqualStrings("x ≤ 0", try f.out("abs(x) = -x", .radians));
    try std.testing.expectEqualStrings("x ≥ 0", try f.out("sqrt(x^2) = x", .radians));
    try std.testing.expectEqualStrings("x ≤ 0", try f.out("x + abs(x) = 0", .radians));
    try std.testing.expectEqualStrings("3 ≤ x < 4", try f.out("floor(x) = 3", .radians));
    try std.testing.expectEqualStrings("x can be any number except 0 (both sides are equal wherever they are defined)", try f.out("x/x = 1", .radians));
    try std.testing.expectEqualStrings("x can be any number except 1 (both sides are equal wherever they are defined)", try f.out("(x^2-1)/(x-1) = x+1", .radians));
    // Past what is looked at closely, and seen only well away from zero.
    try std.testing.expectEqualStrings("0 ≤ x < 100", try f.out("floor(x/100) = 0", .radians));
    try std.testing.expectEqualStrings("0 < x ≤ 200", try f.out("ceil(x/200) = 1", .radians));
    try std.testing.expectEqualStrings("0 ≤ x < 1000", try f.out("floor(x/1000)*x = 0", .radians));
    try std.testing.expectEqualStrings("x < 60", try f.out("sign(x-60) = -1", .radians));
    try std.testing.expectEqualStrings("x ≤ 70", try f.out("abs(x-70) + x = 70", .radians));
    try std.testing.expectEqualStrings("x ≤ 0 or x = 20", try f.out("max(x,0)*(x-20) = 0", .radians));
    try std.testing.expectEqualStrings("x = -3 or x ≥ 0", try f.out("(abs(x)-x)*(x+3) = 0", .radians));
    try std.testing.expectEqualStrings("x ≤ 100", try f.out("if(x>100, 1, 0) = 0", .radians));
    const periodic = try f.out("floor(sin(x)) = 0", .degrees);
    try std.testing.expect(std.mem.indexOf(u8, periodic, "0 ≤ x < 90 or 90 < x ≤ 180") != null);
    try std.testing.expect(std.mem.endsWith(u8, periodic, "(and there are more)"));
    // Still no solution where there is none.
    try std.testing.expectError(error.NoSolution, f.out("exp(-x) = 0", .radians));
}

test "the manual page's examples" {
    var f = Fix.init();
    defer f.deinit();
    try std.testing.expectEqualStrings("55", try f.out("50 + 10%", .degrees));
    try std.testing.expectEqualStrings("3", try f.out("r = 3", .degrees));
    try std.testing.expectEqualStrings("18.84955592", try f.out("2πr", .degrees));
    try std.testing.expectEqualStrings("0.5", try f.out("sin(30)", .degrees));
    try std.testing.expectEqualStrings("12", try f.out("gcd(84, 36)", .degrees));
    try std.testing.expectEqualStrings("2598960", try f.out("nCr(52, 5)", .degrees));
    try std.testing.expectEqualStrings("6", try f.out("mean(3, 5, 10)", .degrees));
    try std.testing.expectEqualStrings("3x²", try f.out("diff(x³, x)", .radians));
    try std.testing.expectEqualStrings("2x·sin(x) + x²·cos(x)", try f.out("diff(x²·sin(x), x)", .radians));
}

test "the guide's examples" {
    var f = Fix.init();
    defer f.deinit();
    try std.testing.expectEqualStrings("1", try f.out("6 ÷ 2(1 + 2)", .degrees));
    try std.testing.expectEqualStrings("8", try f.out("1 << 2 + 1", .degrees));
    try std.testing.expectEqualStrings("2", try f.out("6 & 3", .degrees));
    try std.testing.expectEqualStrings("4", try f.out("√9 + 1", .degrees));
    try std.testing.expectEqualStrings("-3", try f.out("root(−27, 3)", .degrees));
    try std.testing.expectEqualStrings("30", try f.out("200 × 15%", .degrees));
    try std.testing.expectEqualStrings("5", try f.out("mean(2, 4, 9)", .degrees));
    try std.testing.expectEqualStrings("3x² + 2", try f.out("diff(x³ + 2x, x)", .radians));
    try std.testing.expectEqualStrings("2x + 2", try f.out("2(x + 1)", .radians));
    try std.testing.expectEqualStrings("x³", try f.out("x²·x", .radians));
}

test "integrals that diverge, hide a peak or come to 0" {
    var f = Fix.init();
    defer f.deinit();
    for ([_][]const u8{ "integral(1/x, x, -1, 2)", "integral(1/x^3, x, -1, 2)", "integral(1/x^2, x, -1, 1)", "integral(1/(x - 0.3333), x, 0, 1)", "integral(tan(x), x, 0, 3)" }) |text| {
        errdefer std.debug.print("for {s}\n", .{text});
        try std.testing.expectError(error.Domain, f.out(text, .radians));
    }
    try std.testing.expectEqualStrings("0.88622693", try f.out("integral(exp(-x^2), x, 0, 100000)", .radians));
    try std.testing.expectEqualStrings("0.17724539", try f.out("integral(exp(-(x-37.7)^2*100), x, 0, 100)", .radians));
    try std.testing.expectEqualStrings("0", try f.out("integral(sin(x), x, 0, 1000*pi)", .radians));
    try std.testing.expectEqualStrings("-9", try f.out("integral(x^2, x, 3, 0)", .radians));
    try std.testing.expectEqualStrings("-1", try f.out("integral(ln(x), x, 0, 1)", .radians));
}

test "limits that do not exist, and ones rounding used to spoil" {
    var f = Fix.init();
    defer f.deinit();
    for ([_][]const u8{ "limit(sin(x), x, inf)", "limit(cos(x), x, inf)", "limit(floor(x), x, 1)", "limit(sign(x), x, 0)", "limit(1/x, x, 0)", "limit(sin(1/x), x, 0)" }) |text| {
        errdefer std.debug.print("for {s}\n", .{text});
        try std.testing.expectError(error.Domain, f.out(text, .radians));
    }
    const cases = [_][2][]const u8{
        .{ "limit((1-cos(x^4))/x^8, x, 0)", "0.5" },
        .{ "limit(sin(x^7)/x^7, x, 0)", "1" },
        .{ "limit(tan(x)/x, x, 0)", "1" },
        .{ "limit(floor(x), x, 1.5)", "1" },
        .{ "limit(cbrt(x), x, 0)", "0" },
        .{ "limit(sqrt(x), x, 4)", "2" },
        .{ "limit(x sin(1/x), x, 0)", "0" },
        .{ "limit((x^2 - 1)/(x - 1), x, 1)", "2" },
        .{ "limit((2x + 1)/(x + 3), x, inf)", "2" },
        .{ "limit(atan(x), x, -inf)", "-1.57079633" },
    };
    for (cases) |c| {
        errdefer std.debug.print("for {s}\n", .{c[0]});
        try std.testing.expectEqualStrings(c[1], try f.out(c[0], .radians));
    }
    for ([_][]const u8{ "limit(ln(x), x, inf)", "limit(sqrt(x), x, inf)", "limit(1/x^2, x, 0)" }) |text| {
        errdefer std.debug.print("for {s}\n", .{text});
        try std.testing.expectError(error.PlusInfinity, f.out(text, .radians));
    }
    try std.testing.expectError(error.MinusInfinity, f.out("limit(ln(x), x, 0)", .radians));
}

test "a function that calls itself has no derivative, and the work stops" {
    var f = Fix.init();
    defer f.deinit();
    _ = try f.out("g(x) = x*g(x - 1)", .radians);
    try std.testing.expectError(error.Recursion, f.out("diff(g(x), x)", .radians));
}

test "a high order of a product with many factors is cut off by the time limit" {
    var f = Fix.init();
    defer f.deinit();
    const a = f.arena.allocator();
    const o = eval.run(a, &f.session, "diff(sin(x)*cos(x)*exp(x)*ln(x), x, 14)", .{ .angle = .radians, .time_ms = 200 }, &f.problem);
    try std.testing.expectError(error.TooLarge, o);
}
