//! Test helper: removes a scratch folder a test made, so a test run leaves nothing behind in /tmp.

const std = @import("std");

const FTW_PHYS: c_int = 1;
const FTW_DEPTH: c_int = 8;
const FTW_MOUNT: c_int = 2;

extern "c" fn nftw(
    path: [*:0]const u8,
    func: *const fn ([*:0]const u8, ?*const anyopaque, c_int, ?*anyopaque) callconv(.c) c_int,
    fd_limit: c_int,
    flags: c_int,
) c_int;
extern "c" fn remove(path: [*:0]const u8) c_int;
extern "c" fn chmod(path: [*:0]const u8, mode: c_uint) c_int;

fn visit(path: [*:0]const u8, _: ?*const anyopaque, _: c_int, _: ?*anyopaque) callconv(.c) c_int {
    _ = remove(path);
    return 0;
}

/// Deletes `path` and everything under it (links are removed, never followed). A folder a test made
/// unreadable is made readable first. Failures are ignored: this runs from `defer`, also when the test failed.
pub fn wipe(path: [*:0]const u8) void {
    _ = chmod(path, 0o755);
    _ = nftw(path, &visit, 32, FTW_PHYS | FTW_DEPTH | FTW_MOUNT);
}
