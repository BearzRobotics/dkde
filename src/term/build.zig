// SPDX-License-Identifier: GPL-2.0-or-later
//! How dkde-term is built; called by the top-level build.zig.

const std = @import("std");
const Ctx = @import("../../build.zig").Ctx;

pub const menu_entry = true;
pub const data: []const []const u8 = &.{ "term.toml", "term-shell/bash.sh", "term-shell/zsh/.zshenv", "term-shell/zsh/.zshrc" };

pub fn configure(ctx: *const Ctx, mod: *std.Build.Module) void {
    ctx.gtk(mod);
    // Debug builds of libghostty-vt run integrity checks on every linefeed,
    // which makes a screenful of output take seconds; DKTermCore always builds
    // it fast. termcore must use the same libghostty-vt as the program that
    // imports it, so both come from DKTermCore.
    const dkterm = ctx.dkterm();
    mod.addImport("ghostty-vt", dkterm.module("ghostty-vt"));
    mod.addImport("termcore", dkterm.module("termcore"));
    ctx.imports(mod, &.{ "cairo1", "pangocairo1", "graphene1" });
    // dkconsole mode: its renderer, fonts and settings, over the same DKTermCore.
    const console = ctx.b.dependency("dkconsole", .{ .target = ctx.target, .optimize = ctx.optimize }).module("dkconsole-ui");
    console.addImport("ghostty-vt", dkterm.module("ghostty-vt"));
    console.addImport("termcore", dkterm.module("termcore"));
    mod.addImport("dkconsole-ui", console);
}
