// SPDX-License-Identifier: GPL-2.0-or-later
//! The shared module of the GTK programs: everything in `core` plus the
//! widgets and stylesheet. Programs without a window import "core" instead.
//! See SPEC.md 4.2 and ai/DKDE-SPEC.md section 22.

const core = @import("core");

// Toolkit-free parts, re-exported so `common.config` and friends keep working.
pub const appdirs = core.appdirs;
pub const appimage = core.appimage;
pub const steamlinks = core.steamlinks;
pub const appinfo = core.appinfo;
pub const autostart = core.autostart;
pub const apps = core.apps;
pub const audio = core.audio;
pub const civil = core.civil;
pub const zones = core.zones;
pub const rosquin = core.rosquin;
pub const rrule = core.rrule;
pub const config = core.config;
pub const desktop = core.desktop;
pub const events = core.events;
pub const todos = core.todos;
pub const davxml = core.davxml;
pub const dav = core.dav;
pub const davsync = core.davsync;
pub const davdiscover = core.davdiscover;
pub const caldav = core.caldav;
pub const feeds = core.feeds;
pub const goa = core.goa;
pub const gcal = core.gcal;
pub const fsio = core.fsio;
pub const i18n = core.i18n;
pub const icons = core.icons;
pub const ics = core.ics;
pub const calsync = core.calsync;
pub const labwc = core.labwc;
pub const termkeys = core.termkeys;
pub const settingspages = @import("settingspages.zig");
pub const log = core.log;
pub const migrate = core.migrate;
pub const testtmp = core.testtmp;
pub const notify = core.notify;
pub const paths = core.paths;
pub const theme = core.theme;
pub const perf = core.perf;
pub const pixels = core.pixels;
pub const power = core.power;
pub const screenlock = core.screenlock;
pub const proc = core.proc;
pub const session = core.session;
pub const state = core.state;
pub const tomltext = core.tomltext;
pub const toolkits = core.toolkits;
pub const user = core.user;
pub const winmemory = core.winmemory;
pub const userdb = core.userdb;
pub const greetersync = @import("greetersync.zig");
pub const fmservice = @import("fmservice.zig");

// GTK parts.
pub const background = @import("background.zig");
pub const busybar = @import("busybar.zig");
pub const contextmenu = @import("contextmenu.zig");
pub const dialogs = @import("dialogs.zig");
pub const elevate = @import("elevate.zig");
pub const colorpicker = @import("colorpicker.zig");
pub const filepicker = @import("filepicker.zig");
pub const fontpicker = @import("fontpicker.zig");
pub const header = @import("header.zig");
pub const printdialog = @import("printdialog.zig");
pub const menubar = @import("menubar.zig");
pub const runapp = @import("runapp.zig");
pub const style = @import("style.zig");
pub const widgets = @import("widgets.zig");

pub const Config = core.Config;
pub const tr = core.tr;
pub const trn = core.trn;

test {
    @import("std").testing.refAllDecls(@This());
    _ = @import("background.zig");
}
