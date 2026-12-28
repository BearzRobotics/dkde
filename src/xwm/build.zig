// SPDX-License-Identifier: GPL-2.0-or-later
//! dkde-wm: DKDE's X11 window manager (experimental; see ai/COMPOSITOR-SPEC.md
//! section 5). A package of its own, like the compositor: the main build takes
//! it in, and it also builds alone from this folder:
//!
//!   zig build        the window manager
//!   zig build test   its tests
//!
//! Needs libxcb with randr, shape, xfixes and xinput, libxkbcommon, cairo and pango (pangocairo) (and their -dev files). Layout, shortcuts and
//! settings come from the compositor's source, which is shared.

const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // libxcb-randr's header and library, when they are not installed system-wide (as in the main build).
    const randr_prefix = b.option([]const u8, "xcb-randr-prefix", "Folder with include/ and lib/ of libxcb-randr (default: system)");
    const xcb_include = b.option([]const u8, "xcb-include-dir", "Folder with the xcb headers, used with -Dxcb-randr-prefix (default: /usr/include/xcb)") orelse "/usr/include/xcb";
    const translate_c = b.addTranslateC(.{ .root_source_file = b.path("src/c.h"), .target = target, .optimize = optimize });
    translate_c.linkSystemLibrary("xcb", .{});
    translate_c.linkSystemLibrary("xkbcommon", .{});
    translate_c.linkSystemLibrary("pangocairo", .{});
    translate_c.linkSystemLibrary("cairo", .{});
    if (randr_prefix) |prefix| {
        translate_c.addIncludePath(.{ .cwd_relative = b.fmt("{s}/include", .{prefix}) });
        translate_c.addIncludePath(.{ .cwd_relative = xcb_include });
    }

    const toml = b.dependency("toml", .{ .target = target, .optimize = optimize }).module("toml");
    const shared = b.createModule(.{ .root_source_file = b.path("../compositor/src/shared.zig"), .target = target, .optimize = optimize });
    shared.addImport("toml", toml);

    const root = b.createModule(.{ .root_source_file = b.path("src/main.zig"), .target = target, .optimize = optimize, .link_libc = true });
    root.addImport("c", translate_c.createModule());
    root.addImport("shared", shared);
    root.addImport("toml", toml);
    addLibs(root, randr_prefix);
    b.installArtifact(b.addExecutable(.{ .name = "dkde-wm", .root_module = root }));
    // The login-manager entry for an X11 session (`zig build --prefix /usr`).
    b.getInstallStep().dependOn(&b.addInstallFileWithDir(b.path("../../data/dkde-x11.desktop"), .prefix, "share/xsessions/dkde-x11.desktop").step);

    const test_step = b.step("test", "Run the tests");
    const test_mod = b.createModule(.{ .root_source_file = b.path("src/main.zig"), .target = target, .optimize = optimize, .link_libc = true });
    test_mod.addImport("c", translate_c.createModule());
    test_mod.addImport("shared", shared);
    test_mod.addImport("toml", toml);
    addLibs(test_mod, randr_prefix);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = test_mod })).step);
}

/// The system libraries the window manager and its tests link, in one place so the two cannot drift apart.
fn addLibs(m: *std.Build.Module, randr_prefix: ?[]const u8) void {
    m.linkSystemLibrary("xcb", .{});
    if (randr_prefix) |prefix| m.addLibraryPath(.{ .cwd_relative = m.owner.fmt("{s}/lib", .{prefix}) });
    m.linkSystemLibrary("xcb-randr", .{});
    // Shake to find the pointer.
    for ([_][]const u8{ "xcb-shape", "xcb-xfixes", "xcb-xinput" }) |lib| m.linkSystemLibrary(lib, .{});
    m.linkSystemLibrary("xkbcommon", .{});
    m.linkSystemLibrary("pangocairo", .{});
    m.linkSystemLibrary("cairo", .{});
}
