// SPDX-License-Identifier: GPL-2.0-or-later
//! The Network page when NetworkManager is running (an optional backend: dkde works without it,
//! see hwpages.NetworkPage). Everything goes through `nmcli`, so there is no D-Bus code here and
//! no password is kept: a Wi-Fi password is handed to NetworkManager, which stores it.
//!
//! One page: the devices, the Wi-Fi radio and the networks in range, and the saved connections
//! (Wi-Fi and wired) with a details form for each: automatic or fixed IPv4 and IPv6 addresses,
//! gateway and DNS servers, and whether to connect automatically.
//!
//! Changing a connection is `nmcli connection modify`; the connection is brought up again so
//! the change takes effect only if it was already connected. Nothing is changed until Save.

const std = @import("std");
const glib = @import("glib2");
const gobject = @import("gobject2");
const gio = @import("gio2");
const gtk = @import("gtk4");
const common = @import("common");

const c_locale = @import("hardware.zig").c_locale;
const hw = @import("hardware.zig");
const hp = @import("hwpages.zig");
const Poll = @import("poll.zig").Poll;
const win = @import("window.zig");
const np = @import("netparse.zig");
const SettingsWindow = win.SettingsWindow;

const gpa = std.heap.c_allocator;

/// True when NetworkManager is installed and running (asked once, when the page is built; the
/// answer comes back in a few milliseconds).
pub fn available() bool {
    if (!hw.hasProgram("nmcli")) return false;
    const out = win.captureBriefly(gpa, "env LC_ALL=C.UTF-8 LANGUAGE= nmcli -t -f RUNNING general") orelse return false;
    defer gpa.free(out);
    return std.mem.startsWith(u8, out, "running");
}

const methods = [_][:0]const u8{ "auto", "manual", "disabled" };
const method_names = [_]?[*:0]const u8{ "Automatic (DHCP)", "Fixed address", "Off", null };

pub const NmPage = struct {
    window: *SettingsWindow,
    guard: *hw.Guard(NmPage) = undefined,
    status: *gtk.Label,
    /// What the last action did or why it failed. Separate from `status` (the device list), which
    /// every refresh rewrites: a message sharing that label was gone before it could be read.
    message: *gtk.Label,
    wifi_switch: *gtk.Switch,
    syncing: bool = false,
    wifi_box: *gtk.Box,
    saved_box: *gtk.Box,
    /// The VPN profiles (WireGuard, OpenVPN and the like), apart from the other saved connections.
    vpn_box: *gtk.Box,
    wifi_arena: std.heap.ArenaAllocator,
    saved_arena: std.heap.ArenaAllocator,
    dev_arena: std.heap.ArenaAllocator,
    /// The Wi-Fi interface (for Disconnect), from the device list.
    wifi_device: ?[]const u8 = null,
    /// The first wired interface, for "Add wired profile".
    eth_device: ?[]const u8 = null,
    pending_ssid: ?[]u8 = null,
    /// An attempt has not answered yet. Another Connect is ignored until it does, so that a password
    /// asked for afterwards belongs to the network it is typed for.
    wifi_connecting: bool = false,
    vpn_connecting: bool = false,
    /// The VPN being connected, for the password it may ask for.
    pending_vpn: ?[]u8 = null,
    /// The connection whose details are being fetched or saved.
    edit_uuid: ?[]u8 = null,
    /// Settings are being read or written for `edit_uuid`.
    edit_pending: bool = false,
    edit_active: bool = false,
    /// The profile being edited is a VPN: the form then offers to send all traffic through it.
    edit_vpn: bool = false,
    /// The page is on screen: while it is, a timer looks again, because another program (nmcli, a tray applet,
    /// the other half of a VPN import) can add, remove or connect a profile.
    poll: Poll = undefined,
    /// What the list of connections said last: a look that finds the same leaves the rows alone, so a button
    /// is not replaced while the pointer is on it.
    last_saved: ?[]u8 = null,
    /// A timer look has not been answered yet (devices, connections): the next tick waits instead of starting
    /// more nmcli processes behind one that hangs. After `max_waits` ticks it asks again anyway.
    tick_waiting: u8 = 0,

    const max_waits = 12;

    pub fn build(window: *SettingsWindow) *gtk.Box {
        const page = win.SettingsWindow.newPage(common.tr("Network"));
        const self = gpa.create(NmPage) catch @panic("OOM");
        self.* = .{
            .window = window,
            .status = gtk.Label.new(""),
            .message = gtk.Label.new(""),
            .wifi_switch = gtk.Switch.new(),
            .wifi_box = gtk.Box.new(.vertical, 8),
            .saved_box = gtk.Box.new(.vertical, 8),
            .vpn_box = gtk.Box.new(.vertical, 8),
            .wifi_arena = std.heap.ArenaAllocator.init(gpa),
            .saved_arena = std.heap.ArenaAllocator.init(gpa),
            .dev_arena = std.heap.ArenaAllocator.init(gpa),
        };
        self.guard = hw.Guard(NmPage).create(self);
        self.poll = .{ .seconds = 5, .tick = onTick, .data = self };
        self.status.setXalign(0);
        self.status.setWrap(1);
        self.status.as(gtk.Widget).addCssClass("dim-label");
        page.append(self.status.as(gtk.Widget));
        self.message.setXalign(0);
        self.message.setWrap(1);
        self.message.setSelectable(1);
        self.message.as(gtk.Widget).addCssClass("error");
        self.message.as(gtk.Widget).setVisible(0);
        page.append(self.message.as(gtk.Widget));
        _ = gtk.Switch.signals.state_set.connect(self.wifi_switch, *NmPage, &onWifiSwitch, self, .{});
        win.SettingsWindow.addRow(page, common.tr("Wi-Fi"), self.wifi_switch.as(gtk.Widget));
        const rescan = hp.button(NmPage, self, common.tr("Refresh networks"), onRescan, "", "");
        rescan.as(gtk.Widget).setHalign(.start);
        page.append(rescan.as(gtk.Widget));
        const hidden = hp.button(NmPage, self, common.tr("Connect to a hidden network\u{2026}"), onHidden, "", "");
        hidden.as(gtk.Widget).setHalign(.start);
        page.append(hidden.as(gtk.Widget));
        page.append(heading(common.tr("Wi-Fi networks")).as(gtk.Widget));
        page.append(self.wifi_box.as(gtk.Widget));
        page.append(heading(common.tr("Saved connections")).as(gtk.Widget));
        const hint = gtk.Label.new(common.tr("Edit a connection to give it a fixed address, gateway or DNS servers. Forget removes it, with its saved password."));
        hint.setXalign(0);
        hint.setWrap(1);
        hint.as(gtk.Widget).addCssClass("dim-label");
        page.append(hint.as(gtk.Widget));
        page.append(self.saved_box.as(gtk.Widget));
        const wired = hp.button(NmPage, self, common.tr("Add wired profile\u{2026}"), onAddWired, "", "");
        wired.as(gtk.Widget).setHalign(.start);
        page.append(wired.as(gtk.Widget));
        page.append(heading(common.tr("VPN")).as(gtk.Widget));
        const vpn_hint = gtk.Label.new(common.tr("Import a WireGuard (.conf) or OpenVPN (.ovpn) file; NetworkManager keeps the profile and its password. OpenVPN needs the NetworkManager OpenVPN plug-in installed."));
        vpn_hint.setXalign(0);
        vpn_hint.setWrap(1);
        vpn_hint.as(gtk.Widget).addCssClass("dim-label");
        page.append(vpn_hint.as(gtk.Widget));
        const import_button = hp.button(NmPage, self, common.tr("Import from file\u{2026}"), onImportVpn, "", "");
        import_button.as(gtk.Widget).setHalign(.start);
        page.append(import_button.as(gtk.Widget));
        page.append(self.vpn_box.as(gtk.Widget));
        _ = gtk.Widget.signals.destroy.connect(page, *NmPage, &onDestroy, self, .{});
        _ = gtk.Widget.signals.map.connect(page, *NmPage, &onMap, self, .{});
        _ = gtk.Widget.signals.unmap.connect(page, *NmPage, &onUnmap, self, .{});
        return page;
    }

    fn heading(text: [:0]const u8) *gtk.Label {
        const l = gtk.Label.new(text);
        l.setXalign(0);
        l.as(gtk.Widget).addCssClass("title-4");
        l.as(gtk.Widget).setMarginTop(14);
        return l;
    }

    fn onDestroy(_: *gtk.Box, self: *NmPage) callconv(.c) void {
        self.guard.kill();
        self.poll.stop();
        if (self.last_saved) |t| gpa.free(t);
        self.wifi_arena.deinit();
        self.saved_arena.deinit();
        self.dev_arena.deinit();
        if (self.pending_ssid) |s| gpa.free(s);
        if (self.pending_vpn) |s| gpa.free(s);
        if (self.edit_uuid) |s| gpa.free(s);
        gpa.destroy(self);
    }

    fn onMap(_: *gtk.Box, self: *NmPage) callconv(.c) void {
        self.refresh();
        self.poll.start();
    }

    fn onUnmap(_: *gtk.Box, self: *NmPage) callconv(.c) void {
        self.poll.stop();
    }

    /// Looks again at the devices and the saved connections (not the Wi-Fi list, which reorders by signal
    /// strength under the pointer, and which has its own button).
    fn onTick(data: *anyopaque) void {
        const self: *NmPage = @ptrCast(@alignCast(data));
        if (self.tick_waiting > 0 and self.tick_waiting < max_waits) {
            self.tick_waiting += 1;
            return;
        }
        self.tick_waiting = 1;
        hw.run(NmPage, self.guard, &(c_locale ++ [_][]const u8{ "nmcli", "-t", "-f", "DEVICE,TYPE,STATE,CONNECTION", "device", "status" }), onDevices);
        hw.run(NmPage, self.guard, &(c_locale ++ [_][]const u8{ "nmcli", "-t", "-f", "NAME,UUID,TYPE,DEVICE", "connection", "show" }), onSaved);
    }

    fn say(self: *NmPage, text: []const u8) void {
        var buf: [400]u8 = undefined;
        self.status.setText(std.fmt.bufPrintSentinel(&buf, "{s}", .{text}, 0) catch "");
    }

    fn refresh(self: *NmPage) void {
        hw.run(NmPage, self.guard, &(c_locale ++ [_][]const u8{ "nmcli", "-t", "-f", "DEVICE,TYPE,STATE,CONNECTION", "device", "status" }), onDevices);
        hw.run(NmPage, self.guard, &(c_locale ++ [_][]const u8{ "nmcli", "radio", "wifi" }), onRadio);
        hw.run(NmPage, self.guard, &(c_locale ++ [_][]const u8{ "nmcli", "-t", "-f", "IN-USE,SSID,SIGNAL,SECURITY", "device", "wifi", "list", "--rescan", "no" }), onWifi);
        hw.run(NmPage, self.guard, &(c_locale ++ [_][]const u8{ "nmcli", "-t", "-f", "NAME,UUID,TYPE,DEVICE", "connection", "show" }), onSaved);
    }

    /// Shows `text` under the device list (nothing hides it until the next action).
    fn tell(self: *NmPage, text: []const u8) void {
        var buf: [600]u8 = undefined;
        self.message.setText(std.fmt.bufPrintSentinel(&buf, "{s}", .{text}, 0) catch "");
        self.message.as(gtk.Widget).setVisible(@intFromBool(text.len > 0));
    }

    /// Whether the command that just failed did so because the user may not do this (not a wrong or
    /// missing password), or because the network is not there: a password would not help either way.
    fn isPlainFailure(why: []const u8) bool {
        for ([_][]const u8{ "privileges", "not authorized", "not authorised", "permission denied", "policy prevents", "no network with ssid", "not found", "does not exist" }) |needle| {
            if (std.ascii.findIgnoreCase(why, needle) != null) return true;
        }
        return false;
    }

    fn isPermission(why: []const u8) bool {
        for ([_][]const u8{ "privileges", "not authorized", "not authorised", "permission denied", "policy prevents" }) |needle| {
            if (std.ascii.findIgnoreCase(why, needle) != null) return true;
        }
        return false;
    }

    /// Shows why the command whose callback is running failed (what it said on standard error).
    fn failure(self: *NmPage, what: []const u8) void {
        var buf: [600]u8 = undefined;
        const why = common.proc.lastError();
        const text = if (isPermission(why))
            std.fmt.bufPrint(&buf, "{s}: {s}. This account is not allowed to change network connections.", .{ what, why }) catch what
        else if (why.len > 0)
            std.fmt.bufPrint(&buf, "{s}: {s}", .{ what, why }) catch what
        else
            what;
        self.tell(text);
    }

    fn onRescan(self: *NmPage, _: []const u8, _: []const u8) void {
        hw.run(NmPage, self.guard, &(c_locale ++ [_][]const u8{ "nmcli", "device", "wifi", "rescan" }), onChanged);
    }

    /// After any command that changes something: look again.
    fn onChanged(self: *NmPage, ok: bool, _: []const u8) void {
        if (!ok) self.failure(common.tr("NetworkManager refused that"));
        self.refresh();
    }

    fn onDevices(self: *NmPage, ok: bool, out: []const u8) void {
        if (!ok) return self.failure(common.tr("Cannot reach NetworkManager"));
        _ = self.dev_arena.reset(.retain_capacity);
        const a = self.dev_arena.allocator();
        const devs = np.parseDevices(a, out) catch return;
        self.wifi_device = null;
        self.eth_device = null;
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(gpa);
        for (devs) |d| {
            if (std.mem.eql(u8, d.kind, "wifi") and self.wifi_device == null) self.wifi_device = d.name;
            if (std.mem.eql(u8, d.kind, "ethernet") and self.eth_device == null) self.eth_device = d.name;
            text.print(gpa, "{s} ({s}): {s}{s}{s}\n", .{ d.name, np.kindName(d.kind), d.state, if (d.connection.len > 0) " \u{2014} " else "", d.connection }) catch return;
        }
        self.say(std.mem.trim(u8, text.items, "\n"));
    }

    fn onRadio(self: *NmPage, ok: bool, out: []const u8) void {
        if (!ok) return;
        self.syncing = true;
        self.wifi_switch.setActive(@intFromBool(std.mem.startsWith(u8, std.mem.trim(u8, out, " \n"), "enabled")));
        self.syncing = false;
    }

    fn onWifiSwitch(_: *gtk.Switch, state: c_int, self: *NmPage) callconv(.c) c_int {
        if (self.syncing) return 0;
        hw.run(NmPage, self.guard, &(c_locale ++ [_][]const u8{ "nmcli", "radio", "wifi", if (state != 0) "on" else "off" }), onChanged);
        return 0;
    }

    // ---- Wi-Fi networks --------------------------------------------------------------------

    fn onWifi(self: *NmPage, ok: bool, out: []const u8) void {
        hp.clear(self.wifi_box);
        _ = self.wifi_arena.reset(.retain_capacity);
        if (!ok) return;
        const nets = np.parseWifi(self.wifi_arena.allocator(), out) catch return;
        if (nets.len == 0) _ = hp.note(self.wifi_box, common.tr("No Wi-Fi networks found."));
        for (nets) |n| {
            var title_buf: [160]u8 = undefined;
            const title = std.fmt.bufPrintSentinel(&title_buf, "{s}", .{n.ssid}, 0) catch continue;
            var desc_buf: [64]u8 = undefined;
            const secured = np.isSecured(n.security);
            const desc = std.fmt.bufPrintSentinel(&desc_buf, "Signal {d}%{s}{s}", .{ n.signal, if (secured) ", secured" else ", open", if (n.in_use) ", connected" else "" }, 0) catch continue;
            const btn = if (n.in_use)
                hp.button(NmPage, self, common.tr("Disconnect"), onDisconnect, n.ssid, "")
            else
                hp.button(NmPage, self, common.tr("Connect"), onConnect, n.ssid, if (secured) "secured" else "");
            win.SettingsWindow.addRowDesc(self.wifi_box, title, desc, btn.as(gtk.Widget));
        }
    }

    fn onDisconnect(self: *NmPage, _: []const u8, _: []const u8) void {
        const dev = self.wifi_device orelse return;
        hw.run(NmPage, self.guard, &(c_locale ++ [_][]const u8{ "nmcli", "device", "disconnect", dev }), onChanged);
    }

    /// A saved profile (or an open network) is tried first; the password is asked for only when
    /// that fails on a secured network.
    fn onConnect(self: *NmPage, ssid: []const u8, secured: []const u8) void {
        if (self.wifi_connecting) return;
        self.wifi_connecting = true;
        if (self.pending_ssid) |s| gpa.free(s);
        self.pending_ssid = gpa.dupe(u8, ssid) catch {
            self.wifi_connecting = false;
            return;
        };
        self.tell(common.tr("Connecting\u{2026}"));
        hw.run(NmPage, self.guard, &(c_locale ++ [_][]const u8{ "nmcli", "device", "wifi", "connect", ssid }), if (secured.len > 0) onTriedSecured else onTriedOpen);
    }

    fn onTriedOpen(self: *NmPage, ok: bool, _: []const u8) void {
        self.wifi_connecting = false;
        if (ok) self.tell("") else self.failure(common.tr("Could not connect to that network"));
        self.refresh();
    }

    fn onTriedSecured(self: *NmPage, ok: bool, _: []const u8) void {
        self.wifi_connecting = false;
        if (ok) {
            self.tell("");
            return self.refresh();
        }
        // Not allowed, or the network is gone: a password would not help, so say so instead of asking.
        if (isPlainFailure(common.proc.lastError())) {
            self.failure(common.tr("Could not connect"));
            return self.refresh();
        }
        self.tell("");
        var title_buf: [200]u8 = undefined;
        const title = std.fmt.bufPrintSentinel(&title_buf, "{s}: {s}", .{ common.tr("Wi-Fi password"), self.pending_ssid orelse "" }, 0) catch common.tr("Wi-Fi password");
        hp.openForm(NmPage, self.window.window.as(gtk.Window), self, title, common.tr("Connect"), &.{.{ .label = common.tr("Password"), .secret = true }}, onPassword);
    }

    /// The password goes to nmcli on its standard input (--ask), never on the command line where
    /// other local users could read it; NetworkManager then stores it itself. nmcli reads a line, so
    /// the password is sent with its newline, and the copy is wiped afterwards.
    fn onPassword(self: *NmPage, values: []const []const u8) void {
        const ssid = self.pending_ssid orelse return;
        self.tell(common.tr("Connecting\u{2026}"));
        const line = gpa.alloc(u8, values[0].len + 1) catch return;
        defer {
            std.crypto.secureZero(u8, line);
            gpa.free(line);
        }
        @memcpy(line[0..values[0].len], values[0]);
        line[values[0].len] = '\n';
        self.wifi_connecting = true;
        hw.runInput(NmPage, self.guard, &(c_locale ++ [_][]const u8{ "nmcli", "--ask", "device", "wifi", "connect", ssid }), line, onPasswordTried);
    }

    /// A network that does not announce its name: the name is typed, and `hidden yes` makes NetworkManager
    /// probe for it. The password goes through standard input as above; an open network never asks for it.
    fn onHidden(self: *NmPage, _: []const u8, _: []const u8) void {
        if (self.wifi_device == null) return self.tell(common.tr("There is no Wi-Fi adapter."));
        hp.openForm(NmPage, self.window.window.as(gtk.Window), self, common.tr("Hidden network"), common.tr("Connect"), &.{
            .{ .label = common.tr("Network name") },
            .{ .label = common.tr("Password (leave empty for an open network)"), .secret = true },
        }, onHiddenForm);
    }

    fn onHiddenForm(self: *NmPage, values: []const []const u8) void {
        if (self.wifi_connecting) return;
        const ssid = values[0];
        np.checkName(ssid) catch |e| return self.tell(np.describeName(e));
        const line = gpa.alloc(u8, values[1].len + 1) catch return;
        defer {
            std.crypto.secureZero(u8, line);
            gpa.free(line);
        }
        @memcpy(line[0..values[1].len], values[1]);
        line[values[1].len] = '\n';
        self.tell(common.tr("Connecting\u{2026}"));
        self.wifi_connecting = true;
        hw.runInput(NmPage, self.guard, &(c_locale ++ [_][]const u8{ "nmcli", "--ask", "device", "wifi", "connect", ssid, "hidden", "yes" }), line, onPasswordTried);
    }

    /// A wired interface with no profile has none to Edit: NetworkManager makes "Wired connection 1" itself
    /// only when the cable is plugged in, so one can be made by hand here, to give it a fixed address.
    fn onAddWired(self: *NmPage, _: []const u8, _: []const u8) void {
        if (self.eth_device == null) return self.tell(common.tr("There is no wired adapter."));
        hp.openForm(NmPage, self.window.window.as(gtk.Window), self, common.tr("Wired profile"), common.tr("Add"), &.{.{ .label = common.tr("Name") }}, onAddWiredForm);
    }

    fn onAddWiredForm(self: *NmPage, values: []const []const u8) void {
        const dev = self.eth_device orelse return;
        np.checkName(values[0]) catch |e| return self.tell(np.describeName(e));
        hw.run(NmPage, self.guard, &(c_locale ++ [_][]const u8{ "nmcli", "connection", "add", "type", "ethernet", "ifname", dev, "con-name", values[0] }), onChanged);
    }

    fn onPasswordTried(self: *NmPage, ok: bool, out: []const u8) void {
        self.wifi_connecting = false;
        self.tellTried(ok, out);
    }

    fn onVpnPasswordTried(self: *NmPage, ok: bool, out: []const u8) void {
        self.vpn_connecting = false;
        self.tellTried(ok, out);
    }

    fn tellTried(self: *NmPage, ok: bool, _: []const u8) void {
        if (ok) self.tell("") else self.failure(common.tr("Could not connect"));
        self.refresh();
    }

    // ---- saved connections -----------------------------------------------------------------

    fn onSaved(self: *NmPage, ok: bool, out: []const u8) void {
        self.tick_waiting = 0;
        if (ok) {
            if (self.last_saved) |old| {
                if (std.mem.eql(u8, old, out)) return;
                gpa.free(old);
            }
            self.last_saved = gpa.dupe(u8, out) catch null;
        } else if (self.last_saved) |old| {
            // The lists are emptied below, so the same answer as before must fill them again.
            gpa.free(old);
            self.last_saved = null;
        }
        hp.clear(self.saved_box);
        hp.clear(self.vpn_box);
        _ = self.saved_arena.reset(.retain_capacity);
        if (!ok) return;
        const conns = np.parseConnections(self.saved_arena.allocator(), out) catch return;
        var others: usize = 0;
        var vpns: usize = 0;
        for (conns) |c| if (np.isVpn(c.kind)) {
            vpns += 1;
        } else {
            others += 1;
        };
        if (others == 0) _ = hp.note(self.saved_box, common.tr("No saved connections."));
        if (vpns == 0) _ = hp.note(self.vpn_box, common.tr("No VPN profiles."));
        for (conns) |c| {
            if (np.isVpn(c.kind)) {
                var vtitle_buf: [200]u8 = undefined;
                const vtitle = std.fmt.bufPrintSentinel(&vtitle_buf, "{s}", .{c.name}, 0) catch continue;
                var vdesc_buf: [96]u8 = undefined;
                const vdesc = std.fmt.bufPrintSentinel(&vdesc_buf, "{s}{s}", .{ np.kindName(c.kind), if (c.device.len > 0) " \u{00b7} connected" else " \u{00b7} not connected" }, 0) catch continue;
                const vtoggle = if (c.device.len > 0)
                    hp.button(NmPage, self, common.tr("Disconnect"), onDown, c.uuid, "")
                else
                    hp.button(NmPage, self, common.tr("Connect"), onUpVpn, c.uuid, "");
                const vedit = hp.button(NmPage, self, common.tr("Edit\u{2026}"), onEditVpn, c.uuid, if (c.device.len > 0) "active" else "");
                const vforget = hp.button(NmPage, self, common.tr("Forget"), onForget, c.uuid, c.name);
                vforget.as(gtk.Widget).addCssClass("destructive-action");
                win.SettingsWindow.addRowDesc(self.vpn_box, vtitle, vdesc, hp.buttonRow(&.{ vedit, vtoggle, vforget }).as(gtk.Widget));
                continue;
            }
            var title_buf: [200]u8 = undefined;
            const title = std.fmt.bufPrintSentinel(&title_buf, "{s}", .{c.name}, 0) catch continue;
            var desc_buf: [96]u8 = undefined;
            const desc = std.fmt.bufPrintSentinel(&desc_buf, "{s}{s}{s}", .{ np.kindName(c.kind), if (c.device.len > 0) " \u{00b7} connected on " else " \u{00b7} not connected", c.device }, 0) catch continue;
            const edit = hp.button(NmPage, self, common.tr("Edit\u{2026}"), onEdit, c.uuid, if (c.device.len > 0) "active" else "");
            const toggle = if (c.device.len > 0)
                hp.button(NmPage, self, common.tr("Disconnect"), onDown, c.uuid, "")
            else
                hp.button(NmPage, self, common.tr("Connect"), onUp, c.uuid, "");
            const forget = hp.button(NmPage, self, common.tr("Forget"), onForget, c.uuid, c.name);
            forget.as(gtk.Widget).addCssClass("destructive-action");
            win.SettingsWindow.addRowDesc(self.saved_box, title, desc, hp.buttonRow(&.{ edit, toggle, forget }).as(gtk.Widget));
        }
    }

    fn onUp(self: *NmPage, uuid: []const u8, _: []const u8) void {
        self.tell(common.tr("Connecting\u{2026}"));
        hw.run(NmPage, self.guard, &(c_locale ++ [_][]const u8{ "nmcli", "connection", "up", uuid }), onChanged);
    }

    // ---- VPN -------------------------------------------------------------------------------

    /// Connecting a VPN: tried without a password first (NetworkManager may have it saved); when it says a
    /// secret is missing, the password is asked for once and sent to nmcli on its standard input.
    fn onUpVpn(self: *NmPage, uuid: []const u8, _: []const u8) void {
        if (self.vpn_connecting) return;
        self.vpn_connecting = true;
        if (self.pending_vpn) |s| gpa.free(s);
        self.pending_vpn = gpa.dupe(u8, uuid) catch null;
        self.tell(common.tr("Connecting\u{2026}"));
        hw.run(NmPage, self.guard, &(c_locale ++ [_][]const u8{ "nmcli", "connection", "up", uuid }), onVpnTried);
    }

    fn onVpnTried(self: *NmPage, ok: bool, _: []const u8) void {
        self.vpn_connecting = false;
        if (ok) {
            self.tell("");
            return self.refresh();
        }
        const why = common.proc.lastError();
        if (!isPermission(why) and np.needsSecrets(why) and self.pending_vpn != null) {
            self.tell("");
            return hp.openForm(NmPage, self.window.window.as(gtk.Window), self, common.tr("VPN password"), common.tr("Connect"), &.{.{ .label = common.tr("Password"), .secret = true }}, onVpnPassword);
        }
        self.failure(common.tr("Could not connect the VPN"));
        self.refresh();
    }

    fn onVpnPassword(self: *NmPage, values: []const []const u8) void {
        const uuid = self.pending_vpn orelse return;
        self.tell(common.tr("Connecting\u{2026}"));
        const line = gpa.alloc(u8, values[0].len + 1) catch return;
        defer {
            std.crypto.secureZero(u8, line);
            gpa.free(line);
        }
        @memcpy(line[0..values[0].len], values[0]);
        line[values[0].len] = '\n';
        self.vpn_connecting = true;
        hw.runInput(NmPage, self.guard, &(c_locale ++ [_][]const u8{ "nmcli", "--ask", "connection", "up", uuid }), line, onVpnPasswordTried);
    }

    fn onImportVpn(self: *NmPage, _: []const u8, _: []const u8) void {
        self.guard.hold();
        common.filepicker.show(.{ .kind = .open, .parent = self.window.window.as(gtk.Window), .title = common.tr("Choose a VPN file (.conf or .ovpn)") }, NmPage, onVpnFileChosen, self);
    }

    fn onVpnFileChosen(self: *NmPage, files: []const *gio.File) void {
        defer self.guard.release();
        if (self.guard.dead) return;
        if (files.len == 0) return;
        const path_c = files[0].getPath() orelse return;
        defer glib.free(path_c);
        const path = std.mem.span(path_c);
        // A configuration is a few kilobytes (with its certificates inside, a few tens): a big file is not one.
        if (!common.fsio.isPlainFileUnder(path, 1 << 20)) return self.tell(common.tr("That is not a VPN configuration file."));
        var contents: [*]u8 = undefined;
        var len: usize = 0;
        if (glib.fileGetContents(path_c, &contents, &len, null) == 0) return self.tell(common.tr("Cannot read that file."));
        defer glib.free(contents);
        const kind = np.importType(path, contents[0..@min(len, 8192)]) orelse
            return self.tell(common.tr("That is neither a WireGuard (.conf with an [Interface] section) nor an OpenVPN (.ovpn) file."));
        self.tell(common.tr("Importing\u{2026}"));
        hw.run(NmPage, self.guard, &(c_locale ++ [_][]const u8{ "nmcli", "connection", "import", "type", kind, "file", path }), onImported);
    }

    fn onImported(self: *NmPage, ok: bool, _: []const u8) void {
        if (ok) self.tell("") else self.failure(common.tr("Could not import that VPN file"));
        self.refresh();
    }

    fn onDown(self: *NmPage, uuid: []const u8, _: []const u8) void {
        hw.run(NmPage, self.guard, &(c_locale ++ [_][]const u8{ "nmcli", "connection", "down", uuid }), onChanged);
    }

    fn onForget(self: *NmPage, uuid: []const u8, name: []const u8) void {
        const Ask = struct {
            page: *NmPage,
            guard: *hw.Guard(NmPage),
            uuid: [:0]u8,
            fn answered(ask: *@This(), index: c_int) void {
                defer gpa.destroy(ask);
                defer gpa.free(ask.uuid);
                defer ask.guard.release();
                if (index != 1 or ask.guard.dead) return;
                hw.run(NmPage, ask.guard, &(c_locale ++ [_][]const u8{ "nmcli", "connection", "delete", ask.uuid }), onChanged);
            }
        };
        const ask = gpa.create(Ask) catch return;
        ask.* = .{ .page = self, .guard = self.guard, .uuid = gpa.dupeSentinel(u8, uuid, 0) catch {
            gpa.destroy(ask);
            return;
        } };
        const name_z = gpa.dupeSentinel(u8, name, 0) catch {
            gpa.free(ask.uuid);
            gpa.destroy(ask);
            return;
        };
        defer gpa.free(name_z);
        self.guard.hold();
        common.dialogs.choose(self.window.window.as(gtk.Window), common.tr("Forget this connection?"), name_z, &.{ "Cancel", "Forget" }, 0, Ask, Ask.answered, ask);
    }

    // ---- the details form ------------------------------------------------------------------

    fn onEditVpn(self: *NmPage, uuid: []const u8, active: []const u8) void {
        self.editing(uuid, active, true);
    }

    fn onEdit(self: *NmPage, uuid: []const u8, active: []const u8) void {
        self.editing(uuid, active, false);
    }

    fn editing(self: *NmPage, uuid: []const u8, active: []const u8, vpn: bool) void {
        if (self.edit_pending) return;
        self.edit_vpn = vpn;
        if (self.edit_uuid) |s| gpa.free(s);
        self.edit_uuid = gpa.dupe(u8, uuid) catch {
            self.edit_uuid = null;
            return;
        };
        self.edit_active = active.len > 0;
        self.edit_pending = true;
        hw.run(NmPage, self.guard, &(c_locale ++ [_][]const u8{ "nmcli", "-t", "-f", "connection.id,connection.autoconnect,vpn.service-type,vpn.data,ipv4.method,ipv4.addresses,ipv4.gateway,ipv4.dns,ipv4.never-default,ipv6.method,ipv6.addresses,ipv6.gateway,ipv6.dns,ipv6.never-default", "connection", "show", uuid }), onSettings);
    }

    fn onSettings(self: *NmPage, ok: bool, out: []const u8) void {
        self.edit_pending = false;
        if (!ok) return self.failure(common.tr("Could not read that connection"));
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const s = np.parseSettings(arena.allocator(), out) catch return;
        EditForm.open(self, s);
    }

    const EditForm = struct {
        page: *NmPage,
        guard: *hw.Guard(NmPage),
        dialog: *gtk.Window,
        autoconnect: *gtk.Switch,
        /// A VPN only: all traffic goes through it (off: only the traffic for its own network).
        all_traffic: ?*gtk.Switch = null,
        /// An OpenVPN profile only: the user name kept in it.
        user: ?*gtk.Entry = null,
        method: [2]*gtk.DropDown,
        address: [2]*gtk.Entry,
        gateway: [2]*gtk.Entry,
        dns: [2]*gtk.Entry,
        message: *gtk.Label,
        /// The profile as it was read; its strings live in `arena`.
        original: np.Settings,
        arena: std.heap.ArenaAllocator,

        fn open(page: *NmPage, s: np.Settings) void {
            const self = gpa.create(EditForm) catch return;
            const dialog = gtk.Window.new();
            var title_buf: [200]u8 = undefined;
            dialog.setTitle(std.fmt.bufPrintSentinel(&title_buf, "{s}", .{if (s.name.len > 0) s.name else "Connection"}, 0) catch "Connection");
            dialog.setTransientFor(page.window.window.as(gtk.Window));
            dialog.setModal(1);
            common.dialogs.closeOnEscape(dialog);
            dialog.setDefaultSize(440, -1);
            dialog.as(gtk.Widget).addCssClass("dkde");
            const box = gtk.Box.new(.vertical, 8);
            for ([_]*const fn (*gtk.Widget, c_int) callconv(.c) void{ gtk.Widget.setMarginTop, gtk.Widget.setMarginBottom, gtk.Widget.setMarginStart, gtk.Widget.setMarginEnd }) |f| f(box.as(gtk.Widget), 16);
            dialog.setChild(box.as(gtk.Widget));
            self.* = .{
                .page = page,
                .guard = page.guard,
                .dialog = dialog,
                .autoconnect = gtk.Switch.new(),
                .method = undefined,
                .original = undefined,
                .arena = .init(gpa),
                .address = .{ gtk.Entry.new(), gtk.Entry.new() },
                .gateway = .{ gtk.Entry.new(), gtk.Entry.new() },
                .dns = .{ gtk.Entry.new(), gtk.Entry.new() },
                .message = gtk.Label.new(""),
            };
            self.original = copySettings(self.arena.allocator(), s) catch {
                self.arena.deinit();
                gpa.destroy(self);
                dialog.destroy();
                return;
            };
            self.autoconnect.setActive(@intFromBool(s.autoconnect));
            const ac_row = gtk.Box.new(.horizontal, 12);
            const ac_label = gtk.Label.new(common.tr("Connect automatically"));
            ac_label.as(gtk.Widget).setHexpand(1);
            ac_label.setXalign(0);
            ac_row.append(ac_label.as(gtk.Widget));
            ac_row.append(self.autoconnect.as(gtk.Widget));
            box.append(ac_row.as(gtk.Widget));
            if (page.edit_vpn) {
                const sw = gtk.Switch.new();
                sw.setActive(@intFromBool(!s.never_default4));
                self.all_traffic = sw;
                const row = gtk.Box.new(.horizontal, 12);
                const label = gtk.Label.new(common.tr("Send all traffic through this VPN"));
                label.as(gtk.Widget).setHexpand(1);
                label.setXalign(0);
                row.append(label.as(gtk.Widget));
                row.append(sw.as(gtk.Widget));
                box.append(row.as(gtk.Widget));
                const note = gtk.Label.new(common.tr("Off: only the traffic for the VPN's own network goes through it; the rest uses the normal connection."));
                note.setXalign(0);
                note.setWrap(1);
                note.as(gtk.Widget).addCssClass("dim-label");
                box.append(note.as(gtk.Widget));
                if (s.vpn_user) |user| {
                    const entry = gtk.Entry.new();
                    setEntry(entry, user);
                    self.user = entry;
                    box.append(labelled(common.tr("User name (the password is asked for when connecting)"), entry.as(gtk.Widget)).as(gtk.Widget));
                }
            }

            const fams = [2]struct { title: [:0]const u8, ip: np.Ip, example: [:0]const u8 }{
                .{ .title = common.tr("IPv4"), .ip = s.v4, .example = "192.168.1.20/24" },
                .{ .title = common.tr("IPv6"), .ip = s.v6, .example = "fd00::20/64" },
            };
            for (fams, 0..) |fam, i| {
                const h = gtk.Label.new(fam.title);
                h.setXalign(0);
                h.as(gtk.Widget).addCssClass("title-4");
                h.as(gtk.Widget).setMarginTop(8);
                box.append(h.as(gtk.Widget));
                // A method the form has no name for is offered as it is, so
                // that saving does not change it.
                var names: [methods.len + 2]?[*:0]const u8 = @splat(null);
                @memcpy(names[0..methods.len], method_names[0..methods.len]);
                var sel: ?u32 = null;
                for (methods, 0..) |m, mi| if (std.mem.eql(u8, m, fam.ip.method)) {
                    sel = @intCast(mi);
                };
                var keep_buf: [80]u8 = undefined;
                if (sel == null) {
                    names[methods.len] = if (std.fmt.bufPrintSentinel(&keep_buf, "Keep as it is ({s})", .{fam.ip.method}, 0)) |k| k.ptr else |_| "Keep as it is";
                    sel = methods.len;
                }
                self.method[i] = gtk.DropDown.newFromStrings(@ptrCast(&names));
                self.method[i].setSelected(sel.?);
                box.append(self.method[i].as(gtk.Widget));
                self.address[i].setPlaceholderText(fam.example);
                setEntry(self.address[i], fam.ip.address);
                box.append(labelled(common.tr("Address with prefix; separate several with commas"), self.address[i].as(gtk.Widget)).as(gtk.Widget));
                setEntry(self.gateway[i], fam.ip.gateway);
                box.append(labelled(common.tr("Gateway (fixed address only)"), self.gateway[i].as(gtk.Widget)).as(gtk.Widget));
                self.dns[i].setPlaceholderText(if (i == 0) "1.1.1.1 9.9.9.9" else "2606:4700:4700::1111");
                setEntry(self.dns[i], fam.ip.dns);
                box.append(labelled(common.tr("DNS servers, separated by spaces (leave empty to use the network's)"), self.dns[i].as(gtk.Widget)).as(gtk.Widget));
            }
            self.message.setXalign(0);
            self.message.setWrap(1);
            self.message.as(gtk.Widget).addCssClass("error");
            box.append(self.message.as(gtk.Widget));
            const buttons = gtk.Box.new(.horizontal, 8);
            buttons.as(gtk.Widget).setHalign(.end);
            const cancel = gtk.Button.newWithLabel(common.tr("Cancel"));
            const save = gtk.Button.newWithLabel(common.tr("Save"));
            save.as(gtk.Widget).addCssClass("suggested-action");
            buttons.append(cancel.as(gtk.Widget));
            buttons.append(save.as(gtk.Widget));
            box.append(buttons.as(gtk.Widget));
            _ = gtk.Button.signals.clicked.connect(cancel, *EditForm, &onCancel, self, .{});
            _ = gtk.Button.signals.clicked.connect(save, *EditForm, &onSave, self, .{});
            _ = gtk.Widget.signals.destroy.connect(dialog, *EditForm, &onFormDestroy, self, .{});
            self.guard.hold();
            dialog.present();
        }

        fn setEntry(entry: *gtk.Entry, value: []const u8) void {
            const z = gpa.dupeSentinel(u8, value, 0) catch return;
            defer gpa.free(z);
            entry.as(gtk.Editable).setText(z);
        }

        fn copySettings(a: std.mem.Allocator, s: np.Settings) !np.Settings {
            var out = s;
            out.name = "";
            inline for (.{ "v4", "v6" }) |family| {
                inline for (.{ "method", "address", "gateway", "dns" }) |part| @field(@field(out, family), part) = try a.dupe(u8, @field(@field(s, family), part));
            }
            out.vpn_service = try a.dupe(u8, s.vpn_service);
            out.vpn_user = if (s.vpn_user) |u| try a.dupe(u8, u) else null;
            return out;
        }

        fn labelled(text: [:0]const u8, w: *gtk.Widget) *gtk.Box {
            const b = gtk.Box.new(.vertical, 2);
            const l = gtk.Label.new(text);
            l.setXalign(0);
            l.as(gtk.Widget).addCssClass("dim-label");
            b.append(l.as(gtk.Widget));
            b.append(w);
            return b;
        }

        fn onCancel(_: *gtk.Button, self: *EditForm) callconv(.c) void {
            self.dialog.destroy();
        }

        fn onFormDestroy(_: *gtk.Window, self: *EditForm) callconv(.c) void {
            self.guard.release();
            self.arena.deinit();
            gpa.destroy(self);
        }

        fn ipOf(self: *EditForm, i: usize) np.Ip {
            const sel = self.method[i].getSelected();
            return .{
                .method = if (sel < methods.len) methods[sel] else if (i == 0) self.original.v4.method else self.original.v6.method,
                .address = std.mem.trim(u8, std.mem.span(self.address[i].as(gtk.Editable).getText()), " "),
                .gateway = std.mem.trim(u8, std.mem.span(self.gateway[i].as(gtk.Editable).getText()), " "),
                .dns = std.mem.trim(u8, std.mem.span(self.dns[i].as(gtk.Editable).getText()), " "),
            };
        }

        fn onSave(_: *gtk.Button, self: *EditForm) callconv(.c) void {
            if (self.guard.dead) return self.dialog.destroy();
            var user_text: []const u8 = "";
            if (self.user) |entry| {
                user_text = std.mem.trim(u8, std.mem.span(entry.as(gtk.Editable).getText()), " ");
                np.checkUserName(user_text) catch {
                    self.message.setText(common.tr("The user name cannot contain a comma, an equals sign or control characters, or be longer than 128 characters."));
                    return;
                };
            }
            var new: np.Settings = .{ .vpn_user = if (self.user != null) user_text else null, .autoconnect = self.autoconnect.getActive() != 0, .v4 = self.ipOf(0), .v6 = self.ipOf(1), .never_default4 = self.original.never_default4, .never_default6 = self.original.never_default6 };
            if (self.all_traffic) |sw| {
                // Only when the switch was moved: a profile whose two families differ stays as it is otherwise.
                const only_own = sw.getActive() == 0;
                if (only_own != self.original.never_default4) {
                    new.never_default4 = only_own;
                    new.never_default6 = only_own;
                }
            }
            np.checkChanged(self.original.v4, new.v4, false) catch |e| return self.fail("IPv4: ", e);
            np.checkChanged(self.original.v6, new.v6, true) catch |e| return self.fail("IPv6: ", e);
            const page = self.page;
            const uuid = page.edit_uuid orelse return;
            var arena = std.heap.ArenaAllocator.init(gpa);
            defer arena.deinit();
            const a = arena.allocator();
            const changed = np.changes(a, self.original, new) catch return;
            if (changed.len == 0) return self.dialog.destroy();
            // One argument list, every value its own argument (never joined into a shell line).
            var args: std.ArrayList([]const u8) = .empty;
            args.appendSlice(a, &.{ "nmcli", "connection", "modify", uuid }) catch return;
            args.appendSlice(a, changed) catch return;
            page.say(common.tr("Saving\u{2026}"));
            page.edit_pending = true;
            hw.run(NmPage, self.guard, args.items, onModified);
            self.dialog.destroy();
        }

        fn fail(self: *EditForm, prefix: []const u8, e: np.CheckError) void {
            var buf: [300]u8 = undefined;
            self.message.setText(std.fmt.bufPrintSentinel(&buf, "{s}{s}", .{ prefix, np.describeCheck(e) }, 0) catch "");
        }
    };

    fn onModified(self: *NmPage, ok: bool, _: []const u8) void {
        self.edit_pending = false;
        if (!ok) {
            self.failure(common.tr("NetworkManager did not accept those settings"));
            return self.refresh();
        }
        // Already connected: reconnect so the change applies now.
        if (self.edit_active) if (self.edit_uuid) |u| {
            self.tell(common.tr("Saved. Reconnecting\u{2026}"));
            return hw.run(NmPage, self.guard, &(c_locale ++ [_][]const u8{ "nmcli", "connection", "up", u }), onChanged);
        };
        self.tell(common.tr("Saved."));
        self.refresh();
    }
};
