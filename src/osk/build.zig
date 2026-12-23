// SPDX-License-Identifier: GPL-2.0-or-later
//! How dkde-osk is built; called by the top-level build.zig.

const std = @import("std");
const Ctx = @import("../../build.zig").Ctx;

pub const menu_entry = true;

pub fn configure(ctx: *const Ctx, mod: *std.Build.Module) void {
    // gtk4-layer-shell must be linked before libwayland, so before GTK.
    mod.linkSystemLibrary("gtk4-layer-shell-0", .{});
    ctx.gtk(mod);
    ctx.wayland(mod);
    mod.addImport("core", ctx.core);
    const xkb_c = ctx.b.addTranslateC(.{ .root_source_file = ctx.b.path("src/osk/c.h"), .target = ctx.target, .optimize = ctx.optimize });
    xkb_c.linkSystemLibrary("xkbcommon", .{});
    mod.addImport("xkbc", xkb_c.createModule());
    mod.linkSystemLibrary("xkbcommon", .{});
}
