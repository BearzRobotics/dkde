// SPDX-License-Identifier: GPL-2.0-or-later
//! Software's Firmware page: the devices `fwupd` knows, and installing the updates their makers publish.
//! Everything goes through `fwupdmgr`, whose daemon asks polkit for the right to flash (dkde's agent
//! answers), so nothing here runs as root. Without `fwupdmgr` the page is not offered.

const std = @import("std");
const common = @import("common");
const gio = @import("gio2");
const gobject = @import("gobject2");
const gtk = @import("gtk4");

const backend = @import("backend.zig");
const Store = @import("main.zig").Store;
const log = std.log.scoped(.store_firmware);

pub fn available() bool {
    return common.proc.hasProgram("fwupdmgr");
}

pub const Device = struct {
    DeviceId: []const u8 = "",
    Name: []const u8 = "",
    Vendor: []const u8 = "",
    Version: []const u8 = "",
    Flags: []const []const u8 = &.{},
    Releases: []const Release = &.{},

    fn has(self: Device, flag: []const u8) bool {
        for (self.Flags) |f| if (std.mem.eql(u8, f, flag)) return true;
        return false;
    }
};

pub const Release = struct {
    Version: []const u8 = "",
    Summary: []const u8 = "",
    Description: []const u8 = "",
};

const List = std.json.Parsed(struct { Devices: []const Device = &.{} });

fn parse(gpa: std.mem.Allocator, text: []const u8) ?List {
    return std.json.parseFromSlice(@FieldType(List, "value"), gpa, text, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch |err| {
        log.warn("fwupdmgr printed something else than expected: {s}", .{@errorName(err)});
        return null;
    };
}

/// A release description (AppStream's small HTML) as plain text.
fn plain(buf: []u8, html: []const u8) [:0]const u8 {
    var w = std.Io.Writer.fixed(buf[0 .. buf.len - 1]);
    var i: usize = 0;
    outer: while (i < html.len) {
        if (html[i] == '<') {
            const end = std.mem.indexOfScalarPos(u8, html, i, '>') orelse break;
            const tag = html[i + 1 .. end];
            if (std.mem.eql(u8, tag, "li")) w.writeAll("• ") catch break;
            if (std.mem.eql(u8, tag, "/p") or std.mem.eql(u8, tag, "/li")) w.writeByte('\n') catch break;
            i = end + 1;
            continue;
        }
        for ([_][2][]const u8{ .{ "&quot;", "\"" }, .{ "&apos;", "'" }, .{ "&lt;", "<" }, .{ "&gt;", ">" }, .{ "&amp;", "&" } }) |e| {
            if (std.mem.startsWith(u8, html[i..], e[0])) {
                w.writeAll(e[1]) catch break :outer;
                i += e[0].len;
                continue :outer;
            }
        }
        w.writeByte(html[i]) catch break;
        i += 1;
    }
    var n = w.end;
    while (n > 0 and !std.unicode.utf8ValidateSlice(buf[0..n])) n -= 1;
    while (n > 0 and buf[n - 1] == '\n') n -= 1;
    buf[n] = 0;
    return buf[0..n :0];
}

pub const State = struct {
    devices: ?List = null,
    updates: ?List = null,
    /// Commands still to come back.
    reading: u8 = 0,
    loaded: bool = false,
    /// What went wrong last, for the page.
    problem_buf: [300]u8 = undefined,
    problem: [:0]const u8 = "",
    /// The device the question is about, and its name.
    asked_id: [128]u8 = undefined,
    asked_id_len: usize = 0,
    asked_name: [160]u8 = undefined,
    asked_name_len: usize = 0,
    reboot: bool = false,

    pub fn deinit(self: *State) void {
        if (self.devices) |*d| d.deinit();
        if (self.updates) |*u| u.deinit();
    }
};

fn say(state: *State, text: []const u8) void {
    state.problem = backend.copyZ(&state.problem_buf, text);
}

/// Reads the devices and the updates known for them (no network: what `refresh` last fetched).
pub fn load(store: *Store) void {
    const state = &store.firmware;
    if (state.reading > 0) return;
    state.reading = 2;
    common.proc.run(Store, store.guard, &.{ "fwupdmgr", "get-devices", "--json" }, onDevices);
    common.proc.run(Store, store.guard, &.{ "fwupdmgr", "get-updates", "--json", "--no-unreported-check", "--no-metadata-check" }, onUpdates);
}

fn onDevices(store: *Store, ok: bool, out: []const u8) void {
    const state = &store.firmware;
    const next = if (ok) parse(store.allocator, out) else null;
    if (next) |n| {
        if (state.devices) |*d| d.deinit();
        state.devices = n;
    } else say(state, if (ok) "fwupdmgr's answer could not be read" else common.proc.lastError());
    done(store);
}

fn onUpdates(store: *Store, ok: bool, out: []const u8) void {
    const state = &store.firmware;
    if (state.updates) |*u| u.deinit();
    // "Nothing to update" is a failure to fwupdmgr (exit 2), so a failure here only means no list.
    state.updates = if (ok) parse(store.allocator, out) else null;
    done(store);
}

fn done(store: *Store) void {
    store.firmware.reading -= 1;
    if (store.firmware.reading > 0) return;
    store.firmware.loaded = true;
    store.redrawFirmware();
    if (@import("glib2").getenv("DKDE_STORE_FIRMWARE_UPDATE") != null and !hook_done) {
        hook_done = true;
        const updates = store.firmware.updates orelse return;
        if (updates.value.Devices.len > 0) ask(store, updates.value.Devices[0]);
    }
}

var hook_done = false;

fn onCheck(button: *gtk.Button, store: *Store) callconv(.c) void {
    button.as(gtk.Widget).setSensitive(0);
    button.setLabel(common.tr("Checking…"));
    store.firmware.problem = "";
    common.proc.run(Store, store.guard, &.{ "fwupdmgr", "refresh", "--force" }, onRefreshed);
}

fn onRefreshed(store: *Store, ok: bool, _: []const u8) void {
    if (!ok) say(&store.firmware, common.proc.lastError());
    load(store);
    store.redrawFirmware();
}

/// The button's name is the device's place in the updates list.
fn onUpdate(button: *gtk.Button, store: *Store) callconv(.c) void {
    const i = std.fmt.parseInt(usize, std.mem.span(button.as(gtk.Widget).getName()), 10) catch return;
    const updates = store.firmware.updates orelse return;
    if (i < updates.value.Devices.len) ask(store, updates.value.Devices[i]);
}

fn ask(store: *Store, device: Device) void {
    if (store.busy) return;
    const state = &store.firmware;
    if (device.DeviceId.len == 0 or device.DeviceId.len > state.asked_id.len or device.DeviceId[0] == '-') return;
    @memcpy(state.asked_id[0..device.DeviceId.len], device.DeviceId);
    state.asked_id_len = device.DeviceId.len;
    state.asked_name_len = backend.copyZ(&state.asked_name, device.Name).len;
    state.reboot = device.has("needs-reboot") or device.has("needs-shutdown");
    var buf: [256]u8 = undefined;
    const title = backend.fitPrintZ(&buf, "{s} {s}?", .{ common.tr("Update the firmware of"), device.Name });
    common.dialogs.choose(store.window.as(gtk.Window), title, common.tr("Plug in the power supply first. Do not turn the computer off or unplug the device until the update has finished: interrupting it can leave the device unusable. Some updates finish only after a restart."), &.{ common.tr("Cancel"), common.tr("Update firmware") }, 0, Store, onAnswer, store);
}

fn onAnswer(store: *Store, answer: c_int) void {
    const state = &store.firmware;
    if (answer != 1 or store.busy) return;
    const id = state.asked_id[0..state.asked_id_len];
    state.problem = "";
    var buf: [256]u8 = undefined;
    // fwupd cannot be interrupted safely: there is no Cancel.
    store.beginFirmware(backend.fitPrintZ(&buf, "{s} {s}…", .{ common.tr("Updating the firmware of"), state.asked_name[0..state.asked_name_len] }));
    common.proc.run(Store, store.guard, &.{ "fwupdmgr", "update", id, "--assume-yes", "--no-reboot-check" }, onUpdated);
}

fn onUpdated(store: *Store, ok: bool, out: []const u8) void {
    const state = &store.firmware;
    var buf: [256]u8 = undefined;
    const text = backend.fitPrintZ(&buf, "{s}: {s}", .{ state.asked_name[0..state.asked_name_len], if (!ok)
        common.tr("the firmware was not updated")
    else if (state.reboot)
        common.tr("restart the computer to finish the firmware update")
    else
        common.tr("firmware updated") });
    if (!ok) say(state, common.proc.lastError());
    store.endFirmware(ok, text, out);
}

fn put(box: *gtk.Box, content: [:0]const u8, class: ?[:0]const u8) void {
    const l = gtk.Label.new(content);
    l.setXalign(0);
    l.setWrap(1);
    l.setWrapMode(.word_char);
    l.setMaxWidthChars(60);
    if (class) |c| l.as(gtk.Widget).addCssClass(c);
    box.append(l.as(gtk.Widget));
}

pub fn page(store: *Store, box: *gtk.Box) void {
    const state = &store.firmware;
    var buf: [1200]u8 = undefined;
    put(box, common.tr("Firmware"), "title-2");
    put(box, common.tr("Updates that device makers publish through the Linux Vendor Firmware Service. Not every device is covered."), "dim-label");
    const check = gtk.Button.newWithLabel(common.tr("Check for new firmware"));
    check.as(gtk.Widget).setHalign(.start);
    check.as(gtk.Widget).setSensitive(@intFromBool(!store.busy and state.reading == 0));
    _ = gtk.Button.signals.clicked.connect(check, *Store, &onCheck, store, .{});
    box.append(check.as(gtk.Widget));
    if (state.problem.len > 0) put(box, state.problem, "error");
    if (!state.loaded) return put(box, common.tr("Reading the devices…"), "dim-label");

    put(box, common.tr("Available updates"), "dkde-store-heading");
    const updates: []const Device = if (state.updates) |u| u.value.Devices else &.{};
    var shown: usize = 0;
    for (updates, 0..) |d, i| {
        if (d.Releases.len == 0) continue;
        shown += 1;
        const release = d.Releases[0];
        const card = gtk.Box.new(.vertical, 4);
        card.as(gtk.Widget).addCssClass("dkde-card");
        put(card, backend.fitPrintZ(&buf, "{s}", .{d.Name}), "heading");
        put(card, backend.fitPrintZ(&buf, "{s} → {s}", .{ d.Version, release.Version }), null);
        if (release.Summary.len > 0) put(card, backend.fitPrintZ(&buf, "{s}", .{release.Summary}), "dim-label");
        if (release.Description.len > 0) put(card, plain(&buf, release.Description), null);
        const button = gtk.Button.newWithLabel(common.tr("Update firmware"));
        button.as(gtk.Widget).setHalign(.start);
        button.as(gtk.Widget).setSensitive(@intFromBool(!store.busy));
        var ib: [24]u8 = undefined;
        button.as(gtk.Widget).setName(backend.fitPrintZ(&ib, "{d}", .{i}));
        _ = gtk.Button.signals.clicked.connect(button, *Store, &onUpdate, store, .{});
        card.append(button.as(gtk.Widget));
        box.append(card.as(gtk.Widget));
    }
    if (shown == 0) put(box, common.tr("No updates are known. \u{201c}Check for new firmware\u{201d} asks the service again."), "dim-label");

    put(box, common.tr("Devices"), "dkde-store-heading");
    const devices: []const Device = if (state.devices) |d| d.value.Devices else &.{};
    for (devices) |d| {
        if (!d.has("updatable")) continue;
        put(box, backend.fitPrintZ(&buf, "{s}  ·  {s}  ·  {s}", .{ d.Name, d.Vendor, d.Version }), null);
    }
}

test "devices and releases are read" {
    var list = parse(std.testing.allocator,
        \\{"Devices": [{"Name": "UEFI dbx", "DeviceId": "abc", "Version": "1", "Flags": ["updatable", "needs-reboot"],
        \\  "Releases": [{"Version": "2", "Description": "<p>A &quot;fix&quot;.</p><ul><li>One</li></ul>"}], "Extra": 1}]}
    ).?;
    defer list.deinit();
    const d = list.value.Devices[0];
    try std.testing.expect(d.has("needs-reboot") and !d.has("internal"));
    var buf: [100]u8 = undefined;
    try std.testing.expectEqualStrings("A \"fix\".\n• One", plain(&buf, d.Releases[0].Description));
    try std.testing.expect(parse(std.testing.allocator, "nothing") == null);
}
