// SPDX-License-Identifier: GPL-2.0-or-later
//! The command-line contract every DKDE program follows (DKDE-024):
//! `--help` and `--version` print to stdout and exit 0; an unknown option is
//! reported on stderr and exits 2; `--` ends option processing. Operands
//! (files, URIs) are never interpreted as options or shell text.
//!
//! This is its own module (no GTK) so that programs that do not link the UI
//! toolkit, such as the Polkit agent, can use it too.

const std = @import("std");
const build_options = @import("build_options");

pub const Info = struct {
    /// Program name as installed, e.g. "dkde-calc".
    name: []const u8,
    /// One line: what the program is.
    summary: []const u8,
    /// Text after the program name in the usage line, e.g. "[FILE...]". Empty if none.
    usage: []const u8 = "",
    /// Extra option lines for the help text, already formatted; may be empty.
    options: []const u8 = "",
    /// Flags the program parses itself (no value). Skipped here, not validated.
    accepted: []const []const u8 = &.{},
    /// Options that take the next argument as their value (`--page network`,
    /// `-t -1`), also accepted as `--opt=value`. The value is never checked here.
    value_options: []const []const u8 = &.{},
    /// Options after which the rest of the line belongs to the program
    /// (`dkde-term -e COMMAND ARGS...`); nothing further is examined.
    stop_at: []const []const u8 = &.{},
};

pub const Outcome = union(enum) {
    run,
    help,
    version,
    /// An option nobody accepts; the slice borrows from the argument.
    unknown: []const u8,
};

/// Option prefixes GLib and GTK strip before the program sees them
/// (`GApplication.run` handles them), so they are not unknown.
const toolkit_prefixes = [_][]const u8{ "--gapplication-", "--gtk-", "--gdk-", "--g-fatal-" };

/// Decides what the arguments ask for. `args` includes argv[0], which is skipped.
pub fn classify(args: []const [*:0]const u8, info: Info) Outcome {
    var i: usize = @min(1, args.len);
    while (i < args.len) : (i += 1) {
        const arg = std.mem.span(args[i]);
        if (std.mem.eql(u8, arg, "--")) return .run;
        if (arg.len < 2 or arg[0] != '-') continue; // an operand (or a lone "-")
        if (isNegativeNumber(arg)) continue; // `scroll -3`: a value, not an option
        if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) return .help;
        if (std.mem.eql(u8, arg, "-V") or std.mem.eql(u8, arg, "--version")) return .version;
        if (isAccepted(arg, info.stop_at)) return .run;
        if (isAccepted(arg, info.accepted)) continue;
        // The value is the next argument. `--page=net` is refused, not accepted and then ignored:
        // the programs' own parsers read only the separate form, as their help says.
        if (isExactly(arg, info.value_options)) {
            i += 1; // skip the separate value
            continue;
        }
        if (startsWithAny(arg, &toolkit_prefixes)) continue;
        return .{ .unknown = arg };
    }
    return .run;
}

/// "-3", "-0.5", "-.5": a number with a minus sign, which no program here has as an option.
fn isNegativeNumber(arg: []const u8) bool {
    if (arg.len < 2 or arg[0] != '-') return false;
    var digits: usize = 0;
    var dots: usize = 0;
    for (arg[1..]) |c| switch (c) {
        '0'...'9' => digits += 1,
        '.' => dots += 1,
        else => return false,
    };
    return digits > 0 and dots <= 1;
}

fn startsWithAny(s: []const u8, prefixes: []const []const u8) bool {
    for (prefixes) |p| if (std.mem.startsWith(u8, s, p)) return true;
    return false;
}

/// `--name` or `--name=value` for any `name` in `accepted` (which lists the full option).
/// What follows the program name, minus the `--` that ends the options: everything after the
/// first `--` is an operand even if it starts with a dash (`dkde-edit -- -notes.txt`). With no
/// `--` the arguments are returned as they are, options included, for the caller to filter.
pub fn operands(args: []const [*:0]const u8) []const [*:0]const u8 {
    const rest = if (args.len > 0) args[1..] else args;
    for (rest, 0..) |a, i| if (std.mem.eql(u8, std.mem.span(a), "--")) return rest[i + 1 ..];
    return rest;
}

/// True when `args` (as given to `operands`) has a `--`, so dash-named operands are real files.
pub fn hasTerminator(args: []const [*:0]const u8) bool {
    for (if (args.len > 0) args[1..] else args) |a| if (std.mem.eql(u8, std.mem.span(a), "--")) return true;
    return false;
}

fn isExactly(arg: []const u8, names: []const []const u8) bool {
    for (names) |n| if (std.mem.eql(u8, arg, n)) return true;
    return false;
}

fn isAccepted(arg: []const u8, accepted: []const []const u8) bool {
    for (accepted) |a| {
        if (std.mem.eql(u8, arg, a)) return true;
        if (std.mem.startsWith(u8, arg, a) and arg.len > a.len and arg[a.len] == '=') return true;
    }
    return false;
}

/// The version of the whole desktop, for programs that report it (a terminal's XTVERSION answer).
pub const version = build_options.version;

pub fn versionLine(buf: []u8, info: Info) []const u8 {
    return std.fmt.bufPrint(buf, "{s} {s}\n", .{ info.name, build_options.version }) catch buf[0..0];
}

fn helpText(w: *std.Io.Writer, info: Info) std.Io.Writer.Error!void {
    try w.print("{s} - {s}\n\nUsage: {s}{s}{s}\n", .{ info.name, info.summary, info.name, if (info.usage.len != 0) " " else "", info.usage });
    if (info.options.len != 0) try w.print("\n{s}\n", .{info.options});
    try w.print("\n  -h, --help     show this help and exit\n  -V, --version  show the version and exit\n", .{});
}

fn writeAll(fd: c_int, bytes: []const u8) void {
    var rest = bytes;
    while (rest.len > 0) {
        const n = std.c.write(fd, rest.ptr, rest.len);
        if (n <= 0) return;
        rest = rest[@intCast(n)..];
    }
}

extern fn geteuid() c_uint;
extern fn getenv(name: [*:0]const u8) ?[*:0]const u8;
extern fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;

/// `sudo dkde-tasks`: sudo drops the variables that say where the desktop is, so the program
/// ran as root could not open a window ("Authorization required, but no authorization protocol
/// specified"). When we are root through sudo, point at the invoking user's display again:
/// their runtime folder (Wayland), their Xauthority file (X11) and their Wayland socket.
fn sudoDisplay() void {
    if (geteuid() != 0) return;
    const uid_text = getenv("SUDO_UID") orelse return;
    const uid = std.mem.span(uid_text);
    var run_buf: [64:0]u8 = undefined;
    const run_dir = std.fmt.bufPrintSentinel(&run_buf, "/run/user/{s}", .{uid}, 0) catch return;
    if (getenv("XDG_RUNTIME_DIR") == null) _ = setenv("XDG_RUNTIME_DIR", run_dir.ptr, 0);
    if (getenv("DISPLAY") != null) {
        if (getenv("XAUTHORITY") != null) return;
        // The user's own authority file, in their home (from sudo's SUDO_USER).
        const user = getenv("SUDO_USER") orelse return;
        const pw = getpwnam(user) orelse return;
        var xa_buf: [512:0]u8 = undefined;
        const path = std.fmt.bufPrintSentinel(&xa_buf, "{s}/.Xauthority", .{std.mem.span(pw.dir.?)}, 0) catch return;
        if (access(path.ptr, 4) == 0) _ = setenv("XAUTHORITY", path.ptr, 0);
        return;
    }
    if (getenv("WAYLAND_DISPLAY") != null) return;
    // Wayland: the first socket in the user's runtime folder.
    var n: usize = 0;
    while (n < 4) : (n += 1) {
        var sock_buf: [96:0]u8 = undefined;
        const sock = std.fmt.bufPrintSentinel(&sock_buf, "{s}/wayland-{d}", .{ run_dir, n }, 0) catch return;
        if (access(sock.ptr, 0) == 0) {
            var name_buf: [16:0]u8 = undefined;
            const name = std.fmt.bufPrintSentinel(&name_buf, "wayland-{d}", .{n}, 0) catch return;
            _ = setenv("WAYLAND_DISPLAY", name.ptr, 0);
            return;
        }
    }
}

extern fn access(path: [*:0]const u8, mode: c_int) c_int;
extern fn mkdir(path: [*:0]const u8, mode: c_uint) c_int;
extern fn fork() c_int;
extern fn waitpid(pid: c_int, status: ?*c_int, options: c_int) c_int;
extern fn execvp(file: [*:0]const u8, argv: [*]const ?[*:0]const u8) c_int;
extern fn _exit(status: c_int) noreturn;

/// Runs glib-compile-schemas, with the paths as arguments of their own.
fn compileSchemas(target: [:0]const u8, source: []const u8) void {
    var target_arg: [700:0]u8 = undefined;
    var source_arg: [600:0]u8 = undefined;
    const to = std.fmt.bufPrintSentinel(&target_arg, "--targetdir={s}", .{target}, 0) catch return;
    const from = std.fmt.bufPrintSentinel(&source_arg, "{s}", .{source}, 0) catch return;
    const argv = [_]?[*:0]const u8{ "glib-compile-schemas", to.ptr, from.ptr, null };
    const child = fork();
    if (child == 0) {
        _ = execvp("glib-compile-schemas", &argv);
        _exit(127);
    }
    if (child > 0) _ = waitpid(child, null, 0);
}

/// GTK's file dialogs read GSettings, and GLib aborts the whole program ("No GSettings schemas are
/// installed on the system") when `gschemas.compiled` is missing: an image that ships the schema
/// files but never ran `glib-compile-schemas` loses the user's unsaved text at File > Save As.
/// When no compiled schemas exist anywhere, compile the system's into the user's cache once and use those.
fn ensureSchemas() void {
    if (getenv("GSETTINGS_SCHEMA_DIR") != null) return;
    const data_dirs = if (getenv("XDG_DATA_DIRS")) |d| std.mem.span(d) else "/usr/local/share:/usr/share";
    var source_dir: ?[]const u8 = null;
    var src_buf: [512:0]u8 = undefined;
    var dirs = std.mem.splitScalar(u8, data_dirs, ':');
    while (dirs.next()) |d| {
        if (d.len == 0) continue;
        const compiled = std.fmt.bufPrintSentinel(&src_buf, "{s}/glib-2.0/schemas/gschemas.compiled", .{d}, 0) catch continue;
        if (access(compiled.ptr, 0) == 0) return; // schemas are fine
    }
    dirs = std.mem.splitScalar(u8, data_dirs, ':');
    var found_buf: [512]u8 = undefined;
    while (dirs.next()) |d| {
        if (d.len == 0) continue;
        const xml = std.fmt.bufPrintSentinel(&src_buf, "{s}/glib-2.0/schemas/gschema.dtd", .{d}, 0) catch continue;
        if (access(xml.ptr, 0) == 0) {
            source_dir = std.fmt.bufPrint(&found_buf, "{s}/glib-2.0/schemas", .{d}) catch null;
            break;
        }
    }
    const src = source_dir orelse return;
    // As root (a program run with sudo may keep the user's HOME), the schemas
    // are never read from, or written into, a folder somebody else controls.
    const cache = if (geteuid() == 0) "/var/cache" else if (getenv("XDG_CACHE_HOME")) |c| std.mem.span(c) else blk: {
        const home = getenv("HOME") orelse return;
        var hb: [512]u8 = undefined;
        const text = std.fmt.bufPrint(&hb, "{s}/.cache", .{std.mem.span(home)}) catch return;
        break :blk text;
    };
    var target_buf: [640:0]u8 = undefined;
    const target = std.fmt.bufPrintSentinel(&target_buf, "{s}/dkde/schemas", .{cache}, 0) catch return;
    var done_buf: [680:0]u8 = undefined;
    const done = std.fmt.bufPrintSentinel(&done_buf, "{s}/gschemas.compiled", .{target}, 0) catch return;
    if (access(done.ptr, 0) != 0) {
        var parent_buf: [660:0]u8 = undefined;
        const parent = std.fmt.bufPrintSentinel(&parent_buf, "{s}/dkde", .{cache}, 0) catch return;
        _ = mkdir(parent.ptr, 0o755);
        _ = mkdir(target.ptr, 0o755);
        compileSchemas(target, src);
        if (access(done.ptr, 0) != 0) return;
    }
    _ = setenv("GSETTINGS_SCHEMA_DIR", target.ptr, 0);
}
const Passwd = extern struct { name: ?[*:0]const u8, passwd: ?[*:0]const u8, uid: c_uint, gid: c_uint, gecos: ?[*:0]const u8, dir: ?[*:0]const u8, shell: ?[*:0]const u8 };
extern fn getpwnam(name: [*:0]const u8) ?*const Passwd;

/// The most bytes `--help` prints.
pub const help_limit = 16 * 1024;

/// Call first in `main`, before any toolkit or configuration is touched.
/// Returns only when the program should go on to run.
pub fn handle(args: std.process.Args, info: Info) void {
    const argv = args.vector;
    switch (classify(argv, info)) {
        .run => {
            // Starts the program's logging (and its log file, when Settings > For developers asks
            // for one). The `startup` scope is written to a log file at any level.
            std.log.scoped(.startup).info("{s} {s} starting", .{ info.name, build_options.version });
            sudoDisplay();
            ensureSchemas();
            return;
        },
        .help => {
            // Room for a full reference (options, examples, exit status): at 2 KiB a longer text was cut off
            // in silence. tests/doc-coverage.py fails a program whose help does not fit.
            var buf: [help_limit]u8 = undefined;
            var w: std.Io.Writer = .fixed(&buf);
            helpText(&w, info) catch {
                writeAll(1, w.buffered());
                writeAll(2, "\n[help text cut off: it is longer than the program's help buffer]\n");
                std.process.exit(0);
            };
            writeAll(1, w.buffered());
            std.process.exit(0);
        },
        .version => {
            var buf: [128]u8 = undefined;
            writeAll(1, versionLine(&buf, info));
            std.process.exit(0);
        },
        .unknown => |arg| {
            var buf: [512]u8 = undefined;
            const msg = std.fmt.bufPrint(&buf, "{s}: unknown option '{s}'\nTry '{s} --help'.\n", .{ info.name, arg, info.name }) catch "unknown option\n";
            writeAll(2, msg);
            std.process.exit(2);
        },
    }
}

test "classify: operands and no arguments run" {
    const info: Info = .{ .name = "x", .summary = "" };
    try std.testing.expectEqual(Outcome.run, classify(&.{"x"}, info));
    try std.testing.expectEqual(Outcome.run, classify(&.{ "x", "file.txt", "-", "dir/" }, info));
    try std.testing.expectEqual(Outcome.run, classify(&.{}, info));
}

test "classify: help, version and unknown options" {
    const info: Info = .{ .name = "x", .summary = "", .accepted = &.{"--check"} };
    try std.testing.expectEqual(Outcome.help, classify(&.{ "x", "--help" }, info));
    try std.testing.expectEqual(Outcome.help, classify(&.{ "x", "a", "-h" }, info));
    try std.testing.expectEqual(Outcome.version, classify(&.{ "x", "--version" }, info));
    try std.testing.expectEqual(Outcome.version, classify(&.{ "x", "-V" }, info));
    try std.testing.expectEqualStrings("--bogus", classify(&.{ "x", "--bogus" }, info).unknown);
    try std.testing.expectEqualStrings("-z", classify(&.{ "x", "-z" }, info).unknown);
}

test "classify: accepted options, toolkit options and the -- terminator" {
    const info: Info = .{ .name = "x", .summary = "", .accepted = &.{ "--check", "--out" } };
    try std.testing.expectEqual(Outcome.run, classify(&.{ "x", "--check" }, info));
    try std.testing.expectEqual(Outcome.run, classify(&.{ "x", "--out=/tmp/a" }, info));
    try std.testing.expectEqual(Outcome.run, classify(&.{ "x", "--gapplication-service" }, info));
    // Everything after "--" is an operand, even if it looks like an option.
    try std.testing.expectEqual(Outcome.run, classify(&.{ "x", "--", "--help", "--weird" }, info));
    try std.testing.expectEqualStrings("--checkx", classify(&.{ "x", "--checkx" }, info).unknown);
}

test "classify: value options and stop_at" {
    const info: Info = .{ .name = "x", .summary = "", .value_options = &.{ "-t", "--page" }, .stop_at = &.{"-e"} };
    try std.testing.expectEqual(Outcome.run, classify(&.{ "x", "-t", "-1" }, info));
    try std.testing.expectEqual(Outcome.run, classify(&.{ "x", "-e", "ls", "-la", "--help" }, info));
    // The value is skipped, but a bad option after it is still caught.
    try std.testing.expectEqualStrings("--bad", classify(&.{ "x", "--page", "net", "--bad" }, info).unknown);
}

test "help text names the program and the standard options" {
    var buf: [1024]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try helpText(&w, .{ .name = "dkde-calc", .summary = "Calculator", .usage = "[EXPRESSION]" });
    const text = w.buffered();
    try std.testing.expect(std.mem.indexOf(u8, text, "Usage: dkde-calc [EXPRESSION]") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "--version") != null);
}

test "a negative number is an operand, not an unknown option" {
    const info: Info = .{ .name = "t", .summary = "" };
    const scroll = [_][*:0]const u8{ "t", "scroll", "-3" };
    try std.testing.expect(classify(&scroll, info) == .run);
    const decimal = [_][*:0]const u8{ "t", "-0.5" };
    try std.testing.expect(classify(&decimal, info) == .run);
    // Not numbers: still options.
    for ([_][*:0]const u8{ "-3x", "-1.2.3", "-.", "--3" }) |bad| {
        const argv = [_][*:0]const u8{ "t", bad };
        try std.testing.expect(classify(&argv, info) == .unknown);
    }
}

test "a value option takes its value as the next argument; --opt=value is refused" {
    const info: Info = .{ .name = "t", .summary = "", .value_options = &.{"--page"} };
    try std.testing.expect(classify(&.{ "t", "--page", "net" }, info) == .run);
    try std.testing.expectEqualStrings("--page=net", classify(&.{ "t", "--page=net" }, info).unknown);
    // The value is skipped, so a value that looks like an option is not judged.
    try std.testing.expect(classify(&.{ "t", "--page", "--odd" }, info) == .run);
}

test "operands: after -- everything is an operand" {
    const plain = operands(&.{ "x", "a", "-b" });
    try std.testing.expectEqual(@as(usize, 2), plain.len);
    const ended = operands(&.{ "x", "--", "-b", "--" });
    try std.testing.expectEqual(@as(usize, 2), ended.len);
    try std.testing.expectEqualStrings("-b", std.mem.span(ended[0]));
    try std.testing.expect(hasTerminator(&.{ "x", "a", "--" }));
    try std.testing.expect(!hasTerminator(&.{ "x", "a" }));
    try std.testing.expectEqual(@as(usize, 0), operands(&.{}).len);
}
