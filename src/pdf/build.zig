// SPDX-License-Identifier: GPL-2.0-or-later
//! How dkde-pdf is built; called by the top-level build.zig.

const std = @import("std");
const Ctx = @import("../../build.zig").Ctx;

pub const menu_entry = true;

pub fn configure(ctx: *const Ctx, mod: *std.Build.Module) void {
    ctx.gtk(mod);
    ctx.imports(mod, &.{ "cairo1", "glib2" });
    mod.linkSystemLibrary("harfbuzz", .{}); // shapes Hebrew, Arabic and the like in books (shaper.zig)
    mod.linkSystemLibrary("fontconfig", .{}); // finds a font to embed (fonts.zig)
    mod.addImport("pdfrender", ctx.pdfrender);
    mod.addImport("ebook", ctx.ebook); // reads EPUB and MOBI
    mod.addImport("ebookrender", ctx.ebookrender);
    mod.addImport("imgcodec", ctx.imgcodec); // pictures to stamp on pages
    mod.addImport("pdf", ctx.pdf);
    mod.addImport("pdf_openssl", ctx.pdf_openssl); // checks signatures
}
