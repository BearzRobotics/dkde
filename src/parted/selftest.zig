// SPDX-License-Identifier: GPL-2.0-or-later
//! `dkde-parted --selftest IMAGE`: runs the commands the tool generates against
//! a scratch image file, one filesystem at a time, and says what worked. It
//! needs administrator rights (loop devices), so run it as root on a machine
//! where that is safe. It never touches a disk, only the image file it
//! creates (and deletes): a path that already exists is refused.

const std = @import("std");
const common = @import("common");
const model = @import("model.zig");
const fs = @import("fs.zig");
const ops = @import("ops.zig");

extern fn system(command: [*:0]const u8) c_int;
extern fn popen(command: [*:0]const u8, mode: [*:0]const u8) ?*anyopaque;
extern fn pclose(stream: *anyopaque) c_int;
extern fn fread(ptr: [*]u8, size: usize, n: usize, stream: *anyopaque) usize;
extern fn getuid() c_uint;
extern fn write(fd: c_int, buf: [*]const u8, count: usize) isize;

fn say(comptime fmt: []const u8, args: anytype) void {
    var buf: [1024]u8 = undefined;
    const text = std.fmt.bufPrint(&buf, fmt, args) catch return;
    _ = write(1, text.ptr, text.len);
}

fn shell(a: std.mem.Allocator, command: []const u8) bool {
    const z = a.dupeSentinel(u8, command, 0) catch return false;
    defer a.free(z);
    return system(z.ptr) == 0;
}

/// stdout of `command`.
fn capture(a: std.mem.Allocator, command: []const u8) ![]u8 {
    const z = try a.dupeSentinel(u8, command, 0);
    defer a.free(z);
    const f = popen(z.ptr, "r") orelse return error.PopenFailed;
    defer _ = pclose(f);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var buf: [4096]u8 = undefined;
    while (true) {
        const n = fread(&buf, 1, buf.len, f);
        if (n == 0) break;
        try out.appendSlice(a, buf[0..n]);
    }
    return out.toOwnedSlice(a);
}

/// Creates `path` as a new empty file, readable by its owner only. False when
/// anything is already there (a file, a device or a link, even a broken one),
/// so the self-test can never overwrite or remove what it did not make.
fn claimImage(path: []const u8) bool {
    var buf: [4096]u8 = undefined;
    const z = std.fmt.bufPrintSentinel(&buf, "{s}", .{path}, 0) catch return false;
    const fd = std.c.open(z.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .NOFOLLOW = true, .CLOEXEC = true }, @as(c_uint, 0o600));
    if (fd < 0) return false;
    _ = std.c.close(fd);
    return true;
}

fn runCmd(a: std.mem.Allocator, cmd: ops.Cmd) bool {
    var line: std.ArrayList(u8) = .empty;
    defer line.deinit(a);
    for (cmd.argv, 0..) |w, i| {
        if (i > 0) line.append(a, ' ') catch return false;
        line.appendSlice(a, fs.quote(a, w) catch return false) catch return false;
    }
    line.appendSlice(a, " >/dev/null 2>&1") catch return false;
    return shell(a, line.items);
}

fn readDisk(a: std.mem.Allocator, image: []const u8) !model.Disk {
    const cmd = try std.fmt.allocPrint(a, "parted -m -s {s} unit B print 2>/dev/null", .{try fs.quote(a, image)});
    const out = try capture(a, cmd);
    return model.parsePartedMachine(a, image, out, 0);
}

fn step(name: []const u8, ok: bool, failures: *usize) void {
    say("    {s} {s}\n", .{ if (ok) "pass" else "FAIL", name });
    if (!ok) failures.* += 1;
}

/// The image as it is now; a failure to read it counts as a failed step.
fn reread(a: std.mem.Allocator, image: []const u8, failures: *usize) ?model.Disk {
    return readDisk(a, image) catch {
        step("read the image", false, failures);
        return null;
    };
}

/// The command for `op`; having none counts as a failed step.
fn commandFor(a: std.mem.Allocator, disk: model.Disk, op: ops.Op, failures: *usize) ?ops.Cmd {
    const found = ops.commands(a, disk, op) catch null;
    if (found == null) step("write the command", false, failures);
    return found;
}

fn partitionAt(disk: model.Disk, number: u32) ?model.Part {
    for (disk.parts) |part| if (part.number == number) return part;
    return null;
}

pub fn run(allocator: std.mem.Allocator, image: []const u8) u8 {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    if (getuid() != 0) {
        say("The self-test needs administrator rights (it attaches loop devices). Run it with sudo.\n", .{});
        return 2;
    }
    say("Self-test on the scratch image {s} (it is created and removed here).\n", .{image});
    if (!claimImage(image)) {
        say("Cannot create {s}. Give a file name that does not exist yet, in a folder you can write to.\n", .{image});
        return 2;
    }
    defer _ = shell(a, std.fmt.allocPrint(a, "rm -f {s}", .{fs.quote(a, image) catch ""}) catch "true");
    const make = ops.Cmd{ .argv = fs.newImage(a, image, 768, "gpt") catch return 2, .root = false };
    if (!runCmd(a, make)) {
        say("Cannot create the image.\n", .{});
        return 2;
    }

    var failures: usize = 0;
    var tested: usize = 0;
    for (&fs.table) |*f| {
        if (!common.proc.hasProgram(f.mkfs)) {
            say("{s}: skipped ({s} is not installed; package {s})\n", .{ f.name, f.mkfs, f.package });
            continue;
        }
        tested += 1;
        say("{s}:\n", .{f.name});
        // Whatever cannot be done is a step that failed: a filesystem is never
        // left half tested without it being counted.
        var disk = reread(a, image, &failures) orelse continue;
        const gaps = model.freeSpace(a, disk) catch &.{};
        if (gaps.len == 0) {
            step("free space", false, &failures);
            continue;
        }
        const start_mib = gaps[0].start * disk.sector / model.mib;
        const number = fs.nextNumber(disk);
        // Create, format, then check, label and grow, each against the layout at that point.
        const create: ops.Op = .{ .create = .{ .start_mib = start_mib, .end_mib = start_mib + 64 } };
        step("create partition", runCmd(a, commandFor(a, disk, create, &failures) orelse continue), &failures);
        disk = reread(a, image, &failures) orelse continue;
        step("the partition is there", partitionAt(disk, number) != null, &failures);
        const format: ops.Op = .{ .format = .{ .number = number, .fs = f, .label = "dkdetest" } };
        step("format", runCmd(a, commandFor(a, disk, format, &failures) orelse continue), &failures);
        disk = reread(a, image, &failures) orelse continue;
        if (fs.checkScript(a, image, number, "", f)) |script| {
            // Null: this filesystem has no checker.
            if (script) |argv| step("check", runCmd(a, .{ .argv = argv, .root = true }), &failures);
        } else |_| step("write the check command", false, &failures);
        if (f.relabel != null) {
            disk = reread(a, image, &failures) orelse continue;
            const relabel: ops.Op = .{ .label = .{ .number = number, .label = "renamed" } };
            if (commandFor(a, disk, relabel, &failures)) |c| step("change label", runCmd(a, c), &failures);
        }
        if (f.grow != null) {
            disk = reread(a, image, &failures) orelse continue;
            const grow: ops.Op = .{ .resize = .{ .number = number, .new_end_mib = start_mib + 96 } };
            if (commandFor(a, disk, grow, &failures)) |c| {
                step("grow", runCmd(a, c), &failures);
                disk = reread(a, image, &failures) orelse continue;
                const part = partitionAt(disk, number);
                step("the partition grew", part != null and part.?.size >= 95 * model.mib, &failures);
            }
        }
        disk = reread(a, image, &failures) orelse continue;
        const del: ops.Op = .{ .delete = .{ .number = number } };
        step("delete partition", runCmd(a, commandFor(a, disk, del, &failures) orelse continue), &failures);
        disk = reread(a, image, &failures) orelse continue;
        step("the partition is gone", partitionAt(disk, number) == null, &failures);
    }
    say("\n{d} filesystems tested, {d} step{s} failed.\n", .{ tested, failures, if (failures == 1) "" else "s" });
    if (tested == 0) {
        say("Nothing was tested: no filesystem's tools are installed.\n", .{});
        return 1;
    }
    return if (failures == 0) 0 else 1;
}

test "the self-test only takes a path where nothing exists yet" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [256]u8 = undefined;
    const dir = try std.fmt.bufPrint(&buf, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    var path_buf: [320]u8 = undefined;

    const kept = try std.fmt.bufPrint(&path_buf, "{s}/kept.img", .{dir});
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "kept.img", .data = "do not touch" });
    try std.testing.expect(!claimImage(kept));
    var read: [32]u8 = undefined;
    try std.testing.expectEqualStrings("do not touch", try tmp.dir.readFile(std.testing.io, "kept.img", &read));

    // A link is refused even when it points nowhere, so nothing is made behind it.
    try tmp.dir.symLink(std.testing.io, "elsewhere", "link.img", .{});
    var link_buf: [320]u8 = undefined;
    try std.testing.expect(!claimImage(try std.fmt.bufPrint(&link_buf, "{s}/link.img", .{dir})));
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(std.testing.io, "elsewhere", .{}));

    var new_buf: [320]u8 = undefined;
    const fresh = try std.fmt.bufPrint(&new_buf, "{s}/new.img", .{dir});
    try std.testing.expect(claimImage(fresh));
    try std.testing.expect(!claimImage(fresh));
}

test "a new image never replaces a file that has content" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = dir_buf[0..try tmp.dir.realPath(std.testing.io, &dir_buf)];
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // A file with content: refused, and left as it was.
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "kept.img", .data = "do not touch" });
    const kept = try std.fmt.allocPrint(a, "{s}/kept.img", .{dir});
    try std.testing.expect(!runCmd(a, .{ .argv = try fs.newImage(a, kept, 4, "none"), .root = false }));
    var read: [32]u8 = undefined;
    try std.testing.expectEqualStrings("do not touch", try tmp.dir.readFile(std.testing.io, "kept.img", &read));

    // A link, even to nothing: refused.
    try tmp.dir.symLink(std.testing.io, "elsewhere", "link.img", .{});
    const link = try std.fmt.allocPrint(a, "{s}/link.img", .{dir});
    try std.testing.expect(!runCmd(a, .{ .argv = try fs.newImage(a, link, 4, "none"), .root = false }));
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(std.testing.io, "elsewhere", .{}));

    // A name nobody uses, and an empty placeholder: made, at the size asked.
    const fresh = try std.fmt.allocPrint(a, "{s}/fresh.img", .{dir});
    try std.testing.expect(runCmd(a, .{ .argv = try fs.newImage(a, fresh, 4, "none"), .root = false }));
    try std.testing.expectEqual(@as(u64, 4 * 1024 * 1024), (try tmp.dir.statFile(std.testing.io, "fresh.img", .{})).size);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "empty.img", .data = "" });
    const empty = try std.fmt.allocPrint(a, "{s}/empty.img", .{dir});
    try std.testing.expect(runCmd(a, .{ .argv = try fs.newImage(a, empty, 4, "none"), .root = false }));
}
