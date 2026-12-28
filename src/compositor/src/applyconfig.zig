// SPDX-License-Identifier: GPL-2.0-or-later
//! Applying compositor.toml and the input, settings and autostart parts of starting.

const developer = @import("developer.zig");
const main = @import("main.zig");
const Keyboard = main.Keyboard;
const addTablet = main.addTablet;
const addTouch = main.addTouch;
const arrange = main.arrange;
const buildBindings = main.buildBindings;
const c = main.c;
const closeOverview = @import("overviewui.zig").closeOverview;
const pointerinput = @import("pointerinput.zig");
const config = main.config;
const focus = main.focus;
const contentRect = main.contentRect;
const geometryOf = main.geometryOf;
const titlebar = @import("titlebar.zig");
const gpa = main.gpa;
const hideSnapPreview = @import("pointerinput.zig").hideSnapPreview;
const isFocused = main.isFocused;
const kiosk = &main.kiosk;
const layout = main.layout;
const listen = main.listen;
const memoryPath = main.memoryPath;
const nightUpdate = main.nightUpdate;
const protect = main.protect;
const refreshOpacity = main.refreshOpacity;
const remembered = &main.remembered;
const remembered_loaded = &main.remembered_loaded;
const restore = main.restore;
const rules = main.rules;
const runCommand = main.runCommand;
const server = &main.server;
const showIfVisible = main.showIfVisible;
const std = main.std;
const switchWorkspace = main.switchWorkspace;
const testipc = main.testipc;
const unlisten = main.unlisten;
const updateCapabilities = main.updateCapabilities;
const workspaces = main.workspaces;

// ---- input settings --------------------------------------------------------------------------------------------

/// The `[input]` settings, kept as C strings for xkb.
pub var xkb_layout: ?[:0]u8 = null;
pub var xkb_variant: ?[:0]u8 = null;
pub var xkb_options: ?[:0]u8 = null;
pub var input_settings: config.Input = .{};

/// What the settings file last said for the things that can also be changed while running.
var from_file: ?struct { policy: layout.Policy, options: layout.Options, filter: @TypeOf(main.server.filter) } = null;

pub fn replaceString(slot: *?[:0]u8, value: ?[]const u8) void {
    if (slot.*) |old| gpa.free(old);
    slot.* = if (value) |v| gpa.dupeSentinel(u8, v, 0) catch null else null;
}

pub fn applyKeymap(keyboard: *c.wlr_keyboard) void {
    // Null names fall back to XKB_DEFAULT_LAYOUT and friends, which labwc's environment file may set.
    var names = std.mem.zeroes(c.xkb_rule_names);
    if (xkb_layout) |v| names.layout = v.ptr;
    if (xkb_variant) |v| names.variant = v.ptr;
    if (xkb_options) |v| names.options = v.ptr;
    const context = c.xkb_context_new(c.XKB_CONTEXT_NO_FLAGS);
    defer c.xkb_context_unref(context);
    developer.log(.keyboard, "dkde-compositor", "keyboard layout '{s}', variant '{s}'", .{ std.mem.span(@as([*:0]const u8, names.layout orelse "")), std.mem.span(@as([*:0]const u8, names.variant orelse "")) });
    const keymap = c.xkb_keymap_new_from_names(context, &names, c.XKB_KEYMAP_COMPILE_NO_FLAGS) orelse fallback: {
        c._wlr_log(c.WLR_ERROR, "the keyboard layout (compositor.toml, or XKB_DEFAULT_LAYOUT) is not valid");
        // A keyboard just plugged in has none to keep, and must not be left without one.
        if (keyboard.keymap != null) return;
        names = std.mem.zeroes(c.xkb_rule_names);
        names.layout = "us";
        names.variant = "";
        names.options = "";
        break :fallback c.xkb_keymap_new_from_names(context, &names, c.XKB_KEYMAP_COMPILE_NO_FLAGS) orelse return;
    };
    defer c.xkb_keymap_unref(keymap);
    _ = c.wlr_keyboard_set_keymap(keyboard, keymap);
    if (input_settings.numlock) {
        // Num Lock is the "Mod2" modifier; lock it on (keeping Caps Lock and the like as they are).
        const idx = c.xkb_keymap_mod_get_index(keymap, "Mod2");
        if (idx != c.XKB_MOD_INVALID) {
            const locked = c.xkb_state_serialize_mods(keyboard.*.xkb_state, c.XKB_STATE_MODS_LOCKED);
            c.wlr_keyboard_notify_modifiers(keyboard, keyboard.*.modifiers.depressed, keyboard.*.modifiers.latched, locked | (@as(u32, 1) << @intCast(idx)), keyboard.*.modifiers.group);
        }
    }
    c.wlr_keyboard_set_repeat_info(keyboard, input_settings.repeat_rate, input_settings.repeat_delay);
}

pub fn configurePointer(device: *c.wlr_input_device) void {
    if (!c.wlr_input_device_is_libinput(device)) return;
    const li = c.wlr_libinput_get_device_handle(device) orelse return;
    if (input_settings.natural_scrolling) |v| {
        if (c.libinput_device_config_scroll_has_natural_scroll(li) != 0) _ = c.libinput_device_config_scroll_set_natural_scroll_enabled(li, @intFromBool(v));
    }
    if (input_settings.tap_to_click) |v| {
        if (c.libinput_device_config_tap_get_finger_count(li) > 0) {
            _ = c.libinput_device_config_tap_set_enabled(li, if (v) c.LIBINPUT_CONFIG_TAP_ENABLED else c.LIBINPUT_CONFIG_TAP_DISABLED);
        }
    }
    // Unset means a little faster than libinput's 0, which feels slow.
    {
        const v = input_settings.pointer_speed orelse 0.4;
        if (c.libinput_device_config_accel_is_available(li) != 0) _ = c.libinput_device_config_accel_set_speed(li, v);
    }
}

/// Puts the `[input]` settings on every device already plugged in.
pub fn applyInput() void {
    for (server.keyboards.items) |k| {
        if (!k.virtual) applyKeymap(k.keyboard);
    }
    for (server.pointers.items) |p| configurePointer(p.device);
}

/// labwc's `~/.config/labwc/environment` (KEY=VALUE lines; Settings > Keyboard writes XKB_DEFAULT_* there):
/// each variable not already set is set, so the layout chosen in Settings applies here too.
pub fn loadEnvironmentFile() void {
    var path_buf: [1024]u8 = undefined;
    const path = blk: {
        if (std.c.getenv("XDG_CONFIG_HOME")) |d| break :blk std.fmt.bufPrintSentinel(&path_buf, "{s}/labwc/environment", .{std.mem.span(d)}, 0) catch return;
        const home = std.c.getenv("HOME") orelse return;
        break :blk std.fmt.bufPrintSentinel(&path_buf, "{s}/.config/labwc/environment", .{std.mem.span(home)}, 0) catch return;
    };
    const text = readFile(path) orelse return;
    defer gpa.free(text);
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        const key = std.mem.trim(u8, line[0..eq], " \t");
        const value = std.mem.trim(u8, line[eq + 1 ..], " \t");
        const kz = gpa.dupeSentinel(u8, key, 0) catch continue;
        defer gpa.free(kz);
        const vz = gpa.dupeSentinel(u8, value, 0) catch continue;
        defer gpa.free(vz);
        _ = c.setenv(kz.ptr, vz.ptr, 0);
    }
}

pub fn addKeyboard(device: *c.wlr_input_device, set_keymap: bool) void {
    const keyboard = c.wlr_keyboard_from_input_device(device);
    const k = gpa.create(Keyboard) catch return;
    k.* = .{ .keyboard = keyboard, .virtual = !set_keymap };
    // Room in the list first: a keyboard that is not in it would never be asked about Alt, Super or the keys it holds.
    server.keyboards.append(gpa, k) catch {
        gpa.destroy(k);
        return;
    };

    // A virtual keyboard brings its own keymap; a real one gets ours.
    if (set_keymap) applyKeymap(keyboard);

    listen(&keyboard.*.events.modifiers, &k.modifiers, Keyboard.onModifiers);
    listen(&keyboard.*.events.key, &k.key, Keyboard.onKey);
    listen(&device.events.destroy, &k.destroy, Keyboard.onDestroy);
    c.wlr_seat_set_keyboard(server.seat, keyboard);
}

/// A real pointer, kept so that changed `[input]` settings reach it.
pub const Pointer = struct {
    device: *c.wlr_input_device,
    destroy: c.wl_listener = std.mem.zeroes(c.wl_listener),

    pub fn onDestroy(listener: ?*c.wl_listener, _: ?*anyopaque) callconv(.c) void {
        const self: *Pointer = @fieldParentPtr("destroy", listener.?);
        unlisten(&self.destroy);
        for (server.pointers.items, 0..) |item, i| {
            if (item == self) {
                _ = server.pointers.orderedRemove(i);
                break;
            }
        }
        gpa.destroy(self);
    }
};

pub fn addPointer(device: *c.wlr_input_device) void {
    const p = gpa.create(Pointer) catch return;
    p.* = .{ .device = device };
    server.pointers.append(gpa, p) catch {
        gpa.destroy(p);
        return;
    };
    listen(&device.events.destroy, &p.destroy, Pointer.onDestroy);
}

pub fn onNewInput(_: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    const device: *c.wlr_input_device = @ptrCast(@alignCast(data));
    c._wlr_log(c.WLR_INFO, "input device added: %s (type %d)", @as([*c]const u8, device.name), @as(c_int, @intCast(device.type)));
    switch (device.type) {
        c.WLR_INPUT_DEVICE_KEYBOARD => addKeyboard(device, true),
        c.WLR_INPUT_DEVICE_POINTER => {
            c.wlr_cursor_attach_input_device(server.cursor, device);
            addPointer(device);
            configurePointer(device);
        },
        c.WLR_INPUT_DEVICE_TABLET => {
            c.wlr_cursor_attach_input_device(server.cursor, device);
            addTablet(device);
        },
        c.WLR_INPUT_DEVICE_TOUCH => {
            // Mapped to the screen, as a touch screen is: a point on it is a point on the layout.
            c.wlr_cursor_attach_input_device(server.cursor, device);
            addTouch(device);
        },
        else => {},
    }
    updateCapabilities();
}

/// Clients that ask for server-side decorations get client-side ones: the windows draw their own title bars.
pub const Decoration = struct {
    deco: *c.wlr_xdg_toplevel_decoration_v1,
    request_mode: c.wl_listener = std.mem.zeroes(c.wl_listener),
    destroy: c.wl_listener = std.mem.zeroes(c.wl_listener),
    /// Waits for the window's first commit, before which no mode can be sent.
    commit: c.wl_listener = std.mem.zeroes(c.wl_listener),

    pub fn apply(self: *Decoration) void {
        _ = c.wlr_xdg_toplevel_decoration_v1_set_mode(self.deco, c.WLR_XDG_TOPLEVEL_DECORATION_V1_MODE_CLIENT_SIDE);
    }

    pub fn onRequestMode(listener: ?*c.wl_listener, _: ?*anyopaque) callconv(.c) void {
        const self: *Decoration = @fieldParentPtr("request_mode", listener.?);
        if (self.deco.toplevel.*.base.*.initialized) self.apply();
    }

    /// Without an answer a client takes it that we draw the title bar (Qt does, and had no buttons).
    pub fn onCommit(listener: ?*c.wl_listener, _: ?*anyopaque) callconv(.c) void {
        const self: *Decoration = @fieldParentPtr("commit", listener.?);
        if (!self.deco.toplevel.*.base.*.initialized) return;
        unlisten(&self.commit);
        self.apply();
    }

    pub fn onDestroy(listener: ?*c.wl_listener, _: ?*anyopaque) callconv(.c) void {
        const self: *Decoration = @fieldParentPtr("destroy", listener.?);
        unlisten(&self.commit);
        unlisten(&self.request_mode);
        unlisten(&self.destroy);
        gpa.destroy(self);
    }
};

pub fn onNewDecoration(_: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    const deco: *c.wlr_xdg_toplevel_decoration_v1 = @ptrCast(@alignCast(data));
    const d = gpa.create(Decoration) catch return;
    d.* = .{ .deco = deco };
    listen(&deco.events.request_mode, &d.request_mode, Decoration.onRequestMode);
    listen(&deco.events.destroy, &d.destroy, Decoration.onDestroy);
    if (deco.toplevel.*.base.*.initialized) d.apply() else listen(&deco.toplevel.*.base.*.surface.*.events.commit, &d.commit, Decoration.onCommit);
}

/// Whether `client` is told of `global`, and may bind it. Asked each time, so
/// it must always answer the same for one client.
pub fn offerGlobal(client: ?*const c.wl_client, global: ?*const c.wl_global, data: ?*anyopaque) callconv(.c) bool {
    const manager: *c.wlr_security_context_manager_v1 = @ptrCast(@alignCast(data));
    if (c.wlr_security_context_manager_v1_lookup_client(manager, client) == null) return true;
    const interface = c.wl_global_get_interface(global) orelse return false;
    return !protect.isPrivileged(std.mem.span(interface.*.name));
}

/// Marks (as its `data`) a pointer that a program made, not a device.
pub var tool_pointer: u8 = 0;

/// While the screen is locked only real devices act: a program must not type
/// or click on the lock screen.
pub fn heldBack(pointer: *c.wlr_pointer) bool {
    return server.locked and pointer.base.data == @as(?*anyopaque, &tool_pointer);
}

/// Tools that type and click for the user (on-screen keyboards, wtype, dkde-pointer, dkde-snap).
pub fn onNewVirtualKeyboard(_: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    const vk: *c.wlr_virtual_keyboard_v1 = @ptrCast(@alignCast(data));
    addKeyboard(&vk.keyboard.base, false);
    // Under dkde-run --inline the keys come from a terminal, which repeats a held key itself (dkde-stream passes
    // those repeats on). A program repeating on its own timer as well runs away whenever the terminal is slow to
    // send the release: "eeeeeee" in a search box. So its timer is switched off.
    if (c.getenv("DKDE_TTY") != null) c.wlr_keyboard_set_repeat_info(&vk.keyboard, 0, 0);
    updateCapabilities();
}

pub fn onNewVirtualPointer(_: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    const event: *c.wlr_virtual_pointer_v1_new_pointer_event = @ptrCast(@alignCast(data));
    event.new_pointer.*.pointer.base.data = &tool_pointer;
    c.wlr_cursor_attach_input_device(server.cursor, &event.new_pointer.*.pointer.base);
    // Made for one screen: its positions are that screen's, not the whole layout's.
    if (event.suggested_output) |output| c.wlr_cursor_map_input_to_output(server.cursor, &event.new_pointer.*.pointer.base, output);
    // A machine with no real pointer (a tablet, a test) still gets a wl_pointer once a tool brings a virtual one.
    // Programs see the new wl_pointer only after the focus is dropped, so the next motion enters them again.
    if (server.seat.*.capabilities & c.WL_SEAT_CAPABILITY_POINTER == 0) c.wlr_seat_pointer_clear_focus(server.seat);
    updateCapabilities();
}

/// Says in the log who asked to own a selection, and whether it took effect. wlroots ignores a request whose
/// serial is older than the one it holds, so a program can ask and the old text stays: only the log shows that.
pub fn logSelectionRequest(what: [*:0]const u8, mimes: ?*const c.wl_array, serial: u32, took: bool) void {
    var app: [*c]const u8 = "none";
    if (server.seat.*.keyboard_state.focused_surface) |surface| {
        app = "other";
        if (c.wlr_xdg_toplevel_try_from_wlr_surface(surface)) |top| {
            if (top.*.app_id != null) app = top.*.app_id;
        }
    }
    var first: [*c]const u8 = "";
    var count: usize = 0;
    if (mimes) |m| {
        count = m.size / @sizeOf(?[*:0]u8);
        if (count > 0) {
            const items: [*]const ?[*:0]const u8 = @ptrCast(@alignCast(m.data));
            if (items[0]) |t| first = t;
        }
    }
    c._wlr_log(
        c.WLR_INFO,
        "%s requested by a program (focus: %s), serial %u, %zu types (first: %s): %s",
        what,
        app,
        serial,
        count,
        first,
        @as([*:0]const u8, if (took) "taken" else "IGNORED, a newer owner holds it"),
    );
}

pub fn onRequestSetPrimary(_: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    const event: *c.wlr_seat_request_set_primary_selection_event = @ptrCast(@alignCast(data));
    c.wlr_seat_set_primary_selection(server.seat, event.source, event.serial);
    logSelectionRequest("primary selection", if (event.source) |src| &src.*.mime_types else null, event.serial, server.seat.*.primary_selection_source == event.source);
}

/// wp-cursor-shape: the client names a shape ("pointer", "text") instead of sending an image.
pub fn onRequestSetShape(_: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    const event: *c.wlr_cursor_shape_manager_v1_request_set_shape_event = @ptrCast(@alignCast(data));
    if (server.seat.*.pointer_state.focused_client != event.seat_client) return;
    if (server.shake_hidden) return;
    c.wlr_cursor_set_xcursor(server.cursor, server.cursor_mgr, c.wlr_cursor_shape_v1_name(event.shape));
}

/// Anything the user does counts as activity for the idle timers (screen lock, blanking).
pub fn noteActivity() void {
    c.wlr_idle_notifier_v1_notify_activity(server.idle, server.seat);
}

pub fn onRequestCursor(_: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    const event: *c.wlr_seat_pointer_request_set_cursor_event = @ptrCast(@alignCast(data));
    // Only the client with the pointer may set the cursor image.
    if (server.seat.*.pointer_state.focused_client == event.seat_client and !server.shake_hidden) {
        c.wlr_cursor_set_surface(server.cursor, event.surface, event.hotspot_x, event.hotspot_y);
    }
}

pub fn onPointerFocusChange(_: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    const event: *c.wlr_seat_pointer_focus_change_event = @ptrCast(@alignCast(data));
    if (event.new_surface == null) c.wlr_cursor_set_xcursor(server.cursor, server.cursor_mgr, "default");
}

pub fn onRequestSetSelection(_: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    const event: *c.wlr_seat_request_set_selection_event = @ptrCast(@alignCast(data));
    c.wlr_seat_set_selection(server.seat, event.source, event.serial);
    logSelectionRequest("clipboard", if (event.source) |src| &src.*.mime_types else null, event.serial, server.seat.*.selection_source == event.source);
}

// ---- settings ------------------------------------------------------------------------------------------------

/// A client asks to start a drag: only with the serial of a button press it really received.
pub fn onRequestStartDrag(_: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    const event: *c.wlr_seat_request_start_drag_event = @ptrCast(@alignCast(data));
    if (!server.locked and c.wlr_seat_validate_pointer_grab_serial(server.seat, event.origin, event.serial)) {
        c.wlr_seat_start_pointer_drag(server.seat, event.drag, event.serial);
    } else if (event.drag.*.source) |source| {
        c.wlr_data_source_destroy(source);
    }
}

/// The drag began: its icon (if it has one) is drawn above everything, following the pointer.
pub fn onStartDrag(_: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    const drag: *c.wlr_drag = @ptrCast(@alignCast(data));
    const icon = drag.icon orelse return;
    const tree = c.wlr_scene_drag_icon_create(&server.scene.*.tree, icon) orelse return;
    server.drag_icon = tree;
    listen(&icon.*.events.destroy, &server.drag_icon_destroy, onDragIconDestroy);
    moveDragIcon();
}

pub fn onDragIconDestroy(_: ?*c.wl_listener, _: ?*anyopaque) callconv(.c) void {
    // wlroots takes the scene node away with the icon.
    server.drag_icon = null;
    unlisten(&server.drag_icon_destroy);
}

pub fn moveDragIcon() void {
    const tree = server.drag_icon orelse return;
    c.wlr_scene_node_set_position(&tree.node, @intFromFloat(server.cursor.*.x), @intFromFloat(server.cursor.*.y));
}

/// Where the settings file is: DKDE_COMPOSITOR_CONFIG, or ~/.config/dkde/compositor.toml.
pub fn configPath(buf: []u8) ?[:0]const u8 {
    if (std.c.getenv("DKDE_COMPOSITOR_CONFIG")) |p| return std.fmt.bufPrintSentinel(buf, "{s}", .{std.mem.span(p)}, 0) catch null;
    if (std.c.getenv("XDG_CONFIG_HOME")) |d| return std.fmt.bufPrintSentinel(buf, "{s}/dkde/compositor.toml", .{std.mem.span(d)}, 0) catch null;
    const home = std.c.getenv("HOME") orelse return null;
    return std.fmt.bufPrintSentinel(buf, "{s}/.config/dkde/compositor.toml", .{std.mem.span(home)}, 0) catch null;
}

/// compositor.toml's remember-geometry; dkde.toml's main switch can overrule it.
pub var remember_wanted = true;

/// ~/.config/dkde/dkde.toml, or under $XDG_CONFIG_HOME.
pub fn dkdeTomlPath(buf: []u8) ?[:0]const u8 {
    if (std.c.getenv("XDG_CONFIG_HOME")) |d| return std.fmt.bufPrintSentinel(buf, "{s}/dkde/dkde.toml", .{std.mem.span(d)}, 0) catch null;
    const home = std.c.getenv("HOME") orelse return null;
    return std.fmt.bufPrintSentinel(buf, "{s}/.config/dkde/dkde.toml", .{std.mem.span(home)}, 0) catch null;
}

/// What the pointer manager in use was made from. The session's own XCURSOR_* values are what "system" means.
var pointer_now: config.Pointer = .{};
var pointer_system: ?config.Pointer = null;

/// Makes the pointer the theme and size chosen in Settings, for the compositor and the programs it starts.
pub fn applyPointer() void {
    const system = pointer_system orelse blk: {
        var s: config.Pointer = .{ .size = 24 };
        if (std.c.getenv("XCURSOR_THEME")) |t| {
            const name = std.mem.span(t);
            if (config.isThemeName(name)) {
                @memcpy(s.theme_buf[0..name.len], name);
                s.theme_len = name.len;
            }
        }
        if (std.c.getenv("XCURSOR_SIZE")) |v| s.size = std.fmt.parseInt(u32, std.mem.span(v), 10) catch 24;
        pointer_system = s;
        pointer_now = s;
        break :blk s;
    };
    var want: config.Pointer = .{};
    var buf: [1024]u8 = undefined;
    if (dkdeTomlPath(&buf)) |path| if (readFile(path)) |text| {
        defer gpa.free(text);
        want = config.pointer(gpa, text);
    };
    if (want.theme_len == 0) {
        want.theme_buf = system.theme_buf;
        want.theme_len = system.theme_len;
    }
    if (want.size == 0) want.size = system.size;
    if (want.size == pointer_now.size and std.mem.eql(u8, want.theme(), pointer_now.theme())) return;
    var name_buf: [129]u8 = undefined;
    const name: ?[*:0]const u8 = if (want.theme_len == 0) null else (std.fmt.bufPrintSentinel(&name_buf, "{s}", .{want.theme()}, 0) catch return).ptr;
    const manager = c.wlr_xcursor_manager_create(name, want.size) orelse return;
    // The large picture for shake to find belongs to the old theme.
    if (server.shake_hidden) pointerinput.shakeEnd();
    if (server.shake_node) |n| c.wlr_scene_node_destroy(&n.*.node);
    server.shake_node = null;
    if (server.shake_img) |b| c.wlr_buffer_drop(&b.base);
    server.shake_img = null;
    c.wlr_cursor_set_xcursor(server.cursor, manager, "default");
    c.wlr_xcursor_manager_destroy(server.cursor_mgr);
    server.cursor_mgr = manager;
    pointerinput.setXwaylandCursor();
    pointer_now = want;
    developer.log(.pointer, "dkde-compositor", "pointer theme '{s}', size {d}", .{ want.theme(), want.size });
    if (name) |n| _ = c.setenv("XCURSOR_THEME", n, 1) else _ = c.unsetenv("XCURSOR_THEME");
    var size_buf: [12]u8 = undefined;
    if (std.fmt.bufPrintSentinel(&size_buf, "{d}", .{want.size}, 0)) |v| _ = c.setenv("XCURSOR_SIZE", v.ptr, 1) else |_| {}
}

pub fn applyWindowMemory() void {
    applyPointer();
    titlebar.reloadLook();
    var buf: [1024]u8 = undefined;
    var on = true;
    if (dkdeTomlPath(&buf)) |path| if (readFile(path)) |text| {
        defer gpa.free(text);
        on = config.windowMemory(gpa, text);
    };
    server.remember_geometry = remember_wanted and on;
    if (on) return;
    // Switched off altogether: what was remembered goes too.
    var mem_buf: [1024]u8 = undefined;
    if (memoryPath(&mem_buf)) |path| _ = c.unlink(path.ptr);
    remembered.*.deinit(gpa);
    remembered.* = .{};
    remembered_loaded.* = false;
}

/// Reads the settings file (a missing one is fine) and applies it.
/// What [accessibility] reduce-motion said when the settings were last applied.
var still = false;

fn reducedMotionNow() bool {
    var buf: [1024]u8 = undefined;
    const path = dkdeTomlPath(&buf) orelse return false;
    const text = readFile(path) orelse return false;
    defer gpa.free(text);
    return config.reducedMotion(gpa, text);
}

/// Set once a settings file has been applied (or the defaults at start): later failures to read keep it.
pub var config_loaded = false;

pub fn loadConfig() void {
    var path_buf: [1024]u8 = undefined;
    var cfg: config.Config = .{};
    // After the first load, a file that cannot be read (an editor saving by rename makes it vanish for a moment)
    // or understood leaves what is in use alone: defaults would throw the shortcuts and rules away and move windows.
    var kept = false;
    if (configPath(&path_buf)) |path| {
        if (readFile(path)) |text| {
            defer gpa.free(text);
            var warnings: std.ArrayList([]const u8) = .empty;
            defer {
                for (warnings.items) |w| gpa.free(w);
                warnings.deinit(gpa);
            }
            if (config.parse(gpa, text, &warnings)) |parsed| {
                cfg = parsed;
            } else |_| {
                if (config_loaded) kept = true;
            }
            for (warnings.items) |w| c._wlr_log(c.WLR_ERROR, "%s: %.*s", path.ptr, @as(c_int, @intCast(w.len)), w.ptr);
        } else if (config_loaded) kept = true;
    }
    if (kept) {
        c._wlr_log(c.WLR_INFO, "settings file unreadable; keeping the settings in use");
        return;
    }
    config_loaded = true;
    buildBindings(cfg.keys);
    input_settings = cfg.input;
    replaceString(&xkb_layout, cfg.input.layout);
    replaceString(&xkb_variant, cfg.input.variant);
    replaceString(&xkb_options, cfg.input.options);
    input_settings.layout = null;
    input_settings.variant = null;
    input_settings.options = null;
    rules.freeAll(gpa, server.rules);
    server.rules = cfg.rules;
    cfg.rules = &.{};
    for (server.gestures) |e| {
        gpa.free(e.key);
        gpa.free(e.action);
    }
    gpa.free(server.gestures);
    server.gestures = cfg.gestures;
    cfg.gestures = &.{};
    for (server.corner_actions) |e| {
        gpa.free(e.key);
        gpa.free(e.action);
    }
    gpa.free(server.corner_actions);
    server.corner_actions = cfg.corners;
    cfg.corners = &.{};
    server.corner_delay_ms = cfg.corner_delay_ms;
    server.rollup_height = cfg.rollup_height;
    server.placement = cfg.placement;
    server.snap_windows = cfg.snap_windows;
    remember_wanted = cfg.remember_geometry;
    applyWindowMemory();
    const dimming_changed = server.inactive_opacity != cfg.inactive_opacity or server.effects.trailfocus != cfg.effects.trailfocus or server.effects.opacify != cfg.effects.opacify;
    server.inactive_opacity = cfg.inactive_opacity;
    server.effects = cfg.effects;
    still = reducedMotionNow();
    if (still) config.calm(&server.effects);
    if (server.gfx) |g| g.blur_passes = cfg.effects.blur_strength;
    nightUpdate();
    // An effect switched off by the reload must not leave its mode on: paint mode swallows the pointer, and
    // only the (now disabled) toggle could leave it; shelved windows are hidden and could not be brought back.
    if (!cfg.effects.paint and server.paint_on) {
        server.paint_on = false;
        server.paint_down = false;
        server.paint_pts.clearRetainingCapacity();
    }
    if (!cfg.effects.fire) server.fire_on = false;
    if (!cfg.effects.lens) server.lens_on = false;
    if (!cfg.effects.shelf) {
        for (server.managed.items) |t| {
            if (!t.shelved) continue;
            t.shelved = false;
            showIfVisible(t);
        }
    }
    // What can also be chosen while running (tiling, its layout, the colour filter) is taken from the file
    // only when the file says something new, so that a reload for another setting does not undo it.
    const before = from_file;
    from_file = .{ .policy = cfg.policy, .options = cfg.options, .filter = cfg.effects.filter };
    if (before == null or before.?.filter != cfg.effects.filter) server.filter = cfg.effects.filter;
    if (!cfg.effects.zoom) server.zoom_target = 1;
    if (server.overview != null and !(cfg.effects.scale or cfg.effects.expo or cfg.effects.switcher != .off)) closeOverview(null);
    config.free(gpa, cfg);
    cfg.keys = &.{};
    if (dimming_changed) refreshOpacity();
    const was = server.policy;
    applyInput();
    server.ws.count = cfg.workspaces;
    // Windows on a desktop that is no more move to the last one there is.
    for (server.managed.items) |t| {
        if (t.workspace < server.ws.count) continue;
        t.workspace = server.ws.count - 1;
        showIfVisible(t);
    }
    if (server.ws.active >= server.ws.count) {
        // While locked switchWorkspace does nothing, and the index would stay out of range for good.
        if (server.locked) {
            server.ws.active = server.ws.count - 1;
            for (server.managed.items) |t| showIfVisible(t);
        } else switchWorkspace(server.ws.count - 1);
    }
    workspaces.refresh();
    if (before == null or before.?.policy != cfg.policy) server.policy = cfg.policy;
    var options = cfg.options;
    if (before) |b| {
        if (b.options.kind == cfg.options.kind) options.kind = server.layout_options.kind;
        if (b.options.master_ratio == cfg.options.master_ratio) options.master_ratio = server.layout_options.master_ratio;
    }
    server.layout_options = options;
    server.edge_snap = cfg.edge_snap;
    server.snap_layouts = cfg.snap_layouts;
    layout.choices = cfg.snap_layout_choices;
    // The card is built when first shown: a changed choice needs it built again.
    if (server.overlay_tree) |t| {
        c.wlr_scene_node_destroy(&t.node);
        server.overlay_tree = null;
        server.overlay_zones = std.mem.zeroes([layout.snap_layouts.len][4]?*c.wlr_scene_rect);
    }
    if (!cfg.edge_snap or !cfg.snap_layouts) hideSnapPreview();
    // The policy changed: put windows where it says (or back where they were).
    if (was != server.policy) {
        if (server.policy == .floating) {
            for (server.managed.items) |t| restore(t);
        }
    }
    arrange();
}

/// The most that is read of a settings file (1 MiB).
pub const max_settings_bytes = 1024 * 1024;

pub fn readFile(path: [:0]const u8) ?[]u8 {
    // Opened without waiting (a pipe at this path would block the compositor until something wrote to it) and
    // only taken when it is a regular file.
    const fd = c.open(path.ptr, c.O_RDONLY | c.O_NONBLOCK | c.O_CLOEXEC);
    if (fd < 0) return null;
    var st: std.os.linux.Statx = undefined;
    const rc = std.os.linux.statx(fd, "", std.os.linux.AT.EMPTY_PATH, .{ .TYPE = true }, &st);
    if (std.os.linux.errno(rc) != .SUCCESS or (st.mode & 0o170000) != 0o100000) {
        _ = c.close(fd);
        return null;
    }
    const file = c.fdopen(fd, "rb") orelse {
        _ = c.close(fd);
        return null;
    };
    defer _ = c.fclose(file);
    var list: std.ArrayList(u8) = .empty;
    var buf: [4096]u8 = undefined;
    while (true) {
        const n = c.fread(&buf, 1, buf.len, file);
        if (n == 0) break;
        // A settings file is a few kilobytes; a huge one is a mistake (or a hostile file) and is not read.
        if (list.items.len + n > max_settings_bytes) {
            list.deinit(gpa);
            return null;
        }
        list.appendSlice(gpa, buf[0..n]) catch {
            list.deinit(gpa);
            return null;
        };
    }
    return list.toOwnedSlice(gpa) catch null;
}

/// SIGHUP: read the settings again.
pub fn onReload(_: c_int, _: ?*anyopaque) callconv(.c) c_int {
    c._wlr_log(c.WLR_INFO, "reloading the settings");
    loadConfig();
    return 0;
}

/// Settings (and the person's editor) rewrite compositor.toml; apply it as soon as it changes, without a signal.
pub var config_watch_fd: c_int = -1;
pub var config_name_buf: [256]u8 = undefined;
pub var config_name: []const u8 = "compositor.toml";

pub fn onConfigFileChanged(fd: c_int, _: u32, _: ?*anyopaque) callconv(.c) c_int {
    var buf: [4096]u8 align(@alignOf(c.struct_inotify_event)) = undefined;
    var changed = false;
    var switches = false;
    while (true) {
        const n = c.read(fd, &buf, buf.len);
        if (n <= 0) break;
        var off: usize = 0;
        while (off < @as(usize, @intCast(n))) {
            const ev: *const c.struct_inotify_event = @ptrCast(@alignCast(&buf[off]));
            const name_ptr: [*]const u8 = @ptrCast(&buf[off + @sizeOf(c.struct_inotify_event)]);
            if (ev.len > 0 and std.mem.eql(u8, std.mem.sliceTo(name_ptr[0..ev.len], 0), config_name)) changed = true;
            if (ev.len > 0 and std.mem.eql(u8, std.mem.sliceTo(name_ptr[0..ev.len], 0), "dkde.toml")) switches = true;
            off += @sizeOf(c.struct_inotify_event) + ev.len;
        }
    }
    if (changed) {
        c._wlr_log(c.WLR_INFO, "compositor.toml changed; reloading the settings");
        loadConfig();
    } else if (switches) {
        if (reducedMotionNow() != still) loadConfig() else applyWindowMemory();
    }
    return 0;
}

pub fn watchConfigFile(display: *c.wl_display) void {
    var path_buf: [1024]u8 = undefined;
    const path = configPath(&path_buf) orelse return;
    const slash = std.mem.lastIndexOfScalar(u8, path, '/') orelse return;
    var dir_buf: [1024]u8 = undefined;
    const dir = std.fmt.bufPrintSentinel(&dir_buf, "{s}", .{path[0..slash]}, 0) catch return;
    _ = c.mkdir(dir.ptr, 0o755);
    const base = path[slash + 1 ..];
    if (base.len > config_name_buf.len) return;
    @memcpy(config_name_buf[0..base.len], base);
    config_name = config_name_buf[0..base.len];
    const fd = c.inotify_init1(c.IN_NONBLOCK | c.IN_CLOEXEC);
    if (fd < 0) return;
    if (c.inotify_add_watch(fd, dir.ptr, c.IN_CLOSE_WRITE | c.IN_MOVED_TO | c.IN_DELETE | c.IN_MOVED_FROM) < 0) {
        _ = c.close(fd);
        return;
    }
    config_watch_fd = fd;
    // dkde.toml is elsewhere when DKDE_COMPOSITOR_CONFIG points away.
    var dkde_buf: [1024]u8 = undefined;
    if (dkdeTomlPath(&dkde_buf)) |dkde_path| {
        const end = std.mem.lastIndexOfScalar(u8, dkde_path, '/') orelse 0;
        var other_buf: [1024]u8 = undefined;
        if (std.fmt.bufPrintSentinel(&other_buf, "{s}", .{dkde_path[0..end]}, 0)) |other| {
            if (!std.mem.eql(u8, other, dir)) _ = c.inotify_add_watch(fd, other.ptr, c.IN_CLOSE_WRITE | c.IN_MOVED_TO | c.IN_DELETE | c.IN_MOVED_FROM);
        } else |_| {}
    }
    _ = c.wl_event_loop_add_fd(c.wl_display_get_event_loop(display), fd, c.WL_EVENT_READABLE, onConfigFileChanged, null);
}

/// SIGTERM or SIGINT: end the session (Settings' "Log Off" sends SIGTERM).
// What the test socket is told (testipc.zig). Only in a -Dtest-ipc build.

pub fn startTestSocket(display: *c.wl_display, name: [*c]const u8) void {
    const runtime = std.c.getenv("XDG_RUNTIME_DIR") orelse return;
    testipc.start(c.wl_display_get_event_loop(display).?, .{
        .locked = testLocked,
        .settled = testSettled,
        .hasWindow = testHasWindow,
        .write = testWrite,
    }, std.mem.span(runtime), std.mem.span(@as([*:0]const u8, @ptrCast(name)))) catch |err| {
        c._wlr_log(c.WLR_ERROR, "no test socket: %s", @errorName(err).ptr);
    };
}

pub fn testLocked() bool {
    return server.locked;
}

pub fn testSettled() bool {
    return server.animating == 0 and server.cube == null and !server.settle_queued;
}

/// A client's text, as JSON can carry it.
pub fn testText(text: [*c]const u8) []const u8 {
    const s = std.mem.span(@as([*:0]const u8, @ptrCast(text)));
    return if (std.unicode.utf8ValidateSlice(s)) s else "";
}

pub fn testHasWindow(app_id: []const u8) bool {
    for (server.toplevels.items) |t| if (std.mem.eql(u8, testText(t.appId()), app_id)) return true;
    return false;
}

pub fn testWrite(what: testipc.Host.What, out: *std.ArrayList(u8)) anyerror!void {
    switch (what) {
        .windows => {
            try out.append(std.heap.c_allocator, '[');
            for (server.toplevels.items, 0..) |t, i| {
                const g = contentRect(t);
                try testValue(out, .{
                    .app_id = testText(t.appId()),
                    .title = testText(t.title()),
                    .x = g.x,
                    .y = g.y,
                    .width = g.w,
                    .height = g.h,
                    .workspace = t.workspace,
                    .focused = isFocused(t),
                    .minimized = t.minimized,
                    .maximized = t.maximized,
                    .fullscreen = t.fullscreen,
                    .raised = t.tree.*.node.parent == server.fs_tree,
                    .floating = t.floating,
                    .x11 = t.xs != null,
                });
                if (i + 1 < server.toplevels.items.len) try out.append(std.heap.c_allocator, ',');
            }
            try out.append(std.heap.c_allocator, ']');
        },
        .outputs => {
            try out.append(std.heap.c_allocator, '[');
            for (server.outputs.items, 0..) |o, i| {
                var box: c.wlr_box = std.mem.zeroes(c.wlr_box);
                c.wlr_output_layout_get_box(server.output_layout, o.output, &box);
                try testValue(out, .{
                    .name = testText(o.output.name),
                    .x = box.x,
                    .y = box.y,
                    .width = box.width,
                    .height = box.height,
                    .scale = o.output.scale,
                });
                if (i + 1 < server.outputs.items.len) try out.append(std.heap.c_allocator, ',');
            }
            try out.append(std.heap.c_allocator, ']');
        },
        .state => try testValue(out, .{ .locked = server.locked, .workspace = server.ws.active, .settled = testSettled() }),
    }
}

pub fn testValue(out: *std.ArrayList(u8), value: anytype) !void {
    const text = try std.json.Stringify.valueAlloc(std.heap.c_allocator, value, .{});
    defer std.heap.c_allocator.free(text);
    try out.appendSlice(std.heap.c_allocator, text);
}

pub fn onTerminate(_: c_int, data: ?*anyopaque) callconv(.c) c_int {
    c.wl_display_terminate(@ptrCast(@alignCast(data)));
    return 0;
}

// ---- autostart -----------------------------------------------------------------------------------------------

/// What a session needs running beside the compositor: the same as dkde's labwc autostart. A user's own
/// `~/.config/dkde/autostart` (a shell script) replaces it. Set DKDE_NO_AUTOSTART to start nothing (tests).
pub const default_autostart =
    // Programs the bus starts for the session (portals, gvfs helpers) need to know which display this is.
    "command -v dbus-update-activation-environment >/dev/null 2>&1 && dbus-update-activation-environment WAYLAND_DISPLAY XDG_CURRENT_DESKTOP XDG_SESSION_TYPE DKDE_SESSION_PID 2>/dev/null\n" ++
    // The panel is started again when it ends; five quick ends in a row slow that to one try in 30 s.
    "(n=0; while kill -0 \"$DKDE_SESSION_PID\" 2>/dev/null; do t=$(date +%s); dkde-panel; if [ $(($(date +%s) - t)) -lt 10 ]; then n=$((n + 1)); else n=0; fi; echo \"dkde-panel ended\" >&2; if [ $n -ge 5 ]; then sleep 30; else sleep 1; fi; done) &\n" ++
    "[ -f \"${XDG_CONFIG_HOME:-$HOME/.config}/dkde/display.sh\" ] && sh \"${XDG_CONFIG_HOME:-$HOME/.config}/dkde/display.sh\" &\n" ++
    "(n=0; while kill -0 \"$DKDE_SESSION_PID\" 2>/dev/null && [ $n -lt 5 ]; do t=$(date +%s); dkde-idle; if [ $(($(date +%s) - t)) -lt 10 ]; then n=$((n + 1)); else n=0; fi; sleep 2; done\n" ++
    " [ $n -ge 5 ] && command -v notify-send >/dev/null 2>&1 && notify-send -u critical 'Screen lock' 'dkde-idle keeps ending: the screen will not lock by itself.') &\n" ++
    // The authentication agent is started again when it ends (it ends when logind has no session for it yet).
    "command -v pkexec >/dev/null 2>&1 && (n=0; while kill -0 \"$DKDE_SESSION_PID\" 2>/dev/null; do t=$(date +%s); dkde-polkit; if [ $(($(date +%s) - t)) -lt 10 ]; then n=$((n + 1)); else n=0; fi; if [ $n -ge 5 ]; then sleep 30; else sleep 2; fi; done) &\n" ++
    // Sound: the audio server, its session manager and the PulseAudio socket. Left alone when something else
    // already runs it (the socket is there: systemd user units, a dinit user service); the other two wait for
    // the first one's socket, which they connect to.
    "if command -v pipewire >/dev/null 2>&1 && [ ! -S \"${XDG_RUNTIME_DIR:-/nonexistent}/pipewire-0\" ]; then\n" ++
    "  (pipewire >/dev/null 2>&1 & n=0; while [ ! -S \"$XDG_RUNTIME_DIR/pipewire-0\" ] && [ $n -lt 10 ]; do sleep 1; n=$((n + 1)); done\n" ++
    "   command -v wireplumber >/dev/null 2>&1 && wireplumber >/dev/null 2>&1 &\n" ++
    "   command -v pipewire-pulse >/dev/null 2>&1 && pipewire-pulse >/dev/null 2>&1 &) &\n" ++
    "fi\n";

pub fn runAutostart() void {
    if (kiosk.*) |command| {
        runCommand(command);
        return;
    }
    if (std.c.getenv("DKDE_NO_AUTOSTART") != null) return;
    var path_buf: [1024]u8 = undefined;
    const user_script: ?[:0]const u8 = blk: {
        if (std.c.getenv("XDG_CONFIG_HOME")) |d| break :blk std.fmt.bufPrintSentinel(&path_buf, "{s}/dkde/autostart", .{std.mem.span(d)}, 0) catch null;
        const home = std.c.getenv("HOME") orelse break :blk null;
        break :blk std.fmt.bufPrintSentinel(&path_buf, "{s}/.config/dkde/autostart", .{std.mem.span(home)}, 0) catch null;
    };
    if (user_script) |path| {
        if (c.access(path.ptr, c.R_OK) == 0) {
            // In single quotes, with any quote of its own written as '\'' : the path comes from the environment.
            var quoted: std.ArrayList(u8) = .empty;
            defer quoted.deinit(gpa);
            quoted.append(gpa, '\'') catch return;
            for (std.mem.span(path.ptr)) |ch| {
                if (ch == '\'') quoted.appendSlice(gpa, "'\\''") catch return else quoted.append(gpa, ch) catch return;
            }
            quoted.append(gpa, '\'') catch return;
            const line = std.fmt.allocPrint(gpa, "command -v dbus-update-activation-environment >/dev/null 2>&1 && dbus-update-activation-environment WAYLAND_DISPLAY XDG_CURRENT_DESKTOP XDG_SESSION_TYPE DKDE_SESSION_PID 2>/dev/null; sh {s}", .{quoted.items}) catch return;
            defer gpa.free(line);
            runCommand(line);
            return;
        }
    }
    // Written to a file first: the script has quotes of its own. A name nobody can
    // guess, made new: a fixed name in /tmp could be a link someone else planted.
    var dir: []const u8 = if (std.c.getenv("XDG_RUNTIME_DIR")) |r| std.mem.span(r) else "/tmp";
    if (std.mem.indexOfScalar(u8, dir, '\'') != null) dir = "/tmp"; // it goes into the command line in single quotes
    const script_path = std.fmt.bufPrintSentinel(&path_buf, "{s}/dkde-autostart.XXXXXX", .{dir}, 0) catch return;
    const fd = c.mkstemp(script_path.ptr);
    if (fd < 0) return;
    // A cut-off script must not run: a short write ends it.
    const wrote = c.write(fd, default_autostart.ptr, default_autostart.len);
    _ = c.close(fd);
    if (wrote != default_autostart.len) {
        _ = c.unlink(script_path.ptr);
        return;
    }
    var cmd_buf: [1100]u8 = undefined;
    const cmd = std.fmt.bufPrint(&cmd_buf, "sh '{s}'; rm -f '{s}'", .{ script_path, script_path }) catch return;
    runCommand(cmd);
}
