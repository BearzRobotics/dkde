// SPDX-License-Identifier: GPL-2.0-or-later
//! The desktop cube, with no wlroots in it so the geometry can be tested: each workspace is a face of a
//! prism (a cube with four workspaces), seen from outside by a camera in front of it. At rest the front
//! face fills the screen exactly, so entering and leaving the cube has no jump.

const std = @import("std");

pub const Vertex = struct {
    /// Clip-space position for a perspective-correct texture: (ndc_x * w, ndc_y * w, 0, w).
    x: f32,
    y: f32,
    w: f32,
    /// Texture coordinates.
    u: f32,
    v: f32,
};

pub const Face = struct {
    /// Which workspace this face shows.
    index: usize,
    /// Corners in the order top-left, top-right, bottom-left, bottom-right (as the texture is laid out).
    corners: [4]Vertex,
    /// 1 for the face looking straight at the camera, less as it turns away.
    light: f32,
};

/// The position (in workspaces, may be fractional) that animates from `from` to `to` by `p` (0..1),
/// going the short way around.
pub fn position(from: usize, to: usize, count: usize, p: f32) f32 {
    const n: i64 = @intCast(count);
    var delta: i64 = @as(i64, @intCast(to)) - @as(i64, @intCast(from));
    delta = @mod(delta + @divTrunc(n, 2) + (if (@mod(n, 2) == 0) @as(i64, 0) else 0), n) - @divTrunc(n, 2);
    if (@mod(n, 2) == 0 and delta == -@divTrunc(n, 2)) delta = @divTrunc(n, 2); // halfway round: always forward
    return @as(f32, @floatFromInt(from)) + @as(f32, @floatFromInt(delta)) * p;
}

/// Tilts the cube toward the camera by `t` radians: the top comes forward.
fn tiltPoint(y: f32, z: f32, t: f32) [2]f32 {
    return .{ y * @cos(t) - z * @sin(t), y * @sin(t) + z * @cos(t) };
}

/// The camera: its distance from the centre, the prism's radius to the middle of a face, and the focal length
/// that makes the front face exactly screen-sized.
fn camera(count: usize, w: f32) struct { r: f32, d: f32, focal: f32 } {
    const n: f32 = @floatFromInt(count);
    const r = (w / 2) / @tan(std.math.pi / n);
    const d = r + w * 0.9;
    return .{ .r = r, .d = d, .focal = d - r };
}

fn project(cam: anytype, w: f32, h: f32, x: f32, y: f32, z: f32, u: f32, v: f32) Vertex {
    const wc = (cam.d - z) / cam.focal;
    return .{ .x = (x / wc) * 2 / w * wc, .y = -(y / wc) * 2 / h * wc, .w = wc, .u = u, .v = v };
}

/// The faces to draw for a cube of `count` workspaces turned to `pos` and tipped by `tilt`, on a screen of w by h
/// pixels, back to front. `out` needs room for `count` faces; returns how many are visible.
pub fn faces(count: usize, pos: f32, w: f32, h: f32, tilt: f32, mirror: bool, out: []Face) usize {
    std.debug.assert(out.len >= count and count >= 3);
    const n: f32 = @floatFromInt(count);
    const tau: f32 = 2 * std.math.pi;
    const cam = camera(count, w);
    var shown: usize = 0;
    for (0..count) |i| {
        const phi = tau * (@as(f32, @floatFromInt(i)) - pos) / n;
        const cosp = @cos(phi);
        const sinp = @sin(phi);
        // Faces turned away from the camera are not drawn: the normal against the way to the eye, after the tilt.
        const c = tiltPoint(0, cam.r * cosp, tilt);
        const nrm = tiltPoint(0, cosp, tilt);
        const dot = sinp * (0 - cam.r * sinp) + nrm[0] * (0 - c[0]) + nrm[1] * (cam.d - c[1]);
        _ = dot;
        const cy = c[0];
        const cz = c[1];
        const to_eye_z = cam.d - cz;
        const visible = (-cam.r * sinp * sinp) + nrm[0] * (-cy) + nrm[1] * to_eye_z > 0.001;
        if (!visible) continue;
        const cx = cam.r * sinp;
        const tx = cosp;
        const tz = -sinp;
        const half_w = w / 2;
        const half_h = h / 2;
        var f: Face = .{ .index = i, .corners = undefined, .light = 0.55 + 0.45 * cosp };
        const spec = [4][2]f32{ .{ -1, 1 }, .{ 1, 1 }, .{ -1, -1 }, .{ 1, -1 } };
        const uvs = [4][2]f32{ .{ 0, 0 }, .{ 1, 0 }, .{ 0, 1 }, .{ 1, 1 } };
        for (spec, 0..) |sp, q| {
            const px = cx + tx * half_w * sp[0];
            const pz = cam.r * cosp + tz * half_w * sp[0];
            // The reflection is the same face mirrored in the plane of its bottom edge.
            const py = if (mirror) -h - half_h * sp[1] else half_h * sp[1];
            const t = tiltPoint(py, pz, tilt);
            f.corners[q] = project(cam, w, h, px, t[0], t[1], uvs[q][0], uvs[q][1]);
        }
        out[shown] = f;
        shown += 1;
    }
    // Back to front: the face nearest the camera is last.
    std.mem.sort(Face, out[0..shown], {}, struct {
        fn lt(_: void, a: Face, b: Face) bool {
            return a.light < b.light;
        }
    }.lt);
    return shown;
}

/// How the desktop changes from one workspace to another, other than the cube.
pub const Switch = enum { slide, zoom, cover, fade, flip };

/// A flat rectangle: its centre and half-size in clip space (the screen is -1 to 1), turned about its vertical
/// axis by `angle` (radians) with a little perspective.
fn flat(index: usize, cx: f32, scale: f32, angle: f32, light: f32) Face {
    const ca = @cos(angle);
    const sa = @sin(angle);
    var f: Face = .{ .index = index, .corners = undefined, .light = light };
    const spec = [4][2]f32{ .{ -1, -1 }, .{ 1, -1 }, .{ -1, 1 }, .{ 1, 1 } };
    const uvs = [4][2]f32{ .{ 0, 0 }, .{ 1, 0 }, .{ 0, 1 }, .{ 1, 1 } };
    for (spec, 0..) |sp, q| {
        const w = 1 - 0.35 * sp[0] * sa;
        // Clip coordinates: the divide by w that follows makes the nearer edge larger.
        f.corners[q] = .{ .x = cx + sp[0] * scale * ca, .y = sp[1] * scale, .w = w, .u = uvs[q][0], .v = uvs[q][1] };
    }
    return f;
}

/// The faces of a change from workspace `from` to `to` (`forward` when it is to the right) at progress `p`
/// (0 to 1), back to front; `light` is the opacity to draw each with. `out` needs room for 2.
pub fn transition(style: Switch, from: usize, to: usize, forward: bool, p: f32, out: []Face) usize {
    std.debug.assert(out.len >= 2);
    const dir: f32 = if (forward) 1 else -1;
    const q = std.math.clamp(p, 0, 1);
    switch (style) {
        .slide => {
            out[0] = flat(from, -dir * 2 * q, 1, 0, 1);
            out[1] = flat(to, dir * 2 * (1 - q), 1, 0, 1);
            return 2;
        },
        .zoom => {
            // Pulls back, slides, and comes forward again.
            const s = 1 - 0.22 * @sin(std.math.pi * q);
            out[0] = flat(from, -dir * 2.15 * q * s, s, 0, 1);
            out[1] = flat(to, dir * 2.15 * (1 - q) * s, s, 0, 1);
            return 2;
        },
        .cover => {
            // The new desktop slides over the old, which drifts away and dims.
            out[0] = flat(from, -dir * 0.6 * q, 1, 0, 1 - 0.5 * q);
            out[1] = flat(to, dir * 2 * (1 - q), 1, 0, 1);
            return 2;
        },
        .fade => {
            out[0] = flat(from, 0, 1, 0, 1);
            out[1] = flat(to, 0, 1, 0, q);
            return 2;
        },
        .flip => {
            // A card turned over: the old side swings away, then the new one swings in.
            if (q < 0.5) {
                out[0] = flat(from, 0, 1, dir * q * std.math.pi, 1 - 0.4 * q);
            } else {
                out[0] = flat(to, 0, 1, -dir * (1 - q) * std.math.pi, 1 - 0.4 * (1 - q));
            }
            return 1;
        },
    }
}

/// The triangles of the top cap (a fan over the prism's top polygon), if the tilt shows it. `out` needs
/// room for `3 * count` vertices; returns how many were written.
pub fn topCap(count: usize, pos: f32, w: f32, h: f32, tilt: f32, out: []Vertex) usize {
    std.debug.assert(out.len >= 3 * count);
    const cam = camera(count, w);
    // Visible when the camera is above the plane of the top (after the tilt).
    if (cam.d * @sin(tilt) <= h / 2 + 0.001) return 0;
    const n: f32 = @floatFromInt(count);
    const rc = cam.r / @cos(std.math.pi / n);
    var verts: [9]Vertex = undefined;
    for (0..count) |k| {
        const a = 2 * std.math.pi * (@as(f32, @floatFromInt(k)) - pos) / n + std.math.pi / n;
        const t = tiltPoint(h / 2, rc * @cos(a), tilt);
        verts[k] = project(cam, w, h, rc * @sin(a), t[0], t[1], 0.5, 0.5);
    }
    const centre_t = tiltPoint(h / 2, 0, tilt);
    const centre = project(cam, w, h, 0, centre_t[0], centre_t[1], 0.5, 0.5);
    var m: usize = 0;
    for (0..count) |k| {
        out[m] = centre;
        out[m + 1] = verts[k];
        out[m + 2] = verts[(k + 1) % count];
        m += 3;
    }
    return m;
}

/// Whether one of `faces` is workspace `index` filling the screen.
fn fills(faces_: []const Face, index: usize) bool {
    for (faces_) |f| {
        if (f.index != index) continue;
        const tl = f.corners[0];
        const br = f.corners[3];
        if (@abs(tl.x / tl.w + 1) < 1e-3 and @abs(br.x / br.w - 1) < 1e-3 and @abs(tl.y / tl.w + 1) < 1e-3 and @abs(br.y / br.w - 1) < 1e-3) return true;
    }
    return false;
}

test "switch styles start on the old workspace and end on the new one" {
    var out: [2]Face = undefined;
    for ([_]Switch{ .slide, .zoom, .cover, .fade, .flip }) |style| {
        const n0 = transition(style, 0, 1, true, 0, &out);
        try std.testing.expect(fills(out[0..n0], 0));
        const n1 = transition(style, 0, 1, true, 1, &out);
        try std.testing.expect(fills(out[0..n1], 1));
        try std.testing.expectApproxEqAbs(@as(f32, 1), out[n1 - 1].light, 1e-3);
    }
}

test "sliding moves both workspaces and the direction follows" {
    var out: [2]Face = undefined;
    _ = transition(.slide, 0, 1, true, 0.5, &out);
    try std.testing.expect(out[0].corners[1].x <= 0.001 and out[1].corners[0].x >= -0.001);
    _ = transition(.slide, 1, 0, false, 0.5, &out);
    try std.testing.expect(out[0].corners[0].x >= -0.001 and out[1].corners[1].x <= 0.001);
}

test "at rest the front face fills the screen" {
    var out: [8]Face = undefined;
    const n = faces(4, 0, 1600, 900, 0, false, &out);
    try std.testing.expectEqual(@as(usize, 1), n);
    try std.testing.expectEqual(@as(usize, 0), out[0].index);
    const tl = out[0].corners[0];
    try std.testing.expectApproxEqAbs(@as(f32, -1), tl.x / tl.w, 1e-3);
    try std.testing.expectApproxEqAbs(@as(f32, -1), tl.y / tl.w, 1e-3);
    const br = out[0].corners[3];
    try std.testing.expectApproxEqAbs(@as(f32, 1), br.x / br.w, 1e-3);
    try std.testing.expectApproxEqAbs(@as(f32, 1), br.y / br.w, 1e-3);
}

test "halfway between two workspaces both are visible and symmetric" {
    var out: [8]Face = undefined;
    const n = faces(4, 0.5, 1600, 900, 0, false, &out);
    try std.testing.expectEqual(@as(usize, 2), n);
    // Face 0 is to the left, face 1 to the right.
    var left: ?Face = null;
    var right: ?Face = null;
    for (out[0..n]) |f| {
        if (f.index == 0) left = f else right = f;
    }
    try std.testing.expect(left.?.corners[0].x / left.?.corners[0].w < right.?.corners[0].x / right.?.corners[0].w);
    try std.testing.expectApproxEqAbs(left.?.light, right.?.light, 1e-3);
}

test "the reflection lies below the face" {
    var a: [8]Face = undefined;
    var b: [8]Face = undefined;
    _ = faces(4, 0.5, 1600, 900, 0, false, &a);
    _ = faces(4, 0.5, 1600, 900, 0, true, &b);
    // Screen y grows downward: the mirrored face's top is lower than the real face's bottom.
    const real_bottom = a[0].corners[2].y / a[0].corners[2].w;
    const mirror_top = b[0].corners[0].y / b[0].corners[0].w;
    try std.testing.expect(mirror_top >= real_bottom - 1e-3);
}

test "other cube sizes work" {
    var out: [9]Face = undefined;
    for ([_]usize{ 3, 5, 6, 9 }) |count| {
        const n = faces(count, 0, 1280, 720, 0, false, &out);
        try std.testing.expect(n >= 1);
        try std.testing.expectEqual(@as(usize, 0), out[n - 1].index);
    }
}

test "the short way round" {
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), position(0, 1, 4, 0.5), 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 3.5), position(3, 0, 4, 0.5), 1e-6); // forward over the seam
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), position(1, 0, 4, 0.5), 1e-6); // back
    try std.testing.expectApproxEqAbs(@as(f32, 1), position(0, 2, 4, 0.5), 1e-6); // halfway round goes forward
}

test "tipping the cube shows the top, and not at rest" {
    var verts: [27]Vertex = undefined;
    try std.testing.expectEqual(@as(usize, 0), topCap(4, 0, 1600, 900, 0, &verts));
    try std.testing.expectEqual(@as(usize, 12), topCap(4, 0, 1600, 900, 0.4, &verts));
    var out: [9]Face = undefined;
    const n = faces(4, 0.5, 1600, 900, 0.3, false, &out);
    try std.testing.expect(n >= 2);
}
