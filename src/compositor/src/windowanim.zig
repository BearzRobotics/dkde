// SPDX-License-Identifier: GPL-2.0-or-later
//! Window animations.

const main = @import("main.zig");
const Toplevel = main.Toplevel;
const anim = main.anim;
const c = main.c;
const config = main.config;
const cube_mod = main.cube_mod;
const destroyOverview = main.destroyOverview;
const effectiveOpacity = main.effectiveOpacity;
const face_filter = &main.face_filter;
const fire_mod = main.fire_mod;
const geometryOf = main.geometryOf;
const gfx = main.gfx;
const gpa = main.gpa;
const groupShows = main.groupShows;
const isFocused = main.isFocused;
const layout = main.layout;
const onActiveWorkspace = main.onActiveWorkspace;
const screenArea = main.screenArea;
const server = &main.server;
const setFaceFilter = main.setFaceFilter;
const shelfXf = main.shelfXf;
const showIfVisible = main.showIfVisible;
const shownHeight = main.shownHeight;
const snow_mod = main.snow_mod;
const sparks_mod = main.sparks_mod;
const std = main.std;
const switchStyle = main.switchStyle;
const topWindow = main.topWindow;
const wobble_mod = main.wobble_mod;

// ---- animations ------------------------------------------------------------------------------------------------

pub fn nowMs(ts: *const std.c.timespec) u32 {
    const ms: i64 = @as(i64, ts.sec) * 1000 + @divTrunc(@as(i64, ts.nsec), 1_000_000);
    return @truncate(@as(u64, @bitCast(ms)));
}

pub fn currentMs() u32 {
    var now: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.MONOTONIC, &now);
    return nowMs(&now);
}

/// The transform of a window tree while it is animated (the lookup `render` calls for each tree).
pub fn xfOf(node: *c.wlr_scene_node) ?anim.Xf {
    if (node.parent != server.trees[2] and node.parent != server.fs_tree and node.parent != server.menu_tree) return null;
    const t: *Toplevel = @ptrCast(@alignCast(node.data orelse return null));
    if (face_filter.*) |f| {
        // One face of the cube: this workspace's windows (and sticky ones), drawn plainly, and nothing else.
        if (t.minimized or t.shelved or !groupShows(t) or !(t.sticky or t.workspace == f)) return .{ .hidden = true };
        return .{ .force = true };
    }
    var result: ?anim.Xf = null;
    if (server.overview) |ov| result = ov.xfFor(t);
    if (result == null and t.shelved) result = shelfXf(t);
    if (result == null) {
        if (t.anim) |a| {
            const g = geometryOf(t);
            const screen = screenArea();
            result = anim.atStyled(a, currentMs(), @floatFromInt(g.x), @floatFromInt(g.y), @floatFromInt(g.w), @floatFromInt(g.h), @floatFromInt(screen.y + screen.h), &t.deform);
        }
    }
    if (t.wobble) |w| {
        var xf = result orelse anim.Xf{};
        xf.warp = &w.warp;
        result = xf;
    }
    // Translucent windows (their own opacity, or dimmed for not having the focus) lie on a blurred background.
    if (server.effects.blur and server.gfx != null and effectiveOpacity(t) < 1.0) {
        var xf = result orelse anim.Xf{};
        xf.blur = true;
        var g = geometryOf(t);
        g.h = shownHeight(t, g.h);
        xf.blur_rect = rectF(g);
        result = xf;
    }
    if (looksOn()) {
        var xf = result orelse anim.Xf{};
        xf.look = lookOf(t);
        result = xf;
    }
    if (dimOf(t)) |amount| {
        var xf = result orelse anim.Xf{};
        xf.dim = amount;
        result = xf;
    }
    return result;
}

/// How much darker the window is drawn because a dialog that belongs to it has the focus, or null.
pub fn dimOf(t: *const Toplevel) ?f32 {
    if (server.effects.dim_parent == 0 or server.gfx == null) return null;
    const me = t.xdg orelse return null;
    const top = topWindow() orelse return null;
    // The dialog's parent, its parent's parent and so on.
    var p = (top.xdg orelse return null).*.parent;
    var depth: usize = 0;
    while (p != null and depth < 8) : (depth += 1) {
        if (p.? == me) return @as(f32, @floatFromInt(server.effects.dim_parent)) / 100.0;
        p = p.?.*.parent;
    }
    return null;
}

/// Whether the dialog the user is in dims the window it belongs to, so the composer has to draw the frame.
pub fn dimNeeded() bool {
    if (server.effects.dim_parent == 0 or server.gfx == null) return false;
    const top = topWindow() orelse return false;
    const x = top.xdg orelse return false;
    return x.*.parent != null;
}

/// Whether any window is dressed by the composer: a shadow, rounded corners or a glow.
pub fn looksOn() bool {
    if (server.gfx == null) return false;
    const e = server.effects;
    return e.shadow_size > 0 or e.corner_radius > 0 or e.focus_glow;
}

/// How the composer dresses this window; windows that fill the screen are left square and shadowless.
pub fn lookOf(t: *Toplevel) anim.Look {
    const g = geometryOf(t);
    var look: anim.Look = .{ .x = @floatFromInt(g.x), .y = @floatFromInt(g.y), .w = @floatFromInt(g.w), .h = @floatFromInt(shownHeight(t, g.h)) };
    if (t.fullscreen) return look;
    const e = server.effects;
    if (!t.maximized) look.radius = @floatFromInt(e.corner_radius);
    look.shadow_size = @floatFromInt(e.shadow_size);
    look.shadow_alpha = @as(f32, @floatFromInt(e.shadow_strength)) / 100.0;
    look.shadow_dy = look.shadow_size * 0.25;
    if (e.focus_glow and isFocused(t)) {
        look.glow = .{ e.glow_color[0], e.glow_color[1], e.glow_color[2], 0.8 };
        look.glow_size = 14;
    }
    return look;
}

/// The cube for this frame while it turns; null when it is done or not in use.
pub fn currentCube(now: u32) ?gfx.Cube {
    const turn = server.cube orelse return null;
    const ms = anim.switchMs(server.effects.animation_ms, server.effects.switch_speed);
    const f = anim.fraction(.{ .kind = .open, .start_ms = turn.start_ms, .duration_ms = ms }, now);
    if (f >= 1 or server.gfx == null or server.overview != null) {
        server.cube = null;
        return null;
    }
    const flat: ?cube_mod.Switch = switch (switchStyle()) {
        .none, .cube => null,
        inline else => |named| @field(cube_mod.Switch, @tagName(named)),
    };
    // Switching the setting off during a change lets that change finish as the cube.
    return .{
        .pos = cube_mod.position(turn.from, turn.to, server.ws.count, anim.easeOut(f)),
        .tilt = if (flat == null) 0.28 * @sin(std.math.pi * f) else 0,
        .count = server.ws.count,
        .filter = setFaceFilter,
        .style = flat,
        .from = turn.from,
        .to = turn.to,
        .forward = turn.to > turn.from,
        .progress = anim.easeOut(f),
    };
}

/// What falls over the desktop: `weather`, or snow when only the old `snow` key is set.
pub fn weatherKind() ?snow_mod.Kind {
    return switch (server.effects.weather) {
        .none => if (server.effects.snow) snow_mod.Kind.snow else null,
        inline else => |named| @field(snow_mod.Kind, @tagName(named)),
    };
}

/// Snow, the pointer finder, flames and the paint strokes, as the sprites to draw this frame.
pub fn currentSprites(now: u32, output: *c.wlr_output) []const gfx.Sprite {
    server.sprite_list.clearRetainingCapacity();
    const list = &server.sprite_list;
    var box: c.wlr_box = std.mem.zeroes(c.wlr_box);
    c.wlr_output_layout_get_box(server.output_layout, output, &box);
    const w: f32 = @floatFromInt(@max(box.width, 1));
    const h: f32 = @floatFromInt(@max(box.height, 1));
    if (server.gfx == null) return list.items;
    if (weatherKind()) |kind| {
        const count = @max(1, snow_mod.baseCount(kind) * server.effects.weather_amount / 100);
        const speed: f32 = @as(f32, @floatFromInt(server.effects.weather_speed)) / 100.0;
        // Another kind, amount or speed starts the weather again.
        if (server.snow == null or server.snow.?.kind != kind or server.snow.?.count != @min(count, snow_mod.max_flakes) or server.snow.?.speed != speed)
            server.snow = snow_mod.Snow.initKind(kind, w, h, count, speed, @as(u64, now) | 1);
        const dt: f32 = @as(f32, @floatFromInt(@min(now -% server.snow_ms, 100))) / 1000.0;
        server.snow_ms = now;
        server.snow.?.step(dt, w, h);
        var dots: [snow_mod.max_dots]snow_mod.Dot = undefined;
        const n = server.snow.?.dots(&dots);
        for (dots[0..n]) |d| {
            list.append(gpa, .{ .x = d.x + @as(f32, @floatFromInt(box.x)), .y = d.y + @as(f32, @floatFromInt(box.y)), .radius = d.radius, .alpha = d.alpha, .kind = if (d.ring) .ring else if (d.glow) .glow else .dot, .tint = d.tint }) catch break;
        }
    } else server.snow = null;
    if (server.finder_ms != 0) {
        const f = anim.fraction(.{ .kind = .open, .start_ms = server.finder_ms, .duration_ms = 900 }, now);
        if (f >= 1) {
            server.finder_ms = 0;
        } else {
            const e = anim.easeOut(f);
            list.append(gpa, .{ .x = @floatCast(server.cursor.*.x), .y = @floatCast(server.cursor.*.y), .radius = 30 + 160 * e, .alpha = 1 - f, .kind = .ring }) catch {};
        }
    }
    if (server.effects.fire and (server.fire_on or (server.fire != null and server.fire.?.count > 0))) {
        if (server.fire == null) server.fire = fire_mod.Fire.init(@as(u64, now) | 1);
        const dt: f32 = @as(f32, @floatFromInt(@min(now -% server.fire_ms, 100))) / 1000.0;
        server.fire_ms = now;
        server.fire.?.step(dt, server.fire_on, @floatCast(server.cursor.*.x), @floatCast(server.cursor.*.y));
        for (server.fire.?.particles[0..server.fire.?.count]) |p| {
            const pr = fire_mod.Fire.progress(p);
            list.append(gpa, .{ .x = p.x, .y = p.y, .radius = p.size * (1 - 0.65 * pr), .alpha = 1 - pr, .kind = .flame }) catch break;
        }
    } else if (!server.effects.fire) {
        server.fire = null;
        server.fire_on = false;
    }
    if (server.sparks) |*sp| {
        if (now != server.sparks_ms) {
            sp.step(@as(f32, @floatFromInt(@min(now -% server.sparks_ms, 100))) / 1000.0);
            server.sparks_ms = now;
        }
        for (sp.items[0..sp.count]) |spark| {
            const pr = sparks_mod.Sparks.progress(spark);
            list.append(gpa, .{ .x = spark.x, .y = spark.y, .radius = spark.size * (1 - 0.5 * pr), .alpha = (1 - pr) * 0.9, .kind = if (spark.glow) .glow else .dot, .tint = spark.tint }) catch break;
        }
    }
    if (server.gesture_on) {
        for (server.gesture_pts.items) |pt| {
            list.append(gpa, .{ .x = pt[0], .y = pt[1], .radius = 4, .alpha = 0.9, .tint = .{ 0.3, 0.65, 1.0 } }) catch break;
        }
    }
    if (server.effects.paint) {
        for (server.paint_pts.items) |pt| {
            list.append(gpa, .{ .x = pt[0], .y = pt[1], .radius = 4.5, .alpha = 0.95, .tint = .{ 1.0, 0.18, 0.1 } }) catch break;
        }
    }
    return list.items;
}

/// A window that closes leaves its last picture to fade (the animations setting).
pub fn startGhost(t: *Toplevel) void {
    const buf = t.snap orelse return;
    // A close that bends the window (genie, tv, ...) is a ghost of its own kind.
    const bend: ?anim.Style = switch (server.effects.close_effect) {
        .slide => anim.Style.slide,
        .tv => .tv,
        .genie => .genie,
        .dream => .dream,
        .spin => .spin,
        .flip => .flip,
        .fall => .fall,
        .accordion => .accordion,
        else => null,
    };
    if (!server.effects.animations or server.gfx == null or t.minimized or !onActiveWorkspace(t) or t.snap_rect[2] <= 0) {
        t.releaseSnap();
        return;
    }
    const now = currentMs();
    // `random` takes one of the three each time.
    const style: gfx.Ghost.Style = switch (server.effects.close_effect) {
        .fade => .fade,
        .burn => .burn,
        .shatter => .shatter,
        .random => switch (((now *% 2654435761) >> 7) % 3) {
            0 => .fade,
            1 => .burn,
            else => .shatter,
        },
        else => .bent,
    };
    // The ghost takes over the lock.
    server.ghosts.append(gpa, .{ .buf = buf, .x = t.snap_rect[0], .y = t.snap_rect[1], .w = t.snap_rect[2], .h = t.snap_rect[3], .start_ms = now, .style = style, .look = bend orelse .fade, .seed = now | 1 }) catch {
        t.releaseSnap();
        return;
    };
    t.snap = null;
    wakeOutputs();
}

/// The fading windows for this frame; the ones that have faded are let go.
pub fn currentGhosts(now: u32) []const gfx.Ghost {
    server.ghost_out.clearRetainingCapacity();
    var i: usize = 0;
    while (i < server.ghosts.items.len) {
        const gh = server.ghosts.items[i];
        const duration: u32 = switch (gh.style) {
            .fade => server.effects.animation_ms,
            .burn => @max(900, server.effects.animation_ms * 4),
            .shatter => @max(800, server.effects.animation_ms * 4),
            .bent => @max(250, server.effects.animation_ms),
        };
        const f = anim.fraction(.{ .kind = .open, .start_ms = gh.start_ms, .duration_ms = duration }, now);
        if (f >= 1 or server.gfx == null) {
            c.wlr_buffer_unlock(&gh.buf.*.base);
            _ = server.ghosts.orderedRemove(i);
            continue;
        }
        if (gh.buf.*.texture) |tex| {
            const e = anim.easeOut(f);
            var ghost: gfx.Ghost = .{ .texture = tex, .x = gh.x, .y = gh.y, .w = gh.w, .h = gh.h, .scale = if (gh.style == .fade) 1 - 0.1 * e else 1, .alpha = if (gh.style == .fade) 1 - e else 1, .style = gh.style, .t = f, .seed = gh.seed };
            if (gh.style == .bent) {
                // A genie runs to the bottom middle of the screen, where the taskbar usually is.
                const screen = screenArea();
                ghost.deform = .{ .style = gh.look, .a = e, .x = gh.x, .y = gh.y, .w = gh.w, .h = gh.h, .tx = @floatFromInt(screen.x + @divTrunc(screen.w, 2)), .ty = @floatFromInt(screen.y + screen.h), .screen_h = @floatFromInt(screen.y + screen.h) };
                ghost.alpha = ghost.deform.alpha();
                if (gh.look == .slide) ghost.slide = e * gh.h * 0.6;
            }
            server.ghost_out.append(gpa, ghost) catch {};
        }
        i += 1;
    }
    return server.ghost_out.items;
}

pub fn addRipple(now: u32) void {
    var slot: usize = 0;
    var oldest: u32 = 0;
    for (server.ripples, 0..) |r, i| {
        if (!r.live) {
            slot = i;
            oldest = std.math.maxInt(u32);
            break;
        }
        const age = now -% r.start_ms;
        if (age >= oldest) {
            oldest = age;
            slot = i;
        }
    }
    server.ripples[slot] = .{ .x = @floatCast(server.cursor.*.x), .y = @floatCast(server.cursor.*.y), .start_ms = now, .live = true };
}

pub fn ripplesLive() bool {
    for (server.ripples) |r| {
        if (r.live) return true;
    }
    return false;
}

pub fn toggleLens() void {
    if (server.gfx == null or !server.effects.lens) return;
    server.lens_on = !server.lens_on;
    wakeOutputs();
}

pub fn toggleFire() void {
    if (server.gfx == null or !server.effects.fire) return;
    server.fire_on = !server.fire_on;
    server.fire_ms = currentMs();
    wakeOutputs();
}

pub fn togglePaint() void {
    if (server.gfx == null or !server.effects.paint) return;
    server.paint_on = !server.paint_on;
    server.paint_down = false;
    if (server.paint_on) c.wlr_seat_pointer_clear_focus(server.seat);
    wakeOutputs();
}

pub fn clearPaint() void {
    server.paint_pts.clearRetainingCapacity();
    wakeOutputs();
}

/// Adds a point to the stroke being drawn, filling in the gap since the last one.
pub fn paintPoint() void {
    const x: f32 = @floatCast(server.cursor.*.x);
    const y: f32 = @floatCast(server.cursor.*.y);
    if (server.paint_pts.items.len > 20000) return;
    if (server.paint_pts.items.len > 0 and server.paint_down) {
        const last = server.paint_pts.items[server.paint_pts.items.len - 1];
        const dx = x - last[0];
        const dy = y - last[1];
        const dist = @sqrt(dx * dx + dy * dy);
        if (dist < 1.5) return;
        var k: f32 = 3;
        while (k < dist) : (k += 3) {
            server.paint_pts.append(gpa, .{ last[0] + dx * k / dist, last[1] + dy * k / dist }) catch return;
        }
    }
    server.paint_pts.append(gpa, .{ x, y }) catch {};
}

pub fn showPointer() void {
    if (server.gfx == null) return;
    server.finder_ms = currentMs();
    wakeOutputs();
}

/// With blur on, a frame that has a translucent window on it is composed by the GLES composer.
pub fn blurNeeded() bool {
    if (!server.effects.blur or server.gfx == null) return false;
    if (server.opened == 0) return false;
    for (server.toplevels.items) |t| {
        if (t.minimized or !onActiveWorkspace(t)) continue;
        if (effectiveOpacity(t) < 1.0) return true;
    }
    return false;
}

pub fn anyWobble() bool {
    for (server.toplevels.items) |t| {
        if (t.wobble != null) return true;
    }
    return false;
}

pub fn freeWobble(t: *Toplevel) void {
    if (t.wobble) |w| gpa.destroy(w);
    t.wobble = null;
}

pub fn rectF(r: layout.Rect) [4]f32 {
    return .{ @floatFromInt(r.x), @floatFromInt(r.y), @floatFromInt(r.w), @floatFromInt(r.h) };
}

/// Wobbly windows: follows each window's real rectangle with its spring mesh. A window that jumps (a snap,
/// maximize, a tiling change) starts a wobble from where it was; a drag holds the mesh at the pointer.
pub fn tickWobbles(now: u32) void {
    const dt: f32 = @as(f32, @floatFromInt(@min(now -% server.wobble_ms, 100))) / 1000.0;
    server.wobble_ms = now;
    const on = server.effects.wobbly and server.gfx != null;
    for (server.toplevels.items) |t| {
        if (!on) {
            freeWobble(t);
            continue;
        }
        const g = geometryOf(t);
        if (t.wobble) |w| {
            const r = rectF(g);
            w.setRest(r[0], r[1], r[2], r[3]);
            w.step(dt);
            if (w.settled()) freeWobble(t);
        } else if (t.last_geom) |old| {
            const moved = @abs(old.x - g.x) > 8 or @abs(old.y - g.y) > 8 or @abs(old.w - g.w) > 8 or @abs(old.h - g.h) > 8;
            if (moved and !t.minimized and server.overview == null and t.anim == null and g.w > 0 and g.h > 0) {
                const w = gpa.create(wobble_mod.Wobble) catch continue;
                const o = rectF(old);
                w.* = wobble_mod.Wobble.init(o[0], o[1], o[2], o[3]);
                w.params = wobble_mod.paramsFor(server.effects.wobble_stiffness, server.effects.wobble_friction);
                const r = rectF(g);
                w.setRest(r[0], r[1], r[2], r[3]);
                w.step(dt);
                t.wobble = w;
            }
        }
        t.last_geom = g;
    }
}

pub fn wakeOutputs() void {
    for (server.outputs.items) |o| c.wlr_output_schedule_frame(o.output);
}

/// Whether any screen can show what the effects draw: the composer draws upright screens only.
pub fn composable() bool {
    for (server.outputs.items) |o| {
        if (o.output.enabled and o.output.transform == c.WL_OUTPUT_TRANSFORM_NORMAL) return true;
    }
    return false;
}

pub fn startAnimation(t: *Toplevel, kind: anim.Kind) void {
    if (!server.effects.animations or !composable()) return;
    var a: anim.Anim = .{ .kind = kind, .start_ms = currentMs(), .duration_ms = server.effects.animation_ms };
    // The styles that bend a window need the GLES composer; without it every style is a fade.
    const choice = if (kind == .minimize) server.effects.minimize_style else server.effects.open_style;
    a.style = config.styleOf(choice, a.start_ms);
    if (server.gfx == null and a.style != .zoom) a.style = .fade;
    if (kind == .minimize) {
        // Shrink toward the bottom middle of the screen, where the taskbar usually is.
        const screen = screenArea();
        const size = t.contentSize();
        a.to_x = @as(f32, @floatFromInt(screen.x + @divTrunc(screen.w, 2))) - @as(f32, @floatFromInt(t.tree.*.node.x + @divTrunc(size.w, 2)));
        a.to_y = @as(f32, @floatFromInt(screen.y + screen.h)) - @as(f32, @floatFromInt(t.tree.*.node.y + @divTrunc(size.h, 2)));
        a.target_x = @floatFromInt(t.tree.*.node.x + @divTrunc(size.w, 2) + @as(i32, @intFromFloat(a.to_x)));
        a.target_y = @floatFromInt(screen.y + screen.h);
    } else {
        // Coming in, a genie grows out of the same place a minimized window goes to.
        const screen = screenArea();
        a.target_x = @floatFromInt(screen.x + @divTrunc(screen.w, 2));
        a.target_y = @floatFromInt(screen.y + screen.h);
    }
    if (t.anim == null) server.animating += 1;
    t.anim = a;
    wakeOutputs();
}

/// The window moved or changed size at once (snapped, maximized, put back): draw it gliding from `from`, where it was,
/// to where it is, for the length of an animation. The program redraws at its new size meanwhile; the glide is how
/// the window is drawn, not where it is. Needs the GLES composer; without it the window just jumps.
pub fn startGlide(t: *Toplevel, from: layout.Rect) void {
    if (!server.effects.animations or !composable() or server.gfx == null) return;
    if (t.anim != null or t.minimized or t.shelved or t.fullscreen or server.overview != null) return;
    const now = geometryOf(t);
    const near = @abs(from.x - now.x) <= 2 and @abs(from.y - now.y) <= 2 and @abs(from.w - now.w) <= 2 and @abs(from.h - now.h) <= 2;
    if (near or from.w <= 0 or from.h <= 0) return;
    server.animating += 1;
    t.anim = .{ .kind = .glide, .style = .glide, .start_ms = currentMs(), .duration_ms = server.effects.animation_ms, .from = rectF(from) };
    wakeOutputs();
}

pub fn finishAnimation(t: *Toplevel) void {
    if (t.anim == null) return;
    t.anim = null;
    if (server.animating > 0) server.animating -= 1;
    showIfVisible(t);
}

/// Called before each frame: ends the animations that have run their course.
pub fn tickAnimations(now: u32) void {
    if (server.overview) |ov| {
        if (ov.closing and ov.finished()) destroyOverview();
    }
    if (server.animating == 0) return;
    @import("pointerinput.zig").stepSnapPreview(now);
    for (server.toplevels.items) |t| {
        if (t.anim) |a| {
            if (anim.done(a, now)) finishAnimation(t);
        }
    }
}
