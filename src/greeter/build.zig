// SPDX-License-Identifier: GPL-2.0-or-later
//! How dkde-greeter is built; called by the top-level build.zig.

const std = @import("std");
const Ctx = @import("../../build.zig").Ctx;

pub const menu_entry = false;

pub fn configure(ctx: *const Ctx, mod: *std.Build.Module) void {
    ctx.gtk(mod);
    mod.addImport("imgcodec", ctx.imgcodec); // pictures other accounts leave for the login screen
}
