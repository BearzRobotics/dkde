// SPDX-License-Identifier: GPL-2.0-or-later
//! How dkde-color is built; called by the top-level build.zig.

const std = @import("std");
const Ctx = @import("../../build.zig").Ctx;

pub const menu_entry = true;

pub fn configure(ctx: *const Ctx, mod: *std.Build.Module) void {
    ctx.gtk(mod);
    ctx.imports(mod, &.{ "cairo1", "gdkx114" });
    // The eye dropper captures the screen through the shared desktop API.
    ctx.desktopApi(mod);
}
