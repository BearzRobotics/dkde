// SPDX-License-Identifier: GPL-2.0-or-later
//! How dkde-files is built; called by the top-level build.zig.

const std = @import("std");
const Ctx = @import("../../build.zig").Ctx;

pub const menu_entry = true;
// The terminal panel is dkde-term's, with its shell integration.
pub const data: []const []const u8 = &.{ "files.toml", "term-shell/bash.sh", "term-shell/zsh/.zshenv", "term-shell/zsh/.zshrc" };

pub fn configure(ctx: *const Ctx, mod: *std.Build.Module) void {
    ctx.gtk(mod);
    // Archives: libarchive (libarchive-dev at build time).
    mod.linkSystemLibrary("archive", .{});
    ctx.imports(mod, &.{"cairo1"});
    // The terminal pane.
    mod.addImport("termembed", ctx.termEmbed());
}
