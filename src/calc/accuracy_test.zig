// SPDX-License-Identifier: GPL-2.0-or-later
//! Known-answer checks for the calculator. `probe` (run only when CALC_PROBE
//! names a file of entries, one per line, `rad:` or `grad:` in front for that
//! angle unit) prints what the calculator answers, for comparing with values
//! worked out some other way.

const std = @import("std");
const num = @import("num.zig");
const eval = @import("eval.zig");
const rich = @import("rich.zig");
const bigreal = @import("bigreal.zig");
const stepsmod = @import("steps.zig");

/// Decimals the probe shows (CALC_PROBE_DECIMALS, up to 30).
var probe_decimals: u8 = 12;

fn show(a: std.mem.Allocator, o: eval.Outcome) ![]const u8 {
    return switch (o) {
        .value => |v| num.format(a, v, .{ .decimals = probe_decimals }),
        .assigned => |s| num.format(a, s.value, .{ .decimals = probe_decimals }),
        .defined => |d| d,
        .truth => |t| if (t) "true" else "false",
        .uncertain => |u| u.text,
        .symbolic => |sy| try std.fmt.allocPrint(a, "{s} ~ {s}", .{ sy.text, try num.format(a, sy.value, .{ .decimals = probe_decimals }) }),
        .simplified => |x| x,
        .rich => |v| try rich.format(a, v, .{ .decimals = probe_decimals }),
        .system => |sy| try std.fmt.allocPrint(a, "{d} unknowns", .{sy.names.len}),
        .rich_assigned => |s| try rich.format(a, s.value, .{ .decimals = probe_decimals }),
        .complex => |cx| try std.fmt.allocPrint(a, "{d} complex", .{cx.re.len}),
        .solved => |s| blk: {
            var parts: std.ArrayList(u8) = .empty;
            for (s.roots, 0..) |r, i| {
                if (i > 0) try parts.appendSlice(a, "; ");
                try parts.appendSlice(a, try num.format(a, r, .{ .decimals = probe_decimals }));
            }
            break :blk parts.items;
        },
    };
}

test "probe" {
    const path_c = std.c.getenv("CALC_PROBE") orelse return error.SkipZigTest;
    if (std.c.getenv("CALC_PROBE_DECIMALS")) |d| probe_decimals = std.fmt.parseInt(u8, std.mem.span(d), 10) catch 12;
    var io_threaded: std.Io.Threaded = .init_single_threaded;
    const io = io_threaded.io();
    const text = try std.Io.Dir.cwd().readFileAlloc(io, std.mem.span(path_c), std.testing.allocator, .limited(1 << 22));
    defer std.testing.allocator.free(text);
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var session: eval.Session = .{ .gpa = std.testing.allocator };
    defer session.deinit();
    var lines = std.mem.splitScalar(u8, text, '\n');
    var out: std.ArrayList(u8) = .empty;
    while (lines.next()) |raw| {
        var line = raw;
        if (line.len == 0) continue;
        var mode: eval.Mode = .{};
        if (std.mem.startsWith(u8, line, "rad:")) {
            mode.angle = .radians;
            line = line[4..];
        } else if (std.mem.startsWith(u8, line, "solve:")) {
            mode.solve_only = true;
            line = line[6..];
        } else if (std.mem.startsWith(u8, line, "grad:")) {
            mode.angle = .gradians;
            line = line[5..];
        }
        if (std.c.getenv("CALC_PROBE_TRACE") != null) std.debug.print("> {s}\n", .{raw});
        var p: eval.Problem = .{};
        const res: []const u8 = if (eval.run(a, &session, line, mode, &p)) |o| (show(a, o) catch "ERR:fmt") else |e| try std.fmt.allocPrint(a, "ERR:{s}", .{@errorName(e)});
        try out.print(a, "{s}\t=> {s}\n", .{ raw, res });
    }
    const dest_c = std.c.getenv("CALC_PROBE_OUT") orelse return;
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = std.mem.span(dest_c), .data = out.items });
}

fn expectShows(session: *eval.Session, want: []const u8, text: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var p: eval.Problem = .{};
    const o = try eval.run(a, session, text, .{}, &p);
    const got = switch (o) {
        .value => |v| try num.format(a, v, .{}),
        else => return error.TestUnexpectedResult,
    };
    std.testing.expectEqualStrings(want, got) catch |e| {
        std.debug.print("for {s}\n", .{text});
        return e;
    };
}

test "numbers too big for a float are shown from their exact digits" {
    var s: eval.Session = .{ .gpa = std.testing.allocator };
    defer s.deinit();
    // These used to abort the program when displayed.
    try expectShows(&s, "1.0715086072×10^301", "2^1000");
    try expectShows(&s, "7.8865786736×10^374", "200!");
    try expectShows(&s, "-1.0715086072×10^301", "-(2^1000)");
    try expectShows(&s, "1×10^400", "10^400");
    try expectShows(&s, "9.999999999×10^399", "10^400 - 10^390");
    try expectShows(&s, "1×10^-400", "10^-400");
}

test "a small result is never shown as zero" {
    var s: eval.Session = .{ .gpa = std.testing.allocator };
    defer s.deinit();
    try expectShows(&s, "1×10^-12", "1/10^12");
    try expectShows(&s, "0.000000002", "2/10^9");
    try expectShows(&s, "0.1", "1/10");
    try expectShows(&s, "-2.5×10^-10", "-25/10^11");
}

test "choosing more than there are is zero ways" {
    var s: eval.Session = .{ .gpa = std.testing.allocator };
    defer s.deinit();
    try expectShows(&s, "0", "nCr(7, 8)");
    try expectShows(&s, "0", "nPr(7, 8)");
    try expectShows(&s, "1", "nCr(7, 0)");
}

fn runShows(session: *eval.Session, want: []const u8, text: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var p: eval.Problem = .{};
    const o = try eval.run(a, session, text, .{}, &p);
    const got = try show(a, o);
    std.testing.expectEqualStrings(want, got) catch |e| {
        std.debug.print("for {s}\n", .{text});
        return e;
    };
}

test "comparisons are true or false" {
    var s: eval.Session = .{ .gpa = std.testing.allocator };
    defer s.deinit();
    try runShows(&s, "true", "5 > 3");
    try runShows(&s, "false", "5 < 3");
    try runShows(&s, "true", "3 <= 3");
    try runShows(&s, "true", "2 >= 1+1");
    try runShows(&s, "true", "1/3 != 0.3333");
    try runShows(&s, "false", "0.1+0.2 != 0.3");
    try runShows(&s, "true", "5 ≥ 5 and 2 ≠ 3");
    try runShows(&s, "true", "1 < 2 or 5 < 3");
    try runShows(&s, "120", "5!");
    try runShows(&s, "true", "5!=3");
}

test "round with digits, double factorial, percent of" {
    var s: eval.Session = .{ .gpa = std.testing.allocator };
    defer s.deinit();
    try runShows(&s, "2.57", "round(2.567, 2)");
    try runShows(&s, "1200", "round(1234.5678, -2)");
    try runShows(&s, "3", "round(2.5)");
    try runShows(&s, "105", "7!!");
    try runShows(&s, "48", "6!!");
    try runShows(&s, "10", "20% of 50");
    try runShows(&s, "20", "10% of 200");
    try runShows(&s, "55", "50 + 10%");
}

test "statements in a row, solve and simplify" {
    var s: eval.Session = .{ .gpa = std.testing.allocator };
    defer s.deinit();
    try runShows(&s, "10", "x = 5; x * 2");
    try runShows(&s, "9", "f(x) = x^2; f(3)");
    try runShows(&s, "6", "a = 2; b = 3; a * b");
    var t: eval.Session = .{ .gpa = std.testing.allocator };
    defer t.deinit();
    try runShows(&t, "-2; 2", "solve(x^2 = 4, x)");
    try runShows(&t, "-2; 2", "solve(x^2 - 4)");
    try runShows(&t, "-2; 2", "solve(x² = 4, x)");
    try runShows(&t, "2", "solve(2x = 4, x)");
    try runShows(&t, "5x", "simplify(2x + 3x)");
    // The minus sign the calculator prints is also a minus in an exponent.
    try runShows(&t, "0.0015", "1.5e\u{2212}3");
}

test "which entries can be drawn as graphs" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var s: eval.Session = .{ .gpa = std.testing.allocator };
    defer s.deinit();
    const m: eval.Mode = .{};
    try std.testing.expectEqualStrings("sin(x)", eval.graphable(a, &s, "sin(x)", m).?);
    try std.testing.expectEqualStrings("2x+1", eval.graphable(a, &s, "y = 2x+1", m).?);
    try std.testing.expect(eval.graphable(a, &s, "2+2", m) == null);
    try std.testing.expect(eval.graphable(a, &s, "x^2 = 4", m) == null);
    try std.testing.expect(eval.graphable(a, &s, "a*x", m) == null);
    var p: eval.Problem = .{};
    _ = try eval.run(a, &s, "f(x) = x^3", m, &p);
    try std.testing.expectEqualStrings("f", eval.graphable(a, &s, "f", m).?);
    try std.testing.expect(eval.graphable(a, &s, "g", m) == null);
}

test "algebra from the entry" {
    var s: eval.Session = .{ .gpa = std.testing.allocator };
    defer s.deinit();
    try runShows(&s, "x³ + 3x² + 3x + 1", "expand((x+1)^3)");
    try runShows(&s, "(x − 1)(x + 1)", "factor(x^2-1)");
    try runShows(&s, "x + 1", "simplify((x^2-1)/(x-1))");
    try runShows(&s, "5", "expand(2+3)");
    try runShows(&s, "-1.414213562373; 1.414213562373", "solve(x^2 = 2)");
    try runShows(&s, "4", "2x + 3 = 11");
}

test "more of Qalculate's functions" {
    var s: eval.Session = .{ .gpa = std.testing.allocator };
    defer s.deinit();
    try runShows(&s, "1", "if(2 > 1, 1, 0)");
    try runShows(&s, "0", "if(1 > 2, 1, 0)");
    try runShows(&s, "1", "xor(1, 0)");
    try runShows(&s, "0", "xor(1, 1)");
    try runShows(&s, "1.2", "parallel(2, 3)");
    try runShows(&s, "105", "multifactorial(7, 2)");
    try runShows(&s, "20", "shift(5, 2)");
    try runShows(&s, "[1, 2, 3, 4, 6, 12]", "divisors(12)");
    try runShows(&s, "[2, 3, 5, 7, 11]", "primes(12)");
    try runShows(&s, "46", "week(2026-11-14)");
    try runShows(&s, "318", "yearday(2026-11-14)");
}

test "polar and parametric curves are graphable" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var s: eval.Session = .{ .gpa = std.testing.allocator };
    defer s.deinit();
    const m: eval.Mode = .{};
    try std.testing.expectEqualStrings("r = 1 + cos(t)", eval.graphable(a, &s, "r = 1 + cos(t)", m).?);
    try std.testing.expectEqualStrings("(cos(t), sin(t))", eval.graphable(a, &s, "(cos(t), sin(t))", m).?);
    try std.testing.expect(eval.graphable(a, &s, "r = 5", m) == null);
    try std.testing.expect(eval.graphable(a, &s, "(1, 2)", m) == null);
    try std.testing.expect(eval.graphable(a, &s, "(cos(q), sin(q))", m) == null);
}

test "eigenvalues, eigenvectors and factorizations" {
    var s: eval.Session = .{ .gpa = std.testing.allocator };
    defer s.deinit();
    try runShows(&s, "[1, -4, 3]", "charpoly([2,1;1,2])");
    try runShows(&s, "[1; 3]", "eigenvalues([2,1;1,2])");
    try runShows(&s, "[-1, 1; 1, 1]", "eigenvectors([2,1;1,2])");
    try runShows(&s, "[-2; 1]", "nullspace([1,2;2,4])");
    try runShows(&s, "[1, 0; 1.5, 1]", "luL([4,3;6,3])");
    try runShows(&s, "[4, 3; 0, -1.5]", "luU([4,3;6,3])");
    try runShows(&s, "[2, 0; 1, 2]", "cholesky([4,2;2,5])");
}

test "regressions and tests from the entry" {
    var s: eval.Session = .{ .gpa = std.testing.allocator };
    defer s.deinit();
    try runShows(&s, "[1.95, 0.21, 0.998241100494]", "linreg([1,2,3,4,5],[2.2,4.1,5.9,8.2,9.9])");
    try runShows(&s, "[2.840953585413, 5, 0.03620590324]", "ttest([5.1,4.9,5.6,5.8,6,5.5], 5)");
    try runShows(&s, "[2, 2, 0.367879441171]", "chisqtest([20,30,50],[25,25,50])");
    try runShows(&s, "[27, 2, 6, 0.001]", "anova([4,5,6],[7,8,9],[10,11,12])");
}

test "indefinite integrals from the entry" {
    var s: eval.Session = .{ .gpa = std.testing.allocator };
    defer s.deinit();
    try runShows(&s, "x³/3 + C", "integral(x^2, x)");
    try runShows(&s, "x³ + x² + x + C", "integrate(3x^2 + 2x + 1)");
    // Degrees is the mode here: calculus in letters says what it assumes.
    try runShows(&s, "−cos(2x)/2 + C   (angles in radians)", "integral(sin(2x), x)");
    try runShows(&s, "9", "integral(x^2, x, 0, 3)");
}

test "a space after the divisor ends it" {
    var s: eval.Session = .{ .gpa = std.testing.allocator };
    defer s.deinit();
    try runShows(&s, "π/2 ~ 1.570796326795", "1/2 pi");
    try runShows(&s, "1/(2π) ~ 0.159154943092", "1/2π");
    try runShows(&s, "5π ~ 15.707963267949", "10/2 pi");
    try runShows(&s, "5/π ~ 1.591549430919", "10 / 2 pi");
}

test "floor of a high-precision result that stands for a whole number" {
    var s: eval.Session = .{ .gpa = std.testing.allocator };
    defer s.deinit();
    try runShows(&s, "3", "floor(ln(e^3))");
    try runShows(&s, "100", "floor(e^(ln(100)))");
    try runShows(&s, "3", "ceil(ln(e^3))");
    try runShows(&s, "2", "floor(ln(e^3) - 10^-30)");
    try runShows(&s, "-3", "floor(-ln(e^3))");
}

test "diff of one's own function keeps the arguments apart" {
    var s: eval.Session = .{ .gpa = std.testing.allocator };
    defer s.deinit();
    try runShows(&s, "f", "f(x, y) = x - y");
    try runShows(&s, "-1", "diff(f(y, x), x)");
}

test "interest with payments at the start of the period" {
    var s: eval.Session = .{ .gpa = std.testing.allocator };
    defer s.deinit();
    try runShows(&s, "0", "ipmt(0.01, 1, 12, 1000, 0, 1)");
    try runShows(&s, "true", "abs(ipmt(0.01, 2, 12, 1000, 0, 1) + 9.1203) < 0.001");
    try runShows(&s, "true", "abs(ppmt(0.01, 1, 12, 1000, 0, 1) - pmt(0.01, 12, 1000, 0, 1)) < 10^-9");
}

test "entries that used to abort the calculator" {
    var gpa_session: eval.Session = .{ .gpa = std.testing.allocator };
    defer gpa_session.deinit();
    // Each may answer or refuse; none may crash.
    for ([_][]const u8{
        "powmod(2, 2^70, 7)",
        "powmod(2, -2^127, 7)",
        "randbetween(1, 10^30)",
        "gcd(-2^127, 1)",
        "lcm(-2^127, 3)",
        "sum(k, k, -9000000000000000000, 9000000000000000000)",
        "sum(k, k, 9223372036854775806, 9223372036854775807)",
        "expand(x^5000000000)",
        "x^5000000000 = 1",
        "sqrt(8999999999993)*sqrt(8999999999981)",
        "sin(pi*9223372036854775807/12)",
        "pi^(-9223372036854775808)",
        "(1 m)^200",
        "(1 m)^64 * (1 m)^64",
        "(1 N)^2000000000",
        "2026-01-01 + 1000000000000000000 yr",
        "2026-01-01 + 100000000000 yr",
        "addmonths(2026-01-01, 9223372036854775807)",
        "addyears(2026-01-01, 9223372036854775807)",
        "adddays(2026-01-01, 9223372036854775807)",
        "today + 9000000000000000000 d",
        "percentile([1,2,3], [50])",
        "norm([1,2],[3])",
        "zscore([1,2,3],[1])",
        "trimmean([1,2,3],[10])",
    }) |text| {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        for ([_]eval.Angle{ .degrees, .radians }) |angle| {
            var p: eval.Problem = .{};
            _ = eval.run(arena.allocator(), &gpa_session, text, .{ .angle = angle }, &p) catch continue;
        }
    }
}

test "Show Work on entries that used to abort it" {
    var s: eval.Session = .{ .gpa = std.testing.allocator };
    defer s.deinit();
    for ([_][]const u8{
        "1/2 + sin(1)",
        "1/3 * ln(2)",
        "1/3 - sqrt(2)",
        "(1/3) / ln(2)",
        "factor(x^10+x^11)",
        "factor(x^12 + x^23)",
        "factor(x^2 + 5000000000x + 1)",
        "factor(4000000000x^2 + 5x + 4000000000)",
        "4000000000x^2 + 8000000000x + 4000000000 = 0",
    }) |text| {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        _ = stepsmod.explain(.{ .a = arena.allocator(), .session = &s, .mode = .{} }, text) catch continue;
    }
}

test "the equation solver neither invents nor drops roots" {
    var s: eval.Session = .{ .gpa = std.testing.allocator };
    defer s.deinit();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Case = struct { text: []const u8, has: []const f64, count: usize, more: bool };
    for ([_]Case{
        .{ .text = "sin(x) = 0", .has = &.{ 0, std.math.pi, -std.math.pi, 3 * std.math.pi }, .count = 20, .more = true },
        .{ .text = "x*sin(x) = 0", .has = &.{ 0, std.math.pi }, .count = 20, .more = true },
        .{ .text = "sqrt(x) = x/50", .has = &.{ 0, 2500 }, .count = 2, .more = false },
        .{ .text = "ln(x) = x/100", .has = &.{ 1.0101527198538754, 647.2775 }, .count = 2, .more = false },
        .{ .text = "(x - pi)^2 + 1 - cos(0) = 0", .has = &.{std.math.pi}, .count = 1, .more = false },
        .{ .text = "sqrt(x) = 0", .has = &.{0}, .count = 1, .more = false },
    }) |case| {
        var p: eval.Problem = .{};
        const o = try eval.run(a, &s, case.text, .{ .angle = .radians }, &p);
        errdefer std.debug.print("for {s}\n", .{case.text});
        try std.testing.expectEqual(case.count, o.solved.roots.len);
        try std.testing.expectEqual(case.more, o.solved.more);
        for (case.has) |want| {
            for (o.solved.roots) |r| {
                if (@abs(r.toFloat() - want) < 1e-3) break;
            } else {
                std.debug.print("{d} is missing\n", .{want});
                return error.RootMissing;
            }
        }
    }
    // None of these has a solution, though far out the value is 0 to an f64.
    for ([_][]const u8{ "exp(x) = 0", "exp(-x^2) = 0", "exp(x)*(2 + sin(x)) = 0", "tanh(x) = 1" }) |text| {
        errdefer std.debug.print("for {s}\n", .{text});
        var p: eval.Problem = .{};
        try std.testing.expectError(error.NoSolution, eval.run(a, &s, text, .{ .angle = .radians }, &p));
    }
}

test "using a constant allocates nothing that outlives the caller" {
    // π and ln 2 are cached; a copy must come from the caller's allocator, or
    // every use leaves memory behind. The testing allocator would not see it,
    // so count what the caller is given.
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const p = try bigreal.pi(a, 0);
    const l = try bigreal.ln2(a);
    try std.testing.expect(p.m.allocator.ptr == a.ptr);
    try std.testing.expect(l.m.allocator.ptr == a.ptr);
    const negated = try bigreal.neg(a, p);
    try std.testing.expect(negated.m.allocator.ptr == a.ptr);
}

test "dsolve uses every condition it is given, or refuses" {
    var s: eval.Session = .{ .gpa = std.testing.allocator };
    defer s.deinit();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for ([_][]const u8{
        "dsolve(y'' + y = 0, y(0) = 1, y'(1) = 0)", "dsolve(y' = 2y, y'(0) = 4)",     "dsolve(y' = 2y, z(0) = 5)",
        "dsolve(y' = 2y, y(0) = 1, y(0) = 2)",      "dsolve(y'' + y = 0, y'(0) = 1)", "dsolve(y'' + y = 0, y(0) = 1)",
    }) |text| {
        errdefer std.debug.print("for {s}\n", .{text});
        var p: eval.Problem = .{};
        if (eval.run(arena.allocator(), &s, text, .{}, &p)) |_| return error.Accepted else |_| {}
    }
    try runShows(&s, "y = 5·e^(2x)", "dsolve(y' = 2y, y(0) = 5)");
}

test "cumulative Poisson for large arguments" {
    var s: eval.Session = .{ .gpa = std.testing.allocator };
    defer s.deinit();
    // mpmath: 0.5002659615...
    try runShows(&s, "true", "abs(poisson(1000000, 1000000, 1) - 0.5002659615) < 10^-7");
    try runShows(&s, "true", "abs(chisqdist(1000000, 1000000, 1) - 0.5001880631) < 10^-6");
}

test "calculus in degrees says it is in radians" {
    var s: eval.Session = .{ .gpa = std.testing.allocator };
    defer s.deinit();
    try runShows(&s, "−cos(x) + C   (angles in radians)", "integral(sin(x), x)");
    try runShows(&s, "x³/3 + C", "integral(x^2, x)");
    try std.testing.expect(eval.mentionsAngles("taylor(atan(x), x)"));
    try std.testing.expect(!eval.mentionsAngles("sinh(x) + cosh(x) + tanh(x)"));
}

test "comparisons of non-exact numbers keep their full precision" {
    var s: eval.Session = .{ .gpa = std.testing.allocator };
    defer s.deinit();
    try runShows(&s, "true", "pi*1e13 < pi*1e13+1");
    try runShows(&s, "true", "pi*1e13 > pi*1e13-1");
    try runShows(&s, "false", "pi*1e13 = pi*1e13+1");
    try runShows(&s, "true", "sqrt(2)*1e14 < sqrt(2)*1e14+1");
    try runShows(&s, "true", "exp(1000) > 1");
    try runShows(&s, "true", "10^50000 > 0");
    try runShows(&s, "false", "10^50000 < 1");
    try runShows(&s, "true", "sqrt(2)^2 = 2");
    try runShows(&s, "true", "sin(1)^2 + cos(1)^2 = 1");
}

test "the complex fallback follows the angle mode" {
    var s: eval.Session = .{ .gpa = std.testing.allocator };
    defer s.deinit();
    // Degrees is the program's default.
    try runShows(&s, "90 − 75.456129290217i", "asin(2)");
    try runShows(&s, "75.456129290217i", "acos(2)");
    try runShows(&s, "90 + 31.472923730945i", "atan(2i)");
    try runShows(&s, "180", "arg(-1)");
    try runShows(&s, "45", "arg(1+i)");
    try runShows(&s, "30", "asin(0.5)");
    // tan has no value at 90 degrees: an error, not tan of 90 radians.
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var p: eval.Problem = .{};
    try std.testing.expectError(error.Domain, eval.run(arena.allocator(), &s, "tan(90)", .{}, &p));
    try std.testing.expectError(error.Domain, eval.run(arena.allocator(), &s, "tan(450)", .{}, &p));
}

fn radiansShow(want: []const u8, text: []const u8) !void {
    var s: eval.Session = .{ .gpa = std.testing.allocator };
    defer s.deinit();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var p: eval.Problem = .{};
    const o = try eval.run(arena.allocator(), &s, text, .{ .angle = .radians }, &p);
    try std.testing.expectEqualStrings(want, try show(arena.allocator(), o));
}

test "sin and cos of huge arguments are right or refused" {
    // True values from mpmath at 400 digits.
    try radiansShow("-0.148099131372", "sin(1e70)");
    try radiansShow("-0.056589924428", "sin(1e80)");
    try radiansShow("-0.998397506233", "cos(1e80)");
    try radiansShow("-0.372376123661", "sin(1e100)");
    try radiansShow("0.127816077931", "sin(2^400)");
    try radiansShow("0.830389765219", "sin(1e60)");
    // 1e300 does not fit the digits held: an error, never a wrong number.
    var s: eval.Session = .{ .gpa = std.testing.allocator };
    defer s.deinit();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var p: eval.Problem = .{};
    try std.testing.expectError(error.TooLarge, eval.run(arena.allocator(), &s, "tan(1e300)", .{ .angle = .radians }, &p));
}

test "isprime of numbers above 2^63" {
    var s: eval.Session = .{ .gpa = std.testing.allocator };
    defer s.deinit();
    try runShows(&s, "1", "isprime(2^89-1)");
    try runShows(&s, "1", "isprime(10^30+57)");
    try runShows(&s, "1", "isprime(10^20+39)");
    try runShows(&s, "1", "isprime(18446744073709551557)");
    try runShows(&s, "1", "isprime(2^127-1)");
    try runShows(&s, "1", "isprime(9223372036854775783)");
    try runShows(&s, "0", "isprime(10^30+1)");
    try runShows(&s, "0", "isprime((2^89-1)*(2^61-1))");
    try runShows(&s, "0", "isprime(18446744073709551615)");
    try runShows(&s, "0", "isprime(4)");
    try runShows(&s, "0", "isprime(2.5)");
    try runShows(&s, "0", "isprime(-7)");
}

fn expectNear(text: []const u8, want: f64, rel: f64) !void {
    var s: eval.Session = .{ .gpa = std.testing.allocator };
    defer s.deinit();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var p: eval.Problem = .{};
    const o = try eval.run(arena.allocator(), &s, text, .{}, &p);
    const got = switch (o) {
        .value => |v| v.toFloat(),
        else => return error.TestUnexpectedResult,
    };
    if (@abs(got - want) > rel * @abs(want)) {
        std.debug.print("{s}: got {d}, want {d}\n", .{ text, got, want });
        return error.TestExpectedApproxEq;
    }
}

test "normdistinv and probit keep their digits in the tails" {
    // scipy.stats.norm.ppf
    try expectNear("normdistinv(1e-10,0,1)", -6.361340902404056, 1e-12);
    try expectNear("normdistinv(1e-12,0,1)", -7.034483825301131, 1e-12);
    try expectNear("normdistinv(1e-15,0,1)", -7.941345326170998, 1e-12);
    try expectNear("normdistinv(1e-20,0,1)", -9.262340089798409, 1e-12);
    try expectNear("normdistinv(1e-50,0,1)", -14.933337534788487, 1e-12);
    try expectNear("probit(1e-100)", -21.273453560965322, 1e-12);
    try expectNear("probit(0.4)", -0.2533471031357997, 1e-12);
    try expectNear("probit(0.975)", 1.959963984540054, 1e-12);
    try expectNear("normdistinv(0.999999,0,1)", 4.753424308817087, 1e-12);
    try expectNear("normdistinv(0.001, 10, 2)", 10 - 2 * 3.090232306167813, 1e-12);
}

test "frac keeps the sign of its argument" {
    var s: eval.Session = .{ .gpa = std.testing.allocator };
    defer s.deinit();
    try runShows(&s, "-0.5", "frac(-2.5)");
    try runShows(&s, "-0.25", "frac(-0.25)");
    try runShows(&s, "-0.333333333333", "frac(-1/3)");
    try runShows(&s, "0.5", "frac(2.5)");
    try runShows(&s, "0", "frac(-3)");
}

test "numbers above 2^131072 can be shown" {
    var s: eval.Session = .{ .gpa = std.testing.allocator };
    defer s.deinit();
    try runShows(&s, "1×10^39456", "10^39456");
    try runShows(&s, "1×10^39457", "10^39457");
    try runShows(&s, "4.014132182036×10^39456", "2^131072");
    try runShows(&s, "2.806663360426×10^43429", "exp(1e5)");
    try runShows(&s, "-1×10^50000", "-(10^50000)");
    try runShows(&s, "1×10^50000", "abs(-10^50000)");
}

test "factor of a whole number gives its prime factors" {
    var s: eval.Session = .{ .gpa = std.testing.allocator };
    defer s.deinit();
    try runShows(&s, "2³ × 3² × 5", "factor(360)");
    try runShows(&s, "−1 × 2² × 3", "factor(-12)");
    try runShows(&s, "7 × 11 × 13", "factor(1001)");
    try runShows(&s, "97", "factor(97)");
    try runShows(&s, "1", "factor(1)");
    try runShows(&s, "(x − 1)(x + 1)", "factor(x^2-1)");
}

test "a function name with no brackets takes the next term" {
    var s: eval.Session = .{ .gpa = std.testing.allocator };
    defer s.deinit();
    try runShows(&s, "0.5", "sin 30");
    try runShows(&s, "0.5", "sin 30°");
    try runShows(&s, "0.5", "cos 60°");
    try runShows(&s, "0.5", "sin (30)");
    try runShows(&s, "3", "sqrt (4) + 1");
    try runShows(&s, "2", "max (1, 2)");
    try runShows(&s, "1", "ln e");
    try runShows(&s, "2", "ln e^2");
    try runShows(&s, "2", "sqrt 4");
    try runShows(&s, "5", "sqrt 16 + 1");
    try runShows(&s, "6", "sqrt 4 * 3");
    try runShows(&s, "-0.5", "cos 120");
    // Brackets still work, and a name that is not a function is still a variable.
    try runShows(&s, "2", "sqrt(4)");
    try runShows(&s, "6", "x = 3; 2 x");
}

test "comparisons and logic words are written as operators" {
    var s: eval.Session = .{ .gpa = std.testing.allocator };
    defer s.deinit();
    try runShows(&s, "x < 1 or x > 2", "x < 1 or x > 2");
    try runShows(&s, "not x", "not x");
    try runShows(&s, "a and b", "simplify(a and b)");
}
