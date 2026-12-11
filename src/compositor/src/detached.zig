// SPDX-License-Identifier: GPL-2.0-or-later
//! Starting a command the person asked for (a shortcut, the autostart), shared
//! with the X11 window manager. Not `system("cmd &")`: a shell ignores SIGINT
//! and SIGQUIT for what it puts in the background, and that lasts through every
//! program started from there, so Ctrl+C did nothing in a terminal opened with
//! a shortcut. The compositor's own blocked signals went along as well.

const std = @import("std");

extern fn fork() c_int;
extern fn setsid() c_int;
extern fn open(path: [*:0]const u8, flags: c_int, ...) c_int;
extern fn dup2(old: c_int, new: c_int) c_int;
const o_wronly = 1;
extern fn execl(path: [*:0]const u8, arg0: [*:0]const u8, ...) c_int;
extern fn waitpid(pid: c_int, status: ?*c_int, options: c_int) c_int;
extern fn signal(sig: c_int, handler: ?*const anyopaque) ?*const anyopaque;
extern fn sigemptyset(set: *anyopaque) c_int;
extern fn sigprocmask(how: c_int, set: *const anyopaque, old: ?*anyopaque) c_int;
extern fn _exit(status: c_int) noreturn;

const SIG_SETMASK = 2;
/// HUP, INT, QUIT, PIPE, TERM, CHLD, TSTP, TTIN and TTOU, as Linux numbers them.
const reset = [_]c_int{ 1, 2, 3, 13, 15, 17, 20, 21, 22 };

/// Gives the signals their ordinary meaning and unblocks them all, in a process
/// about to run another program. Only calls that may follow a fork.
pub fn ordinarySignals() void {
    // SIG_DFL is a null pointer.
    for (reset) |sig| _ = signal(sig, null);
    // glibc's and musl's sigset_t is 128 bytes.
    var none: [16]u64 = undefined;
    _ = sigemptyset(&none);
    _ = sigprocmask(SIG_SETMASK, &none, null);
}

/// Runs `command` with /bin/sh in a session of its own, without waiting for it
/// and without leaving a process to be collected.
pub fn run(command: [*:0]const u8) void {
    start(command, false);
}

/// For a shortcut's command: one that is not dkde's must not write into our log.
pub fn runQuiet(command: [*:0]const u8) void {
    start(command, true);
}

fn start(command: [*:0]const u8, quiet: bool) void {
    const child = fork();
    if (child < 0) return;
    if (child == 0) {
        // In between, so that the command is init's to collect.
        if (fork() == 0) {
            _ = setsid();
            ordinarySignals();
            if (quiet) {
                const sink = open("/dev/null", o_wronly);
                if (sink >= 0) {
                    _ = dup2(sink, 1);
                    _ = dup2(sink, 2);
                }
            }
            _ = execl("/bin/sh", "sh", "-c", command, @as(?[*:0]const u8, null));
            _exit(127);
        }
        _exit(0);
    }
    _ = waitpid(child, null, 0);
}
