// SPDX-License-Identifier: GPL-2.0-or-later
//! The build of every dkde program. What each program needs (libraries,
//! modules, embedded files, data files, a menu entry) is in its own
//! `src/<name>/build.zig`; this file sets up what programs share and calls
//! each of them.
//!
//!   zig build                    every program, with dkde-compositor and dkde-wm (also: -Dapp=all)
//!   zig build -Dapp=calc         one program, with only its own data
//!   zig build -Dapp=term,edit    a few programs
//!   zig build test               the tests of what is selected
//!   zig build run-<name>         build and run one program from the tree
//!
//! dkde-compositor needs wlroots (-Dwlroots=0.20 for 0.20) and dkde-wm needs
//! X11 libraries. -Dcompositor=false and -Dwm=false leave them out;
//! -Dapp=compositor and -Dapp=wm build just them. dkde-xcomp is built from
//! src/xcomp.

const std = @import("std");

/// Every program, in the order they are configured. Each has a
/// `src/<name>/build.zig`; see `Ctx` for what one may declare.
const programs = .{
    .{ "panel", @import("src/panel/build.zig") },
    .{ "term", @import("src/term/build.zig") },
    .{ "files", @import("src/files/build.zig") },
    .{ "settings", @import("src/settings/build.zig") },
    .{ "calc", @import("src/calc/build.zig") },
    .{ "edit", @import("src/edit/build.zig") },
    .{ "view", @import("src/view/build.zig") },
    .{ "tasks", @import("src/tasks/build.zig") },
    .{ "snip", @import("src/snip/build.zig") },
    .{ "snap", @import("src/snap/build.zig") },
    .{ "setup", @import("src/setup/build.zig") },
    .{ "greeter", @import("src/greeter/build.zig") },
    .{ "pointer", @import("src/pointer/build.zig") },
    .{ "charmap", @import("src/charmap/build.zig") },
    .{ "clock", @import("src/clock/build.zig") },
    .{ "calendar", @import("src/calendar/build.zig") },
    .{ "color", @import("src/color/build.zig") },
    .{ "idle", @import("src/idle/build.zig") },
    .{ "stream", @import("src/stream/build.zig") },
    .{ "pdf", @import("src/pdf/build.zig") },
    .{ "parted", @import("src/parted/build.zig") },
    .{ "hex", @import("src/hex/build.zig") },
    .{ "notify", @import("src/notify/build.zig") },
    .{ "polkit", @import("src/polkit/build.zig") },
    .{ "polkit-ui", @import("src/polkit-ui/build.zig") },
    .{ "help", @import("src/help/build.zig") },
    .{ "pdfcheck", @import("src/pdfcheck/build.zig") },
    .{ "store", @import("src/store/build.zig") },
    .{ "osk", @import("src/osk/build.zig") },
};

/// -Dapp names that are packages of their own (see `addSessionPackages`).
const packages = [_][]const u8{ "compositor", "wm" };

/// Data files (under data/) installed with every program in a per-app install.
const shared_data = [_][]const u8{ "style.css", "dkde.toml", "greeter.toml" };

/// What a program's `build.zig` is given. A program's build file declares:
///
///   pub fn configure(ctx: *const Ctx, mod: *std.Build.Module) void
///       adds the program's imports and libraries to its root module
///       (`src/<name>/main.zig`); it must call `ctx.gtk(mod)` or
///       `ctx.glib(mod)` for the toolkit it uses.
///   pub const data: []const []const u8   its own files under data/ (optional)
///   pub const menu_entry = true          installs data/dkde-<name>.desktop (optional)
pub const Ctx = struct {
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    gobject: *std.Build.Dependency,
    /// The command-line contract (--help, --version); every program has it.
    cli: *std.Build.Module,
    build_options: *std.Build.Module,
    /// Toolkit-free shared code (GLib/GIO only).
    core: *std.Build.Module,
    /// `core` plus the GTK widgets.
    common: *std.Build.Module,
    /// Bindings for the Wayland protocols GTK does not expose.
    wayland_protocols: *std.Build.Module,
    /// The Wayland side of the shared desktop API (windows, workspaces, outputs, capture).
    wldesktop: *std.Build.Module,
    /// libxcb-randr outside the system paths (-Dxcb-randr-prefix), for machines without its -dev package.
    randr_prefix: ?[]const u8,
    /// The compositor's layout, shortcut and settings code (no display code in it), shared with Settings.
    shared: *std.Build.Module,
    /// The X11 side of it (EWMH through XCB).
    x11desktop: *std.Build.Module,
    /// Image decoding in Zig (vendored zigimg).
    imgcodec: *std.Build.Module,
    /// The PDF page renderer and pdf-zig.
    pdfrender: *std.Build.Module,
    pdf: *std.Build.Module,
    /// ebook-zig, and pdfrender-zig's layout and drawing of what it reads.
    ebook: *std.Build.Module,
    ebookrender: *std.Build.Module,
    /// pdf-zig's OpenSSL backend: checking and making signatures.
    pdf_openssl: *std.Build.Module,
    /// polkit's line protocol, shared by the agent and its dialog.
    polkit_proto: *std.Build.Module,

    /// GTK 4 and what comes with it (GLib, Pango, GdkPixbuf).
    pub fn gtk(ctx: *const Ctx, mod: *std.Build.Module) void {
        mod.addImport("common", ctx.common);
        mod.linkSystemLibrary("gtk4", .{});
        ctx.imports(mod, &.{ "glib2", "gobject2", "gio2", "giounix2", "gtk4", "gdk4", "pango1", "gdkpixbuf2" });
    }

    /// GLib and GIO without GTK, for programs that open no window.
    pub fn glib(ctx: *const Ctx, mod: *std.Build.Module) void {
        mod.addImport("core", ctx.core);
        ctx.glibOnly(mod);
    }

    /// GLib and GIO without dkde's `core`.
    pub fn glibOnly(ctx: *const Ctx, mod: *std.Build.Module) void {
        mod.linkSystemLibrary("gio-2.0", .{});
        ctx.imports(mod, &.{ "glib2", "gobject2", "gio2", "giounix2" });
    }

    /// Modules from the GObject bindings, e.g. "cairo1", "pangocairo1".
    pub fn imports(ctx: *const Ctx, mod: *std.Build.Module, names: []const []const u8) void {
        for (names) |name| mod.addImport(name, ctx.gobject.module(name));
    }

    /// The Wayland protocol bindings and libwayland-client.
    pub fn wayland(ctx: *const Ctx, mod: *std.Build.Module) void {
        mod.addImport("gdkwayland4", ctx.gobject.module("gdkwayland4"));
        mod.addImport("wayland", ctx.wayland_protocols);
        mod.linkSystemLibrary("wayland-client", .{});
    }

    /// The Wayland backend of the shared desktop API; needs the protocol bindings too.
    pub fn desktopApi(ctx: *const Ctx, mod: *std.Build.Module) void {
        ctx.wayland(mod);
        mod.addImport("wldesktop", ctx.wldesktop);
        mod.addImport("x11desktop", ctx.x11desktop);
        mod.linkSystemLibrary("xcb", .{});
        if (ctx.randr_prefix) |prefix| mod.addLibraryPath(.{ .cwd_relative = ctx.b.fmt("{s}/lib", .{prefix}) });
        mod.linkSystemLibrary("xcb-randr", .{});
    }

    /// DKTermCore, which builds libghostty-vt once for every user of it.
    pub fn dkterm(ctx: *const Ctx) *std.Build.Dependency {
        return ctx.b.dependency("dkterm", .{ .target = ctx.target, .optimize = ctx.optimize });
    }

    /// The terminal as a widget other programs can host (dkde-files,
    /// dkde-edit): the same view dkde-term uses.
    pub fn termEmbed(ctx: *const Ctx) *std.Build.Module {
        const m = ctx.b.createModule(.{ .root_source_file = ctx.b.path("src/term/embed.zig"), .target = ctx.target, .optimize = ctx.optimize, .link_libc = true });
        m.addImport("common", ctx.common);
        m.addImport("cli", ctx.cli);
        const dep = ctx.dkterm();
        m.addImport("ghostty-vt", dep.module("ghostty-vt"));
        m.addImport("termcore", dep.module("termcore"));
        ctx.imports(m, &.{ "glib2", "gobject2", "gio2", "gtk4", "gdk4", "pango1", "pangocairo1", "cairo1", "gdkpixbuf2" });
        return m;
    }
};

pub fn build(b: *std.Build) void {
    addWindowsCalendar(b);
    addWindowsPdf(b);

    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    // Debug information makes a release program ten times larger on disk (the
    // programs together were 134 MB, and 19 MB without it) and is never loaded
    // when the program runs. Debug builds keep it; every other build drops it,
    // unless -Dstrip=false asks for it (for perf or a debugger).
    const strip = b.option(bool, "strip", "Drop debug information from the programs (default: all builds but Debug)") orelse (optimize != .debug);

    // -Dapp=<name>[,<name>...] builds, tests and installs those programs and
    // what they need; nothing else is configured or compiled. Without it (or
    // with -Dapp=all), everything is.
    const app_option = b.option([]const u8, "app", "Build only these programs (e.g. -Dapp=calc or -Dapp=term,edit); default: all");
    const selection = Selection.parse(b, app_option);

    const build_options = b.addOptions();
    // Shown on the About page and by --version.
    build_options.addOption([]const u8, "version", @import("build.zig.zon").version);
    // One module instance: the same generated file may not sit in two modules.
    const build_options_mod = build_options.createModule();

    const Scanner = (b.lazyImport(@This(), "wayland") orelse return).Scanner;
    const gobject = b.lazyDependency("gobject", .{ .target = target, .optimize = optimize }) orelse return;

    const cli = b.createModule(.{ .root_source_file = b.path("src/cli.zig"), .target = target, .optimize = optimize, .link_libc = true });
    cli.addImport("build_options", build_options_mod);

    const core = b.addModule("core", .{ .root_source_file = b.path("src/common/core.zig"), .target = target, .optimize = optimize, .link_libc = true });
    core.linkSystemLibrary("gio-2.0", .{});
    inline for (.{ "glib2", "gobject2", "gio2", "giounix2" }) |name| core.addImport(name, gobject.module(name));
    // The shipped defaults, so core's tests can check that they parse.
    inline for (.{ "dkde", "panel", "term", "files", "edit", "calendar", "view", "hex" }) |name| {
        core.addAnonymousImport("data-" ++ name ++ ".toml", .{ .root_source_file = b.path("data/" ++ name ++ ".toml") });
    }
    core.addImport("toml", b.dependency("toml", .{ .target = target, .optimize = optimize }).module("toml"));
    core.addImport("xml", b.dependency("xml", .{ .target = target, .optimize = optimize }).module("xml"));

    const common = b.addModule("common", .{ .root_source_file = b.path("src/common/root.zig"), .target = target, .optimize = optimize, .link_libc = true });
    common.addImport("core", core);
    common.linkSystemLibrary("gtk4", .{});
    inline for (.{ "glib2", "gobject2", "gio2", "giounix2", "gtk4", "gdk4", "pango1", "gdkpixbuf2" }) |name| common.addImport(name, gobject.module(name));

    // Protocol bindings for what GTK does not expose (SPEC.md 3).
    const scanner = Scanner.create(b, .{});
    inline for (.{ "wlr-foreign-toplevel-management-unstable-v1", "wlr-screencopy-unstable-v1", "wlr-virtual-pointer-unstable-v1", "ext-workspace-v1", "ext-idle-notify-v1", "virtual-keyboard-unstable-v1", "wlr-output-management-unstable-v1", "wlr-output-power-management-unstable-v1" }) |p| {
        scanner.addCustomProtocol(b.path("protocols/" ++ p ++ ".xml"));
    }
    scanner.generate("wl_seat", 1);
    scanner.generate("wl_output", 4);
    scanner.generate("zwlr_foreign_toplevel_manager_v1", 3);
    scanner.generate("wl_shm", 1);
    scanner.generate("zwlr_screencopy_manager_v1", 3);
    scanner.generate("zwlr_virtual_pointer_manager_v1", 2);
    scanner.generate("ext_workspace_manager_v1", 1);
    scanner.generate("ext_idle_notifier_v1", 1);
    scanner.generate("zwp_virtual_keyboard_manager_v1", 1);
    scanner.generate("zwlr_output_manager_v1", 4);
    scanner.generate("zwlr_output_power_manager_v1", 1);
    const wayland_module = b.createModule(.{ .root_source_file = scanner.result, .target = target, .optimize = optimize });

    const wldesktop = b.createModule(.{ .root_source_file = b.path("src/wldesktop/root.zig"), .target = target, .optimize = optimize, .link_libc = true });
    wldesktop.addImport("wayland", wayland_module);
    wldesktop.addImport("core", core);
    wldesktop.linkSystemLibrary("wayland-client", .{});

    // What dkde-compositor and dkde-wm share; Settings edits the same file with the same parser.
    const shared = b.createModule(.{ .root_source_file = b.path("src/compositor/src/shared.zig"), .target = target, .optimize = optimize });
    shared.addImport("toml", b.dependency("toml", .{ .target = target, .optimize = optimize }).module("toml"));

    // The X11 backend: XCB through Zig's C interop.
    const xcb_c = b.addTranslateC(.{ .root_source_file = b.path("src/x11desktop/c.h"), .target = target, .optimize = optimize });
    xcb_c.linkSystemLibrary("xcb", .{});
    // Where libxcb-randr's header and library are when they are not installed system-wide.
    const randr_prefix = b.option([]const u8, "xcb-randr-prefix", "Folder with include/ and lib/ of libxcb-randr (default: system)");
    if (randr_prefix) |prefix| {
        xcb_c.addIncludePath(.{ .cwd_relative = b.fmt("{s}/include", .{prefix}) });
        // randr.h includes "xcb.h" from its own folder, which the prefix does not have.
        xcb_c.addIncludePath(.{ .cwd_relative = "/usr/include/xcb" });
    }
    const x11desktop = b.createModule(.{ .root_source_file = b.path("src/x11desktop/root.zig"), .target = target, .optimize = optimize, .link_libc = true });
    x11desktop.addImport("c", xcb_c.createModule());
    x11desktop.addImport("core", core);
    x11desktop.addImport("glib2", gobject.module("glib2"));
    x11desktop.linkSystemLibrary("xcb", .{});
    if (randr_prefix) |prefix| x11desktop.addLibraryPath(.{ .cwd_relative = b.fmt("{s}/lib", .{prefix}) });
    x11desktop.linkSystemLibrary("xcb-randr", .{});

    // The picture decoder and the PDF and e-book libraries are configured only for the programs that use them
    // (what the others get in their place is never imported: their build files name only what they need).
    const need_images = selection.any(&.{ "view", "pdf", "pdfcheck", "greeter" });
    const need_pdf = selection.any(&.{ "pdf", "pdfcheck" });
    const unused = b.createModule(.{ .target = target, .optimize = optimize });
    const imgcodec = if (need_images) b.createModule(.{ .root_source_file = b.path("src/imgcodec/root.zig"), .target = target, .optimize = optimize, .link_libc = true }) else unused;
    var pdf_mod = unused;
    var pdf_openssl = unused;
    var pdfrender = unused;
    var ebook_mod = unused;
    var ebookrender = unused;
    if (need_images) imgcodec.addImport("zigimg", b.dependency("zigimg", .{ .target = target, .optimize = optimize }).module("zigimg"));
    if (need_pdf) {
        // The PDF page renderer (pdfrender-zig), here drawing with cairo.
        // With pdf-zig's optional OpenSSL backend (OpenSSL 3.5 or later), which checks signatures.
        const pdf_dep = b.dependency("pdf", .{ .target = target, .optimize = optimize, .openssl = true });
        pdf_mod = pdf_dep.module("pdf");
        pdf_openssl = pdf_dep.module("pdf_openssl");
        const render_dep = b.dependency("pdfrender", .{ .target = target, .optimize = optimize });
        pdfrender = pdfRenderModule(b, target, optimize, render_dep, .{ .pdf = pdf_mod, .imgcodec = imgcodec, .canvas = gobject.module("cairo1") });
        pdfrender.linkSystemLibrary("cairo", .{});
        // ebook-zig, the same release pdfrender-zig is written against.
        // With CBR comics: ebook-zig compiles in the part of libarchive that reads RAR
        // (C code; its notice is in NOTICE), and links libc, which the viewer does anyway.
        ebook_mod = b.dependency("ebook", .{ .target = target, .optimize = optimize, .cbr = true }).module("ebook");
        ebookrender = b.createModule(.{ .root_source_file = render_dep.path("src/ebook.zig"), .target = target, .optimize = optimize });
        ebookrender.addImport("ebook", ebook_mod);
        ebookrender.addImport("canvas", gobject.module("cairo1"));
        ebookrender.addImport("imgcodec", imgcodec);
        ebookrender.addImport("stb", render_dep.module("stb"));
    }

    const polkit_proto = b.createModule(.{ .root_source_file = b.path("src/polkit/proto.zig"), .target = target, .optimize = optimize });

    const ctx: Ctx = .{
        .b = b,
        .target = target,
        .optimize = optimize,
        .gobject = gobject,
        .cli = cli,
        .build_options = build_options_mod,
        .core = core,
        .common = common,
        .wayland_protocols = wayland_module,
        .wldesktop = wldesktop,
        .x11desktop = x11desktop,
        .shared = shared,
        .randr_prefix = randr_prefix,
        .imgcodec = imgcodec,
        .pdfrender = pdfrender,
        .pdf = pdf_mod,
        .ebook = ebook_mod,
        .ebookrender = ebookrender,
        .pdf_openssl = pdf_openssl,
        .polkit_proto = polkit_proto,
    };

    addPdfCompare(b, gobject);

    const test_step = b.step("test", "Run unit tests");
    const addTests = struct {
        fn f(bb: *std.Build, step: *std.Build.Step, mod: *std.Build.Module) *std.Build.Step.Run {
            const run = bb.addRunArtifact(bb.addTest(.{ .root_module = mod }));
            step.dependOn(&run.step);
            return run;
        }
    }.f;
    // core and common are dependencies of most programs, so their tests always run.
    _ = addTests(b, test_step, cli);
    _ = addTests(b, test_step, core);
    _ = addTests(b, test_step, common);
    // Shared modules are tested when a program that uses them is selected.
    if (selection.any(&.{ "view", "pdf", "pdfcheck" })) {
        addTests(b, test_step, imgcodec).has_side_effects = true; // DKDE_TEST_IMAGE is read from the environment
    }
    if (selection.any(&.{ "pdf", "pdfcheck" })) {
        // pdfrender-zig tests itself with its own canvas; these are the same tests over cairo.
        _ = addTests(b, test_step, pdfrender);
    }
    // The Windows front ends' text conversions are plain code: tested here, on this system.
    if (selection.any(&.{"calendar"})) _ = addTests(b, test_step, b.createModule(.{ .root_source_file = b.path("src/winui/wtext.zig"), .target = target, .optimize = optimize }));
    // The manual-page converter (tools/md2roff.zig) runs on the build machine; its tests run on every `zig build test`.
    _ = addTests(b, test_step, b.createModule(.{ .root_source_file = b.path("tools/md2roff.zig"), .target = b.graph.host, .optimize = optimize }));
    if (selection.any(&.{"panel"})) addTests(b, test_step, x11desktop).has_side_effects = true; // DKDE_X11_TEST is read from the environment
    if (selection.any(&.{ "polkit", "polkit-ui" })) _ = addTests(b, test_step, polkit_proto);

    inline for (programs) |p| {
        const name = p[0];
        const sub = p[1];
        if (selection.has(name)) {
            const mod = b.createModule(.{
                .root_source_file = b.path("src/" ++ name ++ "/main.zig"),
                .target = target,
                .optimize = optimize,
                .link_libc = true,
                .strip = strip,
            });
            mod.addImport("build_options", build_options_mod);
            mod.addImport("cli", cli);
            sub.configure(&ctx, mod);

            const exe = b.addExecutable(.{ .name = "dkde-" ++ name, .root_module = mod });
            b.installArtifact(exe);

            const run = b.addRunArtifact(exe);
            // Dev runs read data files straight from the source tree.
            run.setCwd(b.path("."));
            run.setEnvironmentVariable("DKDE_DATA_DIR", "data");
            run.setEnvironmentVariable("DKDE_HELP_DIR", "docs/manpages");
            b.step("run-" ++ name, "Build and run dkde-" ++ name).dependOn(&run.step);

            const run_tests = addTests(b, test_step, mod);
            b.step("test-" ++ name, "Run the tests of dkde-" ++ name).dependOn(&run_tests.step);

            if (@hasDecl(sub, "menu_entry") and sub.menu_entry) {
                b.getInstallStep().dependOn(&b.addInstallFileWithDir(
                    b.path("data/dkde-" ++ name ++ ".desktop"),
                    .prefix,
                    "share/applications/dkde-" ++ name ++ ".desktop",
                ).step);
            }
            if (selection.single() and @hasDecl(sub, "data")) {
                for (sub.data) |file| installDataFile(b, file);
            }
            if (@hasDecl(sub, "install")) sub.install(&ctx);
        }
    }

    addSessionPackages(&ctx, selection, strip, test_step);

    if (selection.single()) {
        // A per-app install carries only that program's data (and the shared defaults).
        for (shared_data) |file| installDataFile(b, file);
    } else {
        // Several programs share data/, so the whole folder is installed.
        b.installDirectory(.{ .source_dir = b.path("data"), .install_dir = .prefix, .install_subdir = "share/dkde" });
    }

    addManPages(b, selection);

    // The PDF libraries' licence asks that every copy says they are used.
    b.getInstallStep().dependOn(&b.addInstallFileWithDir(b.path("NOTICE"), .prefix, "share/doc/dkde/NOTICE").step);

    if (selection.all) {
        // Session scripts and the login-manager entry.
        for ([_][]const u8{ "dkde-session", "dkde-greeter-session", "dkde-greeter-start", "dkde-seatd", "dkde-run", "dkde-reload", "dkde-theme", "dkde-guest", "dkde-remote" }) |script| {
            // @VERSION@ in a script is replaced by the package version.
            const sed = b.addSystemCommand(&.{ "sh", "-c", "sed -e \"s/@VERSION@/$0/g\" \"$1\" > \"$2\" && chmod 755 \"$2\"", @import("build.zig.zon").version });
            sed.addFileArg(b.path(b.fmt("scripts/{s}", .{script})));
            const generated = sed.addOutputFileArg(script);
            b.getInstallStep().dependOn(&b.addInstallBinFile(generated, script).step);
        }
        // The Wayland session entries for greetd and other login managers: dkde, and the labwc backup.
        for ([_][]const u8{ "dkde.desktop", "dkde-labwc.desktop" }) |entry| {
            b.getInstallStep().dependOn(&b.addInstallFileWithDir(b.path(b.fmt("data/{s}", .{entry})), .prefix, b.fmt("share/wayland-sessions/{s}", .{entry})).step);
        }
        // Which DKDE program opens what, until the person chooses otherwise.
        b.getInstallStep().dependOn(&b.addInstallFileWithDir(b.path("data/dkde-mimeapps.list"), .prefix, "share/applications/dkde-mimeapps.list").step);
        // "Show in folder" from browsers and other programs: D-Bus starts dkde-files --service for it.
        b.getInstallStep().dependOn(&b.addInstallFileWithDir(b.path("data/dkde-files.FileManager1.service"), .prefix, "share/dbus-1/services/dkde-files.FileManager1.service").step);
        // The Fluent icon theme goes where every toolkit looks for icon themes.
        b.installDirectory(.{ .source_dir = b.path("icons/Fluent"), .install_dir = .prefix, .install_subdir = "share/icons/Fluent" });
        // The theme is derived from other icon sets: its licence text and the authors go with it.
        b.installFile("icons/COPYING", "share/icons/Fluent/COPYING");
        b.installFile("icons/AUTHORS", "share/icons/Fluent/AUTHORS");
        // Microsoft's Fluent UI System Icons for dkde's own controls; it inherits Fluent.
        b.installDirectory(.{ .source_dir = b.path("icons/dkde-ui"), .install_dir = .prefix, .install_subdir = "share/icons/dkde-ui" });
        // Its place icons (folders, home, trash), behind whatever icon theme is chosen.
        b.installDirectory(.{ .source_dir = b.path("icons/dkde-ui-places"), .install_dir = .prefix, .install_subdir = "share/icons/dkde-ui-places" });
    }
}

/// The manual pages (docs/manpages, Markdown) as roff under share/man/manN, so that `man dkde-term`
/// works. tools/md2roff.zig does the conversion (it keeps tables, which dkman's does not). A
/// one-program install carries that program's own pages (dkde-NAME.1 and NAME.toml.5).
fn addManPages(b: *std.Build, selection: Selection) void {
    const io = b.graph.io;
    var dir = b.root.root_dir.handle.openDir(io, "docs/manpages", .{ .iterate = true }) catch return;
    defer dir.close(io);

    const tool = b.addExecutable(.{ .name = "md2roff", .root_module = b.createModule(.{
        .root_source_file = b.path("tools/md2roff.zig"),
        .target = b.graph.host,
        .optimize = .Debug,
    }) });
    const run = b.addRunArtifact(tool);
    const out = run.addOutputDirectoryArg("man");
    var pages: std.ArrayList([]const u8) = .empty;
    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".md")) continue;
        if (std.mem.eql(u8, entry.name, "template.md")) continue;
        // NAME.N.md: N is the section.
        const stem = entry.name[0 .. entry.name.len - 3];
        const dot = std.mem.lastIndexOfScalar(u8, stem, '.') orelse continue;
        if (stem.len - dot != 2) continue;
        if (selection.single() and !ownPage(selection.names[0], stem[0..dot])) continue;
        pages.append(b.allocator, b.dupe(entry.name)) catch @panic("OOM");
    }
    if (pages.items.len == 0) return;
    for (pages.items) |name| run.addFileArg(b.path(b.fmt("docs/manpages/{s}", .{name})));
    for (pages.items) |name| {
        const stem = name[0 .. name.len - 3];
        const section = stem[stem.len - 1 ..];
        b.getInstallStep().dependOn(&b.addInstallFileWithDir(out.path(b, b.fmt("man{s}/{s}", .{ section, stem })), .prefix, b.fmt("share/man/man{s}/{s}", .{ section, stem })).step);
    }
}

/// Does the manual page `page` (file name without the section) belong to the program `app`?
fn ownPage(app: []const u8, page: []const u8) bool {
    var buf: [64]u8 = undefined;
    const prog = std.fmt.bufPrint(&buf, "dkde-{s}", .{app}) catch return false;
    if (std.mem.eql(u8, page, prog)) return true;
    var buf2: [64]u8 = undefined;
    const conf = std.fmt.bufPrint(&buf2, "{s}.toml", .{app}) catch return false;
    return std.mem.eql(u8, page, conf);
}

/// dkde-compositor and dkde-wm, from their own packages. A package is
/// configured, and its libraries looked for, only when it is being built.
fn addSessionPackages(ctx: *const Ctx, selection: Selection, strip: bool, test_step: *std.Build.Step) void {
    const b = ctx.b;
    const want_compositor = b.option(bool, "compositor", "Build dkde-compositor, which needs wlroots (default: true)") orelse true;
    const want_wm = b.option(bool, "wm", "Build dkde-wm, which needs X11 libraries (default: true)") orelse true;
    const wlroots = b.option([]const u8, "wlroots", "wlroots version for dkde-compositor: 0.19 (default) or 0.20") orelse "0.19";
    const protocols = b.option([]const u8, "wayland-protocols", "Folder with the wayland-protocols XML files, for dkde-compositor") orelse "/usr/share/wayland-protocols";

    const test_ipc = b.option(bool, "test-ipc", "Give dkde-compositor the socket tests look through (never for a release)") orelse false;
    // Naming one with -Dapp builds it whatever -Dcompositor and -Dwm say.
    if (selection.has("compositor") and (want_compositor or !selection.all)) {
        const dep = b.dependency("compositor", .{ .target = ctx.target, .optimize = ctx.optimize, .wlroots = wlroots, .@"wayland-protocols" = protocols, .@"test-ipc" = test_ipc });
        const exe = addPackageProgram(b, dep, "dkde-compositor", strip, test_step, "test-compositor");
        b.step("run-compositor", "Build and run dkde-compositor").dependOn(&b.addRunArtifact(exe).step);
    }
    if (selection.has("wm") and (want_wm or !selection.all)) {
        const dep = if (ctx.randr_prefix) |prefix|
            b.dependency("wm", .{ .target = ctx.target, .optimize = ctx.optimize, .@"xcb-randr-prefix" = prefix })
        else
            b.dependency("wm", .{ .target = ctx.target, .optimize = ctx.optimize });
        _ = addPackageProgram(b, dep, "dkde-wm", strip, test_step, "test-wm");
        // The login-manager entry for the X11 session.
        b.getInstallStep().dependOn(&b.addInstallFileWithDir(b.path("data/dkde-x11.desktop"), .prefix, "share/xsessions/dkde-x11.desktop").step);
    }
}

/// Installs a package's program and adds the package's tests to ours.
fn addPackageProgram(b: *std.Build, dep: *std.Build.Dependency, name: []const u8, strip: bool, test_step: *std.Build.Step, own_test_step: []const u8) *std.Build.Step.Compile {
    const exe = dep.artifact(name);
    exe.root_module.strip = strip;
    b.installArtifact(exe);
    const tests = &dep.builder.top_level_steps.get("test").?.step;
    test_step.dependOn(tests);
    b.step(own_test_step, b.fmt("Run the tests of {s}", .{name})).dependOn(tests);
    return exe;
}

/// The programs -Dapp chose.
const Selection = struct {
    all: bool,
    names: []const []const u8,

    fn parse(b: *std.Build, option: ?[]const u8) Selection {
        const text = option orelse return .{ .all = true, .names = &.{} };
        var names: std.ArrayList([]const u8) = .empty;
        var it = std.mem.tokenizeAny(u8, text, ", ");
        while (it.next()) |name| {
            if (std.mem.eql(u8, name, "all")) return .{ .all = true, .names = &.{} };
            if (!known(name)) {
                var list: std.ArrayList(u8) = .empty;
                inline for (programs) |p| list.print(b.allocator, " {s}", .{p[0]}) catch @panic("OOM");
                for (packages) |package| list.print(b.allocator, " {s}", .{package}) catch @panic("OOM");
                std.process.fatal("unknown -Dapp={s}; choose all or any of:{s}", .{ name, list.items });
            }
            names.append(b.allocator, name) catch @panic("OOM");
        }
        if (names.items.len == 0) return .{ .all = true, .names = &.{} };
        return .{ .all = false, .names = names.items };
    }

    fn known(name: []const u8) bool {
        inline for (programs) |p| if (std.mem.eql(u8, p[0], name)) return true;
        for (packages) |package| if (std.mem.eql(u8, package, name)) return true;
        return false;
    }

    fn has(self: Selection, name: []const u8) bool {
        if (self.all) return true;
        for (self.names) |n| if (std.mem.eql(u8, n, name)) return true;
        return false;
    }

    fn any(self: Selection, names: []const []const u8) bool {
        for (names) |n| if (self.has(n)) return true;
        return false;
    }

    /// One program chosen: install only its own data.
    fn single(self: Selection) bool {
        return !self.all and self.names.len == 1;
    }
};

fn installDataFile(b: *std.Build, file: []const u8) void {
    b.getInstallStep().dependOn(&b.addInstallFileWithDir(b.path(b.fmt("data/{s}", .{file})), .prefix, b.fmt("share/dkde/{s}", .{file})).step);
}

/// The page renderer of pdfrender-zig over modules of this build: its pdf-zig and
/// image decoder, so that a program has one of each, and the canvas to draw with
/// (cairo, or the package's own where there is none).
fn pdfRenderModule(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, dep: *std.Build.Dependency, imports: struct {
    pdf: *std.Build.Module,
    imgcodec: *std.Build.Module,
    canvas: *std.Build.Module,
}) *std.Build.Module {
    const mod = b.createModule(.{ .root_source_file = dep.path("src/render.zig"), .target = target, .optimize = optimize, .link_libc = true });
    mod.addImport("pdf", imports.pdf);
    mod.addImport("truetype", dep.module("truetype"));
    mod.addImport("imgcodec", imports.imgcodec);
    mod.addImport("canvas", imports.canvas);
    // JPEG 2000: built in on Windows, the system's OpenJPEG elsewhere.
    mod.addImport("openjpeg", dep.module("openjpeg"));
    mod.addImport("stb", dep.module("stb"));
    return mod;
}

/// `zig build pdfcompare`: one PDF page drawn with cairo, with pdfrender-zig's canvas,
/// and with that canvas on Windows (for Wine), as zig-out/bin/pdfpage-*. See tools/pdf-compare.
fn addPdfCompare(b: *std.Build, gobject: *std.Build.Dependency) void {
    const step = b.step("pdfcompare", "Build the cairo and z2d page drawers that tools/pdf-compare compares");
    const windows = b.resolveTargetQuery(.{ .cpu_arch = .x86_64, .os_tag = .windows, .abi = .gnu });
    const variants = [_]struct { name: []const u8, target: std.Build.ResolvedTarget, cairo: bool }{
        .{ .name = "pdfpage-cairo", .target = b.graph.host, .cairo = true },
        .{ .name = "pdfpage-z2d", .target = b.graph.host, .cairo = false },
        .{ .name = "pdfpage-win", .target = windows, .cairo = false },
    };
    const optimize: std.builtin.OptimizeMode = .ReleaseSafe;
    for (variants) |v| {
        const dep = b.dependency("pdfrender", .{ .target = v.target, .optimize = optimize });
        const imgcodec = b.createModule(.{ .root_source_file = b.path("src/imgcodec/root.zig"), .target = v.target, .optimize = optimize, .link_libc = true });
        imgcodec.addImport("zigimg", b.dependency("zigimg", .{ .target = v.target, .optimize = optimize }).module("zigimg"));
        const pdf = b.dependency("pdf", .{ .target = v.target, .optimize = optimize }).module("pdf");
        const canvas = if (v.cairo) gobject.module("cairo1") else dep.module("canvas");
        const render = pdfRenderModule(b, v.target, optimize, dep, .{ .pdf = pdf, .imgcodec = imgcodec, .canvas = canvas });
        if (v.cairo) render.linkSystemLibrary("cairo", .{});
        const mod = b.createModule(.{ .root_source_file = b.path("tools/pdf-compare/page.zig"), .target = v.target, .optimize = optimize, .link_libc = true });
        mod.addImport("pdfrender", render);
        mod.addImport("canvas", canvas);
        step.dependOn(&b.addInstallArtifact(b.addExecutable(.{ .name = v.name, .root_module = mod }), .{}).step);
    }
}

/// `zig build winpdf`: the standalone Windows PDF viewer (zig-out/bin/dkde-pdf.exe).
/// Opt-in, as wincal is. It draws with pdfrender-zig's canvas, having no cairo.
fn addWindowsPdf(b: *std.Build) void {
    const step = b.step("winpdf", "Build the standalone Windows PDF viewer (dkde-pdf.exe)");
    const target = b.resolveTargetQuery(.{ .cpu_arch = .x86_64, .os_tag = .windows, .abi = .gnu });
    // With safety checks: it reads files that anyone may have written.
    const optimize: std.builtin.OptimizeMode = .ReleaseSafe;
    const dep = b.dependency("pdfrender", .{ .target = target, .optimize = optimize });
    const imgcodec = b.createModule(.{ .root_source_file = b.path("src/imgcodec/root.zig"), .target = target, .optimize = optimize, .link_libc = true });
    imgcodec.addImport("zigimg", b.dependency("zigimg", .{ .target = target, .optimize = optimize }).module("zigimg"));
    const canvas = dep.module("canvas");
    const pdf = b.dependency("pdf", .{ .target = target, .optimize = optimize }).module("pdf");
    const mod = b.createModule(.{ .root_source_file = b.path("src/pdf/win.zig"), .target = target, .optimize = optimize, .strip = true, .link_libc = true });
    mod.addImport("pdfrender", pdfRenderModule(b, target, optimize, dep, .{ .pdf = pdf, .imgcodec = imgcodec, .canvas = canvas }));
    mod.addImport("pdf", pdf);
    mod.addImport("imgcodec", imgcodec); // named by session.zig's stamps, which are not offered here
    mod.addImport("canvas", canvas);
    mod.addImport("winui", b.createModule(.{ .root_source_file = b.path("src/winui/winui.zig"), .target = target, .optimize = optimize }));
    for ([_][]const u8{ "user32", "gdi32", "comdlg32", "comctl32", "kernel32", "shell32" }) |lib| mod.linkSystemLibrary(lib, .{});
    const exe = b.addExecutable(.{ .name = "dkde-pdf", .root_module = mod, .win32_manifest = b.path("src/pdf/dkde-pdf.manifest") });
    exe.subsystem = .windows;
    step.dependOn(&b.addInstallArtifact(exe, .{}).step);
}

/// `zig build wincal`: the standalone Windows calendar (zig-out/bin/rosquin-calendar.exe).
/// Opt-in only: it is not part of the default install (`zig build`), of `-Dapp=...` builds or
/// of `zig build test`; nothing compiles it unless this step is named.
/// One executable for 64-bit Windows with no GTK, no runtime and no data files;
/// it shares the calendar rules with dkde-calendar and has the glyph font built in.
fn addWindowsCalendar(b: *std.Build) void {
    const step = b.step("wincal", "Build the standalone Windows calendar (rosquin-calendar.exe)");
    const target = b.resolveTargetQuery(.{ .cpu_arch = .x86_64, .os_tag = .windows, .abi = .gnu });
    // With safety checks: it reads files and imports that anyone may have written.
    const rules = b.createModule(.{ .root_source_file = b.path("src/common/wincommon.zig"), .target = target, .optimize = .ReleaseSafe });
    const mod = b.createModule(.{ .root_source_file = b.path("src/calendar/win.zig"), .target = target, .optimize = .ReleaseSafe, .strip = true });
    rules.addImport("toml", b.dependency("toml", .{ .target = target, .optimize = .ReleaseSafe }).module("toml"));
    mod.addImport("common", rules);
    mod.addImport("winui", b.createModule(.{ .root_source_file = b.path("src/winui/winui.zig"), .target = target, .optimize = .ReleaseSafe }));
    mod.addAnonymousImport("rosquin-font", .{ .root_source_file = b.path("data/fonts/RosquinGlyphs.ttf") });
    mod.addAnonymousImport("calendar-defaults", .{ .root_source_file = b.path("data/calendar.toml") });
    mod.addAnonymousImport("branding", .{ .root_source_file = b.path("data/branding-128.bgra") });
    mod.addAnonymousImport("font-cjk", .{ .root_source_file = b.path("data/fonts/native/DroidSansFallbackSubset.ttf") });
    mod.addAnonymousImport("font-he", .{ .root_source_file = b.path("data/fonts/native/NotoSansHebrew-Regular.ttf") });
    mod.addAnonymousImport("font-et", .{ .root_source_file = b.path("data/fonts/native/NotoSansEthiopic-Regular.ttf") });
    mod.addAnonymousImport("font-cop", .{ .root_source_file = b.path("data/fonts/native/NotoSansCoptic-Regular.ttf") });
    mod.linkSystemLibrary("user32", .{});
    mod.linkSystemLibrary("comdlg32", .{});
    mod.linkSystemLibrary("gdi32", .{});
    mod.linkSystemLibrary("kernel32", .{});
    const exe = b.addExecutable(.{ .name = "rosquin-calendar", .root_module = mod });
    exe.subsystem = .windows;
    step.dependOn(&b.addInstallArtifact(exe, .{}).step);
}
