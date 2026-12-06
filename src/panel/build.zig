// SPDX-License-Identifier: GPL-2.0-or-later
//! How dkde-panel is built; called by the top-level build.zig.

const std = @import("std");
const Ctx = @import("../../build.zig").Ctx;

pub const data: []const []const u8 = &.{"panel.toml"};

pub fn configure(ctx: *const Ctx, mod: *std.Build.Module) void {
    // gtk4-layer-shell must be linked before libwayland, so before GTK. (On X11 it is not used.)
    mod.linkSystemLibrary("gtk4-layer-shell-0", .{});
    ctx.gtk(mod);
    ctx.imports(mod, &.{"cairo1"});
    ctx.desktopApi(mod);
    ctx.imports(mod, &.{"gdkx114"});
    // The clock shows the date in any calendar dkde-calendar knows: its own code.
    const calsys = ctx.b.createModule(.{ .root_source_file = ctx.b.path("src/calendar/calsys.zig"), .target = ctx.target, .optimize = ctx.optimize });
    calsys.addImport("common", ctx.common);
    mod.addImport("calsys", calsys);
    // The clock can show the day's Rosquin glyph (@g): the glyph code and its font.
    mod.linkSystemLibrary("fontconfig", .{});
    mod.addAnonymousImport("rosquin-font", .{ .root_source_file = ctx.b.path("data/fonts/RosquinGlyphs.ttf") });
}
