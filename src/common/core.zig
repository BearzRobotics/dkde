// SPDX-License-Identifier: GPL-2.0-or-later
//! dkde-core: what every DKDE program can use without a toolkit. Needs GLib
//! and GIO, but not GTK, so small programs (notifications, setup, the
//! Polkit agent) do not link it. Widgets and the shared stylesheet are in
//! `ui` (root.zig).
//!
//! Dependency rule: nothing here imports GTK or GDK.

pub const appdirs = @import("appdirs.zig");
pub const appimage = @import("appimage.zig");
pub const steamlinks = @import("steamlinks.zig");
pub const appinfo = @import("appinfo.zig");
pub const autostart = @import("autostart.zig");
pub const apps = @import("apps.zig");
pub const audio = @import("audio.zig");
pub const calsync = @import("calsync.zig");
pub const civil = @import("civil.zig");
pub const rosquin = @import("rosquin.zig");
pub const rrule = @import("rrule.zig");
pub const screenlock = @import("screenlock.zig");
pub const config = @import("config.zig");
pub const desktop = @import("desktop.zig");
pub const fsio = @import("fsio.zig");
pub const events = @import("events.zig");
pub const todos = @import("todos.zig");
pub const davxml = @import("davxml.zig");
pub const dav = @import("dav.zig");
pub const davsync = @import("davsync.zig");
pub const davdiscover = @import("davdiscover.zig");
pub const caldav = @import("caldav.zig");
pub const feeds = @import("feeds.zig");
pub const goa = @import("goa.zig");
pub const gcal = @import("gcal.zig");
pub const i18n = @import("i18n.zig");
pub const icons = @import("icons.zig");
pub const ics = @import("ics.zig");
pub const zones = @import("zones.zig");
pub const labwc = @import("labwc.zig");
pub const termkeys = @import("termkeys.zig");
pub const log = @import("log.zig");
pub const migrate = @import("migrate.zig");
pub const testtmp = @import("testtmp.zig");
pub const notify = @import("notify.zig");
pub const paths = @import("paths.zig");
pub const perf = @import("perf.zig");
pub const pixels = @import("pixels.zig");
pub const power = @import("power.zig");
pub const proc = @import("proc.zig");
pub const session = @import("session.zig");
pub const theme = @import("theme.zig");
pub const state = @import("state.zig");
pub const toolkits = @import("toolkits.zig");
pub const tomltext = @import("tomltext.zig");
pub const user = @import("user.zig");
pub const winmemory = @import("winmemory.zig");
pub const userdb = @import("userdb.zig");

pub const Config = config.Config;
pub const tr = i18n.tr;
pub const trn = i18n.trn;

test {
    @import("std").testing.refAllDecls(@This());
}
