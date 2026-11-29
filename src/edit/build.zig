// SPDX-License-Identifier: GPL-2.0-or-later
//! How dkde-edit is built; called by the top-level build.zig.

const std = @import("std");
const Ctx = @import("../../build.zig").Ctx;

pub const menu_entry = true;
// The terminal panel is dkde-term's, with its shell integration.
pub const data: []const []const u8 = &.{ "edit.toml", "term-shell/bash.sh", "term-shell/zsh/.zshenv", "term-shell/zsh/.zshrc" };

pub fn configure(ctx: *const Ctx, mod: *std.Build.Module) void {
    ctx.gtk(mod);
    // Printing, the overview map and the plain editor's line numbers.
    ctx.imports(mod, &.{ "cairo1", "pangocairo1" });
    // The terminal pane.
    mod.addImport("termembed", ctx.termEmbed());
}
