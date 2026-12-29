// SPDX-License-Identifier: GPL-2.0-or-later
//! dkde-compositor, milestone 0: a minimal floating Wayland compositor on
//! wlroots (through Zig's C interop), in the shape of wlroots' `tinywl`.
//!
//! What it does: runs nested in another Wayland session (or headless, with
//! WLR_BACKENDS=headless), shows xdg-shell windows, gives them keyboard and
//! pointer focus, and lets Alt+left-drag move and Alt+right-drag resize them.
//! Super+Shift+Escape quits; Alt+F1 raises the next window; Super+T switches between
//! floating and tiling; Alt+Shift+Space floats or tiles the focused window.
//!
//! The window layout is a policy (see `layout.zig`): floating now, tiling next.

pub const std = @import("std");
const detached = @import("detached.zig");
pub const protect = @import("protect.zig");
pub const testipc = @import("testipc.zig");
const test_ipc = @import("compositor_options").test_ipc;
pub const c = @import("c");
pub const layout = @import("layout.zig");
pub const config = @import("config.zig");
pub const workspaces = @import("workspaces.zig");
const extras = @import("extras.zig");
const inputmethod = @import("inputmethod.zig");
pub const keys = @import("keys.zig");
const developer = @import("developer.zig");
pub const place_mod = @import("place.zig");
const geometry_mod = @import("geometry.zig");
pub const decor = @import("decor.zig");
const titlebar = @import("titlebar.zig");
const shake_mod = @import("shake.zig");
pub const sparks_mod = @import("sparks.zig");
pub const rules = @import("rules.zig");
pub const anim = @import("anim.zig");
const render = @import("render.zig");
pub const overview = @import("overview.zig");
pub const gfx = @import("gfx.zig");
const zoomfit = @import("zoomfit.zig");
const filters = @import("filters.zig");
pub const wobble_mod = @import("wobble.zig");
pub const cube_mod = @import("cube.zig");
pub const corners_mod = @import("corners.zig");
const nightlight = @import("nightlight.zig");
pub const snow_mod = @import("snow.zig");
pub const fire_mod = @import("fire.zig");
const gesture_mod = @import("gesture.zig");
const applyconfig = @import("applyconfig.zig");
const pointerinput = @import("pointerinput.zig");
const windowanim = @import("windowanim.zig");
const overviewui = @import("overviewui.zig");
const screenlock = @import("screenlock.zig");
pub const Lock = screenlock.Lock;
pub const confirmLock = screenlock.confirmLock;
pub const coverOutputs = screenlock.coverOutputs;
pub const keyboardEnter = screenlock.keyboardEnter;
pub const onNewLock = screenlock.onNewLock;
pub const Overview = overviewui.Overview;
pub const confirmSwitcher = overviewui.confirmSwitcher;
pub const destroyOverview = overviewui.destroyOverview;
pub const openOverview = overviewui.openOverview;
pub const overviewForget = overviewui.overviewForget;
pub const overviewKey = overviewui.overviewKey;
pub const overviewMoving = overviewui.overviewMoving;
pub const switcherStep = overviewui.switcherStep;
pub const anyWobble = windowanim.anyWobble;
pub const blurNeeded = windowanim.blurNeeded;
pub const clearPaint = windowanim.clearPaint;
pub const composable = windowanim.composable;
pub const currentCube = windowanim.currentCube;
pub const currentGhosts = windowanim.currentGhosts;
pub const currentMs = windowanim.currentMs;
pub const currentSprites = windowanim.currentSprites;
pub const dimNeeded = windowanim.dimNeeded;
pub const freeWobble = windowanim.freeWobble;
pub const looksOn = windowanim.looksOn;
pub const nowMs = windowanim.nowMs;
pub const ripplesLive = windowanim.ripplesLive;
pub const showPointer = windowanim.showPointer;
pub const startAnimation = windowanim.startAnimation;
pub const startGhost = windowanim.startGhost;
pub const tickAnimations = windowanim.tickAnimations;
pub const tickWobbles = windowanim.tickWobbles;
pub const toggleFire = windowanim.toggleFire;
pub const toggleLens = windowanim.toggleLens;
pub const togglePaint = windowanim.togglePaint;
pub const wakeOutputs = windowanim.wakeOutputs;
pub const xfOf = windowanim.xfOf;
pub const CursorBuf = pointerinput.CursorBuf;
pub const activation_listener = &pointerinput.activation_listener;
pub const altHeld = pointerinput.altHeld;
pub const beginGrab = pointerinput.beginGrab;
pub const new_constraint_listener = &pointerinput.new_constraint_listener;
pub const onActivationRequest = pointerinput.onActivationRequest;
pub const onCursorAxis = pointerinput.onCursorAxis;
pub const onCursorButton = pointerinput.onCursorButton;
pub const onCursorFrame = pointerinput.onCursorFrame;
pub const onCursorMotion = pointerinput.onCursorMotion;
pub const onCursorMotionAbsolute = pointerinput.onCursorMotionAbsolute;
pub const onNewConstraint = pointerinput.onNewConstraint;
pub const pointerButton = pointerinput.pointerButton;
pub const pointer_constraints = &pointerinput.pointer_constraints;
pub const pressed_on = &pointerinput.pressed_on;
pub const processCursorMotion = pointerinput.processCursorMotion;
pub const relative_pointer = &pointerinput.relative_pointer;
pub const resetCursorMode = pointerinput.resetCursorMode;
pub const sceneRect = pointerinput.sceneRect;
pub const syncConstraint = pointerinput.syncConstraint;
pub const Pointer = applyconfig.Pointer;
pub const heldBack = applyconfig.heldBack;
pub const input_settings = &applyconfig.input_settings;
pub const loadConfig = applyconfig.loadConfig;
pub const dkdeTomlPath = applyconfig.dkdeTomlPath;
pub const loadEnvironmentFile = applyconfig.loadEnvironmentFile;
pub const moveDragIcon = applyconfig.moveDragIcon;
pub const noteActivity = applyconfig.noteActivity;
pub const offerGlobal = applyconfig.offerGlobal;
pub const onNewDecoration = applyconfig.onNewDecoration;
pub const onNewInput = applyconfig.onNewInput;
pub const onNewVirtualKeyboard = applyconfig.onNewVirtualKeyboard;
pub const onNewVirtualPointer = applyconfig.onNewVirtualPointer;
pub const onPointerFocusChange = applyconfig.onPointerFocusChange;
pub const onReload = applyconfig.onReload;
pub const onRequestCursor = applyconfig.onRequestCursor;
pub const onRequestSetPrimary = applyconfig.onRequestSetPrimary;
pub const onRequestSetSelection = applyconfig.onRequestSetSelection;
pub const onRequestSetShape = applyconfig.onRequestSetShape;
pub const onRequestStartDrag = applyconfig.onRequestStartDrag;
pub const onStartDrag = applyconfig.onStartDrag;
pub const onTerminate = applyconfig.onTerminate;
pub const readFile = applyconfig.readFile;
pub const runAutostart = applyconfig.runAutostart;
pub const startTestSocket = applyconfig.startTestSocket;
pub const watchConfigFile = applyconfig.watchConfigFile;

pub const gpa = std.heap.c_allocator;

pub const CursorMode = enum { passthrough, move, resize };

const Server = struct {
    display: *c.wl_display,
    backend: *c.wlr_backend,
    renderer: *c.wlr_renderer,
    allocator: *c.wlr_allocator,
    scene: *c.wlr_scene,
    scene_layout: *c.wlr_scene_output_layout,
    output_layout: *c.wlr_output_layout,
    xdg_shell: *c.wlr_xdg_shell,
    layer_shell: *c.wlr_layer_shell_v1,
    foreign: *c.wlr_foreign_toplevel_manager_v1,
    /// Scene layers, bottom to top: background, bottom, windows, top, overlay.
    trees: [5]*c.wlr_scene_tree,
    /// Above the panels and below the overlay layer: the fullscreen window in use, with its dialogs.
    fs_tree: *c.wlr_scene_tree,
    /// Above that one: X11 menus and tooltips, which belong over whichever window they came from.
    menu_tree: *c.wlr_scene_tree,
    layer_surfaces: std.ArrayList(*LayerSurface) = .empty,
    /// What the layer surfaces (panels) leave free for windows.
    usable: ?layout.Rect = null,
    idle: *c.wlr_idle_notifier_v1,
    output_manager: *c.wlr_output_manager_v1,
    session_lock: *c.wlr_session_lock_manager_v1,
    /// True from the moment a lock client takes the screen until it unlocks it. A lock client that dies
    /// leaves the screen locked (a new lock client may take over).
    locked: bool = false,
    lock: ?*Lock = null,
    lock_tree: ?*c.wlr_scene_tree = null,
    /// The black rectangles in `lock_tree`, one over each output, under the lock surfaces.
    lock_covers: ?*c.wlr_scene_tree = null,
    outputs: std.ArrayList(*Output) = .empty,
    /// How output management last set each output up, by name.
    saved_outputs: std.ArrayList(SavedOutput) = .empty,
    settle_queued: bool = false,
    pointers: std.ArrayList(*Pointer) = .empty,
    /// The seat session, for console (VT) switching: null when nested in another session or headless.
    session: ?*c.wlr_session = null,
    session_destroy: c.wl_listener = std.mem.zeroes(c.wl_listener),
    cursor: *c.wlr_cursor,
    cursor_mgr: *c.wlr_xcursor_manager,
    seat: *c.wlr_seat,

    toplevels: std.ArrayList(*Toplevel) = .empty, // focus order, back to front: the last is on top
    managed: std.ArrayList(*Toplevel) = .empty, // mapped windows in the order they appeared (tiling order)
    ws: workspaces.Workspaces = .{ .on_activate = switchWorkspace },
    bindings: std.ArrayList(Binding) = .empty,
    /// A Super key went down and nothing else has been pressed since (a tap opens the Start menu).
    super_pending: bool = false,
    policy: layout.Policy = .floating,
    /// [windows] placement, snap-windows, inactive-opacity and the [[rules]].
    placement: config.Placement = .cascade,
    snap_windows: bool = true,
    remember_geometry: bool = true,
    inactive_opacity: f32 = 1.0,
    rules: []const rules.Rule = &.{},
    effects: config.Effects = .{},
    /// Windows with an animation running; while there are any, frames are composed by `render` instead of the scene output.
    animating: usize = 0,
    /// Scale or Expo, while it is up.
    overview: ?*Overview = null,
    /// The GLES composer (null with another renderer: the effects that need shaders are then off).
    gfx: ?*gfx.Gfx = null,
    /// Screen magnification (1 = off): where it is going, and where it is now (it eases).
    zoom_target: f32 = 1,
    /// The window the screen is zoomed onto (layout coordinates), or null while the zoom follows the pointer.
    zoom_win: ?layout.Rect = null,
    zoom_now: f32 = 1,
    zoom_ms: u32 = 0,
    wobble_ms: u32 = 0,
    /// Opacify: the window the pointer is over (windows above it that cover it turn see-through).
    opacify_for: ?*Toplevel = null,
    /// Tab groups, and the coloured strips drawn above them (rebuilt when `tab_sig` changes).
    groups: std.ArrayList(GroupRec) = .empty,
    next_group: u32 = 1,
    tab_rects: std.ArrayList(*c.wlr_scene_rect) = .empty,
    tab_sig: u64 = 0,
    /// Gestures: the `[gestures]` of the settings, and a stroke being drawn.
    gestures: []const keys.Entry = &.{},
    /// Hot corners: their actions, the wait, and where the pointer is now.
    corner_actions: []const keys.Entry = &.{},
    corner_delay_ms: u32 = 250,
    rollup_height: u32 = 36,
    corner_track: corners_mod.Tracker = .{},
    corner_timer: ?*c.wl_event_source = null,
    /// Night light: how warm the screen is now, and the timer that looks at the clock.
    night_amount: f32 = 0,
    night_timer: ?*c.wl_event_source = null,
    gesture_on: bool = false,
    gesture_pts: std.ArrayList([2]f32) = .empty,
    /// Motion blur: when something last moved.
    motion_ms: u32 = 0,
    /// The cube turning from one workspace to another, while it does.
    cube: ?CubeTurn = null,
    snow: ?snow_mod.Snow = null,
    snow_ms: u32 = 0,
    /// The pointer finder: when it started (0 = not showing).
    finder_ms: u32 = 0,
    sprite_list: std.ArrayList(gfx.Sprite) = .empty,
    /// Windows that have closed and are fading out, and the same for this frame in the form the composer takes.
    ghosts: std.ArrayList(GhostRec) = .empty,
    ghost_out: std.ArrayList(gfx.Ghost) = .empty,
    lens_on: bool = false,
    fire: ?fire_mod.Fire = null,
    fire_on: bool = false,
    fire_ms: u32 = 0,
    paint_on: bool = false,
    paint_down: bool = false,
    paint_pts: std.ArrayList([2]f32) = .empty,
    ripples: [gfx.Post.max_ripples]RippleRec = std.mem.zeroes([gfx.Post.max_ripples]RippleRec),
    ripple_last: [2]f64 = .{ -1000, -1000 },
    /// Shake to find the pointer: the detector, the enlarged picture of the pointer (a scene buffer) and its timer.
    shake: shake_mod.Shake = .{},
    shake_node: ?*c.wlr_scene_buffer = null,
    shake_hidden: bool = false,
    shake_timer: ?*c.wl_event_source = null,
    shake_img: ?*CursorBuf = null,
    /// Mouse effects: the lights, when they were last moved, and where the pointer was when a trail light was last put down.
    sparks: ?sparks_mod.Sparks = null,
    sparks_ms: u32 = 0,
    trail_last: [2]f64 = .{ -1000, -1000 },
    filter: filters.Filter = .none,
    layout_options: layout.Options = .{},
    /// Edge snapping while a window is dragged: on or off (compositor.toml), the zone under the pointer and its preview.
    edge_snap: bool = true,
    /// The card of layouts shown at the top of the screen during a drag (and snap assist after a drop on it).
    snap_layouts: bool = true,
    snap_target: ?layout.Target = null,
    /// The overlay zone the drop landed on (layout, zone), for snap assist.
    snap_hit: ?layout.ZoneIndex = null,
    snap_preview: ?*c.wlr_scene_rect = null,
    /// The outline glides to where a drop would go: where it is drawn now, and the time it was last moved. While it
    /// is on its way it holds one of `animating`, so that frames keep coming.
    snap_shown: [4]f32 = .{ 0, 0, 0, 0 },
    snap_goal: layout.Rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 },
    snap_ms: u32 = 0,
    snap_gliding: bool = false,
    /// The layout card shown at the top of the screen while dragging (built from scene rectangles).
    overlay_on: bool = false,
    overlay_tree: ?*c.wlr_scene_tree = null,
    overlay_box: layout.Rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 },
    overlay_zones: [layout.snap_layouts.len][4]?*c.wlr_scene_rect = std.mem.zeroes([layout.snap_layouts.len][4]?*c.wlr_scene_rect),
    opened: usize = 0, // windows opened so far, for cascading
    keyboards: std.ArrayList(*Keyboard) = .empty,

    cursor_mode: CursorMode = .passthrough,
    grabbed: ?*Toplevel = null,
    grab_x: f64 = 0,
    grab_y: f64 = 0,
    grab_box: c.wlr_box = std.mem.zeroes(c.wlr_box),
    resize_edges: u32 = 0,

    layout_change: c.wl_listener = std.mem.zeroes(c.wl_listener),
    new_output: c.wl_listener = std.mem.zeroes(c.wl_listener),
    new_xdg_toplevel: c.wl_listener = std.mem.zeroes(c.wl_listener),
    new_xdg_popup: c.wl_listener = std.mem.zeroes(c.wl_listener),
    new_layer_surface: c.wl_listener = std.mem.zeroes(c.wl_listener),
    new_lock: c.wl_listener = std.mem.zeroes(c.wl_listener),
    new_x_surface: c.wl_listener = std.mem.zeroes(c.wl_listener),
    x_ready: c.wl_listener = std.mem.zeroes(c.wl_listener),
    xwayland: ?*c.wlr_xwayland = null,
    output_apply: c.wl_listener = std.mem.zeroes(c.wl_listener),
    output_test: c.wl_listener = std.mem.zeroes(c.wl_listener),
    output_power: c.wl_listener = std.mem.zeroes(c.wl_listener),
    new_decoration: c.wl_listener = std.mem.zeroes(c.wl_listener),
    new_virtual_keyboard: c.wl_listener = std.mem.zeroes(c.wl_listener),
    new_virtual_pointer: c.wl_listener = std.mem.zeroes(c.wl_listener),
    request_set_primary: c.wl_listener = std.mem.zeroes(c.wl_listener),
    request_set_shape: c.wl_listener = std.mem.zeroes(c.wl_listener),
    cursor_motion: c.wl_listener = std.mem.zeroes(c.wl_listener),
    cursor_motion_absolute: c.wl_listener = std.mem.zeroes(c.wl_listener),
    cursor_button: c.wl_listener = std.mem.zeroes(c.wl_listener),
    cursor_axis: c.wl_listener = std.mem.zeroes(c.wl_listener),
    cursor_frame: c.wl_listener = std.mem.zeroes(c.wl_listener),
    new_input: c.wl_listener = std.mem.zeroes(c.wl_listener),
    request_cursor: c.wl_listener = std.mem.zeroes(c.wl_listener),
    pointer_focus_change: c.wl_listener = std.mem.zeroes(c.wl_listener),
    request_set_selection: c.wl_listener = std.mem.zeroes(c.wl_listener),
    request_start_drag: c.wl_listener = std.mem.zeroes(c.wl_listener),
    start_drag: c.wl_listener = std.mem.zeroes(c.wl_listener),
    drag_icon_destroy: c.wl_listener = std.mem.zeroes(c.wl_listener),
    /// What is drawn at the pointer while a drag and drop is under way (null when none).
    drag_icon: ?*c.wlr_scene_tree = null,
};

pub var server: Server = undefined;

/// `--kiosk COMMAND`, for a login screen: only COMMAND is started, and there are no shortcuts (nothing
/// may open a terminal or run a program), no X11 programs and no window dragging with Alt. Console
/// switching still works. The command ends the compositor with `kill "$DKDE_SESSION_PID"`.
pub var kiosk: ?[]const u8 = null;
/// `--app COMMAND`, for dkde-run: a kiosk for one ordinary program. X11 programs work, its windows are
/// maximized (full screen only when the program asks, as a video does; dialogs are not), and Alt+Tab and Alt+F4 are the only shortcuts.
pub var app_mode = false;

pub fn listen(signal: *c.wl_signal, listener: *c.wl_listener, notify: c.wl_notify_func_t) void {
    listener.notify = notify;
    c.wl_signal_add(signal, listener);
}

pub fn unlisten(listener: *c.wl_listener) void {
    // A listener that was never added (or already removed) has no links.
    if (listener.link.next == null or listener.link.prev == null) return;
    c.wl_list_remove(&listener.link);
    listener.link.next = null;
    listener.link.prev = null;
}

// ---- outputs -------------------------------------------------------------------------------------------------

const CubeTurn = struct { from: usize, to: usize, start_ms: u32 };

/// A closed window's last picture, held (locked) until it has faded.
const GhostRec = struct { buf: *c.wlr_client_buffer, x: f32, y: f32, w: f32, h: f32, start_ms: u32, style: gfx.Ghost.Style = .fade, look: anim.Style = .fade, seed: u32 = 0 };

const GroupRec = struct { id: u32, active: *Toplevel };

const RippleRec = struct { x: f32 = 0, y: f32 = 0, start_ms: u32 = 0, live: bool = false };

/// While the cube draws one workspace's face: that workspace (the scene then shows only its windows).
pub var face_filter: ?usize = null;

pub fn setFaceFilter(ws: ?usize) void {
    face_filter = ws;
}

/// The start of wlr_output_event_present, which C interop cannot read whole (musl's timespec is opaque to it).
const PresentEvent = extern struct { output: *c.wlr_output, commit_seq: u32, presented: bool };

const Output = struct {
    output: *c.wlr_output,
    /// The last frame of this screen was drawn by the effects, not by the scene: the scene's damage is stale.
    custom_drawn: bool = false,
    frame: c.wl_listener = std.mem.zeroes(c.wl_listener),
    request_state: c.wl_listener = std.mem.zeroes(c.wl_listener),
    destroy: c.wl_listener = std.mem.zeroes(c.wl_listener),
    present: c.wl_listener = std.mem.zeroes(c.wl_listener),
    /// A lock program waits for this screen to show black: the first commit that counts.
    lock_wait: ?u32 = null,
    /// What panels on this screen leave for windows (null before it is worked out).
    usable: ?layout.Rect = null,

    pub fn onFrame(listener: ?*c.wl_listener, _: ?*anyopaque) callconv(.c) void {
        const self: *Output = @fieldParentPtr("frame", listener.?);
        const scene_output = c.wlr_scene_get_scene_output(server.scene, self.output) orelse return;
        // std's timespec rather than the C one: musl's is an opaque type to translate-c.
        var now: std.c.timespec = undefined;
        _ = std.c.clock_gettime(.MONOTONIC, &now);
        tickAnimations(nowMs(&now));
        const rolling = tickRollups(nowMs(&now));
        if (rolling) c.wlr_output_schedule_frame(self.output);
        tickZoom(nowMs(&now));
        tickWobbles(nowMs(&now));
        const post = currentPost(self.output);
        const wobbling = anyWobble();
        const cube = currentCube(nowMs(&now));
        const sprites = currentSprites(nowMs(&now), self.output);
        const ghosts = currentGhosts(nowMs(&now));
        updateTabUi();
        // A locked screen is drawn from the scene alone, under its black cover:
        // the effects draw windows on top of the scene.
        // The effects drawer assumes an upright screen: a turned one is drawn by the scene alone.
        const upright = self.output.transform == c.WL_OUTPUT_TRANSFORM_NORMAL;
        if (!server.locked and upright and (server.animating > 0 or server.overview != null or post.active() or wobbling or blurNeeded() or looksOn() or dimNeeded() or cube != null or sprites.len > 0 or ghosts.len > 0 or anyShelved())) {
            const drawn = if (server.gfx) |g|
                g.compose(self.output, server.output_layout, &server.scene.*.tree, xfOf, post, cube, sprites, ghosts)
            else
                render.compose(self.output, server.output_layout, &server.scene.*.tree, xfOf);
            if (drawn) {
                self.custom_drawn = true;
            } else {
                _ = c.wlr_scene_output_commit(scene_output, null);
            }
            if (server.animating > 0 or overviewMoving() or zoomMoving() or wobbling or cube != null or sprites.len > 0 or ghosts.len > 0 or post.ripple_count > 0 or post.motion > 0) c.wlr_output_schedule_frame(self.output);
        } else {
            if (self.custom_drawn) {
                // The scene output does not know what was drawn behind its back.
                c.wlr_damage_ring_add_whole(&scene_output.*.damage_ring);
                self.custom_drawn = false;
            }
            if (self.lock_wait != null) {
                // The frame to be presented must be drawn even if nothing seems to have changed. Noted before
                // the commit: it may be presented from inside it.
                c.wlr_damage_ring_add_whole(&scene_output.*.damage_ring);
                self.lock_wait = self.output.commit_seq +% 1;
            }
            const committed = c.wlr_scene_output_commit(scene_output, null);
            // A commit that did not happen presents nothing, and no frame follows by itself: the lock waits on
            // this screen's next frame, so ask for one (the lock's own time limit ends the asking).
            if (!committed and self.lock_wait != null) c.wlr_output_schedule_frame(self.output);
            // Animations and the overview move on only from frames, and the scene alone may see no damage.
            const overview_pending = if (server.overview) |ov| ov.closing or overviewMoving() else false;
            if (server.animating > 0 or overview_pending) c.wlr_output_schedule_frame(self.output);
        }
        c.wlr_scene_output_send_frame_done(scene_output, @ptrCast(&now));
    }

    pub fn onPresent(listener: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
        const self: *Output = @fieldParentPtr("present", listener.?);
        const event: *const PresentEvent = @ptrCast(@alignCast(data));
        const wanted = self.lock_wait orelse return;
        // The sequence number wraps: "not before the wanted one".
        if (!event.presented or event.commit_seq -% wanted >= 1 << 31) return;
        self.lock_wait = null;
        confirmLock();
    }

    pub fn onRequestState(listener: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
        const self: *Output = @fieldParentPtr("request_state", listener.?);
        const event: *c.wlr_output_event_request_state = @ptrCast(@alignCast(data));
        _ = c.wlr_output_commit_state(self.output, event.state);
    }

    pub fn onDestroy(listener: ?*c.wl_listener, _: ?*anyopaque) callconv(.c) void {
        const self: *Output = @fieldParentPtr("destroy", listener.?);
        c._wlr_log(c.WLR_INFO, "output %s removed", self.output.name);
        // The scene output must go before anything else moves a window. wlroots would only destroy it after
        // the output's destroy signal, and the output layout's change (which runs `arrange`, below) comes in
        // between: windows are moved while the dying output is still a scene output, one overlapping it is
        // sent "enter" for it again, and that adds a listener to the output's `bind` signal after its
        // destroy signal has gone. `wlr_output_finish` then aborts (Assertion failed:
        // wl_list_empty(&output->events.bind.listener_list)), the compositor with it. Seen when a TV's HDMI
        // link dropped (docs/requests-2026-12-02-dkde-games.md): it happened only when a window overlapped.
        if (c.wlr_scene_get_scene_output(server.scene, self.output)) |scene_output| c.wlr_scene_output_destroy(scene_output);
        for (server.outputs.items, 0..) |o, i| {
            if (o == self) {
                _ = server.outputs.orderedRemove(i);
                break;
            }
        }
        unlisten(&self.frame);
        unlisten(&self.request_state);
        unlisten(&self.destroy);
        unlisten(&self.present);
        const output = self.output;
        gpa.destroy(self);
        confirmLock();
        closeLayersOn(output);
        // The screen that went may have been the only lit one.
        queueSettle();
    }
};

/// Layer surfaces belong to one output. When it goes (unplugged, or a switch to another console, which
/// removes every output) they are told they are closed; their programs make new ones for the new output.
fn closeLayersOn(output: *c.wlr_output) void {
    var i = server.layer_surfaces.items.len;
    while (i > 0) {
        i -= 1;
        // Closing one takes it out of the list.
        if (i >= server.layer_surfaces.items.len) continue;
        const surface = server.layer_surfaces.items[i].surface;
        if (surface.*.output != output) continue;
        surface.*.output = null;
        c.wlr_layer_surface_v1_destroy(surface);
    }
}

/// "1280x720" as {1280, 720}; null for anything else or a size outside 64 to 8192.
fn parseSize(text: []const u8) ?[2]i32 {
    const x = std.mem.indexOfScalar(u8, text, 'x') orelse return null;
    const w = std.fmt.parseInt(i32, text[0..x], 10) catch return null;
    const h = std.fmt.parseInt(i32, text[x + 1 ..], 10) catch return null;
    if (w < 64 or h < 64 or w > 8192 or h > 8192) return null;
    return .{ w, h };
}

test "output size from the environment" {
    try std.testing.expectEqual([2]i32{ 1280, 720 }, parseSize("1280x720").?);
    try std.testing.expect(parseSize("1280") == null);
    try std.testing.expect(parseSize("10x10") == null);
    try std.testing.expect(parseSize("axb") == null);
}

fn onNewOutput(_: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    const output: *c.wlr_output = @ptrCast(@alignCast(data));
    _ = c.wlr_output_init_render(output, server.allocator, server.renderer);

    // An output that has been here before (after a switch to another console they all come back as new
    // ones) gets the mode, scale, rotation and place it was last given.
    var nb: [512]u8 = undefined;
    const saved = savedOutput(screenName(&nb, output));
    var state: c.wlr_output_state = undefined;
    c.wlr_output_state_init(&state);
    c.wlr_output_state_set_enabled(&state, true);
    const preferred = c.wlr_output_preferred_mode(output);
    var mode = preferred;
    if (saved) |s| {
        if (findMode(output, s)) |found| mode = found;
        c.wlr_output_state_set_scale(&state, s.scale);
        c.wlr_output_state_set_transform(&state, s.transform);
    }
    if (mode != null) {
        c.wlr_output_state_set_mode(&state, mode);
    } else if (std.c.getenv("DKDE_OUTPUT_SIZE")) |size_text| {
        // An output with no modes of its own (the headless backend's) is as large as dkde-run --inline
        // measured the terminal: WIDTHxHEIGHT.
        if (parseSize(std.mem.span(size_text))) |size| c.wlr_output_state_set_custom_mode(&state, size[0], size[1], 30000);
    }
    var shown = c.wlr_output_commit_state(output, &state);
    if (!shown and mode != preferred) {
        c._wlr_log(c.WLR_ERROR, "output %s: the saved mode was refused; trying its preferred one", output.name);
        c.wlr_output_state_set_mode(&state, preferred);
        shown = c.wlr_output_commit_state(output, &state);
    }
    c._wlr_log(c.WLR_INFO, "output %s added: %dx%d at %d mHz, scale %.2f%s%s", output.name, output.width, output.height, output.refresh, @as(f64, output.scale), @as([*:0]const u8, if (saved != null) ", settings restored" else ""), @as([*:0]const u8, if (shown) "" else ", COULD NOT BE TURNED ON"));
    c.wlr_output_state_finish(&state);

    const out = gpa.create(Output) catch {
        // Lit but never drawn is worse than off.
        var off: c.wlr_output_state = undefined;
        c.wlr_output_state_init(&off);
        c.wlr_output_state_set_enabled(&off, false);
        _ = c.wlr_output_commit_state(output, &off);
        c.wlr_output_state_finish(&off);
        return;
    };
    out.* = .{ .output = output };
    // An output the compositor cannot keep track of is not left lit: the lock, the panels and the covers would miss it.
    server.outputs.append(gpa, out) catch {
        gpa.destroy(out);
        var off: c.wlr_output_state = undefined;
        c.wlr_output_state_init(&off);
        c.wlr_output_state_set_enabled(&off, false);
        _ = c.wlr_output_commit_state(output, &off);
        c.wlr_output_state_finish(&off);
        return;
    };
    listen(&output.events.frame, &out.frame, Output.onFrame);
    listen(&output.events.request_state, &out.request_state, Output.onRequestState);
    listen(&output.events.destroy, &out.destroy, Output.onDestroy);
    listen(&output.events.present, &out.present, Output.onPresent);

    const layout_output = if (saved != null and saved.?.placed) c.wlr_output_layout_add(server.output_layout, output, saved.?.x, saved.?.y) else c.wlr_output_layout_add_auto(server.output_layout, output);
    const scene_output = c.wlr_scene_output_create(server.scene, output);
    c.wlr_scene_output_layout_add_output(server.scene_layout, layout_output, scene_output);
    // Which should be off is decided when all that are coming have come.
    queueSettle();
    publishOutputs();
    // R5-CMP-014: a screen plugged in while a lock waits for blank screens is waited for as well, or `locked`
    // could be sent before this one shows black. Same sentinel `awaitBlankScreens` uses; the lock's own timer
    // (still armed while the lock has not told) ends the wait if the screen never presents.
    if (server.lock) |lock| {
        if (!lock.told and out.output.enabled) {
            out.lock_wait = out.output.commit_seq +% (1 << 30);
            c.wlr_output_schedule_frame(out.output);
        }
    }
}

/// An output's setup, as output management (Settings > Display, wlr-randr) last left it.
const SavedOutput = struct {
    /// The connector and the screen on it: another screen on the same socket
    /// does not take over these settings.
    name: []u8,
    enabled: bool = true,
    /// Whether a place was ever chosen for it (x, y).
    placed: bool = false,
    width: i32 = 0,
    height: i32 = 0,
    refresh: i32 = 0,
    scale: f32 = 1,
    transform: c.enum_wl_output_transform = 0,
    x: i32 = 0,
    y: i32 = 0,
};

fn screenName(buf: []u8, output: *const c.wlr_output) []const u8 {
    const connector = std.mem.span(output.name);
    return std.fmt.bufPrint(buf, "{s}|{s}|{s}|{s}", .{ connector, spanOrEmpty(output.make), spanOrEmpty(output.model), spanOrEmpty(output.serial) }) catch connector;
}

fn savedOutput(name: []const u8) ?*SavedOutput {
    for (server.saved_outputs.items) |*s| {
        if (std.mem.eql(u8, s.name, name)) return s;
    }
    return null;
}

fn rememberOutput(head: *const c.wlr_output_head_v1_state) void {
    const output: *c.wlr_output = head.output orelse return;
    var nb: [512]u8 = undefined;
    const name = screenName(&nb, output);
    const s = savedOutput(name) orelse blk: {
        const copy = gpa.dupe(u8, name) catch return;
        server.saved_outputs.append(gpa, .{ .name = copy }) catch {
            gpa.free(copy);
            return;
        };
        break :blk &server.saved_outputs.items[server.saved_outputs.items.len - 1];
    };
    s.enabled = head.enabled;
    // Switching an output off says nothing about the rest: keep what it had.
    if (!head.enabled) return;
    s.width = output.width;
    s.height = output.height;
    s.refresh = output.refresh;
    s.scale = output.scale;
    s.transform = output.transform;
    s.x = head.x;
    s.y = head.y;
    s.placed = true;
}

/// Once the screens that are coming or going have done so: those switched off
/// by choice are off again, and whatever was chosen, one is lit.
fn settleOutputs(_: ?*anyopaque) callconv(.c) void {
    server.settle_queued = false;
    if (server.outputs.items.len == 0) return;
    const wanted = struct {
        fn on(output: *c.wlr_output) bool {
            var nb: [512]u8 = undefined;
            const saved = savedOutput(screenName(&nb, output)) orelse return true;
            return saved.enabled;
        }
    };
    var any_wanted = false;
    for (server.outputs.items) |o| {
        if (wanted.on(o.output)) any_wanted = true;
    }
    var lit = false;
    for (server.outputs.items) |o| {
        if (wanted.on(o.output) and o.output.enabled) lit = true;
    }
    if (!lit) {
        // Light one that is wanted, or, when none is, the first.
        for (server.outputs.items) |o| {
            if (any_wanted and !wanted.on(o.output)) continue;
            if (setOutputEnabled(o.output, true)) {
                lit = true;
                break;
            }
        }
    }
    if (!lit or !any_wanted) return;
    for (server.outputs.items) |o| {
        if (!wanted.on(o.output) and o.output.enabled) _ = setOutputEnabled(o.output, false);
    }
    publishOutputs();
}

fn setOutputEnabled(output: *c.wlr_output, on: bool) bool {
    var state: c.wlr_output_state = undefined;
    c.wlr_output_state_init(&state);
    defer c.wlr_output_state_finish(&state);
    c.wlr_output_state_set_enabled(&state, on);
    if (on) {
        if (c.wlr_output_preferred_mode(output)) |mode| c.wlr_output_state_set_mode(&state, mode);
    }
    if (!c.wlr_output_commit_state(output, &state)) return false;
    if (on) {
        if (c.wlr_output_layout_get(server.output_layout, output) == null) {
            const layout_output = c.wlr_output_layout_add_auto(server.output_layout, output);
            if (c.wlr_scene_get_scene_output(server.scene, output)) |scene_output| c.wlr_scene_output_layout_add_output(server.scene_layout, layout_output, scene_output);
        }
    } else c.wlr_output_layout_remove(server.output_layout, output);
    return true;
}

fn queueSettle() void {
    if (server.settle_queued) return;
    const events = c.wl_display_get_event_loop(server.display) orelse return;
    if (c.wl_event_loop_add_idle(events, settleOutputs, null) != null) server.settle_queued = true;
}

fn findMode(output: *c.wlr_output, s: *const SavedOutput) ?*c.wlr_output_mode {
    var node: *c.struct_wl_list = @ptrCast(output.modes.next);
    while (node != &output.modes) : (node = @ptrCast(node.next)) {
        const mode: *c.wlr_output_mode = @fieldParentPtr("link", node);
        if (mode.width == s.width and mode.height == s.height and mode.refresh == s.refresh) return mode;
    }
    return null;
}

// ---- output management (wlr-randr, Settings > Display, screen off) ---------------------------------------------

/// Tells output-management clients how the outputs are set up now.
fn publishOutputs() void {
    const cfg = c.wlr_output_configuration_v1_create() orelse return;
    for (server.outputs.items) |o| {
        const head = c.wlr_output_configuration_head_v1_create(cfg, o.output) orelse continue;
        if (c.wlr_output_layout_get(server.output_layout, o.output)) |l| {
            head.*.state.x = l.*.x;
            head.*.state.y = l.*.y;
        }
    }
    c.wlr_output_manager_v1_set_configuration(server.output_manager, cfg);
}

/// Applies (or only tests) what a client asked for. True when every output accepted it.
fn applyOutputConfig(cfg: *c.wlr_output_configuration_v1, test_only: bool) bool {
    // Every head is tested first, so one that fails leaves the others as they were.
    if (!test_only and !applyOutputConfig(cfg, true)) return false;
    var ok = true;
    var node: *c.struct_wl_list = @ptrCast(cfg.heads.next);
    while (node != &cfg.heads) : (node = @ptrCast(node.next)) {
        const head: *c.wlr_output_configuration_head_v1 = @fieldParentPtr("link", node);
        const output = head.state.output;
        // A position far outside any screen would overflow the layout's sums (the client chooses it).
        if (head.state.enabled and (@abs(head.state.x) > 1 << 20 or @abs(head.state.y) > 1 << 20)) {
            ok = false;
            continue;
        }
        var state: c.wlr_output_state = undefined;
        c.wlr_output_state_init(&state);
        c.wlr_output_head_v1_state_apply(&head.state, &state);
        const accepted = if (test_only) c.wlr_output_test_state(output, &state) else c.wlr_output_commit_state(output, &state);
        c.wlr_output_state_finish(&state);
        if (!accepted) ok = false;
    }
    if (ok and !test_only) {
        node = @ptrCast(cfg.heads.next);
        while (node != &cfg.heads) : (node = @ptrCast(node.next)) {
            const head: *c.wlr_output_configuration_head_v1 = @fieldParentPtr("link", node);
            rememberOutput(&head.state);
            if (head.state.enabled) {
                // An output that was out of the layout (switched off before) must rejoin the scene's layout too, or its
                // picture stays unplaced.
                const was_out = c.wlr_output_layout_get(server.output_layout, head.state.output) == null;
                const layout_output = c.wlr_output_layout_add(server.output_layout, head.state.output, head.state.x, head.state.y);
                if (was_out and layout_output != null) {
                    if (c.wlr_scene_get_scene_output(server.scene, head.state.output)) |scene_output| c.wlr_scene_output_layout_add_output(server.scene_layout, layout_output, scene_output);
                }
            } else {
                c.wlr_output_layout_remove(server.output_layout, head.state.output);
            }
        }
    }
    return ok;
}

fn onOutputApply(_: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    const cfg: *c.wlr_output_configuration_v1 = @ptrCast(@alignCast(data));
    if (applyOutputConfig(cfg, false)) c.wlr_output_configuration_v1_send_succeeded(cfg) else c.wlr_output_configuration_v1_send_failed(cfg);
    c.wlr_output_configuration_v1_destroy(cfg);
    publishOutputs();
}

fn onOutputTest(_: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    const cfg: *c.wlr_output_configuration_v1 = @ptrCast(@alignCast(data));
    if (applyOutputConfig(cfg, true)) c.wlr_output_configuration_v1_send_succeeded(cfg) else c.wlr_output_configuration_v1_send_failed(cfg);
    c.wlr_output_configuration_v1_destroy(cfg);
}

/// wlr-output-power-management: a client (dkde-idle) blanks or wakes one output. The output keeps its mode and
/// place; only its power state changes, so waking it is a plain commit and no output is ever left unconfigured.
fn onOutputPower(_: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    const event: *c.wlr_output_power_v1_set_mode_event = @ptrCast(@alignCast(data));
    const on = event.mode == c.ZWLR_OUTPUT_POWER_V1_MODE_ON;
    const output: *c.wlr_output = event.output;
    if (output.enabled == on) return;
    var state: c.wlr_output_state = undefined;
    c.wlr_output_state_init(&state);
    defer c.wlr_output_state_finish(&state);
    c.wlr_output_state_set_enabled(&state, on);
    if (!c.wlr_output_commit_state(output, &state)) {
        std.log.warn("output power: could not switch {s} {s}", .{ output.name, if (on) "on" else "off" });
        return;
    }
    if (on) c.wlr_output_schedule_frame(output);
}

// ---- windows -------------------------------------------------------------------------------------------------

/// The widest and tallest a window is taken to be.
const max_window_side = 32767;

pub const Toplevel = struct {
    /// A window is either an xdg-shell toplevel or an X11 window (through Xwayland).
    xdg: ?*c.wlr_xdg_toplevel = null,
    xs: ?*c.wlr_xwayland_surface = null,
    tree: *c.wlr_scene_tree,
    /// The surface drawn for an X11 window (it exists while the window is associated with a wl_surface).
    x_scene: ?*c.wlr_scene_surface = null,
    x_scene_destroy: c.wl_listener = std.mem.zeroes(c.wl_listener),
    x_associate: c.wl_listener = std.mem.zeroes(c.wl_listener),
    x_dissociate: c.wl_listener = std.mem.zeroes(c.wl_listener),
    x_request_configure: c.wl_listener = std.mem.zeroes(c.wl_listener),
    x_commit: c.wl_listener = std.mem.zeroes(c.wl_listener),
    x_set_decorations: c.wl_listener = std.mem.zeroes(c.wl_listener),
    x_set_window_type: c.wl_listener = std.mem.zeroes(c.wl_listener),
    x_set_override_redirect: c.wl_listener = std.mem.zeroes(c.wl_listener),
    /// The title bar of an X11 window that has one (titlebar.zig), and whether it is drawn as the active one.
    deco: ?*titlebar.Deco = null,
    active: bool = false,
    /// In the lists of windows: set at map and taken back at unmap. Whether an X11
    /// window is override-redirect may change while it is mapped, so it is this
    /// record, not that flag, that says what there is to undo.
    listed: bool = false,
    /// Kept out of the tiling (a dialog, or a window the user floated).
    floating: bool = false,
    /// Where it was before tiling took it, to put it back.
    saved: ?layout.Rect = null,
    /// Where a floating window was before it was snapped, for Super+Down and for the size it gets back when it is
    /// dragged away by its title. Dropped when it is moved or resized by hand.
    unsnap: ?layout.Rect = null,
    minimized: bool = false,
    /// Visible on every workspace.
    sticky: bool = false,
    /// Kept above or below the other windows.
    above: bool = false,
    below: bool = false,
    /// The window's own opacity (1 = opaque); dimming for focus comes on top of it.
    opacity: f32 = 1.0,
    anim: ?anim.Anim = null,
    /// The bend of the style being played (`anim.atStyled` fills it; the frame points at it).
    deform: anim.Deform = .{},
    /// Wobbly windows: the spring mesh while the window swings, and where the window was last frame.
    wobble: ?*wobble_mod.Wobble = null,
    /// The window's latest picture (locked), kept so a close animation has something to draw, and where it was.
    /// Shelved: drawn as a small thumbnail at the edge of the screen (the real window is hidden).
    shelved: bool = false,
    /// The tab group it belongs to (0 = none): only the group's active window is shown.
    group: u32 = 0,
    snap: ?*c.wlr_client_buffer = null,
    snap_rect: [4]f32 = .{ 0, 0, 0, 0 },
    last_geom: ?layout.Rect = null,
    /// Minimized by Show Desktop, so that it can bring it back.
    hidden_by_desktop: bool = false,
    maximized: bool = false,
    fullscreen: bool = false,
    /// Rolled up to its title bar: how tall it is shown now (it moves while rolling), and the roll in progress.
    rolled: bool = false,
    roll_h: f32 = 0,
    roll_from: f32 = 0,
    roll_to: f32 = 0,
    roll_start: u32 = 0,
    rolling: bool = false,
    /// Where it was before it was maximized or made fullscreen.
    before: ?layout.Rect = null,
    /// The workspace it is on.
    workspace: usize = 0,
    /// Where tiling wants the window's content; kept so it can be moved again when the client changes its own margins.
    cell: ?layout.Rect = null,
    /// What the taskbar sees of this window.
    handle: ?*c.wlr_foreign_toplevel_handle_v1 = null,
    handle_activate: c.wl_listener = std.mem.zeroes(c.wl_listener),
    handle_close: c.wl_listener = std.mem.zeroes(c.wl_listener),
    handle_minimize: c.wl_listener = std.mem.zeroes(c.wl_listener),
    set_title: c.wl_listener = std.mem.zeroes(c.wl_listener),
    set_app_id: c.wl_listener = std.mem.zeroes(c.wl_listener),

    map: c.wl_listener = std.mem.zeroes(c.wl_listener),
    unmap: c.wl_listener = std.mem.zeroes(c.wl_listener),
    commit: c.wl_listener = std.mem.zeroes(c.wl_listener),
    destroy: c.wl_listener = std.mem.zeroes(c.wl_listener),
    request_move: c.wl_listener = std.mem.zeroes(c.wl_listener),
    request_resize: c.wl_listener = std.mem.zeroes(c.wl_listener),
    request_maximize: c.wl_listener = std.mem.zeroes(c.wl_listener),
    request_fullscreen: c.wl_listener = std.mem.zeroes(c.wl_listener),
    request_minimize: c.wl_listener = std.mem.zeroes(c.wl_listener),
    x_request_activate: c.wl_listener = std.mem.zeroes(c.wl_listener),

    pub fn surf(self: *const Toplevel) ?*c.wlr_surface {
        if (self.xdg) |x| return x.base.*.surface;
        if (self.xs) |x| return x.surface;
        return null;
    }

    pub fn title(self: *const Toplevel) [*c]const u8 {
        if (self.xdg) |x| return if (x.title != null) x.title else "";
        if (self.xs) |x| return if (x.title != null) x.title else "";
        return "";
    }

    pub fn appId(self: *const Toplevel) [*c]const u8 {
        if (self.xdg) |x| return if (x.app_id != null) x.app_id else "";
        if (self.xs) |x| return if (x.class != null) x.class else "";
        return "";
    }

    pub fn sendClose(self: *Toplevel) void {
        if (self.xdg) |x| c.wlr_xdg_toplevel_send_close(x);
        if (self.xs) |x| c.wlr_xwayland_surface_close(x);
    }

    pub fn activate(self: *Toplevel, on: bool) void {
        if (self.xdg) |x| _ = c.wlr_xdg_toplevel_set_activated(x, on);
        if (self.xs) |x| c.wlr_xwayland_surface_activate(x, on);
        self.active = on;
        titlebar.sync(self);
    }

    pub fn setTiledEdges(self: *Toplevel, edges: u32) void {
        if (self.xdg) |x| _ = c.wlr_xdg_toplevel_set_tiled(x, edges);
    }

    pub fn setMaxFlag(self: *Toplevel, on: bool) void {
        if (self.xdg) |x| _ = c.wlr_xdg_toplevel_set_maximized(x, on);
        if (self.xs) |x| c.wlr_xwayland_surface_set_maximized(x, on, on);
        titlebar.sync(self);
    }

    pub fn setFullFlag(self: *Toplevel, on: bool) void {
        if (self.xdg) |x| _ = c.wlr_xdg_toplevel_set_fullscreen(x, on);
        if (self.xs) |x| c.wlr_xwayland_surface_set_fullscreen(x, on);
        titlebar.sync(self);
    }

    /// Ready for configure requests (an X11 window always is).
    pub fn ready(self: *const Toplevel) bool {
        if (self.xdg) |x| return x.base.*.initialized;
        return true;
    }

    pub fn reconfigure(self: *Toplevel) void {
        if (self.xdg) |x| _ = c.wlr_xdg_surface_schedule_configure(x.base);
    }

    /// Whether this window is a dialog of `owner`, or a dialog of one.
    pub fn isDialogOf(self: *const Toplevel, owner: *const Toplevel) bool {
        var depth: usize = 0;
        if (self.xdg) |x| {
            const want = owner.xdg orelse return false;
            var p = x.*.parent;
            while (p != null and depth < 8) : (depth += 1) {
                if (p == want) return true;
                p = p.*.parent;
            }
        }
        if (self.xs) |x| {
            const want = owner.xs orelse return false;
            var p = x.*.parent;
            while (p != null and depth < 8) : (depth += 1) {
                if (p == want) return true;
                p = p.*.parent;
            }
        }
        return false;
    }

    pub fn hasParent(self: *const Toplevel) bool {
        if (self.xdg) |x| return x.parent != null;
        if (self.xs) |x| return x.parent != null;
        return false;
    }

    /// An X11 menu or tooltip: placed where it asks, never tiled, never focused.
    pub fn unmanaged(self: *const Toplevel) bool {
        if (self.xs) |x| return x.override_redirect;
        return false;
    }

    /// The window's content size.
    pub fn contentSize(self: *const Toplevel) struct { w: i32, h: i32 } {
        // A program chooses its own size (wp_viewport takes any positive one), and positions are added to it:
        // clamped here so that no later sum overflows.
        if (self.xdg) |x| return .{ .w = std.math.clamp(x.base.*.geometry.width, 0, max_window_side), .h = std.math.clamp(x.base.*.geometry.height, 0, max_window_side) };
        if (self.xs) |x| return .{ .w = x.width, .h = x.height };
        return .{ .w = 0, .h = 0 };
    }

    pub fn wantsMaximized(self: *const Toplevel) bool {
        if (self.xdg) |x| return x.requested.maximized;
        if (self.xs) |x| return x.maximized_vert and x.maximized_horz;
        return false;
    }

    pub fn wantsFullscreen(self: *const Toplevel) bool {
        if (self.xdg) |x| return x.requested.fullscreen;
        if (self.xs) |x| return x.fullscreen;
        return false;
    }

    pub fn onMap(listener: ?*c.wl_listener, _: ?*anyopaque) callconv(.c) void {
        const self: *Toplevel = @fieldParentPtr("map", listener.?);
        c._wlr_log(c.WLR_INFO, "window mapped: %s", self.title());
        if (self.unmanaged()) {
            // A menu or tooltip of an X11 program: where it asks, above the windows, not in any list. It may
            // have been created long before, so it is put on top each time it is shown.
            c.wlr_scene_node_reparent(&self.tree.*.node, server.menu_tree);
            c.wlr_scene_node_raise_to_top(&self.tree.*.node);
            c.wlr_scene_node_set_position(&self.tree.*.node, self.xs.?.x, self.xs.?.y);
            return;
        }
        // An X11 window that was a menu the last time it was shown is in the menus' layer still.
        if (self.tree.*.node.parent == server.menu_tree) c.wlr_scene_node_reparent(&self.tree.*.node, server.trees[2]);
        server.toplevels.append(gpa, self) catch return;
        server.managed.append(gpa, self) catch {};
        self.listed = true;
        // A window with a parent (a dialog) or a fixed size is not tiled.
        if (self.hasParent() or (self.xs != null and self.xs.?.override_redirect)) self.floating = true;
        // The settings opened from the overlay key (Shift+F8) stay a window over the program, not full screen.
        if (app_mode and std.mem.eql(u8, spanOrEmpty(self.appId()), "org.dkde.settings")) self.floating = true;
        self.workspace = server.ws.active;
        // The [[rules]] that match this window, then where it goes (a cascade spot unless asked otherwise, so
        // the place it goes back to when tiling is switched off is a good one).
        const rule = rules.resolve(server.rules, spanOrEmpty(self.appId()), spanOrEmpty(self.title()));
        applyRule(self, rule);
        placeNew(self, rule);
        server.opened += 1;
        addHandle(self);
        showIfVisible(self);
        if (onActiveWorkspace(self)) focus(self);
        updateStacking();
        applyOpacity(self);
        if (onActiveWorkspace(self)) startAnimation(self, .open);
        // A rule decides; otherwise what the window asked for before it was mapped, which could not be
        // done then (the login screen starts fullscreen this way).
        // Under dkde-run --app a program fills the screen by being maximized, not fullscreen: browsers built on
        // Chromium hide their tab strip and address bar when they are told "fullscreen". A program that asks for
        // fullscreen itself (a video, a game) still gets it.
        const fills = app_mode and !self.floating;
        if (rule.maximized orelse (self.wantsMaximized() or fills)) setMaximized(self, true);
        if (rule.fullscreen orelse self.wantsFullscreen()) setFullscreen(self, true);
        arrange();
        titlebar.sync(self);
    }

    pub fn onUnmap(listener: ?*c.wl_listener, _: ?*anyopaque) callconv(.c) void {
        const self: *Toplevel = @fieldParentPtr("unmap", listener.?);
        if (!self.listed) return;
        startGhost(self);
        rememberGeometry(self);
        const had_keyboard = holdsKeyboard(self);
        self.unlist();
        titlebar.remove(self);
        unroll(self);
        // A window that maps again starts afresh: the old flags would make the next maximize or fullscreen
        // request look done already, and a minimized one would take the keyboard unseen.
        if (!app_mode) c.wlr_scene_node_reparent(&self.tree.*.node, server.trees[2]);
        self.fullscreen = false;
        self.maximized = false;
        self.minimized = false;
        self.before = null;
        self.cell = null;
        if (had_keyboard) refocus();
        restackFullscreen();
        arrange();
    }

    /// Takes the window out of everything that remembers it.
    pub fn unlist(self: *Toplevel) void {
        if (!self.listed) return;
        self.listed = false;
        if (server.grabbed == self) resetCursorMode();
        if (pressed_on.* == self) pressed_on.* = null;
        overviewForget(self);
        titlebar.forget(self);
        freeWobble(self);
        if (server.opacify_for == self) server.opacify_for = null;
        leaveGroup(self);
        self.shelved = false;
        if (self.anim != null) {
            self.anim = null;
            if (server.animating > 0) server.animating -= 1;
        }
        dropHandle(self);
        removeFromList(self);
        removeManaged(self);
    }

    pub fn onCommit(listener: ?*c.wl_listener, _: ?*anyopaque) callconv(.c) void {
        const self: *Toplevel = @fieldParentPtr("commit", listener.?);
        if (self.xdg) |x| {
            if (x.base.*.initial_commit) {
                // Let the client pick its own size.
                _ = c.wlr_xdg_toplevel_set_size(x, 0, 0);
            }
        }
        // New surfaces of the window (menus, subsurfaces) start opaque.
        if (self.opacity != 1.0 or server.inactive_opacity != 1.0 or server.effects.trailfocus) applyOpacity(self);
        if (server.effects.animations and server.gfx != null) self.snapshot();
    }

    /// Keeps the window's current picture, so that closing it can fade it out.
    pub fn snapshot(self: *Toplevel) void {
        const surface = self.surf() orelse return;
        const buf = surface.*.buffer orelse return;
        if (self.snap != buf) {
            _ = c.wlr_buffer_lock(&buf.*.base);
            self.releaseSnap();
            self.snap = buf;
        }
        var gx: i32 = 0;
        var gy: i32 = 0;
        if (self.xdg) |x| {
            gx = x.base.*.geometry.x;
            gy = x.base.*.geometry.y;
        }
        self.snap_rect = .{
            @floatFromInt(self.tree.*.node.x - gx),
            @floatFromInt(self.tree.*.node.y - gy),
            @floatFromInt(surface.*.current.width),
            @floatFromInt(surface.*.current.height),
        };
    }

    pub fn releaseSnap(self: *Toplevel) void {
        if (self.snap) |b| c.wlr_buffer_unlock(&b.*.base);
        self.snap = null;
    }

    pub fn onDestroy(listener: ?*c.wl_listener, _: ?*anyopaque) callconv(.c) void {
        const self: *Toplevel = @fieldParentPtr("destroy", listener.?);
        // A window that was never listed (or no longer is) can still have been grabbed or pressed on.
        if (server.grabbed == self) resetCursorMode();
        if (pressed_on.* == self) pressed_on.* = null;
        // Normally done at unmap; nothing may be left pointing at what is freed below.
        self.unlist();
        titlebar.forget(self);
        titlebar.remove(self);
        self.releaseSnap();
        unlisten(&self.map);
        unlisten(&self.unmap);
        unlisten(&self.commit);
        unlisten(&self.destroy);
        unlisten(&self.request_move);
        unlisten(&self.request_resize);
        unlisten(&self.request_maximize);
        unlisten(&self.request_fullscreen);
        unlisten(&self.request_minimize);
        unlisten(&self.x_request_activate);
        // X11 windows only. wlroots aborts when a window it destroys still has anyone listening.
        unlisten(&self.x_associate);
        unlisten(&self.x_dissociate);
        unlisten(&self.x_request_configure);
        unlisten(&self.x_commit);
        unlisten(&self.x_set_decorations);
        unlisten(&self.x_set_window_type);
        unlisten(&self.x_set_override_redirect);
        dropHandle(self);
        // The tree must not go on pointing at the window. An xdg window's tree goes with its xdg_surface,
        // which a program may keep; an X11 window's tree is ours to destroy.
        self.tree.*.node.data = null;
        if (self.xs != null) c.wlr_scene_node_destroy(&self.tree.*.node);
        gpa.destroy(self);
    }

    pub fn onRequestMove(listener: ?*c.wl_listener, _: ?*anyopaque) callconv(.c) void {
        const self: *Toplevel = @fieldParentPtr("request_move", listener.?);
        beginGrab(self, .move, 0);
    }

    pub fn onRequestResize(listener: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
        const self: *Toplevel = @fieldParentPtr("request_resize", listener.?);
        // The two kinds of window send different events.
        const edges = if (self.xs != null)
            @as(*c.wlr_xwayland_resize_event, @ptrCast(@alignCast(data))).edges
        else
            @as(*c.wlr_xdg_toplevel_resize_event, @ptrCast(@alignCast(data))).edges;
        beginGrab(self, .resize, edges);
    }

    /// An X11 program asking for one of its windows to come forward. It may
    /// take the keyboard from another of its own, never from another program.
    pub fn onXRequestActivate(listener: ?*c.wl_listener, _: ?*anyopaque) callconv(.c) void {
        const self: *Toplevel = @fieldParentPtr("x_request_activate", listener.?);
        const x = self.xs orelse return;
        if (!self.listed or server.locked or !onActiveWorkspace(self)) return;
        if (server.seat.*.keyboard_state.focused_surface) |surface| {
            const same = for (server.toplevels.items) |t| {
                if (t.surf() == @as(?*c.wlr_surface, surface)) break t.xs != null and x.pid != 0 and t.xs.?.pid == x.pid;
            } else false;
            if (!same) return;
        }
        setMinimized(self, false);
        focus(self);
    }

    /// A program's own minimize button.
    pub fn onRequestMinimize(listener: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
        const self: *Toplevel = @fieldParentPtr("request_minimize", listener.?);
        var minimize = true;
        if (self.xs) |x| {
            const event: *c.wlr_xwayland_minimize_event = @ptrCast(@alignCast(data));
            minimize = event.minimize;
            c.wlr_xwayland_surface_set_minimized(x, minimize);
        }
        if (self.listed) setMinimized(self, minimize);
    }

    pub fn onRequestMaximize(listener: ?*c.wl_listener, _: ?*anyopaque) callconv(.c) void {
        const self: *Toplevel = @fieldParentPtr("request_maximize", listener.?);
        setMaximized(self, self.wantsMaximized());
    }

    pub fn onRequestFullscreen(listener: ?*c.wl_listener, _: ?*anyopaque) callconv(.c) void {
        const self: *Toplevel = @fieldParentPtr("request_fullscreen", listener.?);
        setFullscreen(self, self.wantsFullscreen());
    }
};

fn removeFromList(t: *Toplevel) void {
    for (server.toplevels.items, 0..) |item, i| {
        if (item == t) {
            _ = server.toplevels.orderedRemove(i);
            return;
        }
    }
}

// ---- the taskbar's view of the windows (wlr-foreign-toplevel-management) -----------------------------------

fn addHandle(t: *Toplevel) void {
    const h = c.wlr_foreign_toplevel_handle_v1_create(server.foreign) orelse return;
    t.handle = h;
    c.wlr_foreign_toplevel_handle_v1_set_title(h, t.title());
    c.wlr_foreign_toplevel_handle_v1_set_app_id(h, t.appId());
    if (c.wlr_output_layout_get_center_output(server.output_layout)) |output| c.wlr_foreign_toplevel_handle_v1_output_enter(h, output);
    listen(&h.*.events.request_activate, &t.handle_activate, onHandleActivate);
    listen(&h.*.events.request_close, &t.handle_close, onHandleClose);
    listen(&h.*.events.request_minimize, &t.handle_minimize, onHandleMinimize);
    if (t.xdg) |x| {
        listen(&x.events.set_title, &t.set_title, onSetTitle);
        listen(&x.events.set_app_id, &t.set_app_id, onSetAppId);
    }
    if (t.xs) |x| {
        listen(&x.events.set_title, &t.set_title, onSetTitle);
        listen(&x.events.set_class, &t.set_app_id, onSetAppId);
    }
}

fn dropHandle(t: *Toplevel) void {
    const h = t.handle orelse return;
    unlisten(&t.handle_activate);
    unlisten(&t.handle_close);
    unlisten(&t.handle_minimize);
    unlisten(&t.set_title);
    unlisten(&t.set_app_id);
    c.wlr_foreign_toplevel_handle_v1_destroy(h);
    t.handle = null;
}

fn onSetTitle(listener: ?*c.wl_listener, _: ?*anyopaque) callconv(.c) void {
    const t: *Toplevel = @fieldParentPtr("set_title", listener.?);
    if (t.handle) |h| c.wlr_foreign_toplevel_handle_v1_set_title(h, t.title());
    titlebar.sync(t);
}

fn onSetAppId(listener: ?*c.wl_listener, _: ?*anyopaque) callconv(.c) void {
    const t: *Toplevel = @fieldParentPtr("set_app_id", listener.?);
    if (t.handle) |h| c.wlr_foreign_toplevel_handle_v1_set_app_id(h, t.appId());
}

fn onHandleActivate(listener: ?*c.wl_listener, _: ?*anyopaque) callconv(.c) void {
    const t: *Toplevel = @fieldParentPtr("handle_activate", listener.?);
    if (server.locked) return;
    bringForward(t);
}

/// Shows a window that was asked for and gives it the keyboard: the workspace it is on first, and a minimized
/// window is restored, so what is typed never goes to a window that cannot be seen.
pub fn bringForward(t: *Toplevel) void {
    if (!onActiveWorkspace(t)) switchWorkspace(t.workspace);
    setMinimized(t, false);
    focus(t);
}

fn onHandleClose(listener: ?*c.wl_listener, _: ?*anyopaque) callconv(.c) void {
    const t: *Toplevel = @fieldParentPtr("handle_close", listener.?);
    t.sendClose();
}

fn onHandleMinimize(listener: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    const t: *Toplevel = @fieldParentPtr("handle_minimize", listener.?);
    const event: *c.wlr_foreign_toplevel_handle_v1_minimized_event = @ptrCast(@alignCast(data));
    setMinimized(t, event.minimized);
}

/// Hides a window (the taskbar shows it as minimized) or brings it back.
pub fn setMinimized(t: *Toplevel, minimized: bool) void {
    if (t.minimized == minimized) return;
    const had_keyboard = holdsKeyboard(t);
    t.minimized = minimized;
    if (t.xs) |x| c.wlr_xwayland_surface_set_minimized(x, minimized);
    if (server.effects.animations and onActiveWorkspace(t) and composable()) {
        // Minimizing: the window stays drawn until the animation ends (finishAnimation hides it).
        // Restoring: it is shown now and grows back.
        if (minimized) {
            startAnimation(t, .minimize);
        } else {
            showIfVisible(t);
            startAnimation(t, .restore);
        }
    } else showIfVisible(t);
    if (t.handle) |h| c.wlr_foreign_toplevel_handle_v1_set_minimized(h, minimized);
    if (minimized and had_keyboard) refocus();
    arrange();
}

// ---- maximize and fullscreen -----------------------------------------------------------------------------------

/// The screen at layout position (x, y), else the middle one.
pub fn outputAt(x: f64, y: f64) ?*c.wlr_output {
    return c.wlr_output_layout_output_at(server.output_layout, x, y) orelse c.wlr_output_layout_get_center_output(server.output_layout);
}

/// The screen a window is on: the one under its middle.
pub fn outputOf(t: *Toplevel) ?*c.wlr_output {
    const g = geometryOf(t);
    return outputAt(@floatFromInt(g.x + @divTrunc(g.w, 2)), @floatFromInt(g.y + @divTrunc(g.h, 2)));
}

/// What panels leave for windows on `output`.
pub fn workAreaOf(output: ?*c.wlr_output) layout.Rect {
    const wanted = output orelse return workArea();
    for (server.outputs.items) |o| {
        if (o.output != wanted) continue;
        return o.usable orelse break;
    }
    return screenAreaOf(output);
}

/// The whole of `output`, panels included, for fullscreen windows.
fn screenAreaOf(output: ?*c.wlr_output) layout.Rect {
    var box: c.wlr_box = std.mem.zeroes(c.wlr_box);
    if (output != null) c.wlr_output_layout_get_box(server.output_layout, output, &box);
    if (box.width <= 0 or box.height <= 0) return screenArea();
    return .{ .x = box.x, .y = box.y, .w = box.width, .h = box.height };
}

/// All the screens together.
pub fn screenArea() layout.Rect {
    var box: c.wlr_box = std.mem.zeroes(c.wlr_box);
    c.wlr_output_layout_get_box(server.output_layout, null, &box);
    if (box.width <= 0 or box.height <= 0) return .{ .x = 0, .y = 0, .w = 1280, .h = 720 };
    return .{ .x = box.x, .y = box.y, .w = box.width, .h = box.height };
}

pub fn setMaximized(t: *Toplevel, on: bool) void {
    if (!t.ready()) return;
    // Before it is shown it has no size or place to go back to; showing it
    // looks at what it asked for.
    if (!t.listed) return t.reconfigure();
    if (on == t.maximized) {
        t.reconfigure();
        return;
    }
    unroll(t);
    const from = geometryOf(t);
    t.maximized = on;
    t.setMaxFlag(on);
    if (on) {
        if (t.before == null) t.before = from;
        place(t, workAreaOf(outputOf(t)));
    } else if (!t.fullscreen) {
        leaveBig(t);
    }
    arrange();
    windowanim.startGlide(t, from);
}

fn setFullscreen(t: *Toplevel, on: bool) void {
    if (!t.ready()) return;
    // Before it is shown it has no size or place to go back to; showing it
    // looks at what it asked for.
    if (!t.listed) return t.reconfigure();
    if (on == t.fullscreen) {
        t.reconfigure();
        return;
    }
    unroll(t);
    // Taken before the flag: a fullscreen window has no title bar.
    if (on and t.before == null) t.before = geometryOf(t);
    t.fullscreen = on;
    t.setFullFlag(on);
    if (on) {
        // The screen the program asked for, if it named one (a screenshot
        // editor must open on the screen it pictured).
        const asked: ?*c.wlr_output = if (t.xdg) |x| x.requested.fullscreen_output else null;
        place(t, screenAreaOf(asked orelse outputOf(t)));
    } else {
        if (t.maximized) place(t, workAreaOf(outputOf(t))) else leaveBig(t);
    }
    restackFullscreen();
    arrange();
}

/// The fullscreen window `t` is, or is a dialog of.
fn fullscreenOwner(t: *Toplevel) ?*Toplevel {
    if (t.fullscreen) return t;
    for (server.toplevels.items) |o| {
        if (o.fullscreen and t.isDialogOf(o)) return o;
    }
    return null;
}

/// Whether `t` belongs above the panels: it is a fullscreen window (or its dialog) that no other window the
/// user switched to since lies over. A window on another screen does not take a fullscreen one down.
fn aboveThePanels(t: *Toplevel) bool {
    const owner = fullscreenOwner(t) orelse return false;
    const area = geometryOf(owner);
    var later = false;
    for (server.toplevels.items) |o| {
        if (o == owner) {
            later = true;
            continue;
        }
        if (!later or o.below or o.minimized or o.shelved or !onActiveWorkspace(o) or !groupShows(o) or o.isDialogOf(owner)) continue;
        if (rectsOverlap(area, geometryOf(o))) return false;
    }
    return true;
}

/// Puts each window in the layer it belongs in: called when the focus order, what is shown or a fullscreen
/// state changes. In --app a fullscreen window stays in the window layer: the layer above would hide the
/// program's own dialogs.
pub fn restackFullscreen() void {
    if (app_mode) return;
    var moved = false;
    for (server.toplevels.items) |t| {
        const want = if (aboveThePanels(t)) server.fs_tree else server.trees[2];
        if (t.tree.*.node.parent == want) continue;
        c.wlr_scene_node_reparent(&t.tree.*.node, want);
        moved = true;
    }
    if (!moved) return;
    // A window moved to a layer lands on top of it: put them back in the order they were used.
    for (server.toplevels.items) |t| c.wlr_scene_node_raise_to_top(&t.tree.*.node);
    updateStacking();
}

/// Back to the place and size from before maximizing or fullscreen.
fn leaveBig(t: *Toplevel) void {
    if (t.before) |r| {
        place(t, r);
        t.before = null;
    }
}

// ---- workspaces ----------------------------------------------------------------------------------------------

/// A window is drawn when it is on the current workspace and not minimized.
pub fn onActiveWorkspace(t: *const Toplevel) bool {
    return t.sticky or t.workspace == server.ws.active;
}

pub fn showIfVisible(t: *Toplevel) void {
    // A shelved window is drawn by the composer as a thumbnail; a window behind another tab is hidden.
    const shown = !t.minimized and onActiveWorkspace(t) and !t.shelved and groupShows(t);
    c.wlr_scene_node_set_enabled(&t.tree.*.node, shown);
    restackFullscreen();
    // A video in a window that was just hidden no longer keeps the screen from locking.
    extras.apply();
}

const log_check_ms = 60 * 1000;
var log_timer: ?*c.wl_event_source = null;

fn logTick(_: ?*anyopaque) callconv(.c) c_int {
    developer.keepSmall();
    if (log_timer) |timer| _ = c.wl_event_source_timer_update(timer, log_check_ms);
    return 0;
}

/// For extras: false for a surface of a window that is minimized, behind another tab or on another workspace
/// (a shelved one is still on the screen, small).
fn surfaceSeen(surface: *c.wlr_surface) bool {
    // Nothing is seen behind the lock: a video there must not keep the screen lit.
    if (server.locked) return false;
    const root = c.wlr_surface_get_root_surface(surface);
    for (server.toplevels.items) |t| {
        if (t.surf() == @as(?*c.wlr_surface, root)) return !t.minimized and onActiveWorkspace(t) and groupShows(t);
    }
    return true;
}

/// Whether the keyboard goes to `t`, or to nothing a window could be missed by.
fn holdsKeyboard(t: *Toplevel) bool {
    const focused = server.seat.*.keyboard_state.focused_surface orelse return true;
    return t.surf() == @as(?*c.wlr_surface, focused);
}

/// The window on top of what can be seen takes the keyboard. When there is
/// none, nothing has it: what is typed must never reach a window that is not
/// there to be seen.
pub fn refocus() void {
    if (server.locked) return;
    if (exclusiveLayer()) |ls| return focusLayer(ls);
    if (topWindow()) |t| {
        // focus() does nothing for the window that already has the keyboard.
        c.wlr_seat_keyboard_clear_focus(server.seat);
        return focus(t);
    }
    c.wlr_seat_keyboard_clear_focus(server.seat);
    for (server.toplevels.items) |t| {
        t.activate(false);
        if (t.handle) |h| c.wlr_foreign_toplevel_handle_v1_set_activated(h, false);
    }
}

/// The window on top among those on the current workspace, if any.
pub fn topWindow() ?*Toplevel {
    var i = server.toplevels.items.len;
    while (i > 0) : (i -= 1) {
        const t = server.toplevels.items[i - 1];
        if (!t.minimized and onActiveWorkspace(t) and !t.shelved and groupShows(t)) return t;
    }
    return null;
}

/// How workspaces change: `workspace-switch`, or the cube when only the old `cube` key is set.
pub fn switchStyle() config.WorkspaceSwitch {
    if (server.effects.workspace_switch != .none) return server.effects.workspace_switch;
    return if (server.effects.cube) .cube else .none;
}

pub fn switchWorkspace(index: usize) void {
    // A taskbar or workspace switcher asking while locked is not obeyed.
    if (server.locked) return;
    if (index >= server.ws.count or index == server.ws.active) return;
    const style = switchStyle();
    if (style != .none and server.gfx != null and server.overview == null and
        (style != .cube or server.ws.count >= 3) and (style == .cube or (server.ws.count <= 9)))
    {
        server.cube = .{ .from = server.ws.active, .to = index, .start_ms = currentMs() };
        wakeOutputs();
    }
    server.ws.active = index;
    for (server.toplevels.items) |t| showIfVisible(t);
    refocus();
    arrange();
    workspaces.refresh();
}

/// Sends a window to a workspace, and with it the rest of its tab group (a group lives on one
/// workspace: its tabs left behind would be hidden there with no strip to reach them).
pub fn setWorkspace(t: *Toplevel, index: usize) void {
    t.workspace = index;
    if (t.group != 0) for (server.managed.items) |o| {
        if (o != t and o.group == t.group) {
            o.workspace = index;
            o.sticky = t.sticky;
            showIfVisible(o);
        }
    };
    showIfVisible(t);
}

/// Alt+Shift+number: sends the focused window to another workspace.
fn moveWindowToWorkspace(index: usize) void {
    if (index >= server.ws.count) return;
    const t = topWindow() orelse return;
    setWorkspace(t, index);
    refocus();
    arrange();
}

fn removeManaged(t: *Toplevel) void {
    for (server.managed.items, 0..) |item, i| {
        if (item == t) {
            _ = server.managed.orderedRemove(i);
            return;
        }
    }
}

/// The part of the screen windows may use (the whole output layout for now;
/// panels will reserve their strips from it).
pub fn workArea() layout.Rect {
    if (server.usable) |u| return u;
    var box: c.wlr_box = std.mem.zeroes(c.wlr_box);
    c.wlr_output_layout_get_box(server.output_layout, null, &box);
    if (box.width <= 0 or box.height <= 0) return .{ .x = 0, .y = 0, .w = 1280, .h = 720 };
    return .{ .x = box.x, .y = box.y, .w = box.width, .h = box.height };
}

/// The room a window takes: its content, and the title bar when it has one.
pub fn geometryOf(t: *Toplevel) layout.Rect {
    return decor.frame(contentRect(t), titlebar.barHeight(t));
}

/// What the program draws.
pub fn contentRect(t: *const Toplevel) layout.Rect {
    // The scene puts the window's geometry (its content, without shadows) at the tree's position.
    const size = t.contentSize();
    return .{ .x = t.tree.*.node.x, .y = t.tree.*.node.y, .w = size.w, .h = size.h };
}

/// Puts a window, title bar included, in `frame`.
pub fn place(t: *Toplevel, frame: layout.Rect) void {
    const r = decor.content(frame, titlebar.barHeight(t));
    defer titlebar.sync(t);
    c.wlr_scene_node_set_position(&t.tree.*.node, r.x, r.y);
    // A panel with a large exclusive zone can leave no room at all: a size below zero aborts wlroots.
    if (t.xdg) |x| _ = c.wlr_xdg_toplevel_set_size(x, @max(r.w, 0), @max(r.h, 0));
    if (t.xs) |x| configureX(x, r.x, r.y, r.w, r.h);
}

/// Places a window in a tiling cell and tells it so (clients then draw square, shadowless windows).
fn placeTiled(t: *Toplevel, r: layout.Rect) void {
    t.cell = r;
    t.setTiledEdges(c.WLR_EDGE_TOP | c.WLR_EDGE_BOTTOM | c.WLR_EDGE_LEFT | c.WLR_EDGE_RIGHT);
    place(t, r);
}

/// The windows tiling covers on this workspace, in tiling order.
fn tiledWindows(tiled: *std.ArrayList(*Toplevel)) void {
    for (server.managed.items) |t| {
        if (!t.floating and !t.minimized and !t.maximized and !t.fullscreen and !t.sticky and !t.shelved and groupShows(t) and t.workspace == server.ws.active) tiled.append(gpa, t) catch return;
    }
}

/// Puts every window where the policy says. Floating windows stay put.
pub fn arrange() void {
    if (server.policy != .tiling) return;
    var tiled: std.ArrayList(*Toplevel) = .empty;
    defer tiled.deinit(gpa);
    tiledWindows(&tiled);
    const cells = gpa.alloc(layout.Rect, tiled.items.len) catch return;
    defer gpa.free(cells);
    layout.tile(workArea(), tiled.items.len, server.layout_options, cells);
    for (tiled.items, cells) |t, cell| {
        if (t.saved == null) t.saved = geometryOf(t);
        placeTiled(t, cell);
    }
}

/// Super+Shift+T: the next way of tiling.
fn cycleTileLayout() void {
    server.layout_options.kind = server.layout_options.kind.next();
    arrange();
}

/// Super+Ctrl+H / L: the master wider or narrower.
fn changeMasterRatio(delta: f32) void {
    server.layout_options.master_ratio = layout.ratioChanged(server.layout_options.master_ratio, delta);
    arrange();
}

/// The focused window's place among the tiled ones, with the cells they have now.
fn tilePosition(tiled: []*Toplevel, cells: []layout.Rect) ?usize {
    const top = topWindow() orelse return null;
    layout.tile(workArea(), tiled.len, server.layout_options, cells);
    for (tiled, 0..) |t, i| if (t == top) return i;
    return null;
}

/// Super+H/J/K/L: focus the tiled window in that direction.
fn focusTiled(dir: layout.Direction) void {
    if (server.policy != .tiling) return;
    var tiled: std.ArrayList(*Toplevel) = .empty;
    defer tiled.deinit(gpa);
    tiledWindows(&tiled);
    const cells = gpa.alloc(layout.Rect, tiled.items.len) catch return;
    defer gpa.free(cells);
    const from = tilePosition(tiled.items, cells) orelse return;
    if (layout.neighbor(cells, from, dir, server.layout_options.kind)) |j| focus(tiled.items[j]);
}

fn indexInManaged(t: *Toplevel) ?usize {
    for (server.managed.items, 0..) |m, i| if (m == t) return i;
    return null;
}

/// Swaps two tiled windows' places in the tiling order.
fn swapTiled(a: *Toplevel, b: *Toplevel) void {
    const i = indexInManaged(a) orelse return;
    const j = indexInManaged(b) orelse return;
    server.managed.items[i] = b;
    server.managed.items[j] = a;
    arrange();
}

/// Super+Shift+H/J/K/L: the focused window changes places with its neighbour that way.
fn swapTiledDir(dir: layout.Direction) void {
    if (server.policy != .tiling) return;
    var tiled: std.ArrayList(*Toplevel) = .empty;
    defer tiled.deinit(gpa);
    tiledWindows(&tiled);
    const cells = gpa.alloc(layout.Rect, tiled.items.len) catch return;
    defer gpa.free(cells);
    const from = tilePosition(tiled.items, cells) orelse return;
    if (layout.neighbor(cells, from, dir, server.layout_options.kind)) |j| swapTiled(tiled.items[from], tiled.items[j]);
}

/// Super+Shift+Return: the focused window becomes the master; the master itself swaps with the next window.
fn swapWithMaster() void {
    if (server.policy != .tiling) return;
    var tiled: std.ArrayList(*Toplevel) = .empty;
    defer tiled.deinit(gpa);
    tiledWindows(&tiled);
    if (tiled.items.len < 2) return;
    const top = topWindow() orelse return;
    const other = if (tiled.items[0] == top) tiled.items[1] else tiled.items[0];
    for (tiled.items) |t| if (t == top) return swapTiled(top, other);
}

/// Floating <-> tiling for the whole screen.
fn togglePolicy() void {
    server.policy = server.policy.toggled();
    if (server.policy == .tiling) {
        arrange();
    } else {
        for (server.managed.items) |t| restore(t);
    }
}

/// Gives a window back the place and size it had before tiling.
pub fn restore(t: *Toplevel) void {
    t.cell = null;
    t.setTiledEdges(0);
    // A maximized or fullscreen window stays that; the old place is where it goes when it is let out.
    if (t.maximized or t.fullscreen) {
        if (t.saved) |r| t.before = r;
        t.saved = null;
        return;
    }
    if (t.saved) |r| {
        place(t, r);
        t.saved = null;
    }
}

/// Alt+Shift+Space: keeps the focused window out of the tiling, or puts it back in.
fn toggleWindowFloating() void {
    const t = topWindow() orelse return;
    t.floating = !t.floating;
    if (t.floating) restore(t);
    arrange();
}

/// libseat can fail under us; wlroots then frees the session.
var backend_destroy: c.wl_listener = std.mem.zeroes(c.wl_listener);
/// wlroots destroyed the backend itself (the seat was lost, as at shutdown): let go of it and end.
var backend_gone = false;

fn onBackendDestroy(_: ?*c.wl_listener, _: ?*anyopaque) callconv(.c) void {
    unlisten(&backend_destroy);
    unlisten(&server.new_output);
    unlisten(&server.new_input);
    backend_gone = true;
    c.wl_display_terminate(server.display);
}

fn onSessionDestroy(_: ?*c.wl_listener, _: ?*anyopaque) callconv(.c) void {
    unlisten(&server.session_destroy);
    server.session = null;
}

/// A new size, scale or arrangement of the screens: the lock screen's surfaces
/// follow, or the password box could be off the screen.
fn fitLockSurfaces() void {
    const lock = server.lock orelse return;
    var node: *c.struct_wl_list = @ptrCast(lock.lock.surfaces.next);
    while (node != &lock.lock.surfaces) : (node = @ptrCast(node.next)) {
        const surface: *c.wlr_session_lock_surface_v1 = @fieldParentPtr("link", node);
        const output = surface.output orelse continue;
        var box: c.wlr_box = std.mem.zeroes(c.wlr_box);
        c.wlr_output_layout_get_box(server.output_layout, output, &box);
        if (box.width <= 0 or box.height <= 0) continue;
        _ = c.wlr_session_lock_surface_v1_configure(surface, @intCast(box.width), @intCast(box.height));
        const tree: *c.wlr_scene_tree = @ptrCast(@alignCast(surface.data orelse continue));
        c.wlr_scene_node_set_position(&tree.*.node, box.x, box.y);
    }
}

fn onLayoutChange(_: ?*c.wl_listener, _: ?*anyopaque) callconv(.c) void {
    coverOutputs();
    fitLockSurfaces();
    arrangeLayers();
    rescueStranded();
    arrange();
    // A screen's scale may have changed: title bars are drawn at it.
    for (server.toplevels.items) |t| titlebar.sync(t);
    publishOutputs();
}

/// A screen that went away (an undocked laptop, a switched-off monitor) takes its windows' places with it: a
/// window whose middle is on no screen any more is brought onto the nearest one, whole if it fits. A maximized
/// or fullscreen window is fitted to its screen again, whether that screen left or changed its size.
fn rescueStranded() void {
    const center = c.wlr_output_layout_get_center_output(server.output_layout) orelse return;
    for (server.managed.items) |t| {
        if (t.fullscreen or t.maximized) {
            if (!t.ready()) continue;
            // The place to go back to may have left with the screen as well.
            if (t.before) |r| t.before = ontoScreens(r, center);
            place(t, if (t.fullscreen) screenAreaOf(outputOf(t)) else workAreaOf(outputOf(t)));
            continue;
        }
        if (t.cell != null) continue;
        const g = geometryOf(t);
        const mx: f64 = @floatFromInt(g.x + @divTrunc(g.w, 2));
        const my: f64 = @floatFromInt(g.y + @divTrunc(g.h, 2));
        if (c.wlr_output_layout_output_at(server.output_layout, mx, my) != null) continue;
        place(t, ontoScreens(g, center));
    }
}

/// `r`, or when its middle is on no screen, `r` moved (and shrunk if need be) into `output`'s work area.
fn ontoScreens(r: layout.Rect, output: *c.wlr_output) layout.Rect {
    const mx: f64 = @floatFromInt(r.x + @divTrunc(r.w, 2));
    const my: f64 = @floatFromInt(r.y + @divTrunc(r.h, 2));
    if (c.wlr_output_layout_output_at(server.output_layout, mx, my) != null) return r;
    const area = workAreaOf(output);
    if (area.w <= 0 or area.h <= 0) return r;
    const w = @min(r.w, area.w);
    const h = @min(r.h, area.h);
    return .{
        .x = std.math.clamp(r.x, area.x, area.x + area.w - w),
        .y = std.math.clamp(r.y, area.y, area.y + area.h - h),
        .w = w,
        .h = h,
    };
}

fn onNewToplevel(_: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    const xdg: *c.wlr_xdg_toplevel = @ptrCast(@alignCast(data));
    c._wlr_log(c.WLR_INFO, "new window");
    const t = gpa.create(Toplevel) catch return;
    const tree = c.wlr_scene_xdg_surface_create(server.trees[2], xdg.base) orelse {
        gpa.destroy(t);
        return;
    };
    t.* = .{ .xdg = xdg, .tree = tree };
    tree.*.node.data = t;
    xdg.base.*.data = tree;

    const surface = xdg.base.*.surface;
    listen(&surface.*.events.map, &t.map, Toplevel.onMap);
    listen(&surface.*.events.unmap, &t.unmap, Toplevel.onUnmap);
    listen(&surface.*.events.commit, &t.commit, Toplevel.onCommit);
    listen(&xdg.events.destroy, &t.destroy, Toplevel.onDestroy);
    listen(&xdg.events.request_move, &t.request_move, Toplevel.onRequestMove);
    listen(&xdg.events.request_resize, &t.request_resize, Toplevel.onRequestResize);
    listen(&xdg.events.request_maximize, &t.request_maximize, Toplevel.onRequestMaximize);
    listen(&xdg.events.request_fullscreen, &t.request_fullscreen, Toplevel.onRequestFullscreen);
    listen(&xdg.events.request_minimize, &t.request_minimize, Toplevel.onRequestMinimize);
}

// ---- X11 programs (Xwayland) -----------------------------------------------------------------------------------

/// Xwayland is up. Programs run as root (GParted through pkexec) may use it: wlroots starts it without the key
/// file that other desktops pass on to them. Root can already do anything this user can, so this gives it no
/// new power.
fn onXwaylandReady(_: [*c]c.wl_listener, _: ?*anyopaque) callconv(.c) void {
    const xw = server.xwayland orelse return;
    const conn = c.wlr_xwayland_get_xwm_connection(xw) orelse return;
    // A server-interpreted entry is "type", a zero byte, "value".
    const who = "localuser\x00root";
    developer.log(.windows, "dkde-compositor", "XWayland ready; letting root's programs use it", .{});
    _ = c.xcb_change_hosts(conn, c.XCB_HOST_MODE_INSERT, c.XCB_FAMILY_SERVER_INTERPRETED, who.len, who);
    _ = c.xcb_flush(conn);
    // Programs that set no pointer of their own get the default one.
    pointerinput.setXwaylandCursor();
}

fn onNewXSurface(_: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    const xs: *c.wlr_xwayland_surface = @ptrCast(@alignCast(data));
    const t = gpa.create(Toplevel) catch return;
    const tree = c.wlr_scene_tree_create(server.trees[2]) orelse {
        gpa.destroy(t);
        return;
    };
    t.* = .{ .xs = xs, .tree = tree };
    tree.*.node.data = t;
    listen(&xs.events.associate, &t.x_associate, onXAssociate);
    listen(&xs.events.dissociate, &t.x_dissociate, onXDissociate);
    listen(&xs.events.destroy, &t.destroy, Toplevel.onDestroy);
    listen(&xs.events.request_configure, &t.x_request_configure, onXRequestConfigure);
    listen(&xs.events.request_maximize, &t.request_maximize, Toplevel.onRequestMaximize);
    listen(&xs.events.request_fullscreen, &t.request_fullscreen, Toplevel.onRequestFullscreen);
    listen(&xs.events.request_minimize, &t.request_minimize, Toplevel.onRequestMinimize);
    // A title bar the program draws itself asks for the move or resize.
    listen(&xs.events.request_move, &t.request_move, Toplevel.onRequestMove);
    listen(&xs.events.request_resize, &t.request_resize, Toplevel.onRequestResize);
    listen(&xs.events.request_activate, &t.x_request_activate, Toplevel.onXRequestActivate);
    listen(&xs.events.set_decorations, &t.x_set_decorations, onXSetDecorations);
    listen(&xs.events.set_window_type, &t.x_set_window_type, onXSetWindowType);
    listen(&xs.events.set_override_redirect, &t.x_set_override_redirect, onXSetOverrideRedirect);
    // Already associated with a surface (it can happen before we hear of it)?
    if (xs.surface != null) onXAssociate(&t.x_associate, null);
}

/// The window now has a wl_surface: draw it, and follow its map and unmap.
fn onXAssociate(listener: ?*c.wl_listener, _: ?*anyopaque) callconv(.c) void {
    const t: *Toplevel = @fieldParentPtr("x_associate", listener.?);
    const xs = t.xs.?;
    const surface = xs.surface orelse return;
    t.x_scene = c.wlr_scene_surface_create(t.tree, surface);
    // wlroots removes this node by itself when the wl_surface is destroyed, which can come before dissociate.
    if (t.x_scene) |scene| listen(&scene.*.buffer.*.node.events.destroy, &t.x_scene_destroy, onXSceneDestroy);
    listen(&surface.*.events.map, &t.map, Toplevel.onMap);
    listen(&surface.*.events.unmap, &t.unmap, Toplevel.onUnmap);
    listen(&surface.*.events.commit, &t.x_commit, onXCommit);
}

fn onXDissociate(listener: ?*c.wl_listener, _: ?*anyopaque) callconv(.c) void {
    const t: *Toplevel = @fieldParentPtr("x_dissociate", listener.?);
    unlisten(&t.map);
    unlisten(&t.unmap);
    unlisten(&t.x_commit);
    if (t.x_scene) |scene| c.wlr_scene_node_destroy(&scene.*.buffer.*.node);
    t.x_scene = null;
}

fn onXSceneDestroy(listener: ?*c.wl_listener, _: ?*anyopaque) callconv(.c) void {
    const t: *Toplevel = @fieldParentPtr("x_scene_destroy", listener.?);
    unlisten(&t.x_scene_destroy);
    t.x_scene = null;
}

/// The program asks to move or resize itself. Floating windows may; a tiled one is put back in its cell.
/// Sends an X window its place. X11 positions are 16 bits: a layout offset plus a position, or a size a client
/// asked for, can be beyond that, and an out-of-range cast would abort the compositor.
pub fn configureX(xs: *c.wlr_xwayland_surface, x: anytype, y: anytype, w: anytype, h: anytype) void {
    c.wlr_xwayland_surface_configure(xs, std.math.lossyCast(i16, x), std.math.lossyCast(i16, y), std.math.lossyCast(u16, @max(w, 1)), std.math.lossyCast(u16, @max(h, 1)));
}

fn onXRequestConfigure(listener: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    const t: *Toplevel = @fieldParentPtr("x_request_configure", listener.?);
    const ev: *c.wlr_xwayland_surface_configure_event = @ptrCast(@alignCast(data));
    const xs = t.xs.?;
    // Fullscreen and maximized first: a window that was tiled and then asked for the whole screen must not be
    // put back in its old cell.
    if (t.maximized or t.fullscreen) {
        c.wlr_xwayland_surface_configure(xs, xs.x, xs.y, xs.width, xs.height);
        return;
    }
    const bar = titlebar.barHeight(t);
    if (t.cell) |cell| {
        const r = decor.content(cell, bar);
        configureX(xs, r.x, r.y, r.w, r.h);
        return;
    }
    // A program may ask for the top of the screen: its title bar stays below the panel.
    var y: i16 = ev.y;
    if (bar > 0) y = std.math.lossyCast(i16, decor.below(ev.y, bar, workAreaOf(outputAt(@floatFromInt(ev.x), @floatFromInt(ev.y))).y));
    c.wlr_xwayland_surface_configure(xs, ev.x, y, ev.width, ev.height);
    // A menu or tooltip moves itself (a combo list, a popup placed again): it is not in any list, but it is
    // drawn where it last asked.
    if (t.unmanaged() or t.handle != null) c.wlr_scene_node_set_position(&t.tree.*.node, ev.x, y);
    titlebar.sync(t);
}

/// The program changed whether it wants a title bar (its hints, its window type, override-redirect):
/// a window that is placed by us is placed again with or without one.
fn xDecorationChanged(t: *Toplevel) void {
    titlebar.sync(t);
    if (!t.listed or t.unmanaged() or t.fullscreen) return;
    if (t.maximized) return place(t, workAreaOf(outputOf(t)));
    if (t.cell) |cell| return place(t, cell);
    const bar = titlebar.barHeight(t);
    if (bar == 0) return;
    const r = contentRect(t);
    const y = decor.below(r.y, bar, workAreaOf(outputOf(t)).y);
    if (y != r.y) moveWindow(t, r.x, y);
}

fn onXSetDecorations(listener: ?*c.wl_listener, _: ?*anyopaque) callconv(.c) void {
    xDecorationChanged(@fieldParentPtr("x_set_decorations", listener.?));
}

fn onXSetWindowType(listener: ?*c.wl_listener, _: ?*anyopaque) callconv(.c) void {
    xDecorationChanged(@fieldParentPtr("x_set_window_type", listener.?));
}

fn onXSetOverrideRedirect(listener: ?*c.wl_listener, _: ?*anyopaque) callconv(.c) void {
    xDecorationChanged(@fieldParentPtr("x_set_override_redirect", listener.?));
}

fn onXCommit(listener: ?*c.wl_listener, _: ?*anyopaque) callconv(.c) void {
    titlebar.sync(@fieldParentPtr("x_commit", listener.?));
}

const Popup = struct {
    xdg: *c.wlr_xdg_popup,
    /// Where its parent is drawn.
    parent: *c.wlr_scene_tree,
    commit: c.wl_listener = std.mem.zeroes(c.wl_listener),
    destroy: c.wl_listener = std.mem.zeroes(c.wl_listener),
    reposition: c.wl_listener = std.mem.zeroes(c.wl_listener),

    /// The program asked for the popup to be placed again (GTK does this for a tooltip once it knows its size):
    /// the same rules keep it on the screen, or it is left where the new rules put it, possibly off the edge.
    pub fn onReposition(listener: ?*c.wl_listener, _: ?*anyopaque) callconv(.c) void {
        const self: *Popup = @fieldParentPtr("reposition", listener.?);
        self.keepOnScreen();
        _ = c.wlr_xdg_surface_schedule_configure(self.xdg.base);
    }

    pub fn onCommit(listener: ?*c.wl_listener, _: ?*anyopaque) callconv(.c) void {
        const self: *Popup = @fieldParentPtr("commit", listener.?);
        if (self.xdg.base.*.initial_commit) {
            self.keepOnScreen();
            _ = c.wlr_xdg_surface_schedule_configure(self.xdg.base);
        }
    }

    /// Lets the menu's own rules (flip, slide, shrink) keep it on the screen
    /// its parent is on.
    pub fn keepOnScreen(self: *Popup) void {
        var x: c_int = 0;
        var y: c_int = 0;
        _ = c.wlr_scene_node_coords(&self.parent.node, &x, &y);
        const screen = screenAreaOf(outputAt(@floatFromInt(x), @floatFromInt(y)));
        // Wanted in the parent's own coordinates.
        var box: c.wlr_box = .{ .x = screen.x - x, .y = screen.y - y, .width = screen.w, .height = screen.h };
        c.wlr_xdg_popup_unconstrain_from_box(self.xdg, &box);
    }

    pub fn onDestroy(listener: ?*c.wl_listener, _: ?*anyopaque) callconv(.c) void {
        const self: *Popup = @fieldParentPtr("destroy", listener.?);
        unlisten(&self.commit);
        unlisten(&self.destroy);
        unlisten(&self.reposition);
        gpa.destroy(self);
    }
};

fn onNewPopup(_: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    const xdg: *c.wlr_xdg_popup = @ptrCast(@alignCast(data));
    // A popup of a layer surface has no xdg parent; the layer surface announces it itself.
    const parent_surface = xdg.parent orelse return;
    const parent = c.wlr_xdg_surface_try_from_wlr_surface(parent_surface) orelse return;
    const parent_tree: *c.wlr_scene_tree = @ptrCast(@alignCast(parent.*.data orelse return));
    addPopup(xdg, parent_tree);
}

fn addPopup(xdg: *c.wlr_xdg_popup, parent_tree: *c.wlr_scene_tree) void {
    const popup = gpa.create(Popup) catch return;
    popup.* = .{ .xdg = xdg, .parent = parent_tree };
    xdg.base.*.data = c.wlr_scene_xdg_surface_create(parent_tree, xdg.base);
    listen(&xdg.base.*.surface.*.events.commit, &popup.commit, Popup.onCommit);
    listen(&xdg.events.destroy, &popup.destroy, Popup.onDestroy);
    listen(&xdg.events.reposition, &popup.reposition, Popup.onReposition);
}

/// Gives the keyboard focus to `t` and raises it.
// ---- shelf: windows shrunk to thumbnails at the edge ------------------------------------------------------------

const shelf_scale: f32 = 0.28;

fn anyShelved() bool {
    for (server.toplevels.items) |t| {
        if (t.shelved and onActiveWorkspace(t) and !t.minimized) return true;
    }
    return false;
}

/// Where a shelved window's thumbnail is (layout coordinates): along the bottom right, newest toward the middle.
fn shelfSlot(t: *const Toplevel) layout.Rect {
    const area = workArea();
    var right: i32 = area.x + area.w - 14;
    for (server.toplevels.items) |o| {
        if (!o.shelved or !onActiveWorkspace(o) or o.minimized) continue;
        const g = geometryOf(o);
        const w: i32 = @intFromFloat(@as(f32, @floatFromInt(g.w)) * shelf_scale);
        const h: i32 = @intFromFloat(@as(f32, @floatFromInt(g.h)) * shelf_scale);
        const r = layout.Rect{ .x = right - w, .y = area.y + area.h - 14 - h, .w = w, .h = h };
        if (o == t) return r;
        right -= w + 12;
    }
    return .{ .x = 0, .y = 0, .w = 0, .h = 0 };
}

pub fn shelfXf(t: *Toplevel) ?anim.Xf {
    if (!onActiveWorkspace(t) or t.minimized) return null;
    const slot = shelfSlot(t);
    const node = t.tree.*.node;
    return .{
        .scale = shelf_scale,
        .ax = @floatFromInt(node.x),
        .ay = @floatFromInt(geometryOf(t).y),
        .tx = @as(f32, @floatFromInt(slot.x - node.x)),
        .ty = @as(f32, @floatFromInt(slot.y - geometryOf(t).y)),
        .alpha = 0.95,
        .force = true,
    };
}

pub fn shelfAt(px: f64, py: f64) ?*Toplevel {
    var i = server.toplevels.items.len;
    while (i > 0) : (i -= 1) {
        const t = server.toplevels.items[i - 1];
        if (!t.shelved or !onActiveWorkspace(t) or t.minimized) continue;
        const r = shelfSlot(t);
        if (px >= @as(f64, @floatFromInt(r.x)) and px < @as(f64, @floatFromInt(r.x + r.w)) and py >= @as(f64, @floatFromInt(r.y)) and py < @as(f64, @floatFromInt(r.y + r.h))) return t;
    }
    return null;
}

pub fn toggleShelf(t: *Toplevel) void {
    if (!server.effects.shelf) return;
    t.shelved = !t.shelved;
    showIfVisible(t);
    if (t.shelved) {
        refocus();
    } else focus(t);
    arrange();
    wakeOutputs();
}

// ---- tab groups ---------------------------------------------------------------------------------------------------------

fn groupRec(id: u32) ?*GroupRec {
    for (server.groups.items) |*g| {
        if (g.id == id) return g;
    }
    return null;
}

/// Whether the window is shown as far as its group goes (not in one, or the active tab).
pub fn groupShows(t: *const Toplevel) bool {
    if (t.group == 0) return true;
    const g = groupRec(t.group) orelse return true;
    return g.active == t;
}

fn groupMembers(id: u32, out: []*Toplevel) usize {
    var n: usize = 0;
    for (server.managed.items) |t| {
        if (t.group == id and n < out.len) {
            out[n] = t;
            n += 1;
        }
    }
    return n;
}

/// Makes `t` the shown tab of its group; it takes the place of the one it replaces.
fn activateTab(t: *Toplevel) void {
    const g = groupRec(t.group) orelse return;
    const old = g.active;
    if (old == t) return;
    t.floating = true;
    t.cell = null;
    place(t, geometryOf(old));
    g.active = t;
    showIfVisible(old);
    showIfVisible(t);
}

/// Takes `t` out of its group; a group of one is dissolved.
fn leaveGroup(t: *Toplevel) void {
    if (t.group == 0) return;
    const id = t.group;
    t.group = 0;
    var rest: [32]*Toplevel = undefined;
    const n = groupMembers(id, &rest);
    const rec = groupRec(id) orelse return;
    if (n <= 1) {
        for (rest[0..n]) |o| o.group = 0;
        for (server.groups.items, 0..) |g, i| {
            if (g.id == id) {
                _ = server.groups.orderedRemove(i);
                break;
            }
        }
        for (rest[0..n]) |o| showIfVisible(o);
    } else if (rec.active == t) {
        rec.active = rest[0];
        showIfVisible(rest[0]);
    }
    showIfVisible(t);
}

/// Super+G: group the window with the one below it into tabs, or take it out of its group.
fn toggleGroup() void {
    if (!server.effects.groups) return;
    const t = topWindow() orelse return;
    if (t.group != 0) {
        leaveGroup(t);
        return;
    }
    // The partner: the window below this one on the workspace.
    var partner: ?*Toplevel = null;
    var i = server.toplevels.items.len;
    while (i > 0) : (i -= 1) {
        const o = server.toplevels.items[i - 1];
        if (o != t and !o.minimized and !o.shelved and onActiveWorkspace(o) and !o.unmanaged()) {
            partner = o;
            break;
        }
    }
    const p = partner orelse return;
    // The tab strip and the cycling hold at most this many tabs.
    if (p.group != 0) {
        var members: [32]*Toplevel = undefined;
        if (groupMembers(p.group, &members) >= members.len) return;
    }
    if (p.group == 0) {
        const id = server.next_group;
        server.next_group += 1;
        server.groups.append(gpa, .{ .id = id, .active = p }) catch return;
        p.group = id;
    }
    t.group = p.group;
    activateTab(t);
    focus(t);
}

fn tabStep(dir: i32) void {
    const t = topWindow() orelse return;
    if (t.group == 0) return;
    var members: [32]*Toplevel = undefined;
    const n = groupMembers(t.group, &members);
    if (n < 2) return;
    var idx: usize = 0;
    for (members[0..n], 0..) |m, k| {
        if (m == t) idx = k;
    }
    const next = members[@intCast(@mod(@as(i64, @intCast(idx)) + dir, @as(i64, @intCast(n))))];
    activateTab(next);
    focus(next);
}

/// The coloured strips above the groups' windows: one segment per tab, the shown one bright.
fn updateTabUi() void {
    var sig: u64 = 1469598103934665603;
    for (server.groups.items) |g| {
        const t = g.active;
        if (t.minimized or !onActiveWorkspace(t) or t.shelved) continue;
        const r = geometryOf(t);
        var members: [32]*Toplevel = undefined;
        const n = groupMembers(g.id, &members);
        for ([_]u64{ @bitCast(@as(i64, r.x)), @bitCast(@as(i64, r.y)), @bitCast(@as(i64, r.w)), n, @intFromPtr(t) }) |v| sig = (sig ^ v) *% 1099511628211;
    }
    if (sig == server.tab_sig) return;
    server.tab_sig = sig;
    for (server.tab_rects.items) |r| c.wlr_scene_node_destroy(&r.*.node);
    server.tab_rects.clearRetainingCapacity();
    for (server.groups.items) |g| {
        const t = g.active;
        if (t.minimized or !onActiveWorkspace(t) or t.shelved) continue;
        const r = geometryOf(t);
        var members: [32]*Toplevel = undefined;
        const n = groupMembers(g.id, &members);
        if (n == 0) continue;
        const seg = @min(@as(i32, 96), @divTrunc(r.w, @as(i32, @intCast(n))));
        for (members[0..n], 0..) |m, k| {
            const color = if (m == t) [4]f32{ 0.21, 0.52, 0.89, 1 } else [4]f32{ 0.45, 0.47, 0.52, 1 };
            const box = layout.Rect{ .x = r.x + @as(i32, @intCast(k)) * (seg + 2), .y = r.y - 7, .w = seg, .h = 5 };
            if (sceneRect(server.trees[4], box, color)) |rect| server.tab_rects.append(gpa, rect) catch c.wlr_scene_node_destroy(&rect.*.node);
        }
    }
}

// ---- mouse gestures -----------------------------------------------------------------------------------------------------

pub fn superHeld() bool {
    for (server.keyboards.items) |k| {
        if (c.wlr_keyboard_get_modifiers(k.keyboard) & c.WLR_MODIFIER_LOGO != 0) return true;
    }
    return false;
}

fn gestureAction(name: []const u8) ?keys.Action {
    // The settings first, then the built-in ones.
    for (server.gestures) |e| {
        if (std.mem.eql(u8, e.key, name)) return keys.parseAction(e.action);
    }
    for (gesture_mod.defaults) |e| {
        if (std.mem.eql(u8, e.name, name)) return keys.parseAction(e.action);
    }
    return null;
}

pub fn finishGesture() void {
    server.gesture_on = false;
    var buf: [8]u8 = undefined;
    const name = gesture_mod.classify(server.gesture_pts.items, &buf);
    server.gesture_pts.clearRetainingCapacity();
    wakeOutputs();
    if (name.len == 0) return;
    if (gestureAction(name)) |action| perform(action);
}

// ---- zoom and colour filters (GLES only) --------------------------------------------------------------------

fn zoomMoving() bool {
    return @abs(server.zoom_now - server.zoom_target) > 0.002;
}

/// Eases the zoom toward its target.
fn tickZoom(now: u32) void {
    if (!zoomMoving()) {
        server.zoom_now = server.zoom_target;
        if (server.zoom_target == 1) server.zoom_win = null;
        return;
    }
    const dt: f32 = @floatFromInt(@min(now -% server.zoom_ms, 100));
    server.zoom_ms = now;
    // About a fifth of the way each frame at 60 Hz.
    const k = 1 - std.math.pow(f32, 0.8, dt / 16.0);
    server.zoom_now += (server.zoom_target - server.zoom_now) * k;
}

/// What is done to the finished frame: the zoom about the pointer and the colour filter.
fn currentPost(output: *c.wlr_output) gfx.Post {
    var p: gfx.Post = .{};
    if (server.gfx == null) return p;
    if (server.zoom_now > 1.001) {
        var box: c.wlr_box = std.mem.zeroes(c.wlr_box);
        c.wlr_output_layout_get_box(server.output_layout, output, &box);
        p.zoom = server.zoom_now;
        const fx = (server.cursor.*.x - @as(f64, @floatFromInt(box.x))) / @as(f64, @floatFromInt(@max(box.width, 1)));
        const fy = (server.cursor.*.y - @as(f64, @floatFromInt(box.y))) / @as(f64, @floatFromInt(@max(box.height, 1)));
        p.fx = @floatCast(std.math.clamp(fx, 0, 1));
        p.fy = @floatCast(std.math.clamp(fy, 0, 1));
        if (server.zoom_win) |w| {
            // Zoomed onto a window: the focus keeps the window's centre in the middle of the screen at every step.
            const bw: f32 = @floatFromInt(@max(box.width, 1));
            const bh: f32 = @floatFromInt(@max(box.height, 1));
            const cx = (@as(f32, @floatFromInt(w.x - box.x)) + @as(f32, @floatFromInt(w.w)) / 2) / bw;
            const cy = (@as(f32, @floatFromInt(w.y - box.y)) + @as(f32, @floatFromInt(w.h)) / 2) / bh;
            p.fx = zoomfit.focusFor(cx, server.zoom_now);
            p.fy = zoomfit.focusFor(cy, server.zoom_now);
        }
    }
    if (server.lens_on and server.effects.lens) {
        var box: c.wlr_box = std.mem.zeroes(c.wlr_box);
        c.wlr_output_layout_get_box(server.output_layout, output, &box);
        const bw: f64 = @floatFromInt(@max(box.width, 1));
        const bh: f64 = @floatFromInt(@max(box.height, 1));
        p.lens_x = @floatCast(std.math.clamp((server.cursor.*.x - @as(f64, @floatFromInt(box.x))) / bw, 0, 1));
        p.lens_y = @floatCast(std.math.clamp((server.cursor.*.y - @as(f64, @floatFromInt(box.y))) / bh, 0, 1));
        p.lens_r = 0.2; // a fifth of the screen's height
        p.lens_zoom = 2.5;
    }
    if (server.effects.water or ripplesLive()) {
        var box: c.wlr_box = std.mem.zeroes(c.wlr_box);
        c.wlr_output_layout_get_box(server.output_layout, output, &box);
        const bw: f32 = @floatFromInt(@max(box.width, 1));
        const bh: f32 = @floatFromInt(@max(box.height, 1));
        const now = currentMs();
        for (&server.ripples) |*r| {
            if (!r.live) continue;
            const f = anim.fraction(.{ .kind = .open, .start_ms = r.start_ms, .duration_ms = 1700 }, now);
            if (f >= 1) {
                r.live = false;
                continue;
            }
            p.ripples[p.ripple_count] = .{ (r.x - @as(f32, @floatFromInt(box.x))) / bw, (r.y - @as(f32, @floatFromInt(box.y))) / bh, 0.01 + 0.4 * anim.easeOut(f), (1 - f) };
            p.ripple_count += 1;
        }
    }
    if (server.effects.motion_blur) {
        const now_m = currentMs();
        if (server.cursor_mode == .move or anyWobble() or server.animating > 0 or server.cube != null or overviewMoving()) server.motion_ms = now_m;
        const since = now_m -% server.motion_ms;
        if (server.motion_ms != 0 and since < 180) p.motion = @as(f32, @floatFromInt(server.effects.motion_blur_amount)) / 100.0 * (1 - @as(f32, @floatFromInt(since)) / 180.0);
    }
    if (server.filter != .none or server.night_amount > 0) {
        var m = filters.matrixFor(server.filter);
        if (server.night_amount > 0) m = nightlight.apply(m, server.effects.night_temperature, server.night_amount);
        p.m = gfx.fromRows(m.rows);
        p.off = m.off;
    }
    return p;
}

const Tm = extern struct { sec: c_int, min: c_int, hour: c_int, mday: c_int, mon: c_int, year: c_int, wday: c_int, yday: c_int, isdst: c_int, gmtoff: c_long, zone: ?[*:0]const u8 };
extern "c" fn localtime_r(t: *const i64, out: *Tm) ?*Tm;

/// Minutes after midnight, local time.
fn localMinutes() u32 {
    var now: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.REALTIME, &now);
    const secs: i64 = @intCast(now.sec);
    var tm: Tm = undefined;
    if (localtime_r(&secs, &tm) == null) return 0;
    return @intCast(@as(i32, tm.hour) * 60 + @as(i32, tm.min));
}

fn nightTick(_: ?*anyopaque) callconv(.c) c_int {
    nightUpdate();
    return 0;
}

/// Looks at the clock (and the settings) and warms or cools the screen; looks again in half a minute while it is on.
pub fn nightUpdate() void {
    const e = server.effects;
    var amount: f32 = 0;
    if (e.night_light and server.gfx != null) amount = nightlight.strength(localMinutes(), e.night_start, e.night_end, 30);
    if (amount != server.night_amount) {
        server.night_amount = amount;
        wakeOutputs();
    }
    if (!e.night_light) return;
    if (server.night_timer == null) server.night_timer = c.wl_event_loop_add_timer(c.wl_display_get_event_loop(server.display), nightTick, null);
    if (server.night_timer) |tm| _ = c.wl_event_source_timer_update(tm, 30000);
}

fn zoomBy(factor: f32) void {
    if (server.gfx == null or !server.effects.zoom) return;
    server.zoom_win = null;
    server.zoom_target = std.math.clamp(server.zoom_target * factor, 1.0, 8.0);
    if (server.zoom_target < 1.05) server.zoom_target = 1.0;
    server.zoom_ms = currentMs();
    wakeOutputs();
}

/// Zooms the screen onto the focused window so that it fills most of it, or back out when it already is.
fn zoomWindow() void {
    if (server.gfx == null or !server.effects.zoom or server.locked) return;
    if (server.zoom_win != null and server.zoom_target > 1) {
        server.zoom_target = 1;
        server.zoom_ms = currentMs();
        wakeOutputs();
        return;
    }
    const t = topWindow() orelse return;
    const out = outputOf(t) orelse return;
    var box: c.wlr_box = std.mem.zeroes(c.wlr_box);
    c.wlr_output_layout_get_box(server.output_layout, out, &box);
    if (box.width <= 0 or box.height <= 0) return;
    const g = geometryOf(t);
    const bw: f32 = @floatFromInt(box.width);
    const bh: f32 = @floatFromInt(box.height);
    const fit = zoomfit.fit(.{
        .x = @as(f32, @floatFromInt(g.x - box.x)) / bw,
        .y = @as(f32, @floatFromInt(g.y - box.y)) / bh,
        .w = @as(f32, @floatFromInt(g.w)) / bw,
        .h = @as(f32, @floatFromInt(g.h)) / bh,
    }, 0.92);
    if (fit.zoom <= 1.05) return;
    server.zoom_win = g;
    server.zoom_target = fit.zoom;
    server.zoom_ms = currentMs();
    wakeOutputs();
}

fn nextFilter() void {
    if (server.gfx == null) return;
    server.filter = server.filter.next();
    wakeOutputs();
}

// ---- rules, placement, stacking and opacity ---------------------------------------------------------------------

fn spanOrEmpty(p: [*c]const u8) []const u8 {
    return if (p == null) "" else std.mem.span(p);
}

/// What the window's `[[rules]]` say about it, apart from where it goes (see `placeNew`).
fn applyRule(t: *Toplevel, r: rules.Rule) void {
    if (r.floating) |f| t.floating = f;
    if (r.workspace) |w| {
        if (w < server.ws.count) t.workspace = w;
    }
    if (r.sticky) |v| t.sticky = v;
    if (r.above) |v| {
        t.above = v;
        if (v) t.below = false;
    }
    if (r.below) |v| {
        t.below = v;
        if (v) t.above = false;
    }
    if (r.opacity) |v| t.opacity = v;
}

/// The rectangles of the other windows on the screen (for smart placement and edge magnetism).
pub fn otherWindows(except: *const Toplevel, out: []layout.Rect) usize {
    var n: usize = 0;
    for (server.managed.items) |o| {
        if (o == except or o.minimized or !onActiveWorkspace(o) or n >= out.len) continue;
        out[n] = geometryOf(o);
        n += 1;
    }
    return n;
}

// ---- remembered window sizes and places (remember-geometry) -----------------------------------------------

pub var remembered: geometry_mod.Memory = .{};
pub var remembered_loaded = false;

pub fn memoryPath(buf: []u8) ?[:0]const u8 {
    if (std.c.getenv("XDG_STATE_HOME")) |d| return std.fmt.bufPrintSentinel(buf, "{s}/dkde/window-geometry", .{std.mem.span(d)}, 0) catch null;
    const home = std.c.getenv("HOME") orelse return null;
    return std.fmt.bufPrintSentinel(buf, "{s}/.local/state/dkde/window-geometry", .{std.mem.span(home)}, 0) catch null;
}

fn rememberedFor(app_id: []const u8) ?geometry_mod.Entry {
    if (!remembered_loaded) {
        remembered_loaded = true;
        var buf: [1024]u8 = undefined;
        if (memoryPath(&buf)) |path| if (readFile(path)) |text| {
            defer gpa.free(text);
            remembered = geometry_mod.parse(gpa, text) catch .{};
        };
    }
    return remembered.get(app_id);
}

/// As a floating window closes: keeps where it was, for the next time its program opens.
fn rememberGeometry(t: *Toplevel) void {
    if (!server.remember_geometry or t.hasParent() or t.minimized or t.maximized or t.fullscreen) return;
    if (server.policy == .tiling and !t.floating) return;
    const id = spanOrEmpty(t.appId());
    if (id.len == 0) return;
    _ = rememberedFor(id); // loads the file first
    const g = contentRect(t); // the file holds sizes without any frame
    const changed = remembered.put(gpa, id, .{ .x = g.x, .y = g.y, .w = g.w, .h = g.h }) catch false;
    if (!changed) return;
    var buf: [1024]u8 = undefined;
    const path = memoryPath(&buf) orelse return;
    const text = geometry_mod.format(gpa, &remembered) catch return;
    defer gpa.free(text);
    if (std.mem.lastIndexOfScalar(u8, path, '/')) |slash| mkdirAll(path[0..slash]);
    // Written beside the file and renamed over it: a crash or a full disk mid-write
    // must not leave a half file that the next start reads as the whole memory.
    var tmp_buf: [1100]u8 = undefined;
    const tmp = std.fmt.bufPrintSentinel(&tmp_buf, "{s}.new", .{path}, 0) catch return;
    const f = c.fopen(tmp.ptr, "wb") orelse return;
    const wrote = c.fwrite(text.ptr, 1, text.len, f) == text.len;
    const closed = c.fclose(f) == 0;
    if (!wrote or !closed or c.rename(tmp.ptr, path.ptr) != 0) _ = c.unlink(tmp.ptr);
}

/// `mkdir -p`: every missing folder on the way.
fn mkdirAll(dir: []const u8) void {
    var buf: [1024]u8 = undefined;
    if (dir.len == 0 or dir.len >= buf.len) return;
    @memcpy(buf[0..dir.len], dir);
    buf[dir.len] = 0;
    var i: usize = 1;
    while (i <= dir.len) : (i += 1) {
        if (i != dir.len and buf[i] != '/') continue;
        const keep = buf[i];
        buf[i] = 0;
        _ = c.mkdir(@ptrCast(&buf), 0o755);
        buf[i] = keep;
    }
}

/// Puts a window that has just appeared where its rule or the `placement` setting says.
/// Moves a window without resizing it. An X11 program is told: it places its menus and tooltips by where it
/// believes its window is.
pub fn moveWindow(t: *Toplevel, x: i32, y: i32) void {
    c.wlr_scene_node_set_position(&t.tree.*.node, x, y);
    const xs = t.xs orelse return;
    if (t.unmanaged()) return;
    c.wlr_xwayland_surface_configure(xs, std.math.lossyCast(i16, x), std.math.lossyCast(i16, y), xs.width, xs.height);
    titlebar.sync(t);
}

fn placeNew(t: *Toplevel, rule: rules.Rule) void {
    var r = rule;
    // Positions here are the frame's, sizes in rules and in memory the content's.
    const bar = titlebar.barHeight(t);
    // A rule that says nothing about size or place leaves it to what the program had last time.
    if (server.remember_geometry and !t.hasParent() and (server.policy == .floating or t.floating) and
        r.width == null and r.height == null and r.x == null and r.y == null and r.position == null)
    {
        if (rememberedFor(spanOrEmpty(t.appId()))) |e| {
            const a = workArea();
            const fit = geometry_mod.fit(e, a.x, a.y + bar, a.w, a.h - bar);
            r.x = fit.x;
            r.y = fit.y - bar;
            r.width = fit.w;
            r.height = fit.h;
        }
    }
    const area = workArea();
    const size = t.contentSize();
    const w = r.width orelse (if (size.w > 0) size.w else 640);
    const h = (r.height orelse (if (size.h > 0) size.h else 420)) +| bar;
    var rect = layout.Rect{ .x = area.x, .y = area.y, .w = w, .h = h };
    if (r.x != null or r.y != null) {
        rect.x = r.x orelse area.x;
        rect.y = r.y orelse area.y;
    } else if (r.position) |p| {
        rect = place_mod.put(area, w, h, p);
    } else switch (server.placement) {
        .cascade => {
            const step = layout.cascade(area, server.opened);
            const spot = layout.within(area, step.x, step.y, w, h);
            rect.x = spot.x;
            rect.y = spot.y;
        },
        .center => rect = place_mod.put(area, w, h, .center),
        .smart => {
            var others: [64]layout.Rect = undefined;
            const n = otherWindows(t, &others);
            const spot = place_mod.smart(area, w, h, others[0..n]);
            rect.x = spot.x;
            rect.y = spot.y;
        },
        .pointer => {
            rect.x = std.math.clamp(@as(i32, @intFromFloat(server.cursor.*.x)) - @divTrunc(w, 2), area.x, @max(area.x, area.x + area.w - w));
            rect.y = std.math.clamp(@as(i32, @intFromFloat(server.cursor.*.y)) - @divTrunc(h, 2), area.y, @max(area.y, area.y + area.h - h));
        },
    }
    // With a title bar the window must not start above the screen, or be taller than it has room for.
    var shrunk = false;
    if (bar > 0) {
        rect.y = @max(rect.y, area.y);
        if (rect.h > area.h and area.h > bar) {
            rect.h = area.h;
            shrunk = true;
        }
    }
    moveWindow(t, rect.x, rect.y + bar);
    if (r.width != null or r.height != null or shrunk) place(t, rect);
}

/// Windows kept above or below the rest go back to their layer after anything else was raised.
/// Puts the window nodes back in the order the windows were used in, after something (the switcher) raised
/// others over the one with the keyboard.
pub fn restoreStacking() void {
    for (server.toplevels.items) |t| c.wlr_scene_node_raise_to_top(&t.tree.*.node);
    updateStacking();
    restackFullscreen();
}

fn updateStacking() void {
    for (server.toplevels.items) |t| {
        if (t.below) c.wlr_scene_node_lower_to_bottom(&t.tree.*.node);
    }
    // A window's dialogs stay over it: a click on the window must not hide the question it is waiting on.
    if (server.toplevels.getLastOrNull()) |top| for (server.toplevels.items) |t| {
        if (t != top and t.isDialogOf(top)) c.wlr_scene_node_raise_to_top(&t.tree.*.node);
    };
    for (server.toplevels.items) |t| {
        if (t.above) c.wlr_scene_node_raise_to_top(&t.tree.*.node);
    }
}

fn setBufferOpacity(buffer: ?*c.wlr_scene_buffer, _: c_int, _: c_int, data: ?*anyopaque) callconv(.c) void {
    const v: *f32 = @ptrCast(@alignCast(data.?));
    c.wlr_scene_buffer_set_opacity(buffer, v.*);
}

pub fn isFocused(t: *const Toplevel) bool {
    const surface = t.surf() orelse return false;
    return server.seat.*.keyboard_state.focused_surface == surface;
}

/// The window's own opacity, times the dimming for windows that do not have the focus.
fn applyOpacity(t: *Toplevel) void {
    var v: f32 = effectiveOpacity(t);
    c.wlr_scene_node_for_each_buffer(&t.tree.*.node, setBufferOpacity, &v);
}

/// How far down the focus order a window is on its workspace (0 = the one on top).
fn focusRank(t: *const Toplevel) usize {
    var rank: usize = 0;
    var i = server.toplevels.items.len;
    while (i > 0) : (i -= 1) {
        const o = server.toplevels.items[i - 1];
        if (o == t) return rank;
        if (!o.minimized and onActiveWorkspace(o)) rank += 1;
    }
    return rank;
}

/// The window's own opacity, with dimming for not having the focus: one step, or (trailfocus) more the further back.
pub fn effectiveOpacity(t: *Toplevel) f32 {
    var v: f32 = t.opacity;
    if (server.effects.trailfocus) {
        v *= @max(0.35, 1.0 - 0.17 * @as(f32, @floatFromInt(focusRank(t))));
    } else if (server.inactive_opacity < 1.0 and !isFocused(t)) {
        v *= server.inactive_opacity;
    }
    if (opacified(t)) v *= 0.28;
    return v;
}

fn rectsOverlap(a: layout.Rect, b: layout.Rect) bool {
    return a.x < b.x + b.w and b.x < a.x + a.w and a.y < b.y + b.h and b.y < a.y + a.h;
}

/// With Opacify on: whether `t` lies over the window the pointer is on.
fn opacified(t: *Toplevel) bool {
    if (!server.effects.opacify) return false;
    const h = server.opacify_for orelse return false;
    if (h == t or h.minimized) return false;
    var seen_h = false;
    for (server.toplevels.items) |o| {
        if (o == h) {
            seen_h = true;
            continue;
        }
        if (o == t) return seen_h and !t.minimized and onActiveWorkspace(t) and rectsOverlap(geometryOf(t), geometryOf(h));
    }
    return false;
}

/// The pointer moved onto a (different) window, or off all of them.
pub fn updateOpacify(over: ?*Toplevel) void {
    if (!server.effects.opacify) return;
    if (server.opacify_for == over) return;
    server.opacify_for = over;
    refreshOpacity();
    wakeOutputs();
}

pub fn refreshOpacity() void {
    for (server.toplevels.items) |t| applyOpacity(t);
}

/// Put the window at a corner, an edge or the centre; it keeps its size and leaves the tiling.
fn putWindow(t: *Toplevel, pos: place_mod.Position) void {
    if (t.maximized) {
        t.maximized = false;
        t.setMaxFlag(false);
    }
    t.floating = true;
    t.cell = null;
    t.saved = null;
    t.setTiledEdges(0);
    const size = geometryOf(t);
    const rect = place_mod.put(workAreaOf(outputOf(t)), size.w, size.h, pos);
    moveWindow(t, rect.x, rect.y + titlebar.barHeight(t));
    restackFullscreen();
    arrange();
}

/// The part of a window that is shown now, in layout pixels tall: all of it, or what a roll has got to.
pub fn shownHeight(t: *const Toplevel, full: i32) i32 {
    if (!t.rolled and !t.rolling) return full;
    return @min(full, @as(i32, @intFromFloat(@max(t.roll_h, 1))));
}

/// Crops the window to `h` pixels from the top of its content (null: whole again).
fn applyRollClip(t: *Toplevel, h: ?f32) void {
    const node = &t.tree.*.node;
    const h_px = h orelse return c.wlr_scene_subsurface_tree_set_clip(node, null);
    var box: c.wlr_box = std.mem.zeroes(c.wlr_box);
    if (t.xdg) |x| {
        box = .{ .x = x.base.*.geometry.x, .y = x.base.*.geometry.y, .width = x.base.*.geometry.width, .height = @intFromFloat(@max(h_px, 1)) };
    } else {
        box = .{ .x = 0, .y = 0, .width = t.contentSize().w, .height = @intFromFloat(@max(h_px, 1)) };
    }
    c.wlr_scene_subsurface_tree_set_clip(node, &box);
}

/// A rolled window shown whole again, at once.
fn unroll(t: *Toplevel) void {
    if (!t.rolled and !t.rolling) return;
    t.rolled = false;
    t.rolling = false;
    if (t.xs != null) {
        if (t.x_scene) |scene| c.wlr_scene_node_set_enabled(&scene.*.buffer.*.node, true);
    } else applyRollClip(t, null);
    titlebar.sync(t);
}

/// Rolls the window up to its title bar, or back down. A full-screen window is not rolled.
fn toggleRollup(t: *Toplevel) void {
    if (t.fullscreen or t.shelved) return;
    if (t.xs != null) {
        // An X11 window rolls up only to a title bar of ours, at once: its content is hidden.
        const bar = titlebar.barHeight(t);
        const content = t.x_scene orelse return;
        if (bar == 0) return;
        t.rolled = !t.rolled;
        t.roll_h = @floatFromInt(bar);
        c.wlr_scene_node_set_enabled(&content.*.buffer.*.node, !t.rolled);
        titlebar.sync(t);
        wakeOutputs();
        return;
    }
    const full: f32 = @floatFromInt(t.contentSize().h);
    if (full <= 0) return;
    const now = currentMs();
    t.roll_from = if (t.rolling or t.rolled) t.roll_h else full;
    t.rolled = !t.rolled;
    t.roll_to = if (t.rolled) @min(full, @as(f32, @floatFromInt(server.rollup_height))) else full;
    t.roll_start = now;
    // Without animations the change is at once.
    if (!server.effects.animations) {
        t.roll_h = t.roll_to;
        t.rolling = false;
        applyRollClip(t, if (t.rolled) t.roll_h else null);
        wakeOutputs();
        return;
    }
    t.rolling = true;
    t.roll_h = t.roll_from;
    wakeOutputs();
}

/// Moves the rolls in progress along; true while any is still going.
fn tickRollups(now: u32) bool {
    var any = false;
    for (server.toplevels.items) |t| {
        if (!t.rolling) continue;
        const f = anim.fraction(.{ .kind = .open, .start_ms = t.roll_start, .duration_ms = @max(120, server.effects.animation_ms) }, now);
        t.roll_h = t.roll_from + (t.roll_to - t.roll_from) * anim.easeOut(f);
        if (f >= 1) {
            t.rolling = false;
            t.roll_h = t.roll_to;
            applyRollClip(t, if (t.rolled) t.roll_h else null);
        } else {
            applyRollClip(t, t.roll_h);
            any = true;
        }
    }
    return any;
}

fn toggleSticky(t: *Toplevel) void {
    t.sticky = !t.sticky;
    if (!t.sticky) t.workspace = server.ws.active;
    if (t.group != 0) for (server.managed.items) |o| {
        if (o != t and o.group == t.group) {
            o.sticky = t.sticky;
            o.workspace = t.workspace;
            showIfVisible(o);
        }
    };
    showIfVisible(t);
    arrange();
}

fn toggleAbove(t: *Toplevel) void {
    t.above = !t.above;
    if (t.above) t.below = false;
    updateStacking();
}

fn toggleBelow(t: *Toplevel) void {
    t.below = !t.below;
    if (t.below) t.above = false;
    updateStacking();
}

fn changeOpacity(t: *Toplevel, delta: f32) void {
    t.opacity = std.math.clamp(t.opacity + delta, 0.2, 1.0);
    applyOpacity(t);
}

/// Minimizes every window of the workspace, or brings back the ones it hid.
fn showDesktop() void {
    var batch: [64]*Toplevel = undefined;
    var n: usize = 0;
    for (server.toplevels.items) |t| {
        if (!t.minimized and onActiveWorkspace(t) and n < batch.len) {
            batch[n] = t;
            n += 1;
        }
    }
    if (n > 0) {
        for (batch[0..n]) |t| t.hidden_by_desktop = true;
        for (batch[0..n]) |t| setMinimized(t, true);
        return;
    }
    for (server.toplevels.items) |t| {
        if (t.hidden_by_desktop and n < batch.len) {
            batch[n] = t;
            n += 1;
        }
    }
    for (batch[0..n]) |t| {
        t.hidden_by_desktop = false;
        setMinimized(t, false);
    }
}

pub fn focus(t: *Toplevel) void {
    // Not listed: a window that was a menu when it appeared. Focusing it would put it in a list that
    // unmapping never takes it out of.
    if (server.locked or t.unmanaged() or !t.listed) return;
    if (t.shelved) {
        t.shelved = false;
        showIfVisible(t);
    }
    if (t.group != 0) activateTab(t);
    const seat = server.seat;
    const surface = t.surf() orelse return;
    const previous = seat.*.keyboard_state.focused_surface;
    if (previous == surface) return;
    // A dialog taking or giving up the focus dims or lights the window it belongs to.
    if (server.effects.dim_parent > 0) wakeOutputs();
    if (previous) |prev| {
        for (server.toplevels.items) |other| {
            if (other.surf() == prev) other.activate(false);
        }
    }
    // Room first: a window taken out of the focus order and not put back would be unreachable by Alt+Tab and the stacking.
    server.toplevels.ensureUnusedCapacity(gpa, 1) catch return;
    c.wlr_scene_node_raise_to_top(&t.tree.*.node);
    removeFromList(t);
    server.toplevels.appendAssumeCapacity(t);
    t.activate(true);
    for (server.toplevels.items) |other| {
        if (other.handle) |h| c.wlr_foreign_toplevel_handle_v1_set_activated(h, other == t);
    }
    // A window that appears or is clicked does not take what is being typed
    // into a launcher or prompt; it gets the keyboard when that closes.
    if (exclusiveLayer() == null) keyboardEnter(surface);
    restackFullscreen();
    updateStacking();
    if (server.inactive_opacity < 1.0 or server.effects.trailfocus or server.effects.opacify) refreshOpacity();
}

const Hit = struct { toplevel: ?*Toplevel, layer: ?*LayerSurface, surface: *c.wlr_surface, sx: f64, sy: f64 };

/// The window and surface under layout position (lx, ly), if any.
pub fn windowAt(lx: f64, ly: f64) ?Hit {
    var sx: f64 = 0;
    var sy: f64 = 0;
    const node = c.wlr_scene_node_at(&server.scene.*.tree.node, lx, ly, &sx, &sy) orelse return null;
    if (node.*.type != c.WLR_SCENE_NODE_BUFFER) return null;
    const buffer = c.wlr_scene_buffer_from_node(node);
    const scene_surface = c.wlr_scene_surface_try_from_buffer(buffer) orelse return null;
    // Walk up to the tree that stands for a window or a layer surface; its parent says which.
    var tree: ?*c.wlr_scene_tree = node.*.parent;
    while (tree) |t| : (tree = t.node.parent) {
        // The lock screen: the pointer reaches it, nothing else.
        if (server.lock_tree != null and t == server.lock_tree.?) {
            return .{ .toplevel = null, .layer = null, .surface = scene_surface.*.surface, .sx = sx, .sy = sy };
        }
        const data = t.node.data orelse continue;
        const parent = t.node.parent orelse return null;
        // Overlay layer surfaces share a tree with fullscreen windows: which of
        // the two this is, is settled by the list, never by where it hangs.
        for (server.layer_surfaces.items) |ls| if (@intFromPtr(ls) == @intFromPtr(data)) {
            return .{ .toplevel = null, .layer = ls, .surface = scene_surface.*.surface, .sx = sx, .sy = sy };
        };
        if (parent == server.trees[2] or parent == server.fs_tree or parent == server.menu_tree) {
            return .{ .toplevel = @ptrCast(@alignCast(data)), .layer = null, .surface = scene_surface.*.surface, .sx = sx, .sy = sy };
        }
    }
    return null;
}

// ---- layer surfaces: panels, launchers, the desktop background -------------------------------------------

const LayerSurface = struct {
    surface: *c.wlr_layer_surface_v1,
    scene: *c.wlr_scene_layer_surface_v1,
    map: c.wl_listener = std.mem.zeroes(c.wl_listener),
    unmap: c.wl_listener = std.mem.zeroes(c.wl_listener),
    commit: c.wl_listener = std.mem.zeroes(c.wl_listener),
    destroy: c.wl_listener = std.mem.zeroes(c.wl_listener),
    new_popup: c.wl_listener = std.mem.zeroes(c.wl_listener),

    pub fn onMap(listener: ?*c.wl_listener, _: ?*anyopaque) callconv(.c) void {
        const self: *LayerSurface = @fieldParentPtr("map", listener.?);
        arrangeLayers();
        focusLayer(self);
    }

    pub fn onUnmap(listener: ?*c.wl_listener, _: ?*anyopaque) callconv(.c) void {
        const self: *LayerSurface = @fieldParentPtr("unmap", listener.?);
        // A layer surface that held the keyboard gives it to what is next.
        if (server.seat.*.keyboard_state.focused_surface == self.surface.*.surface) {
            c.wlr_seat_keyboard_clear_focus(server.seat);
            refocus();
        }
        arrangeLayers();
    }

    pub fn onCommit(listener: ?*c.wl_listener, _: ?*anyopaque) callconv(.c) void {
        const self: *LayerSurface = @fieldParentPtr("commit", listener.?);
        const surface = self.surface;
        // Arranging sends every layer surface a configure, which each answers
        // with a commit. So only a commit that changes the layout may arrange:
        // doing it for each redraw set the compositor and the panel talking
        // without end.
        const changed = surface.*.current.committed;
        if (!surface.*.initial_commit and changed == 0) return;
        if (changed & c.WLR_LAYER_SURFACE_V1_STATE_LAYER != 0) {
            const layer: usize = surface.*.current.layer;
            c.wlr_scene_node_reparent(&self.scene.*.tree.*.node, server.trees[if (layer >= 2) layer + 1 else layer]);
        }
        arrangeLayers();
        if (changed & c.WLR_LAYER_SURFACE_V1_STATE_KEYBOARD_INTERACTIVITY != 0 and surface.*.surface.*.mapped) {
            if (surface.*.current.keyboard_interactive != c.ZWLR_LAYER_SURFACE_V1_KEYBOARD_INTERACTIVITY_NONE) {
                focusLayer(self);
            } else if (server.seat.*.keyboard_state.focused_surface == surface.*.surface) {
                c.wlr_seat_keyboard_clear_focus(server.seat);
                refocus();
            }
        }
    }

    pub fn onNewPopup(listener: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
        const self: *LayerSurface = @fieldParentPtr("new_popup", listener.?);
        const popup: *c.wlr_xdg_popup = @ptrCast(@alignCast(data));
        addPopup(popup, self.scene.*.tree);
    }

    pub fn onDestroy(listener: ?*c.wl_listener, _: ?*anyopaque) callconv(.c) void {
        const self: *LayerSurface = @fieldParentPtr("destroy", listener.?);
        unlisten(&self.map);
        unlisten(&self.unmap);
        unlisten(&self.commit);
        unlisten(&self.destroy);
        unlisten(&self.new_popup);
        for (server.layer_surfaces.items, 0..) |item, i| {
            if (item == self) {
                _ = server.layer_surfaces.orderedRemove(i);
                break;
            }
        }
        gpa.destroy(self);
        arrangeLayers();
    }
};

fn onNewLayerSurface(_: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    const surface: *c.wlr_layer_surface_v1 = @ptrCast(@alignCast(data));
    // A client that names no output gets the primary one.
    if (surface.output == null) {
        surface.output = c.wlr_output_layout_get_center_output(server.output_layout);
        if (surface.output == null) {
            c.wlr_layer_surface_v1_destroy(surface);
            return;
        }
    }
    const layer: usize = surface.pending.layer;
    const parent = server.trees[if (layer >= 2) layer + 1 else layer];
    // A surface that cannot be shown is refused, not left as a client that waits for a configure.
    const scene = c.wlr_scene_layer_surface_v1_create(parent, surface) orelse return c.wlr_layer_surface_v1_destroy(surface);
    const self = gpa.create(LayerSurface) catch return c.wlr_layer_surface_v1_destroy(surface);
    self.* = .{ .surface = surface, .scene = scene };
    // Not in the list, the hit test would take its data for a window's: refuse it.
    server.layer_surfaces.append(gpa, self) catch {
        gpa.destroy(self);
        c.wlr_layer_surface_v1_destroy(surface);
        return;
    };
    scene.*.tree.*.node.data = self;
    listen(&surface.*.surface.*.events.map, &self.map, LayerSurface.onMap);
    listen(&surface.*.surface.*.events.unmap, &self.unmap, LayerSurface.onUnmap);
    listen(&surface.*.surface.*.events.commit, &self.commit, LayerSurface.onCommit);
    listen(&surface.*.events.destroy, &self.destroy, LayerSurface.onDestroy);
    listen(&surface.*.events.new_popup, &self.new_popup, LayerSurface.onNewPopup);
}

/// Gives a layer surface the keyboard when it asks for it (a launcher), unless it asked not to have it.
pub fn focusLayer(ls: *LayerSurface) void {
    const mode = ls.surface.*.current.keyboard_interactive;
    if (mode == c.ZWLR_LAYER_SURFACE_V1_KEYBOARD_INTERACTIVITY_NONE) return;
    if (!ls.surface.*.surface.*.mapped) return;
    if (exclusiveLayer()) |holder| if (holder != ls and !wantsExclusive(ls)) return;
    keyboardEnter(ls.surface.*.surface);
}

/// A panel-level or overlay surface that asked to have the keyboard to itself
/// (a launcher, a password prompt).
fn wantsExclusive(ls: *LayerSurface) bool {
    return ls.surface.*.surface.*.mapped and ls.surface.*.current.layer >= c.ZWLR_LAYER_SHELL_V1_LAYER_TOP and
        ls.surface.*.current.keyboard_interactive == c.ZWLR_LAYER_SURFACE_V1_KEYBOARD_INTERACTIVITY_EXCLUSIVE;
}

/// The newest of those: while it is there, no window takes the keyboard.
fn exclusiveLayer() ?*LayerSurface {
    var i = server.layer_surfaces.items.len;
    while (i > 0) : (i -= 1) {
        if (wantsExclusive(server.layer_surfaces.items[i - 1])) return server.layer_surfaces.items[i - 1];
    }
    return null;
}

/// Lays out every layer surface on the primary output and works out what is left for windows.
fn arrangeLayers() void {
    const primary = c.wlr_output_layout_get_center_output(server.output_layout) orelse return;
    var changed = false;
    // Each screen has its own panels, wallpaper and room left for windows.
    for (server.outputs.items) |o| {
        var full: c.wlr_box = std.mem.zeroes(c.wlr_box);
        c.wlr_output_layout_get_box(server.output_layout, o.output, &full);
        if (full.width <= 0 or full.height <= 0) continue; // switched off
        var usable = full;
        // Surfaces that reserve space first, so the others lay out in what remains.
        var pass: u8 = 0;
        while (pass < 2) : (pass += 1) {
            var layer: i32 = 3;
            while (layer >= 0) : (layer -= 1) {
                for (server.layer_surfaces.items) |ls| {
                    // wlroots asserts on configuring one before its first commit.
                    if (!ls.surface.*.initialized) continue;
                    if (ls.surface.*.output != o.output) continue;
                    if (ls.surface.*.current.layer != layer) continue;
                    const exclusive = ls.surface.*.current.exclusive_zone > 0;
                    if ((pass == 0) != exclusive) continue;
                    c.wlr_scene_layer_surface_v1_configure(ls.scene, &full, &usable);
                }
            }
        }
        const area = layout.Rect{ .x = usable.x, .y = usable.y, .w = usable.width, .h = usable.height };
        if (o.usable == null or !std.meta.eql(o.usable.?, area)) changed = true;
        o.usable = area;
        if (o.output == primary) server.usable = area;
    }
    if (!changed) return;
    for (server.managed.items) |t| {
        if (t.maximized and !t.fullscreen and t.ready()) place(t, workAreaOf(outputOf(t)));
    }
    arrange();
}

// ---- drawing tablets ------------------------------------------------------------------------
//
// A program that understands pens (wp-tablet-v2) gets pressure and tilt from them. Over anything
// else, and over our own screens (lock, Scale, painting), the pen is a mouse.

var tablet_manager: ?*c.wlr_tablet_manager_v2 = null;
var pen_axis: c.wl_listener = std.mem.zeroes(c.wl_listener);
var pen_proximity: c.wl_listener = std.mem.zeroes(c.wl_listener);
var pen_tip: c.wl_listener = std.mem.zeroes(c.wl_listener);
var pen_button: c.wl_listener = std.mem.zeroes(c.wl_listener);
/// The tip is down and is being treated as the left button.
var pen_as_mouse = false;
/// Where the surface under a pen that is down begins.
var pen_origin: [2]f64 = .{ 0, 0 };

pub fn addTablet(device: *c.wlr_input_device) void {
    const tablet = c.wlr_tablet_from_input_device(device);
    tablet.*.data = c.wlr_tablet_create(tablet_manager.?, server.seat, device);
}

// ---- touch screens ----------------------------------------------------------------------------------------------
//
// A touch goes to the program under the finger, as the pointer does: the window it lands on is focused and
// raised, and the later movement and the lift go to that same surface wherever the finger goes. The
// compositor's own gestures (moving a window by its edge, the overview, the shelf) stay with the pointer.

var touch_devices: usize = 0;

/// A touch screen, kept so that its removal is noticed. The listener must come off the device's signal before
/// wlroots finishes the device, or it aborts the compositor (unplugging, suspend, switching consoles, exit).
const TouchDevice = struct {
    destroy: c.wl_listener = std.mem.zeroes(c.wl_listener),

    pub fn onDestroy(listener: ?*c.wl_listener, _: ?*anyopaque) callconv(.c) void {
        const self: *TouchDevice = @fieldParentPtr("destroy", listener.?);
        unlisten(&self.destroy);
        gpa.destroy(self);
        touch_devices -= 1;
        updateCapabilities();
    }
};

pub fn addTouch(device: *c.wlr_input_device) void {
    const t = gpa.create(TouchDevice) catch return;
    t.* = .{};
    touch_devices += 1;
    listen(&device.events.destroy, &t.destroy, TouchDevice.onDestroy);
}

/// Tells programs what kinds of input there are.
pub fn updateCapabilities() void {
    var caps: u32 = c.WL_SEAT_CAPABILITY_POINTER;
    if (server.keyboards.items.len > 0) caps |= c.WL_SEAT_CAPABILITY_KEYBOARD;
    if (touch_devices > 0) caps |= c.WL_SEAT_CAPABILITY_TOUCH;
    c.wlr_seat_set_capabilities(server.seat, caps);
}

/// Where a finger that went down at (lx, ly) on a surface has its origin, so that movement is reported in the
/// surface's own coordinates for as long as the finger is down.
const touch_slots = 10;
var touch_ids: [touch_slots]i32 = @splat(-1);
var touch_origin: [touch_slots][2]f64 = @splat(.{ 0, 0 });

fn touchSlot(id: i32) ?usize {
    for (touch_ids, 0..) |t, i| if (t == id) return i;
    return null;
}

fn onTouchDown(_: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    noteActivity();
    const event: *c.wlr_touch_down_event = @ptrCast(@alignCast(data));
    var lx: f64 = 0;
    var ly: f64 = 0;
    c.wlr_cursor_absolute_to_layout_coords(server.cursor, &event.touch.*.base, event.x, event.y, &lx, &ly);
    if (server.overview != null and !server.locked) return;
    const hit = windowAt(lx, ly) orelse return;
    const slot = touchSlot(-1) orelse return;
    if (!server.locked) {
        if (hit.toplevel) |t| focus(t);
        if (hit.layer) |ls| focusLayer(ls);
    }
    touch_ids[slot] = event.touch_id;
    touch_origin[slot] = .{ lx - hit.sx, ly - hit.sy };
    _ = c.wlr_seat_touch_notify_down(server.seat, hit.surface, event.time_msec, event.touch_id, hit.sx, hit.sy);
}

fn onTouchMotion(_: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    noteActivity();
    const event: *c.wlr_touch_motion_event = @ptrCast(@alignCast(data));
    const slot = touchSlot(event.touch_id) orelse return;
    var lx: f64 = 0;
    var ly: f64 = 0;
    c.wlr_cursor_absolute_to_layout_coords(server.cursor, &event.touch.*.base, event.x, event.y, &lx, &ly);
    c.wlr_seat_touch_notify_motion(server.seat, event.time_msec, event.touch_id, lx - touch_origin[slot][0], ly - touch_origin[slot][1]);
}

fn onTouchUp(_: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    noteActivity();
    const event: *c.wlr_touch_up_event = @ptrCast(@alignCast(data));
    const slot = touchSlot(event.touch_id) orelse return;
    touch_ids[slot] = -1;
    _ = c.wlr_seat_touch_notify_up(server.seat, event.time_msec, event.touch_id);
}

fn onTouchCancel(_: ?*c.wl_listener, _: ?*anyopaque) callconv(.c) void {
    // The device gave up on what is down (a palm, a gesture of its own): every finger is let go.
    var told: ?*c.wlr_seat_client = null;
    for (touch_ids) |id| {
        if (id < 0) continue;
        const point = c.wlr_seat_touch_get_point(server.seat, id) orelse continue;
        // One cancel per program: it ends all of its fingers.
        if (point.*.client != told) {
            told = point.*.client;
            c.wlr_seat_touch_notify_cancel(server.seat, point.*.client);
        }
    }
    touch_ids = @splat(-1);
}

fn onTouchFrame(_: ?*c.wl_listener, _: ?*anyopaque) callconv(.c) void {
    c.wlr_seat_touch_notify_frame(server.seat);
}

var touch_down_l: c.wl_listener = std.mem.zeroes(c.wl_listener);
var touch_motion_l: c.wl_listener = std.mem.zeroes(c.wl_listener);
var touch_up_l: c.wl_listener = std.mem.zeroes(c.wl_listener);
var touch_cancel_l: c.wl_listener = std.mem.zeroes(c.wl_listener);
var touch_frame_l: c.wl_listener = std.mem.zeroes(c.wl_listener);

const Pen = struct {
    tool: *c.wlr_tablet_tool,
    handle: *c.wlr_tablet_v2_tablet_tool = undefined,
    set_cursor: c.wl_listener = std.mem.zeroes(c.wl_listener),
    destroy: c.wl_listener = std.mem.zeroes(c.wl_listener),

    pub fn onSetCursor(_: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
        const event: *c.wlr_tablet_v2_event_cursor = @ptrCast(@alignCast(data));
        c.wlr_cursor_set_surface(server.cursor, event.surface, event.hotspot_x, event.hotspot_y);
    }

    pub fn onDestroy(listener: ?*c.wl_listener, _: ?*anyopaque) callconv(.c) void {
        const self: *Pen = @fieldParentPtr("destroy", listener.?);
        unlisten(&self.set_cursor);
        unlisten(&self.destroy);
        self.tool.data = null;
        gpa.destroy(self);
    }
};

fn penOf(tool: *c.wlr_tablet_tool) ?*Pen {
    if (tool.data) |p| return @ptrCast(@alignCast(p));
    const pen = gpa.create(Pen) catch return null;
    pen.* = .{ .tool = tool };
    // Ours first: it lets go of the handle before wlroots frees it.
    listen(&tool.events.destroy, &pen.destroy, Pen.onDestroy);
    pen.handle = c.wlr_tablet_tool_create(tablet_manager.?, server.seat, tool) orelse {
        unlisten(&pen.destroy);
        gpa.destroy(pen);
        return null;
    };
    listen(&pen.handle.events.set_cursor, &pen.set_cursor, Pen.onSetCursor);
    tool.data = pen;
    return pen;
}

fn penLeave(pen: *Pen) void {
    if (pen.handle.focused_surface != null) c.wlr_tablet_v2_tablet_tool_notify_proximity_out(pen.handle);
}

/// The pen is now where the cursor is. True if a program took it as a pen.
fn penMove(pen: *Pen, tablet: *c.wlr_tablet, time: u32) bool {
    const cursor = server.cursor;
    const handle = pen.handle;
    // Held down, it stays with the surface it began on.
    if (handle.is_down and handle.focused_surface != null) {
        c.wlr_tablet_v2_tablet_tool_notify_motion(handle, cursor.*.x - pen_origin[0], cursor.*.y - pen_origin[1]);
        return true;
    }
    const ours = pen_as_mouse or server.locked or server.overview != null or server.paint_on or server.gesture_on or server.cursor_mode != .passthrough or altHeld();
    const v2: ?*c.wlr_tablet_v2_tablet = @ptrCast(@alignCast(tablet.data));
    if (!ours) if (v2) |t| if (windowAt(cursor.*.x, cursor.*.y)) |hit| if (c.wlr_surface_accepts_tablet_v2(hit.surface, t)) {
        pen_origin = .{ cursor.*.x - hit.sx, cursor.*.y - hit.sy };
        if (handle.focused_surface != hit.surface) {
            penLeave(pen);
            c.wlr_seat_pointer_clear_focus(server.seat);
            c.wlr_tablet_v2_tablet_tool_notify_proximity_in(handle, t, hit.surface);
        }
        c.wlr_tablet_v2_tablet_tool_notify_motion(handle, hit.sx, hit.sy);
        return true;
    };
    penLeave(pen);
    processCursorMotion(time);
    c.wlr_seat_pointer_notify_frame(server.seat);
    return false;
}

fn onPenAxis(_: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    noteActivity();
    const event: *c.wlr_tablet_tool_axis_event = @ptrCast(@alignCast(data));
    const pen = penOf(event.tool) orelse return;
    const axes = event.updated_axes;
    const moved = axes & (c.WLR_TABLET_TOOL_AXIS_X | c.WLR_TABLET_TOOL_AXIS_Y) != 0;
    if (moved) {
        // An axis that did not change is NaN, which leaves the cursor where it is.
        const x = if (axes & c.WLR_TABLET_TOOL_AXIS_X != 0) event.x else std.math.nan(f64);
        const y = if (axes & c.WLR_TABLET_TOOL_AXIS_Y != 0) event.y else std.math.nan(f64);
        c.wlr_cursor_warp_absolute(server.cursor, &event.tablet.*.base, x, y);
        _ = penMove(pen, event.tablet, event.time_msec);
    }
    const handle = pen.handle;
    if (handle.focused_surface == null) return;
    if (axes & c.WLR_TABLET_TOOL_AXIS_PRESSURE != 0) c.wlr_tablet_v2_tablet_tool_notify_pressure(handle, event.pressure);
    if (axes & c.WLR_TABLET_TOOL_AXIS_DISTANCE != 0) c.wlr_tablet_v2_tablet_tool_notify_distance(handle, event.distance);
    if (axes & (c.WLR_TABLET_TOOL_AXIS_TILT_X | c.WLR_TABLET_TOOL_AXIS_TILT_Y) != 0) c.wlr_tablet_v2_tablet_tool_notify_tilt(handle, event.tilt_x, event.tilt_y);
    if (axes & c.WLR_TABLET_TOOL_AXIS_ROTATION != 0) c.wlr_tablet_v2_tablet_tool_notify_rotation(handle, event.rotation);
    if (axes & c.WLR_TABLET_TOOL_AXIS_SLIDER != 0) c.wlr_tablet_v2_tablet_tool_notify_slider(handle, event.slider);
    if (axes & c.WLR_TABLET_TOOL_AXIS_WHEEL != 0) c.wlr_tablet_v2_tablet_tool_notify_wheel(handle, event.wheel_delta, 0);
}

fn onPenProximity(_: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    noteActivity();
    const event: *c.wlr_tablet_tool_proximity_event = @ptrCast(@alignCast(data));
    const pen = penOf(event.tool) orelse return;
    if (event.state == c.WLR_TABLET_TOOL_PROXIMITY_OUT) return penLeave(pen);
    c.wlr_cursor_warp_absolute(server.cursor, &event.tablet.*.base, event.x, event.y);
    _ = penMove(pen, event.tablet, event.time_msec);
}

fn onPenTip(_: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    noteActivity();
    const event: *c.wlr_tablet_tool_tip_event = @ptrCast(@alignCast(data));
    const pen = penOf(event.tool) orelse return;
    const down = event.state == c.WLR_TABLET_TOOL_TIP_DOWN;
    if (down) {
        if (penMove(pen, event.tablet, event.time_msec)) {
            c.wlr_tablet_v2_tablet_tool_notify_down(pen.handle);
            c.wlr_tablet_tool_v2_start_implicit_grab(pen.handle);
            if (windowAt(server.cursor.*.x, server.cursor.*.y)) |hit| {
                if (hit.toplevel) |t| focus(t);
                if (hit.layer) |ls| focusLayer(ls);
            }
            return;
        }
        pen_as_mouse = true;
    } else if (!pen_as_mouse) {
        c.wlr_tablet_v2_tablet_tool_notify_up(pen.handle);
        return;
    }
    penAsButton(event.time_msec, 0x110, down);
    if (!down) pen_as_mouse = false;
}

fn onPenButton(_: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    noteActivity();
    const event: *c.wlr_tablet_tool_button_event = @ptrCast(@alignCast(data));
    const pen = penOf(event.tool) orelse return;
    const down = event.state == c.WLR_BUTTON_PRESSED;
    if (pen.handle.focused_surface != null) {
        c.wlr_tablet_v2_tablet_tool_notify_button(pen.handle, event.button, @intCast(event.state));
        return;
    }
    // BTN_STYLUS is the right button, BTN_STYLUS2 the middle one.
    penAsButton(event.time_msec, if (event.button == 0x14c) 0x112 else 0x111, down);
}

fn penAsButton(time: u32, button: u32, down: bool) void {
    var click = std.mem.zeroes(c.wlr_pointer_button_event);
    click.time_msec = time;
    click.button = button;
    click.state = if (down) c.WL_POINTER_BUTTON_STATE_PRESSED else c.WL_POINTER_BUTTON_STATE_RELEASED;
    pointerButton(&click);
    c.wlr_seat_pointer_notify_frame(server.seat);
}

// ---- keyboards -----------------------------------------------------------------------------------------------

/// The xkb key code for an evdev one; null for a code no keyboard has (a virtual keyboard sends any u32,
/// and the addition would overflow).
fn xkbKeycode(evdev: u32) ?u32 {
    if (evdev > 0xFFFF) return null;
    return evdev + 8;
}

test {
    _ = @import("pointerinput.zig");
}

test "xkbKeycode drops codes that would overflow" {
    try std.testing.expectEqual(@as(?u32, 38), xkbKeycode(30));
    try std.testing.expectEqual(@as(?u32, null), xkbKeycode(0xFFFFFFFF));
    try std.testing.expectEqual(@as(?u32, null), xkbKeycode(0xFFFFFFF8));
}

pub const Keyboard = struct {
    keyboard: *c.wlr_keyboard,
    /// A virtual keyboard (an on-screen keyboard, wtype) brings its own keymap.
    virtual: bool = false,
    /// Keys taken as shortcuts and still down: no program saw them go down.
    taken: std.StaticBitSet(768) = .empty,
    /// The key that asked for a console switch, until it comes up: no program saw it go down.
    vt_key: ?u32 = null,
    modifiers: c.wl_listener = std.mem.zeroes(c.wl_listener),
    key: c.wl_listener = std.mem.zeroes(c.wl_listener),
    destroy: c.wl_listener = std.mem.zeroes(c.wl_listener),

    pub fn onModifiers(listener: ?*c.wl_listener, _: ?*anyopaque) callconv(.c) void {
        const self: *Keyboard = @fieldParentPtr("modifiers", listener.?);
        if (server.locked and self.virtual) return;
        if (!server.locked and !self.virtual and inputmethod.forwardModifiers(self.keyboard)) return;
        c.wlr_seat_set_keyboard(server.seat, self.keyboard);
        c.wlr_seat_keyboard_notify_modifiers(server.seat, &self.keyboard.*.modifiers);
        // The switcher goes to the chosen window when Alt comes up (a key release, or a virtual keyboard
        // that only reports the modifier state).
        if (server.overview) |ov| {
            if (ov.switcher != .off and !ov.closing and modsOf(c.wlr_keyboard_get_modifiers(self.keyboard)) & keys.Mod.alt == 0) confirmSwitcher();
        }
    }

    pub fn onKey(listener: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
        const self: *Keyboard = @fieldParentPtr("key", listener.?);
        const event: *c.wlr_keyboard_key_event = @ptrCast(@alignCast(data));
        noteActivity();

        // Without a keymap (none could be built) a key means nothing.
        if (self.keyboard.*.keymap == null or self.keyboard.*.xkb_state == null) return;

        // Translate the evdev keycode to an xkb one and look up what the key is without Shift
        // (level 0), so "S-1" matches the 1 key whatever the layout makes of Shift.
        const keycode: u32 = xkbKeycode(event.keycode) orelse return;
        // Console switching comes before everything that can take or forward a key: the screen lock,
        // painting, Scale and Expo, and the user's shortcuts.
        if (self.switchConsole(event, keycode)) return;
        const mods = modsOf(c.wlr_keyboard_get_modifiers(self.keyboard));
        const layout_index = c.xkb_state_key_get_layout(self.keyboard.*.xkb_state, keycode);
        var syms: [*c]const c.xkb_keysym_t = null;
        const count = c.xkb_keymap_key_get_syms_by_level(self.keyboard.*.keymap, keycode, layout_index, 0, &syms);
        var handled = false;
        const pressed = event.state == c.WL_KEYBOARD_KEY_STATE_PRESSED;
        // While the screen is locked no shortcut works: every key goes to the lock
        // screen, from real keyboards only (`heldBack` says why).
        if (server.locked) {
            if (self.virtual) return;
            c.wlr_seat_set_keyboard(server.seat, self.keyboard);
            c.wlr_seat_keyboard_notify_key(server.seat, event.time_msec, event.keycode, event.state);
            return;
        }
        if (server.paint_on and pressed) {
            var k: usize = 0;
            while (k < @as(usize, @intCast(@max(count, 0)))) : (k += 1) {
                if (syms[k] == c.XKB_KEY_Escape) {
                    togglePaint();
                    return;
                }
            }
        }
        if (server.overview != null) {
            // Nothing reaches the programs while Scale or Expo is up; the shortcuts and Escape/Return still work.
            var k: usize = 0;
            while (k < @as(usize, @intCast(@max(count, 0)))) : (k += 1) {
                if (!pressed) {
                    if ((syms[k] == c.XKB_KEY_Alt_L or syms[k] == c.XKB_KEY_Alt_R) and server.overview != null and server.overview.?.switcher != .off) confirmSwitcher();
                    continue;
                }
                if (isSuper(syms[k])) continue;
                if (!runBinding(mods, syms[k])) overviewKey(syms[k]);
            }
            return;
        }
        var i: usize = 0;
        while (i < @as(usize, @intCast(@max(count, 0)))) : (i += 1) {
            const sym = syms[i];
            if (pressed) {
                if (isSuper(sym) and activeInhibitor() == null) {
                    // A bare Super tap acts when the key comes up, if nothing else was pressed meanwhile.
                    server.super_pending = true;
                    handled = true;
                    continue;
                }
                server.super_pending = false;
                if (activeInhibitor()) |inhibitor| {
                    // The program has the keys. Super+Escape takes them back.
                    if (mods == keys.Mod.logo and sym == c.XKB_KEY_Escape) {
                        c.wlr_keyboard_shortcuts_inhibitor_v1_deactivate(inhibitor);
                        handled = true;
                    }
                    continue;
                }
                if (runBinding(mods, sym)) handled = true;
            } else if (isSuper(sym)) {
                if (server.super_pending) {
                    server.super_pending = false;
                    _ = runBinding(0, c.XKB_KEY_Super_L);
                }
            }
        }
        // The Super key itself is also sent on, so clients see a normal key press (some use it).
        if (count > 0 and isSuper(syms[0])) handled = false;
        if (event.keycode < 768) {
            if (pressed) {
                self.taken.setValue(event.keycode, handled);
            } else if (self.taken.isSet(event.keycode)) {
                self.taken.unset(event.keycode);
                handled = true;
            }
        }
        if (!handled) {
            // The input method (typing Chinese, Japanese, Korean) gets the key first, when it has asked
            // for them; what it does not use comes back through its own virtual keyboard.
            if (!self.virtual and inputmethod.forwardKey(self.keyboard, event.time_msec, event.keycode, event.state)) return;
            c.wlr_seat_set_keyboard(server.seat, self.keyboard);
            c.wlr_seat_keyboard_notify_key(server.seat, event.time_msec, event.keycode, event.state);
        }
    }

    /// Ctrl+Alt+F1..F12. True when the key was one of these and must go no further. With no session
    /// (nested, headless) it is an ordinary key.
    pub fn switchConsole(self: *Keyboard, event: *const c.wlr_keyboard_key_event, keycode: u32) bool {
        // A program's keyboard has whatever keys the program gave it; only a
        // person at the machine changes console.
        if (self.virtual) return false;
        if (event.state != c.WL_KEYBOARD_KEY_STATE_PRESSED) {
            if (self.vt_key != event.keycode) return false;
            self.vt_key = null;
            return true;
        }
        const session = server.session orelse return false;
        // With the modifiers applied: the keymap has XF86Switch_VT_n on the Ctrl+Alt level of F1..F12.
        var syms: [*c]const c.xkb_keysym_t = null;
        const count = c.xkb_state_key_get_syms(self.keyboard.*.xkb_state, keycode, &syms);
        var i: usize = 0;
        while (i < @as(usize, @intCast(@max(count, 0)))) : (i += 1) {
            const vt = keys.consoleOf(syms[i]) orelse continue;
            self.vt_key = event.keycode;
            server.super_pending = false;
            c._wlr_log(c.WLR_INFO, "switching to console %u", vt);
            if (!c.wlr_session_change_vt(session, vt)) c._wlr_log(c.WLR_ERROR, "cannot switch to console %u", vt);
            return true;
        }
        return false;
    }

    pub fn onDestroy(listener: ?*c.wl_listener, _: ?*anyopaque) callconv(.c) void {
        const self: *Keyboard = @fieldParentPtr("destroy", listener.?);
        unlisten(&self.modifiers);
        unlisten(&self.key);
        unlisten(&self.destroy);
        for (server.keyboards.items, 0..) |item, i| {
            if (item == self) {
                _ = server.keyboards.orderedRemove(i);
                break;
            }
        }
        // The seat must keep a keyboard, or the next change of focus is not
        // told to the program, and what is typed next goes to the old one.
        const current = c.wlr_seat_get_keyboard(server.seat);
        if (current == null or current == self.keyboard) {
            var next: ?*c.wlr_keyboard = null;
            for (server.keyboards.items) |k| {
                if (next == null or !k.virtual) next = k.keyboard;
            }
            if (next) |kb| c.wlr_seat_set_keyboard(server.seat, kb);
        }
        gpa.destroy(self);
    }
};

// ---- shortcuts -----------------------------------------------------------------------------------------------

const Binding = struct {
    mods: u8,
    sym: c.xkb_keysym_t,
    action: keys.Action,
};

fn modsOf(raw: u32) u8 {
    var m: u8 = 0;
    if (raw & c.WLR_MODIFIER_SHIFT != 0) m |= keys.Mod.shift;
    if (raw & c.WLR_MODIFIER_CTRL != 0) m |= keys.Mod.ctrl;
    if (raw & c.WLR_MODIFIER_ALT != 0) m |= keys.Mod.alt;
    if (raw & c.WLR_MODIFIER_LOGO != 0) m |= keys.Mod.logo;
    return m;
}

fn keysymNamed(name: []const u8) ?c.xkb_keysym_t {
    const z = gpa.dupeSentinel(u8, name, 0) catch return null;
    defer gpa.free(z);
    var sym = c.xkb_keysym_from_name(z.ptr, c.XKB_KEYSYM_NO_FLAGS);
    if (sym == c.XKB_KEY_NoSymbol) sym = c.xkb_keysym_from_name(z.ptr, c.XKB_KEYSYM_CASE_INSENSITIVE);
    // "W-Q" means the Q key, whose level-0 symbol is the lower-case q (a capital would need Shift, which is S-):
    // bindings are matched against level 0, so a capital letter would never fire.
    if (sym >= 'A' and sym <= 'Z') sym += 'a' - 'A';
    return if (sym == c.XKB_KEY_NoSymbol) null else sym;
}

fn clearBindings() void {
    for (server.bindings.items) |b| {
        switch (b.action) {
            .exec => |cmd| gpa.free(cmd),
            else => {},
        }
    }
    server.bindings.clearRetainingCapacity();
}

fn addBinding(key_text: []const u8, action_text: []const u8) void {
    const pk = keys.parseKey(key_text) orelse return;
    const sym = keysymNamed(pk.name) orelse {
        c._wlr_log(c.WLR_ERROR, "unknown key name in a shortcut: %.*s", @as(c_int, @intCast(pk.name.len)), pk.name.ptr);
        return;
    };
    var action = keys.parseAction(action_text) orelse return;
    // Whatever this key did before is replaced.
    var i: usize = 0;
    while (i < server.bindings.items.len) {
        const b = server.bindings.items[i];
        if (b.mods == pk.mods and b.sym == sym) {
            switch (b.action) {
                .exec => |cmd| gpa.free(cmd),
                else => {},
            }
            _ = server.bindings.orderedRemove(i);
        } else i += 1;
    }
    if (action == .none) return;
    if (action == .exec) action = .{ .exec = gpa.dupe(u8, action.exec) catch return };
    server.bindings.append(gpa, .{ .mods = pk.mods, .sym = sym, .action = action }) catch {};
}

/// The built-in shortcuts, then the user's from compositor.toml on top.
pub fn buildBindings(user: []const keys.Entry) void {
    clearBindings();
    if (kiosk != null) {
        if (app_mode) {
            for (keys.defaults) |d| {
                for ([_][]const u8{ "next-window", "prev-window", "close" }) |wanted| {
                    if (std.mem.eql(u8, d.action, wanted)) addBinding(d.key, d.action);
                }
            }
            // Sound and the other settings, over the program (dkconsole keeps Shift+F1 to F5 for itself).
            addBinding(keys.app_settings_key, "exec dkde-settings --page audio");
            // The user's [keys] too, so that key can be moved or removed.
            for (user) |e| addBinding(e.key, e.action);
        }
        return;
    }
    for (keys.defaults) |d| addBinding(d.key, d.action);
    for (user) |e| addBinding(e.key, e.action);
}

// ---- programs that ask for the shortcut keys --------------------------------------------------

var shortcuts_inhibit: ?*c.wlr_keyboard_shortcuts_inhibit_manager_v1 = null;
var new_inhibitor: c.wl_listener = std.mem.zeroes(c.wl_listener);

fn onNewInhibitor(_: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    const inhibitor: *c.wlr_keyboard_shortcuts_inhibitor_v1 = @ptrCast(@alignCast(data));
    c.wlr_keyboard_shortcuts_inhibitor_v1_activate(inhibitor);
}

/// The inhibitor in force: an active one of the window that has the keyboard.
fn activeInhibitor() ?*c.wlr_keyboard_shortcuts_inhibitor_v1 {
    const manager = shortcuts_inhibit orelse return null;
    const focused = server.seat.*.keyboard_state.focused_surface orelse return null;
    var node = manager.inhibitors.next;
    while (node != &manager.inhibitors) : (node = node.*.next) {
        const inhibitor: *c.wlr_keyboard_shortcuts_inhibitor_v1 = @alignCast(@fieldParentPtr("link", @as(*c.wl_list, @ptrCast(node))));
        if (inhibitor.active and inhibitor.surface == focused) return inhibitor;
    }
    return null;
}

fn runBinding(mods: u8, sym: c.xkb_keysym_t) bool {
    for (server.bindings.items) |b| {
        if (b.mods == mods and b.sym == sym) {
            perform(b.action);
            return true;
        }
    }
    return false;
}

fn isSuper(sym: c.xkb_keysym_t) bool {
    return sym == c.XKB_KEY_Super_L or sym == c.XKB_KEY_Super_R;
}

/// Runs a shell command in the background, without waiting for it.
/// A shortcut's command. Only dkde's own programs may write into our log.
fn execCommand(cmd: []const u8) void {
    if (std.mem.startsWith(u8, cmd, "dkde-")) return runCommand(cmd);
    const line = gpa.dupeSentinel(u8, cmd, 0) catch return;
    defer gpa.free(line);
    detached.runQuiet(line);
}

pub fn runCommand(cmd: []const u8) void {
    const line = gpa.dupeSentinel(u8, cmd, 0) catch return;
    defer gpa.free(line);
    detached.run(line);
}

pub fn perform(action: keys.Action) void {
    // Whatever asks (a gesture, a corner), no action runs on a locked screen.
    if (server.locked) return;
    switch (action) {
        .none => {},
        .quit => c.wl_display_terminate(server.display),
        .close => if (topWindow()) |t| t.sendClose(),
        .next_window => {
            if (server.effects.switcher != .off) {
                switcherStep(1);
                return;
            }
            // The window at the bottom of this workspace comes to the top.
            for (server.toplevels.items) |t| {
                if (!t.minimized and onActiveWorkspace(t) and !t.shelved and groupShows(t)) {
                    focus(t);
                    break;
                }
            }
        },
        .prev_window => {
            if (server.effects.switcher != .off) {
                switcherStep(-1);
                return;
            }
            var seen: usize = 0;
            var i = server.toplevels.items.len;
            while (i > 0) : (i -= 1) {
                const t = server.toplevels.items[i - 1];
                if (t.minimized or !onActiveWorkspace(t) or t.shelved or !groupShows(t)) continue;
                seen += 1;
                if (seen == 2) {
                    focus(t);
                    break;
                }
            }
        },
        .maximize => if (topWindow()) |t| setMaximized(t, !t.maximized),
        .fullscreen => if (topWindow()) |t| setFullscreen(t, !t.fullscreen),
        .float => toggleWindowFloating(),
        .toggle_layout => togglePolicy(),
        .cycle_tile_layout => cycleTileLayout(),
        .focus_dir => |d| focusTiled(d),
        .swap_dir => |d| swapTiledDir(d),
        .swap_master => swapWithMaster(),
        .tile_grow => changeMasterRatio(0.05),
        .tile_shrink => changeMasterRatio(-0.05),
        .workspace => |n| switchWorkspace(n),
        .workspace_prev => switchWorkspace((server.ws.active + server.ws.count - 1) % server.ws.count),
        .workspace_next => switchWorkspace((server.ws.active + 1) % server.ws.count),
        .move_to_workspace => |n| moveWindowToWorkspace(n),
        .move_to_prev => moveWindowToWorkspace((server.ws.active + server.ws.count - 1) % server.ws.count),
        .move_to_next => moveWindowToWorkspace((server.ws.active + 1) % server.ws.count),
        .snap => |region| if (topWindow()) |t| snapTo(t, region),
        .snap_step => |step| if (topWindow()) |t| stepSnap(t, step),
        .put => |pos| if (topWindow()) |t| putWindow(t, pos),
        .sticky => if (topWindow()) |t| toggleSticky(t),
        .rollup => if (topWindow()) |t| toggleRollup(t),
        .above => if (topWindow()) |t| toggleAbove(t),
        .below => if (topWindow()) |t| toggleBelow(t),
        .show_desktop => showDesktop(),
        .zoom_in => zoomBy(1.0 + @as(f32, @floatFromInt(server.effects.zoom_step)) / 100.0),
        .zoom_out => zoomBy(1.0 / (1.0 + @as(f32, @floatFromInt(server.effects.zoom_step)) / 100.0)),
        .zoom_reset => zoomBy(0.01),
        .zoom_window => zoomWindow(),
        .next_filter => nextFilter(),
        .show_pointer => showPointer(),
        .lens => toggleLens(),
        .fire => toggleFire(),
        .paint => togglePaint(),
        .paint_clear => clearPaint(),
        .group => toggleGroup(),
        .next_tab => tabStep(1),
        .prev_tab => tabStep(-1),
        .shelf => if (topWindow()) |t| toggleShelf(t),
        .scale => openOverview(false),
        .expo => openOverview(true),
        .opacity_up => if (topWindow()) |t| changeOpacity(t, 0.1),
        .opacity_down => if (topWindow()) |t| changeOpacity(t, -0.1),
        .exec => |cmd| execCommand(cmd),
    }
}

/// Puts a window in a part of the screen and keeps it out of the tiling.
pub fn snapTo(t: *Toplevel, region: keys.Region) void {
    const from = geometryOf(t);
    defer windowanim.startGlide(t, from);
    if (t.unsnap == null and !t.maximized and (t.floating or server.policy == .floating)) t.unsnap = geometryOf(t);
    if (t.maximized) {
        t.maximized = false;
        t.setMaxFlag(false);
    }
    t.floating = true;
    t.cell = null;
    t.saved = null;
    t.setTiledEdges(0);
    place(t, layout.regionRect(workAreaOf(outputOf(t)), region));
    arrange();
}

/// Super+arrow as in Windows 11 (`layout.snapStep` says what comes next).
fn stepSnap(t: *Toplevel, step: layout.Step) void {
    switch (layout.snapStep(workAreaOf(outputOf(t)), geometryOf(t), t.maximized, step)) {
        .none => {},
        .region => |region| snapTo(t, region),
        .maximize => {
            if (t.unsnap == null and !t.maximized and (t.floating or server.policy == .floating)) t.unsnap = geometryOf(t);
            setMaximized(t, true);
        },
        .restore => {
            if (t.maximized) {
                setMaximized(t, false);
            } else if (t.unsnap) |u| {
                const from = geometryOf(t);
                place(t, u);
                t.unsnap = null;
                arrange();
                windowanim.startGlide(t, from);
            }
        },
    }
}

// ---- start ---------------------------------------------------------------------------------------------------

const version = "0.3.9-rc33";

const help_text =
    "dkde-compositor - DKDE's own Wayland compositor\n\n" ++
    "USAGE:\n" ++
    "    dkde-compositor                     run the desktop session compositor\n" ++
    "    dkde-compositor --kiosk COMMAND     login screen: only COMMAND\n" ++
    "    dkde-compositor --app COMMAND       one program full screen (dkde-run)\n\n" ++
    "MODES:\n" ++
    "    --kiosk COMMAND  Start only COMMAND (a shell command line): no shortcuts,\n" ++
    "                     no X11 programs, no Alt-drag. COMMAND ends the session\n" ++
    "                     with: kill \"$DKDE_SESSION_PID\"\n" ++
    "    --app COMMAND    Start only COMMAND with its windows maximized and X11\n" ++
    "                     programs supported. Only Alt+Tab, Alt+F4, Shift+F8 and\n" ++
    "                     your [keys] work. The last of --kiosk/--app given wins.\n\n" ++
    "GENERAL OPTIONS:\n" ++
    "    -h, --help       Show this help and exit (status 0).\n" ++
    "    -V, --version    Show the version and exit (status 0).\n\n" ++
    "ENVIRONMENT:\n" ++
    "    DKDE_COMPOSITOR_CONFIG=FILE  settings file instead of\n" ++
    "                                 ~/.config/dkde/compositor.toml\n" ++
    "    DKDE_DEBUG=1                 log at debug level\n" ++
    "    DKDE_NO_AUTOSTART=1          start no session programs\n" ++
    "    DKDE_NO_XWAYLAND=1           do not offer Xwayland\n" ++
    "    DKDE_OUTPUT_SIZE=WxH         size of a headless output\n" ++
    "    WLR_BACKENDS, WLR_RENDERER   wlroots: drm, wayland, x11, headless;\n" ++
    "                                 gles2 or pixman (effects need gles2)\n\n" ++
    "SIGNALS:\n" ++
    "    SIGHUP re-reads the settings; SIGTERM or SIGINT end the session.\n\n" ++
    "EXIT STATUS:\n" ++
    "    0 normal end   1 could not start (see the log)   2 bad option\n\n" ++
    "EXAMPLES:\n" ++
    "    Nested in another Wayland session:   dkde-compositor\n" ++
    "    Try another settings file:           DKDE_COMPOSITOR_CONFIG=./c.toml \\\n" ++
    "                                           dkde-compositor\n" ++
    "    Reload settings of a running one:    kill -HUP $DKDE_SESSION_PID\n\n" ++
    "DOCUMENTATION:\n" ++
    "    man dkde-compositor     man compositor.toml\n";

pub fn main(init: std.process.Init.Minimal) !void {
    // The command-line contract every dkde program follows: --help and --version exit 0; an unknown option exits 2.
    var args = init.args.vector[1..];
    while (args.len > 0) {
        const arg = std.mem.span(args[0]);
        args = args[1..];
        if ((std.mem.eql(u8, arg, "--kiosk") or std.mem.eql(u8, arg, "--app")) and args.len > 0) {
            app_mode = std.mem.eql(u8, arg, "--app");
            kiosk = std.mem.span(args[0]);
            args = args[1..];
            continue;
        }
        if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            _ = std.c.write(1, help_text.ptr, help_text.len);
            return;
        }
        if (std.mem.eql(u8, arg, "-V") or std.mem.eql(u8, arg, "--version")) {
            const text = "dkde-compositor " ++ version ++ "\n";
            _ = std.c.write(1, text.ptr, text.len);
            return;
        }
        if (arg.len > 0 and arg[0] == '-') {
            const text = "dkde-compositor: unknown option\nTry 'dkde-compositor --help'.\n";
            _ = std.c.write(2, text.ptr, text.len);
            std.process.exit(2);
        }
    }
    loadEnvironmentFile();
    // Settings > For developers: the log level (wlroots has error, info and debug) and a log file.
    const dev = developer.read_file();
    // Under dkde-run, what the program prints belongs to the terminal it was started from.
    if (!app_mode) developer.redirectStderr(dev, "dkde-compositor");
    c.wlr_log_init(if (dev.debug()) c.WLR_DEBUG else if (dev.level == .err or dev.level == .warn) c.WLR_ERROR else c.WLR_INFO, null);
    c._wlr_log(c.WLR_INFO, "dkde-compositor %s starting (log level %s)", version.ptr, @tagName(dev.level).ptr);

    const display = c.wl_display_create() orelse return error.NoDisplay;
    var session: ?*c.wlr_session = null;
    const backend = c.wlr_backend_autocreate(c.wl_display_get_event_loop(display), @ptrCast(&session)) orelse return error.NoBackend;
    const renderer = c.wlr_renderer_autocreate(backend) orelse return error.NoRenderer;
    _ = c.wlr_renderer_init_wl_display(renderer, display);
    const allocator = c.wlr_allocator_autocreate(backend, renderer) orelse return error.NoAllocator;

    // Sandboxes mark their programs' connections with this, and the filter
    // then keeps from them what reaches past the sandbox.
    const security_context = c.wlr_security_context_manager_v1_create(display) orelse return error.NoProtocol;
    c.wl_display_set_global_filter(display, offerGlobal, security_context);

    // The protocols every client expects.
    const compositor = c.wlr_compositor_create(display, 5, renderer) orelse return error.NoProtocol;
    _ = c.wlr_subcompositor_create(display);
    _ = c.wlr_data_device_manager_create(display);
    _ = c.wlr_screencopy_manager_v1_create(display);
    // The newer way to capture the screen, which recorders and screen sharing are moving to.
    _ = c.wlr_ext_image_copy_capture_manager_v1_create(display, 1);
    _ = c.wlr_ext_output_image_capture_source_manager_v1_create(display, 1);
    // Virtual machines and remote desktops ask for the keys that are otherwise ours.
    shortcuts_inhibit = c.wlr_keyboard_shortcuts_inhibit_v1_create(display) orelse return error.NoProtocol;
    tablet_manager = c.wlr_tablet_v2_create(display) orelse return error.NoProtocol;

    const output_layout = c.wlr_output_layout_create(display) orelse return error.NoLayout;
    _ = c.wlr_xdg_output_manager_v1_create(display, output_layout);
    const scene = c.wlr_scene_create() orelse return error.NoScene;
    const scene_layout = c.wlr_scene_attach_output_layout(scene, output_layout) orelse return error.NoScene;
    const xdg_shell = c.wlr_xdg_shell_create(display, 3) orelse return error.NoXdgShell;
    const layer_shell = c.wlr_layer_shell_v1_create(display, 4) orelse return error.NoLayerShell;
    const foreign = c.wlr_foreign_toplevel_manager_v1_create(display) orelse return error.NoForeignToplevel;
    var trees: [5]*c.wlr_scene_tree = undefined;
    for (&trees) |*t| t.* = c.wlr_scene_tree_create(&scene.*.tree) orelse return error.NoScene;
    const fs_tree = c.wlr_scene_tree_create(&scene.*.tree) orelse return error.NoScene;
    c.wlr_scene_node_place_below(&fs_tree.*.node, &trees[4].*.node);
    const menu_tree = c.wlr_scene_tree_create(&scene.*.tree) orelse return error.NoScene;
    c.wlr_scene_node_place_below(&menu_tree.*.node, &trees[4].*.node);
    const decoration_manager = c.wlr_xdg_decoration_manager_v1_create(display) orelse return error.NoProtocol;
    const virtual_keyboard = c.wlr_virtual_keyboard_manager_v1_create(display) orelse return error.NoProtocol;
    const virtual_pointer = c.wlr_virtual_pointer_manager_v1_create(display) orelse return error.NoProtocol;
    _ = c.wlr_primary_selection_v1_device_manager_create(display);
    _ = c.wlr_viewporter_create(display);
    relative_pointer.* = c.wlr_relative_pointer_manager_v1_create(display);
    pointer_constraints.* = c.wlr_pointer_constraints_v1_create(display);
    if (pointer_constraints.*) |pc| listen(&pc.*.events.new_constraint, &new_constraint_listener.*, onNewConstraint);
    if (c.wlr_xdg_activation_v1_create(display)) |activation| listen(&activation.*.events.request_activate, &activation_listener.*, onActivationRequest);
    _ = c.wlr_fractional_scale_manager_v1_create(display, 1);
    const shape_manager = c.wlr_cursor_shape_manager_v1_create(display, 1) orelse return error.NoProtocol;
    const idle = c.wlr_idle_notifier_v1_create(display) orelse return error.NoProtocol;
    const output_manager = c.wlr_output_manager_v1_create(display) orelse return error.NoProtocol;
    const output_power = c.wlr_output_power_manager_v1_create(display) orelse return error.NoProtocol;
    const session_lock = c.wlr_session_lock_manager_v1_create(display) orelse return error.NoProtocol;
    const cursor = c.wlr_cursor_create() orelse return error.NoCursor;
    c.wlr_cursor_attach_output_layout(cursor, output_layout);
    const cursor_mgr = c.wlr_xcursor_manager_create(null, 24) orelse return error.NoCursor;
    const seat = c.wlr_seat_create(display, "seat0") orelse return error.NoSeat;

    server = .{
        .display = display,
        .backend = backend,
        .session = session,
        .renderer = renderer,
        .allocator = allocator,
        .scene = scene,
        .scene_layout = scene_layout,
        .output_layout = output_layout,
        .xdg_shell = xdg_shell,
        .layer_shell = layer_shell,
        .foreign = foreign,
        .trees = trees,
        .fs_tree = fs_tree,
        .menu_tree = menu_tree,
        .idle = idle,
        .output_manager = output_manager,
        .session_lock = session_lock,
        .cursor = cursor,
        .cursor_mgr = cursor_mgr,
        .seat = seat,
    };

    extras.init(display, scene, seat, idle, cursor);
    extras.visible = surfaceSeen;
    extras.activity = noteActivity;
    inputmethod.init(display, seat, output_layout, trees[4]);
    workspaces.init(display, &server.ws);
    server.gfx = gfx.Gfx.create(gpa, renderer);
    if (server.gfx == null) c._wlr_log(c.WLR_INFO, "effects: not using the GLES renderer; zoom and colour filters are off");
    loadConfig();
    _ = c.wl_event_loop_add_signal(c.wl_display_get_event_loop(display), c.SIGHUP, onReload, null);
    log_timer = c.wl_event_loop_add_timer(c.wl_display_get_event_loop(display), logTick, null);
    if (log_timer) |timer| _ = c.wl_event_source_timer_update(timer, log_check_ms);
    _ = c.wl_event_loop_add_signal(c.wl_display_get_event_loop(display), c.SIGTERM, onTerminate, display);
    _ = c.wl_event_loop_add_signal(c.wl_display_get_event_loop(display), c.SIGINT, onTerminate, display);
    watchConfigFile(display);
    listen(&output_layout.*.events.change, &server.layout_change, onLayoutChange);
    listen(&backend.*.events.new_output, &server.new_output, onNewOutput);
    listen(&backend.*.events.destroy, &backend_destroy, onBackendDestroy);
    if (session) |s| listen(&s.events.destroy, &server.session_destroy, onSessionDestroy);
    listen(&xdg_shell.*.events.new_toplevel, &server.new_xdg_toplevel, onNewToplevel);
    listen(&xdg_shell.*.events.new_popup, &server.new_xdg_popup, onNewPopup);
    listen(&layer_shell.*.events.new_surface, &server.new_layer_surface, onNewLayerSurface);
    listen(&cursor.*.events.motion, &server.cursor_motion, onCursorMotion);
    listen(&cursor.*.events.motion_absolute, &server.cursor_motion_absolute, onCursorMotionAbsolute);
    listen(&cursor.*.events.button, &server.cursor_button, onCursorButton);
    listen(&cursor.*.events.tablet_tool_axis, &pen_axis, onPenAxis);
    listen(&cursor.*.events.tablet_tool_proximity, &pen_proximity, onPenProximity);
    listen(&cursor.*.events.tablet_tool_tip, &pen_tip, onPenTip);
    listen(&cursor.*.events.tablet_tool_button, &pen_button, onPenButton);
    listen(&cursor.*.events.touch_down, &touch_down_l, onTouchDown);
    listen(&cursor.*.events.touch_motion, &touch_motion_l, onTouchMotion);
    listen(&cursor.*.events.touch_up, &touch_up_l, onTouchUp);
    listen(&cursor.*.events.touch_cancel, &touch_cancel_l, onTouchCancel);
    listen(&cursor.*.events.touch_frame, &touch_frame_l, onTouchFrame);
    listen(&cursor.*.events.axis, &server.cursor_axis, onCursorAxis);
    listen(&cursor.*.events.frame, &server.cursor_frame, onCursorFrame);
    listen(&backend.*.events.new_input, &server.new_input, onNewInput);
    listen(&session_lock.*.events.new_lock, &server.new_lock, onNewLock);
    listen(&output_manager.*.events.apply, &server.output_apply, onOutputApply);
    listen(&output_manager.*.events.@"test", &server.output_test, onOutputTest);
    listen(&output_power.*.events.set_mode, &server.output_power, onOutputPower);
    listen(&decoration_manager.*.events.new_toplevel_decoration, &server.new_decoration, onNewDecoration);
    listen(&virtual_keyboard.*.events.new_virtual_keyboard, &server.new_virtual_keyboard, onNewVirtualKeyboard);
    listen(&shortcuts_inhibit.?.events.new_inhibitor, &new_inhibitor, onNewInhibitor);
    listen(&virtual_pointer.*.events.new_virtual_pointer, &server.new_virtual_pointer, onNewVirtualPointer);
    listen(&shape_manager.*.events.request_set_shape, &server.request_set_shape, onRequestSetShape);
    listen(&seat.*.events.request_set_primary_selection, &server.request_set_primary, onRequestSetPrimary);
    listen(&seat.*.events.request_set_cursor, &server.request_cursor, onRequestCursor);
    listen(&seat.*.pointer_state.events.focus_change, &server.pointer_focus_change, onPointerFocusChange);
    listen(&seat.*.events.request_set_selection, &server.request_set_selection, onRequestSetSelection);
    listen(&seat.*.events.request_start_drag, &server.request_start_drag, onRequestStartDrag);
    listen(&seat.*.events.start_drag, &server.start_drag, onStartDrag);

    // X11 programs: Xwayland starts when the first one connects.
    var xwayland: ?*c.wlr_xwayland = null;
    if ((kiosk == null or app_mode) and std.c.getenv("DKDE_NO_XWAYLAND") == null) {
        xwayland = c.wlr_xwayland_create(display, compositor, true);
        if (xwayland) |xw| {
            listen(&xw.events.new_surface, &server.new_x_surface, onNewXSurface);
            server.xwayland = xw;
            listen(&xw.events.ready, &server.x_ready, onXwaylandReady);
            c.wlr_xwayland_set_seat(xw, seat);
            _ = c.setenv("DISPLAY", xw.display_name, 1);
        }
    }

    const socket = c.wl_display_add_socket_auto(display) orelse return error.NoSocket;
    if (!c.wlr_backend_start(backend)) return error.BackendStart;
    _ = c.setenv("WAYLAND_DISPLAY", socket, 1);
    c._wlr_log(c.WLR_INFO, "dkde-compositor running on WAYLAND_DISPLAY=%s", socket);
    // Programs started by the session (Settings, the panel) learn who runs it, to find its config and to end it.
    if (test_ipc) startTestSocket(display, socket);
    defer if (test_ipc) testipc.stop();
    _ = c.setenv("DKDE_SESSION_COMPOSITOR", "dkde-compositor", 1);
    var pid_buf: [24]u8 = undefined;
    if (std.fmt.bufPrintSentinel(&pid_buf, "{d}", .{c.getpid()}, 0)) |pid| _ = c.setenv("DKDE_SESSION_PID", pid.ptr, 1) else |_| {}
    runAutostart();

    c.wl_display_run(display);

    workspaces.deinit();
    if (xwayland) |xw| {
        unlisten(&server.new_x_surface);
        unlisten(&server.x_ready);
        c.wlr_xwayland_destroy(xw);
    }
    // Detach the listeners first: wlroots asserts that none are left when it frees an object.
    // wlroots asserts at display destruction that nobody listens on these any more.
    unlisten(&new_constraint_listener.*);
    unlisten(&activation_listener.*);
    unlisten(&server.new_output);
    unlisten(&server.session_destroy);
    unlisten(&server.layout_change);
    unlisten(&server.new_xdg_toplevel);
    unlisten(&server.new_xdg_popup);
    unlisten(&server.new_layer_surface);
    unlisten(&server.cursor_motion);
    unlisten(&server.cursor_motion_absolute);
    unlisten(&server.cursor_button);
    unlisten(&server.cursor_axis);
    unlisten(&server.cursor_frame);
    unlisten(&touch_down_l);
    unlisten(&touch_motion_l);
    unlisten(&touch_up_l);
    unlisten(&touch_cancel_l);
    unlisten(&touch_frame_l);
    unlisten(&pen_axis);
    unlisten(&pen_proximity);
    unlisten(&pen_tip);
    unlisten(&pen_button);
    if (shortcuts_inhibit != null) unlisten(&new_inhibitor);
    unlisten(&server.new_input);
    unlisten(&server.new_lock);
    unlisten(&server.output_apply);
    unlisten(&server.output_test);
    unlisten(&server.output_power);
    unlisten(&server.new_decoration);
    unlisten(&server.new_virtual_keyboard);
    unlisten(&server.new_virtual_pointer);
    unlisten(&server.request_set_shape);
    unlisten(&server.request_set_primary);
    unlisten(&server.request_cursor);
    unlisten(&server.pointer_focus_change);
    unlisten(&server.request_set_selection);
    unlisten(&server.request_start_drag);
    unlisten(&server.start_drag);
    extras.finish();
    inputmethod.finish();
    // Shut down in the order wlroots wants: clients, then the backend (each output's destroy handler still
    // looks its scene output up, so the scene must outlive it), then the scene, then the rest.
    c.wl_display_destroy_clients(display);
    if (!backend_gone) {
        unlisten(&backend_destroy);
        c.wlr_backend_destroy(backend);
        backend_gone = true;
    }
    c.wlr_scene_node_destroy(&scene.*.tree.node);
    // Settings may have replaced the one made at the start.
    c.wlr_xcursor_manager_destroy(server.cursor_mgr);
    c.wlr_cursor_destroy(cursor);
    c.wlr_allocator_destroy(allocator);
    c.wlr_renderer_destroy(renderer);
    c.wl_display_destroy(display);
}
