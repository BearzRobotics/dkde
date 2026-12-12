// SPDX-License-Identifier: GPL-2.0-or-later
//! How dkde-stream is built; called by the top-level build.zig.

const std = @import("std");
const Ctx = @import("../../build.zig").Ctx;

pub fn configure(ctx: *const Ctx, mod: *std.Build.Module) void {
    // No window: the Wayland client bindings and libc only.
    ctx.gtk(mod);
    ctx.wayland(mod);
    mod.addImport("core", ctx.core);
}
