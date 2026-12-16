// SPDX-License-Identifier: GPL-2.0-or-later
//! What the GLES frame composers share, with no GL calls in it: the shader sources, the frame post-effect
//! settings and colour-matrix helper. src/compositor/src/gfx.zig (Wayland) and src/xcomp (X11) both use it.

const std = @import("std");

/// What happens to the finished frame: a zoom about a point (which stays where it is) and a colour matrix.
pub const Post = struct {
    zoom: f32 = 1,
    /// The point that stays put, as a fraction of the output (0..1).
    fx: f32 = 0.5,
    fy: f32 = 0.5,
    /// Column-major 3x3 colour matrix and a per-channel offset (identity = no change).
    m: [9]f32 = identity,
    off: [3]f32 = .{ 0, 0, 0 },
    /// The magnifier lens: centre (fractions of the output), radius (fraction of the height), zoom; radius 0 = off.
    lens_x: f32 = 0.5,
    lens_y: f32 = 0.5,
    lens_r: f32 = 0,
    lens_zoom: f32 = 2.5,
    ripples: [max_ripples][4]f32 = std.mem.zeroes([max_ripples][4]f32),
    ripple_count: usize = 0,
    /// Motion blur: how much of the previous frame is mixed in (0 = none).
    motion: f32 = 0,

    pub const max_ripples = 8;
    pub const identity = [9]f32{ 1, 0, 0, 0, 1, 0, 0, 0, 1 };

    pub fn active(self: Post) bool {
        return self.zoom != 1 or self.lens_r > 0 or self.ripple_count > 0 or self.motion > 0 or !std.mem.eql(f32, &self.m, &identity) or self.off[0] != 0 or self.off[1] != 0 or self.off[2] != 0;
    }
};

/// A ripple in the screen (the water effect): centre as a fraction of the output, radius in the output's
/// height, strength.
pub const Ripple = struct { x: f32, y: f32, radius: f32, strength: f32 };

/// A colour matrix given by rows (as they are usually written); the result is column-major for GL.
pub fn fromRows(r: [9]f32) [9]f32 {
    return .{ r[0], r[3], r[6], r[1], r[4], r[7], r[2], r[5], r[8] };
}

pub const vertex_src =
    \\attribute vec2 a_pos;
    \\attribute vec2 a_uv;
    \\uniform vec2 u_size;
    \\varying vec2 v_uv;
    \\void main() {
    \\    v_uv = a_uv;
    \\    gl_Position = vec4(a_pos.x / u_size.x * 2.0 - 1.0, a_pos.y / u_size.y * 2.0 - 1.0, 0.0, 1.0);
    \\}
;

/// Like `vertex_src`, and also the position in output pixels, for the shaders that shape a window.
pub const vertex_pos =
    \\attribute vec2 a_pos;
    \\attribute vec2 a_uv;
    \\uniform vec2 u_size;
    \\varying vec2 v_uv;
    \\varying vec2 v_pos;
    \\void main() {
    \\    v_uv = a_uv;
    \\    v_pos = a_pos;
    \\    gl_Position = vec4(a_pos.x / u_size.x * 2.0 - 1.0, a_pos.y / u_size.y * 2.0 - 1.0, 0.0, 1.0);
    \\}
;

/// The distance to a rounded box (negative inside); shared by the window shaders below.
const sdf =
    \\float rbox(vec2 p, vec4 b, float r) {
    \\    vec2 c = (b.xy + b.zw) * 0.5;
    \\    vec2 q = abs(p - c) - (b.zw - b.xy) * 0.5 + vec2(r);
    \\    return length(max(q, 0.0)) + min(max(q.x, q.y), 0.0) - r;
    \\}
    \\
;

/// A window whose corners are cut round: inside the box's rectangle, what lies outside the rounded corner is clear.
pub const frag_round = "#ifdef GL_FRAGMENT_PRECISION_HIGH\nprecision highp float;\n#else\nprecision mediump float;\n#endif\n" ++ sdf ++
    \\varying vec2 v_uv;
    \\varying vec2 v_pos;
    \\uniform sampler2D u_tex;
    \\uniform float u_alpha;
    \\uniform float u_has_alpha;
    \\uniform vec3 u_tint;
    \\uniform vec4 u_box;
    \\uniform float u_radius;
    \\void main() {
    \\    vec4 t = texture2D(u_tex, v_uv);
    \\    if (u_has_alpha < 0.5) t.a = 1.0;
    \\    t.rgb *= u_tint;
    \\    float m = 1.0;
    \\    if (v_pos.x > u_box.x && v_pos.y > u_box.y && v_pos.x < u_box.z && v_pos.y < u_box.w)
    \\        m = 1.0 - smoothstep(-0.5, 0.5, rbox(v_pos, u_box, u_radius));
    \\    gl_FragColor = t * (u_alpha * m);
    \\}
;

/// A soft shadow (or glow) around a rounded box, left clear over the window itself (`u_hole`).
pub const frag_shadow = "#ifdef GL_FRAGMENT_PRECISION_HIGH\nprecision highp float;\n#else\nprecision mediump float;\n#endif\n" ++ sdf ++
    \\varying vec2 v_pos;
    \\uniform vec4 u_box;
    \\uniform vec4 u_hole;
    \\uniform float u_radius;
    \\uniform float u_sigma;
    \\uniform vec4 u_color;
    \\void main() {
    \\    float a = 1.0 - smoothstep(-u_sigma * 0.5, u_sigma, rbox(v_pos, u_box, u_radius));
    \\    a *= a;
    \\    a *= smoothstep(-0.5, 0.5, rbox(v_pos, u_hole, u_radius));
    \\    float k = a * u_color.a;
    \\    gl_FragColor = vec4(u_color.rgb * k, k);
    \\}
;

pub const frag_tex =
    \\precision mediump float;
    \\varying vec2 v_uv;
    \\uniform sampler2D u_tex;
    \\uniform float u_alpha;
    \\uniform float u_has_alpha;
    \\uniform vec3 u_tint;
    \\void main() {
    \\    vec4 t = texture2D(u_tex, v_uv);
    \\    if (u_has_alpha < 0.5) t.a = 1.0;
    \\    t.rgb *= u_tint;
    \\    gl_FragColor = t * u_alpha;
    \\}
;

pub const frag_ext =
    \\#extension GL_OES_EGL_image_external : require
    \\precision mediump float;
    \\varying vec2 v_uv;
    \\uniform samplerExternalOES u_tex;
    \\uniform float u_alpha;
    \\uniform float u_has_alpha;
    \\uniform vec3 u_tint;
    \\void main() {
    \\    vec4 t = texture2D(u_tex, v_uv);
    \\    if (u_has_alpha < 0.5) t.a = 1.0;
    \\    t.rgb *= u_tint;
    \\    gl_FragColor = t * u_alpha;
    \\}
;

/// A closing window that burns away: a ragged front climbs from the bottom, with a charred band and a glowing edge
/// (the flames themselves are sprites drawn by the composer). `u_progress` is 0 (whole) to 1 (gone).
pub const frag_burn =
    \\precision mediump float;
    \\varying vec2 v_uv;
    \\uniform sampler2D u_tex;
    \\uniform float u_alpha;
    \\uniform float u_has_alpha;
    \\uniform float u_progress;
    \\uniform vec2 u_aspect;
    \\float hash(vec2 p) { return fract(sin(dot(p, vec2(127.1, 311.7))) * 43758.5453); }
    \\float noise(vec2 p) {
    \\    vec2 i = floor(p);
    \\    vec2 f = fract(p);
    \\    f = f * f * (3.0 - 2.0 * f);
    \\    return mix(mix(hash(i), hash(i + vec2(1.0, 0.0)), f.x), mix(hash(i + vec2(0.0, 1.0)), hash(i + vec2(1.0, 1.0)), f.x), f.y);
    \\}
    \\void main() {
    \\    vec4 t = texture2D(u_tex, v_uv);
    \\    if (u_has_alpha < 0.5) t.a = 1.0;
    \\    float n = noise(v_uv * u_aspect / 22.0) * 0.6 + noise(v_uv * u_aspect / 7.0) * 0.4;
    \\    float v = (1.0 - v_uv.y) * 0.75 + n * 0.25;
    \\    float d = v - (u_progress * 1.3 - 0.15);
    \\    if (d < 0.0) discard;
    \\    float charred = smoothstep(0.11, 0.0, d);
    \\    float glow = smoothstep(0.04, 0.0, d);
    \\    vec3 fire = mix(vec3(1.0, 0.32, 0.0), vec3(1.0, 0.92, 0.45), smoothstep(0.014, 0.0, d));
    \\    vec3 rgb = mix(t.rgb, vec3(0.06, 0.02, 0.0) * t.a, charred * 0.85);
    \\    rgb = mix(rgb, fire * t.a, glow);
    \\    gl_FragColor = vec4(rgb, t.a) * u_alpha;
    \\}
;

pub const vertex_persp =
    \\attribute vec4 a_pos;
    \\attribute vec2 a_uv;
    \\varying vec2 v_uv;
    \\void main() {
    \\    v_uv = a_uv;
    \\    gl_Position = a_pos;
    \\}
;

pub const frag_solid =
    \\precision mediump float;
    \\varying vec2 v_uv;
    \\uniform vec4 u_color;
    \\void main() {
    \\    gl_FragColor = u_color;
    \\}
;

pub const frag_post =
    \\precision mediump float;
    \\varying vec2 v_uv;
    \\uniform sampler2D u_tex;
    \\uniform float u_zoom;
    \\uniform vec2 u_focus;
    \\uniform mat3 u_matrix;
    \\uniform vec3 u_offset;
    \\uniform float u_aspect;
    \\uniform vec4 u_lens;
    \\uniform vec4 u_ripple[8];
    \\uniform sampler2D u_prev;
    \\uniform float u_motion;
    \\void main() {
    \\    vec2 uv = u_focus + (v_uv - u_focus) / u_zoom;
    \\    float edge = 0.0;
    \\    if (u_lens.z > 0.0) {
    \\        vec2 d = (uv - u_lens.xy) * vec2(u_aspect, 1.0);
    \\        float dist = length(d);
    \\        if (dist < u_lens.z) {
    \\            uv = u_lens.xy + (uv - u_lens.xy) / u_lens.w;
    \\            edge = smoothstep(u_lens.z - 0.012, u_lens.z, dist);
    \\        }
    \\    }
    \\    for (int i = 0; i < 8; i++) {
    \\        vec4 r = u_ripple[i];
    \\        if (r.w > 0.0) {
    \\            vec2 d = (uv - r.xy) * vec2(u_aspect, 1.0);
    \\            float dist = length(d);
    \\            float k = (dist - r.z) / 0.035;
    \\            float wave = exp(-k * k) * sin(k * 3.0) * r.w;
    \\            uv += normalize(d + vec2(0.0001)) * wave * vec2(1.0 / u_aspect, 1.0) * 0.03;
    \\        }
    \\    }
    \\    vec3 rgb = texture2D(u_tex, uv).rgb;
    \\    rgb = clamp(u_matrix * rgb + u_offset, 0.0, 1.0);
    \\    if (u_motion > 0.0) rgb = mix(rgb, texture2D(u_prev, v_uv).rgb, u_motion);
    \\    gl_FragColor = vec4(mix(rgb, vec3(0.1), edge * 0.8), 1.0);
    \\}
;

pub const frag_blur =
    \\precision mediump float;
    \\varying vec2 v_uv;
    \\uniform sampler2D u_tex;
    \\uniform vec2 u_step;
    \\uniform vec4 u_clamp;
    \\void main() {
    \\    vec2 lo = u_clamp.xy;
    \\    vec2 hi = u_clamp.zw;
    \\    vec4 c = texture2D(u_tex, clamp(v_uv, lo, hi)) * 0.2270270270;
    \\    c += texture2D(u_tex, clamp(v_uv + u_step * 1.3846153846, lo, hi)) * 0.3162162162;
    \\    c += texture2D(u_tex, clamp(v_uv - u_step * 1.3846153846, lo, hi)) * 0.3162162162;
    \\    c += texture2D(u_tex, clamp(v_uv + u_step * 3.2307692308, lo, hi)) * 0.0702702703;
    \\    c += texture2D(u_tex, clamp(v_uv - u_step * 3.2307692308, lo, hi)) * 0.0702702703;
    \\    gl_FragColor = c;
    \\}
;


/// What dkde-wm asks of the compositing manager (src/xcomp), which it cannot do itself: it sends the root window a
/// `_DKDE_COMP_ACTION` ClientMessage (substructure-notify mask) whose first 32-bit word is one of these.
pub const request_message = "_DKDE_COMP_ACTION";

pub const Request = enum(u32) { zoom_in = 1, zoom_out, zoom_reset, next_filter, show_pointer, lens, zoom_window, _ };
