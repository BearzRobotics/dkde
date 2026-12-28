// SPDX-License-Identifier: GPL-2.0-or-later
//! The GLES frame composer: draws the scene graph with our own shaders, so a frame can be zoomed,
//! colour-filtered, and (later) have windows warped, blurred or placed in 3D. It needs wlroots' GLES2 renderer;
//! with another renderer `Gfx.create` returns null and the render-pass composer in render.zig is used.
//!
//! It shares the EGL context of the wlroots renderer: it makes it current, renders into the output's own
//! swapchain buffer through the renderer's framebuffer, waits for the GPU (glFinish), then lets a wlroots
//! render pass add the software cursor, and commits.

const std = @import("std");
const extras = @import("extras.zig");
const c = @import("c");
const render = @import("render.zig");
const anim = @import("anim.zig");
const cube_mod = @import("cube.zig");
const fx = @import("fx.zig");

pub const Xf = anim.Xf;

pub const Post = fx.Post;

/// A small round picture drawn over the scene: a soft dot (snow) or a ring (the pointer finder). The
/// position is the centre in layout coordinates.
pub const Sprite = struct {
    x: f32,
    y: f32,
    radius: f32,
    alpha: f32,
    kind: Kind = .dot,
    tint: [3]f32 = .{ 1, 1, 1 },

    /// `glow` is a soft white dot added to what is behind (tinted, it is a spark of light).
    pub const Kind = enum { dot, ring, flame, glow };
};

/// A window that has closed, still drawn while it fades: its last picture, where it was and how big.
pub const Ghost = struct {
    texture: *c.wlr_texture,
    x: f32,
    y: f32,
    w: f32,
    h: f32,
    scale: f32,
    alpha: f32,
    /// How it goes: fading, burning away, or breaking into shards; `t` is how far along, 0 to 1.
    style: Style = .fade,
    t: f32 = 0,
    seed: u32 = 0,
    /// For `bent`: how the window is bent, and how far it has slipped down (the slide style).
    deform: anim.Deform = .{},
    slide: f32 = 0,

    pub const Style = enum { fade, burn, shatter, bent };
};

pub const Ripple = fx.Ripple;

/// The desktop cube for this frame.
pub const Cube = struct {
    /// Where it is turned to, in workspaces (fractional while it turns), and how many faces it has.
    pos: f32,
    count: usize,
    /// How far the cube is tipped toward the camera (radians), which shows its top.
    tilt: f32 = 0,
    /// Called with the workspace whose windows the scene should show next (null: back to normal).
    filter: *const fn (?usize) void,
    /// A flat change between two workspaces instead of the turning cube: how, between which, and how far (0 to 1).
    style: ?cube_mod.Switch = null,
    from: usize = 0,
    to: usize = 0,
    forward: bool = true,
    progress: f32 = 0,
};

pub const fromRows = fx.fromRows;

const vertex_src = fx.vertex_src;
const frag_tex = fx.frag_tex;
const frag_ext = fx.frag_ext;
const vertex_persp = fx.vertex_persp;
const frag_solid = fx.frag_solid;
const frag_post = fx.frag_post;
const frag_blur = fx.frag_blur;
const frag_burn = fx.frag_burn;
const vertex_pos = fx.vertex_pos;
const frag_round = fx.frag_round;
const frag_shadow = fx.frag_shadow;

const Program = struct {
    id: c.GLuint = 0,
    size: c.GLint = -1,
    tex: c.GLint = -1,
    alpha: c.GLint = -1,
    has_alpha: c.GLint = -1,
    color: c.GLint = -1,
    zoom: c.GLint = -1,
    focus: c.GLint = -1,
    matrix: c.GLint = -1,
    offset: c.GLint = -1,
    step: c.GLint = -1,
    clamp: c.GLint = -1,
    tint: c.GLint = -1,
    aspect: c.GLint = -1,
    lens: c.GLint = -1,
    ripple: c.GLint = -1,
    prev: c.GLint = -1,
    motion: c.GLint = -1,
    progress: c.GLint = -1,
    box: c.GLint = -1,
    hole: c.GLint = -1,
    radius: c.GLint = -1,
    sigma: c.GLint = -1,
};

fn compile(kind: c.GLenum, source: [*:0]const u8) c.GLuint {
    const shader = c.glCreateShader(kind);
    const sources = [_][*c]const u8{source};
    c.glShaderSource(shader, 1, &sources, null);
    c.glCompileShader(shader);
    var ok: c.GLint = 0;
    c.glGetShaderiv(shader, c.GL_COMPILE_STATUS, &ok);
    if (ok == 0) {
        var log: [512]u8 = undefined;
        var len: c.GLsizei = 0;
        c.glGetShaderInfoLog(shader, log.len, &len, &log);
        c._wlr_log(c.WLR_ERROR, "shader: %.*s", @as(c_int, @intCast(len)), &log);
        c.glDeleteShader(shader);
        return 0;
    }
    return shader;
}

fn link(vertex: [*:0]const u8, fragment: [*:0]const u8) ?Program {
    const vs = compile(c.GL_VERTEX_SHADER, vertex);
    if (vs == 0) return null;
    const fs = compile(c.GL_FRAGMENT_SHADER, fragment);
    if (fs == 0) {
        c.glDeleteShader(vs);
        return null;
    }
    const id = c.glCreateProgram();
    c.glAttachShader(id, vs);
    c.glAttachShader(id, fs);
    c.glBindAttribLocation(id, 0, "a_pos");
    c.glBindAttribLocation(id, 1, "a_uv");
    c.glLinkProgram(id);
    c.glDeleteShader(vs);
    c.glDeleteShader(fs);
    var ok: c.GLint = 0;
    c.glGetProgramiv(id, c.GL_LINK_STATUS, &ok);
    if (ok == 0) {
        c._wlr_log(c.WLR_ERROR, "shader program does not link");
        c.glDeleteProgram(id);
        return null;
    }
    return .{
        .id = id,
        .size = c.glGetUniformLocation(id, "u_size"),
        .tex = c.glGetUniformLocation(id, "u_tex"),
        .alpha = c.glGetUniformLocation(id, "u_alpha"),
        .has_alpha = c.glGetUniformLocation(id, "u_has_alpha"),
        .color = c.glGetUniformLocation(id, "u_color"),
        .zoom = c.glGetUniformLocation(id, "u_zoom"),
        .focus = c.glGetUniformLocation(id, "u_focus"),
        .matrix = c.glGetUniformLocation(id, "u_matrix"),
        .offset = c.glGetUniformLocation(id, "u_offset"),
        .step = c.glGetUniformLocation(id, "u_step"),
        .clamp = c.glGetUniformLocation(id, "u_clamp"),
        .tint = c.glGetUniformLocation(id, "u_tint"),
        .aspect = c.glGetUniformLocation(id, "u_aspect"),
        .lens = c.glGetUniformLocation(id, "u_lens"),
        .ripple = c.glGetUniformLocation(id, "u_ripple"),
        .prev = c.glGetUniformLocation(id, "u_prev"),
        .motion = c.glGetUniformLocation(id, "u_motion"),
        .progress = c.glGetUniformLocation(id, "u_progress"),
        .box = c.glGetUniformLocation(id, "u_box"),
        .hole = c.glGetUniformLocation(id, "u_hole"),
        .radius = c.glGetUniformLocation(id, "u_radius"),
        .sigma = c.glGetUniformLocation(id, "u_sigma"),
    };
}

/// Two repeatable pseudo-random numbers (0 to 1) for a seed and an index.
fn hash2(seed: u32, index: u32) [2]f32 {
    var h: u32 = seed *% 0x9E3779B1 +% index *% 0x85EBCA6B;
    h ^= h >> 15;
    h *%= 0x2C1B3C6D;
    h ^= h >> 12;
    h *%= 0x297A2D39;
    h ^= h >> 15;
    const a: f32 = @floatFromInt(h & 0xFFFF);
    const b: f32 = @floatFromInt((h >> 16) & 0xFFFF);
    return .{ a / 65535.0, b / 65535.0 };
}

const Vertex = extern struct { x: f32, y: f32, u: f32, v: f32 };

pub const Gfx = struct {
    renderer: *c.wlr_renderer,
    display: c.EGLDisplay,
    context: c.EGLContext,
    tex: Program,
    ext: ?Program,
    solid: Program,
    post: Program,
    blur: Program,
    persp: Program,
    /// Closing windows that burn (null where the shader does not build: they fade instead).
    burn: ?Program = null,
    /// Rounded corners and soft shadows (null where the shaders do not build: windows stay square, shadowless).
    round: ?Program = null,
    shadow: ?Program = null,
    /// One texture and framebuffer per workspace, for the faces of the cube.
    face_tex: [9]c.GLuint = std.mem.zeroes([9]c.GLuint),
    face_fbo: [9]c.GLuint = std.mem.zeroes([9]c.GLuint),
    face_w: i32 = 0,
    face_h: i32 = 0,
    /// Textures for the sprites (made when first needed).
    dot_tex: c.GLuint = 0,
    ring_tex: c.GLuint = 0,
    flame_tex: c.GLuint = 0,
    cap_tex: c.GLuint = 0,
    /// The last finished frame, for motion blur, and whether it can be used.
    prev_tex: c.GLuint = 0,
    prev_w: i32 = 0,
    prev_h: i32 = 0,
    prev_valid: bool = false,
    /// The screen `prev_tex` holds the last frame of: another's must not be mixed in.
    prev_output: ?*c.wlr_output = null,
    /// Blur of what is behind translucent windows: a copy of the frame, and two half-size targets to blur between.
    blur_src: c.GLuint = 0,
    blur_tex: [2]c.GLuint = .{ 0, 0 },
    blur_fbo: [2]c.GLuint = .{ 0, 0 },
    blur_w: i32 = 0,
    blur_h: i32 = 0,
    /// How many blur passes pairs (each widens the blur).
    blur_passes: u32 = 2,
    scene_tex: c.GLuint = 0,
    scene_fbo: c.GLuint = 0,
    scene_w: i32 = 0,
    scene_h: i32 = 0,

    /// Null when the renderer is not GLES2 or a shader does not build.
    pub fn create(allocator: std.mem.Allocator, renderer: *c.wlr_renderer) ?*Gfx {
        if (!c.wlr_renderer_is_gles2(renderer)) return null;
        const egl = c.wlr_gles2_renderer_get_egl(renderer) orelse return null;
        const display = c.wlr_egl_get_display(egl);
        const context = c.wlr_egl_get_context(egl);
        if (c.eglMakeCurrent(display, c.EGL_NO_SURFACE, c.EGL_NO_SURFACE, context) == 0) {
            c._wlr_log(c.WLR_ERROR, "effects: cannot use the renderer's EGL context");
            return null;
        }
        defer _ = c.eglMakeCurrent(display, c.EGL_NO_SURFACE, c.EGL_NO_SURFACE, c.EGL_NO_CONTEXT);
        const tex = link(vertex_src, frag_tex) orelse return null;
        const solid = link(vertex_src, frag_solid) orelse return null;
        const post = link(vertex_src, frag_post) orelse return null;
        const blur = link(vertex_src, frag_blur) orelse return null;
        const persp = link(vertex_persp, frag_tex) orelse return null;
        // The external-image variant exists only where the driver has the extension.
        const ext = if (c.wlr_gles2_renderer_check_ext(renderer, "GL_OES_EGL_image_external")) link(vertex_src, frag_ext) else null;
        const self = allocator.create(Gfx) catch return null;
        self.* = .{ .renderer = renderer, .display = display, .context = context, .tex = tex, .ext = ext, .solid = solid, .post = post, .blur = blur, .persp = persp, .burn = link(vertex_src, frag_burn), .round = link(vertex_pos, frag_round), .shadow = link(vertex_pos, frag_shadow) };
        return self;
    }

    pub fn destroy(self: *Gfx, allocator: std.mem.Allocator) void {
        allocator.destroy(self);
    }

    fn ensureScene(self: *Gfx, w: i32, h: i32) bool {
        if (self.scene_w == w and self.scene_h == h and self.scene_fbo != 0) return true;
        if (self.scene_tex != 0) c.glDeleteTextures(1, &self.scene_tex);
        if (self.scene_fbo != 0) c.glDeleteFramebuffers(1, &self.scene_fbo);
        c.glGenTextures(1, &self.scene_tex);
        c.glBindTexture(c.GL_TEXTURE_2D, self.scene_tex);
        c.glTexImage2D(c.GL_TEXTURE_2D, 0, c.GL_RGBA, w, h, 0, c.GL_RGBA, c.GL_UNSIGNED_BYTE, null);
        c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_MIN_FILTER, c.GL_LINEAR);
        c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_MAG_FILTER, c.GL_LINEAR);
        c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_WRAP_S, c.GL_CLAMP_TO_EDGE);
        c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_WRAP_T, c.GL_CLAMP_TO_EDGE);
        c.glGenFramebuffers(1, &self.scene_fbo);
        c.glBindFramebuffer(c.GL_FRAMEBUFFER, self.scene_fbo);
        c.glFramebufferTexture2D(c.GL_FRAMEBUFFER, c.GL_COLOR_ATTACHMENT0, c.GL_TEXTURE_2D, self.scene_tex, 0);
        const ok = c.glCheckFramebufferStatus(c.GL_FRAMEBUFFER) == c.GL_FRAMEBUFFER_COMPLETE;
        // A size is only remembered for a buffer that works.
        self.scene_w = if (ok) w else 0;
        self.scene_h = if (ok) h else 0;
        return ok;
    }

    fn makeTexture(w: i32, h: i32) c.GLuint {
        var t: c.GLuint = 0;
        c.glGenTextures(1, &t);
        c.glBindTexture(c.GL_TEXTURE_2D, t);
        c.glTexImage2D(c.GL_TEXTURE_2D, 0, c.GL_RGBA, w, h, 0, c.GL_RGBA, c.GL_UNSIGNED_BYTE, null);
        c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_MIN_FILTER, c.GL_LINEAR);
        c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_MAG_FILTER, c.GL_LINEAR);
        c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_WRAP_S, c.GL_CLAMP_TO_EDGE);
        c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_WRAP_T, c.GL_CLAMP_TO_EDGE);
        return t;
    }

    fn ensureBlur(self: *Gfx, w: i32, h: i32) bool {
        if (self.blur_w == w and self.blur_h == h and self.blur_src != 0) return true;
        if (self.blur_src != 0) c.glDeleteTextures(1, &self.blur_src);
        for (0..2) |i| {
            if (self.blur_tex[i] != 0) c.glDeleteTextures(1, &self.blur_tex[i]);
            if (self.blur_fbo[i] != 0) c.glDeleteFramebuffers(1, &self.blur_fbo[i]);
        }
        self.blur_src = makeTexture(w, h);
        var ok = true;
        for (0..2) |i| {
            self.blur_tex[i] = makeTexture(@divTrunc(w, 2) + 1, @divTrunc(h, 2) + 1);
            c.glGenFramebuffers(1, &self.blur_fbo[i]);
            c.glBindFramebuffer(c.GL_FRAMEBUFFER, self.blur_fbo[i]);
            c.glFramebufferTexture2D(c.GL_FRAMEBUFFER, c.GL_COLOR_ATTACHMENT0, c.GL_TEXTURE_2D, self.blur_tex[i], 0);
            if (c.glCheckFramebufferStatus(c.GL_FRAMEBUFFER) != c.GL_FRAMEBUFFER_COMPLETE) ok = false;
        }
        // A size is only remembered when both targets work; otherwise the window is drawn without blur (R6-CMP-008).
        self.blur_w = if (ok) w else 0;
        self.blur_h = if (ok) h else 0;
        return ok;
    }

    /// A white picture whose opacity follows `alpha_at(distance from the centre, 0..1)`.
    /// A flame dot: white-yellow in the middle, orange, then red at the edge, premultiplied.
    fn makeFlame() c.GLuint {
        const size = 64;
        var pixels: [size * size * 4]u8 = undefined;
        for (0..size) |j| {
            for (0..size) |i| {
                const dx = (@as(f32, @floatFromInt(i)) + 0.5) / size * 2 - 1;
                const dy = (@as(f32, @floatFromInt(j)) + 0.5) / size * 2 - 1;
                const d = @sqrt(dx * dx + dy * dy);
                const a = if (d >= 1) 0 else (1 - d) * (1 - d);
                const heat = 1 - d; // 1 in the middle
                const o = (j * size + i) * 4;
                pixels[o] = @intFromFloat(std.math.clamp(a * 1.0, 0, 1) * 255);
                pixels[o + 1] = @intFromFloat(std.math.clamp(a * (0.25 + 0.7 * heat), 0, 1) * 255);
                pixels[o + 2] = @intFromFloat(std.math.clamp(a * heat * heat * 0.5, 0, 1) * 255);
                pixels[o + 3] = @intFromFloat(std.math.clamp(a * 0.9, 0, 1) * 255);
            }
        }
        var t: c.GLuint = 0;
        c.glGenTextures(1, &t);
        c.glBindTexture(c.GL_TEXTURE_2D, t);
        c.glTexImage2D(c.GL_TEXTURE_2D, 0, c.GL_RGBA, size, size, 0, c.GL_RGBA, c.GL_UNSIGNED_BYTE, &pixels);
        c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_MIN_FILTER, c.GL_LINEAR);
        c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_MAG_FILTER, c.GL_LINEAR);
        c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_WRAP_S, c.GL_CLAMP_TO_EDGE);
        c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_WRAP_T, c.GL_CLAMP_TO_EDGE);
        return t;
    }

    /// A small texture of one opaque colour.
    fn makeSolid(r: u8, g: u8, b: u8) c.GLuint {
        const px = [16]u8{ r, g, b, 255, r, g, b, 255, r, g, b, 255, r, g, b, 255 };
        var t: c.GLuint = 0;
        c.glGenTextures(1, &t);
        c.glBindTexture(c.GL_TEXTURE_2D, t);
        c.glTexImage2D(c.GL_TEXTURE_2D, 0, c.GL_RGBA, 2, 2, 0, c.GL_RGBA, c.GL_UNSIGNED_BYTE, &px);
        c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_MIN_FILTER, c.GL_LINEAR);
        c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_MAG_FILTER, c.GL_LINEAR);
        return t;
    }

    fn makeSprite(comptime alpha_at: fn (f32) f32) c.GLuint {
        const size = 64;
        var pixels: [size * size * 4]u8 = undefined;
        for (0..size) |j| {
            for (0..size) |i| {
                const dx = (@as(f32, @floatFromInt(i)) + 0.5) / size * 2 - 1;
                const dy = (@as(f32, @floatFromInt(j)) + 0.5) / size * 2 - 1;
                const a = std.math.clamp(alpha_at(@sqrt(dx * dx + dy * dy)), 0, 1);
                const v: u8 = @intFromFloat(a * 255); // premultiplied white
                const o = (j * size + i) * 4;
                pixels[o] = v;
                pixels[o + 1] = v;
                pixels[o + 2] = v;
                pixels[o + 3] = v;
            }
        }
        var t: c.GLuint = 0;
        c.glGenTextures(1, &t);
        c.glBindTexture(c.GL_TEXTURE_2D, t);
        c.glTexImage2D(c.GL_TEXTURE_2D, 0, c.GL_RGBA, size, size, 0, c.GL_RGBA, c.GL_UNSIGNED_BYTE, &pixels);
        c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_MIN_FILTER, c.GL_LINEAR);
        c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_MAG_FILTER, c.GL_LINEAR);
        c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_WRAP_S, c.GL_CLAMP_TO_EDGE);
        c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_WRAP_T, c.GL_CLAMP_TO_EDGE);
        return t;
    }

    fn dotAlpha(d: f32) f32 {
        return if (d >= 1) 0 else (1 - d) * (1 - d) * 1.3;
    }

    fn ringAlpha(d: f32) f32 {
        // A soft ring at 0.8 of the radius.
        const k = (d - 0.8) / 0.12;
        return std.math.exp(-k * k);
    }

    fn drawSprites(self: *Gfx, painter: *const Painter, sprites: []const Sprite) void {
        if (sprites.len == 0) return;
        if (self.dot_tex == 0) self.dot_tex = makeSprite(dotAlpha);
        if (self.ring_tex == 0) self.ring_tex = makeSprite(ringAlpha);
        if (self.flame_tex == 0) self.flame_tex = makeFlame();
        c.glEnable(c.GL_BLEND);
        c.glUseProgram(self.tex.id);
        c.glUniform2f(self.tex.size, painter.w, painter.h);
        c.glUniform1f(self.tex.has_alpha, 1);
        c.glUniform1i(self.tex.tex, 0);
        c.glActiveTexture(c.GL_TEXTURE0);
        var additive = false;
        c.glBlendFunc(c.GL_ONE, c.GL_ONE_MINUS_SRC_ALPHA);
        for (sprites) |sp| {
            const want_add = sp.kind == .flame or sp.kind == .glow;
            if (want_add != additive) {
                additive = want_add;
                c.glBlendFunc(c.GL_ONE, if (additive) c.GL_ONE else c.GL_ONE_MINUS_SRC_ALPHA);
            }
            c.glBindTexture(c.GL_TEXTURE_2D, switch (sp.kind) {
                .dot, .glow => self.dot_tex,
                .ring => self.ring_tex,
                .flame => self.flame_tex,
            });
            c.glUniform1f(self.tex.alpha, sp.alpha);
            c.glUniform3f(self.tex.tint, sp.tint[0], sp.tint[1], sp.tint[2]);
            const p0 = painter.dev(sp.x - sp.radius, sp.y - sp.radius, null);
            const p1 = painter.dev(sp.x + sp.radius, sp.y + sp.radius, null);
            const quad = [_]Vertex{
                .{ .x = p0[0], .y = p0[1], .u = 0, .v = 0 }, .{ .x = p1[0], .y = p0[1], .u = 1, .v = 0 }, .{ .x = p0[0], .y = p1[1], .u = 0, .v = 1 },
                .{ .x = p1[0], .y = p0[1], .u = 1, .v = 0 }, .{ .x = p1[0], .y = p1[1], .u = 1, .v = 1 }, .{ .x = p0[0], .y = p1[1], .u = 0, .v = 1 },
            };
            c.glVertexAttribPointer(0, 2, c.GL_FLOAT, c.GL_FALSE, @sizeOf(Vertex), &quad[0].x);
            c.glVertexAttribPointer(1, 2, c.GL_FLOAT, c.GL_FALSE, @sizeOf(Vertex), &quad[0].u);
            c.glDrawArrays(c.GL_TRIANGLES, 0, 6);
        }
        c.glUniform3f(self.tex.tint, 1, 1, 1);
        c.glBlendFunc(c.GL_ONE, c.GL_ONE_MINUS_SRC_ALPHA);
    }

    /// Windows that have closed, fading out (their last picture).
    fn drawGhosts(self: *Gfx, painter: *const Painter, ghosts: []const Ghost) void {
        for (ghosts) |gh| {
            if (!c.wlr_texture_is_gles2(gh.texture)) continue;
            var attribs: c.wlr_gles2_texture_attribs = std.mem.zeroes(c.wlr_gles2_texture_attribs);
            c.wlr_gles2_texture_get_attribs(gh.texture, &attribs);
            const prog = if (attribs.target == c.GL_TEXTURE_EXTERNAL_OES) (self.ext orelse continue) else self.tex;
            // The special endings need an ordinary texture; an external one just fades.
            if (attribs.target == c.GL_TEXTURE_2D) switch (gh.style) {
                .burn => if (self.burn) |b| {
                    self.drawBurn(painter, gh, b, attribs);
                    continue;
                },
                .shatter => {
                    self.drawShatter(painter, gh, attribs);
                    continue;
                },
                .fade, .bent => {},
            };
            c.glEnable(c.GL_BLEND);
            c.glBlendFunc(c.GL_ONE, c.GL_ONE_MINUS_SRC_ALPHA);
            c.glUseProgram(prog.id);
            c.glUniform2f(prog.size, painter.w, painter.h);
            c.glUniform1f(prog.alpha, gh.alpha);
            c.glUniform1f(prog.has_alpha, if (attribs.has_alpha) 1 else 0);
            c.glUniform3f(prog.tint, 1, 1, 1);
            c.glActiveTexture(c.GL_TEXTURE0);
            c.glBindTexture(attribs.target, attribs.tex);
            c.glUniform1i(prog.tex, 0);
            const cx = gh.x + gh.w / 2;
            const cy = gh.y + gh.h / 2;
            const xf: Xf = .{ .scale = gh.scale, .ax = cx, .ay = cy, .ty = gh.slide, .deform = if (gh.style == .bent and gh.deform.bends()) &gh.deform else null };
            if (xf.deform != null) {
                painter.drawWarped(xf, gh.x, gh.y, gh.w, gh.h, .{ 0, 0, 1, 1 }, c.WL_OUTPUT_TRANSFORM_NORMAL);
                continue;
            }
            const p0 = painter.dev(gh.x, gh.y, xf);
            const p1 = painter.dev(gh.x + gh.w, gh.y + gh.h, xf);
            const quad = [_]Vertex{
                .{ .x = p0[0], .y = p0[1], .u = 0, .v = 0 }, .{ .x = p1[0], .y = p0[1], .u = 1, .v = 0 }, .{ .x = p0[0], .y = p1[1], .u = 0, .v = 1 },
                .{ .x = p1[0], .y = p0[1], .u = 1, .v = 0 }, .{ .x = p1[0], .y = p1[1], .u = 1, .v = 1 }, .{ .x = p0[0], .y = p1[1], .u = 0, .v = 1 },
            };
            c.glVertexAttribPointer(0, 2, c.GL_FLOAT, c.GL_FALSE, @sizeOf(Vertex), &quad[0].x);
            c.glVertexAttribPointer(1, 2, c.GL_FLOAT, c.GL_FALSE, @sizeOf(Vertex), &quad[0].u);
            c.glDrawArrays(c.GL_TRIANGLES, 0, 6);
        }
    }

    /// A window burning away: the shader eats it from the bottom up, and flames lick along the edge of what is left.
    fn drawBurn(self: *Gfx, painter: *const Painter, gh: Ghost, prog: Program, attribs: c.wlr_gles2_texture_attribs) void {
        c.glEnable(c.GL_BLEND);
        c.glBlendFunc(c.GL_ONE, c.GL_ONE_MINUS_SRC_ALPHA);
        c.glUseProgram(prog.id);
        c.glUniform2f(prog.size, painter.w, painter.h);
        c.glUniform1f(prog.alpha, 1 - std.math.clamp((gh.t - 0.92) / 0.08, 0, 1));
        c.glUniform1f(prog.has_alpha, if (attribs.has_alpha) 1 else 0);
        c.glUniform1f(prog.progress, gh.t);
        c.glUniform2f(prog.aspect, gh.w, gh.h);
        c.glActiveTexture(c.GL_TEXTURE0);
        c.glBindTexture(attribs.target, attribs.tex);
        c.glUniform1i(prog.tex, 0);
        const p0 = painter.dev(gh.x, gh.y, null);
        const p1 = painter.dev(gh.x + gh.w, gh.y + gh.h, null);
        const quad = [_]Vertex{
            .{ .x = p0[0], .y = p0[1], .u = 0, .v = 0 }, .{ .x = p1[0], .y = p0[1], .u = 1, .v = 0 }, .{ .x = p0[0], .y = p1[1], .u = 0, .v = 1 },
            .{ .x = p1[0], .y = p0[1], .u = 1, .v = 0 }, .{ .x = p1[0], .y = p1[1], .u = 1, .v = 1 }, .{ .x = p0[0], .y = p1[1], .u = 0, .v = 1 },
        };
        c.glVertexAttribPointer(0, 2, c.GL_FLOAT, c.GL_FALSE, @sizeOf(Vertex), &quad[0].x);
        c.glVertexAttribPointer(1, 2, c.GL_FLOAT, c.GL_FALSE, @sizeOf(Vertex), &quad[0].u);
        c.glDrawArrays(c.GL_TRIANGLES, 0, 6);
        // The flames: along the front, rising and thinning out.
        const front_uv_y = 1 - (gh.t * 1.3 - 0.15 - 0.125) / 0.75;
        if (front_uv_y < -0.1 or front_uv_y > 1.1) return;
        var flames: [36]Sprite = undefined;
        var n: usize = 0;
        for (0..flames.len) |k| {
            const r = hash2(gh.seed, @intCast(k));
            const phase = @mod(r[1] + gh.t * 2.5, 1.0);
            const fy = std.math.clamp(front_uv_y + (r[0] - 0.5) * 0.12, 0, 1);
            const x = gh.x + r[0] * gh.w;
            const y = gh.y + fy * gh.h - phase * 46;
            const heat = 1 - phase;
            flames[n] = .{ .x = x, .y = y, .radius = 10 + 24 * r[1] * heat + 6, .alpha = 0.85 * heat * (1 - std.math.clamp((gh.t - 0.85) / 0.15, 0, 1)), .kind = .flame };
            n += 1;
        }
        self.drawSprites(painter, flames[0..n]);
    }

    /// A window that breaks: triangles of it fly apart, turn and fall, and fade.
    fn drawShatter(self: *Gfx, painter: *const Painter, gh: Ghost, attribs: c.wlr_gles2_texture_attribs) void {
        const cols = 9;
        const rows = 6;
        var verts: [cols * rows * 6]Vertex = undefined;
        var n: usize = 0;
        // A short moment whole (the blow), then the pieces go.
        const tt = std.math.clamp((gh.t - 0.07) / 0.93, 0, 1);
        const sec = tt * 1.0;
        const cx = gh.x + gh.w / 2;
        const cy = gh.y + gh.h / 2;
        for (0..rows) |j| {
            for (0..cols) |i| {
                const fi: f32 = @floatFromInt(i);
                const fj: f32 = @floatFromInt(j);
                const ua = fi / cols;
                const ub = (fi + 1) / cols;
                const va = fj / rows;
                const vb = (fj + 1) / rows;
                // Two triangles a cell, the diagonal either way.
                const flip = hash2(gh.seed, @intCast(j * cols + i))[0] > 0.5;
                const tris = if (flip)
                    [2][3][2]f32{ .{ .{ ua, va }, .{ ub, va }, .{ ua, vb } }, .{ .{ ub, va }, .{ ub, vb }, .{ ua, vb } } }
                else
                    [2][3][2]f32{ .{ .{ ua, va }, .{ ub, va }, .{ ub, vb } }, .{ .{ ua, va }, .{ ub, vb }, .{ ua, vb } } };
                for (tris, 0..) |tri, s| {
                    const id: u32 = @intCast((j * cols + i) * 2 + s);
                    const r = hash2(gh.seed +% 7, id);
                    const r2 = hash2(gh.seed +% 13, id);
                    const mu = (tri[0][0] + tri[1][0] + tri[2][0]) / 3;
                    const mv = (tri[0][1] + tri[1][1] + tri[2][1]) / 3;
                    const mx = gh.x + mu * gh.w;
                    const my = gh.y + mv * gh.h;
                    var dx = mx - cx;
                    var dy = my - cy;
                    const len = @max(@sqrt(dx * dx + dy * dy), 1);
                    dx /= len;
                    dy /= len;
                    const speed = 140 + 420 * r[0];
                    const ox = dx * speed * sec + (r[1] - 0.5) * 120 * sec;
                    const oy = dy * speed * 0.6 * sec - 160 * r2[0] * sec + 1100 * sec * sec;
                    const ang = (r2[1] - 0.5) * 9 * sec;
                    const sc = 1 - 0.35 * tt;
                    const cs = @cos(ang);
                    const sn = @sin(ang);
                    for (tri) |pt| {
                        const lx = gh.x + pt[0] * gh.w - mx;
                        const ly = gh.y + pt[1] * gh.h - my;
                        const rx = (lx * cs - ly * sn) * sc;
                        const ry = (lx * sn + ly * cs) * sc;
                        const d = painter.dev(mx + rx + ox, my + ry + oy, null);
                        verts[n] = .{ .x = d[0], .y = d[1], .u = pt[0], .v = pt[1] };
                        n += 1;
                    }
                }
            }
        }
        const prog = self.tex;
        c.glEnable(c.GL_BLEND);
        c.glBlendFunc(c.GL_ONE, c.GL_ONE_MINUS_SRC_ALPHA);
        c.glUseProgram(prog.id);
        c.glUniform2f(prog.size, painter.w, painter.h);
        c.glUniform1f(prog.alpha, 1 - std.math.clamp((tt - 0.55) / 0.45, 0, 1));
        c.glUniform1f(prog.has_alpha, if (attribs.has_alpha) 1 else 0);
        // A cool glassy cast.
        c.glUniform3f(prog.tint, 0.93, 1.0, 1.07);
        c.glActiveTexture(c.GL_TEXTURE0);
        c.glBindTexture(attribs.target, attribs.tex);
        c.glUniform1i(prog.tex, 0);
        c.glVertexAttribPointer(0, 2, c.GL_FLOAT, c.GL_FALSE, @sizeOf(Vertex), &verts[0].x);
        c.glVertexAttribPointer(1, 2, c.GL_FLOAT, c.GL_FALSE, @sizeOf(Vertex), &verts[0].u);
        c.glDrawArrays(c.GL_TRIANGLES, 0, @intCast(n));
        c.glUniform3f(prog.tint, 1, 1, 1);
    }

    fn ensureFace(self: *Gfx, index: usize, w: i32, h: i32) bool {
        if (self.face_w != w or self.face_h != h) {
            for (0..9) |i| {
                if (self.face_tex[i] != 0) c.glDeleteTextures(1, &self.face_tex[i]);
                if (self.face_fbo[i] != 0) c.glDeleteFramebuffers(1, &self.face_fbo[i]);
                self.face_tex[i] = 0;
                self.face_fbo[i] = 0;
            }
            self.face_w = w;
            self.face_h = h;
        }
        if (self.face_fbo[index] != 0) return true;
        self.face_tex[index] = makeTexture(w, h);
        c.glGenFramebuffers(1, &self.face_fbo[index]);
        c.glBindFramebuffer(c.GL_FRAMEBUFFER, self.face_fbo[index]);
        c.glFramebufferTexture2D(c.GL_FRAMEBUFFER, c.GL_COLOR_ATTACHMENT0, c.GL_TEXTURE_2D, self.face_tex[index], 0);
        return c.glCheckFramebufferStatus(c.GL_FRAMEBUFFER) == c.GL_FRAMEBUFFER_COMPLETE;
    }

    fn drawCube(self: *Gfx, painter: *Painter, lookup: render.Lookup, root: *c.wlr_scene_tree, cb: Cube, target: c.GLuint, w: i32, h: i32) void {
        drawCubeImpl(self, painter, lookup, root, cb, target, w, h);
    }

    /// Draws the whole scene onto the output and commits it. False when anything failed.
    pub fn compose(self: *Gfx, output: *c.wlr_output, layout: *c.wlr_output_layout, root: *c.wlr_scene_tree, lookup: render.Lookup, post: Post, cube: ?Cube, sprites: []const Sprite, ghosts: []const Ghost) bool {
        if (c.eglMakeCurrent(self.display, c.EGL_NO_SURFACE, c.EGL_NO_SURFACE, self.context) == 0) return false;
        defer _ = c.eglMakeCurrent(self.display, c.EGL_NO_SURFACE, c.EGL_NO_SURFACE, c.EGL_NO_CONTEXT);

        var state: c.wlr_output_state = undefined;
        c.wlr_output_state_init(&state);
        defer c.wlr_output_state_finish(&state);
        // The output's own swapchain (wlroots keeps it there and re-creates it when the mode changes);
        // a fresh one every frame would leak all its buffers.
        if (!c.wlr_output_configure_primary_swapchain(output, &state, &output.*.swapchain)) return false;
        const buffer = c.wlr_swapchain_acquire(output.*.swapchain) orelse return false;
        defer c.wlr_buffer_unlock(buffer);
        const out_fbo = c.wlr_gles2_renderer_get_buffer_fbo(self.renderer, buffer);
        if (out_fbo == 0) return false;
        const w: i32 = @intCast(buffer.*.width);
        const h: i32 = @intCast(buffer.*.height);

        var box: c.wlr_box = std.mem.zeroes(c.wlr_box);
        c.wlr_output_layout_get_box(layout, output, &box);
        var painter: Painter = .{
            .gfx = self,
            .w = @floatFromInt(w),
            .h = @floatFromInt(h),
            .ox = @floatFromInt(box.x),
            .oy = @floatFromInt(box.y),
            .scale = output.*.scale,
        };

        var painter_fbo = out_fbo;
        const use_scene = post.active();
        if (use_scene) {
            if (!self.ensureScene(w, h)) return false;
            c.glBindFramebuffer(c.GL_FRAMEBUFFER, self.scene_fbo);
            painter_fbo = self.scene_fbo;
        } else {
            c.glBindFramebuffer(c.GL_FRAMEBUFFER, out_fbo);
        }
        c.glViewport(0, 0, w, h);
        c.glDisable(c.GL_SCISSOR_TEST);
        c.glClearColor(0, 0, 0, 1);
        c.glClear(c.GL_COLOR_BUFFER_BIT);
        c.glEnable(c.GL_BLEND);
        c.glBlendFunc(c.GL_ONE, c.GL_ONE_MINUS_SRC_ALPHA);
        c.glEnableVertexAttribArray(0);
        c.glEnableVertexAttribArray(1);
        painter.fbo = painter_fbo;
        if (cube) |cb| {
            self.drawCube(&painter, lookup, root, cb, painter_fbo, w, h);
        } else {
            render.walk(&painter, lookup, &root.node, 0, 0, null);
        }
        self.drawGhosts(&painter, ghosts);
        self.drawSprites(&painter, sprites);

        if (use_scene) {
            c.glBindFramebuffer(c.GL_FRAMEBUFFER, out_fbo);
            c.glViewport(0, 0, w, h);
            c.glDisable(c.GL_BLEND);
            c.glUseProgram(self.post.id);
            c.glUniform2f(self.post.size, 1, 1);
            c.glActiveTexture(c.GL_TEXTURE0);
            c.glBindTexture(c.GL_TEXTURE_2D, self.scene_tex);
            c.glUniform1i(self.post.tex, 0);
            c.glUniform1f(self.post.zoom, post.zoom);
            c.glUniform2f(self.post.focus, post.fx, post.fy);
            c.glUniformMatrix3fv(self.post.matrix, 1, c.GL_FALSE, &post.m);
            c.glUniform3f(self.post.offset, post.off[0], post.off[1], post.off[2]);
            c.glUniform1f(self.post.aspect, @as(f32, @floatFromInt(w)) / @as(f32, @floatFromInt(h)));
            c.glUniform4f(self.post.lens, post.lens_x, post.lens_y, post.lens_r, post.lens_zoom);
            var rip = std.mem.zeroes([Post.max_ripples][4]f32);
            for (0..post.ripple_count) |i| rip[i] = post.ripples[i];
            c.glUniform4fv(self.post.ripple, Post.max_ripples, &rip[0][0]);
            if (self.prev_output != output) {
                self.prev_output = output;
                self.prev_valid = false;
            }
            if (self.prev_w != w or self.prev_h != h) {
                if (self.prev_tex != 0) c.glDeleteTextures(1, &self.prev_tex);
                self.prev_tex = makeTexture(w, h);
                self.prev_w = w;
                self.prev_h = h;
                self.prev_valid = false;
                // makeTexture bound the new one: the scene is the shader's input on this unit.
                c.glBindTexture(c.GL_TEXTURE_2D, self.scene_tex);
            }
            const blend: f32 = if (self.prev_valid) post.motion else 0;
            c.glUniform1f(self.post.motion, blend);
            c.glUniform1i(self.post.prev, 1);
            c.glActiveTexture(c.GL_TEXTURE1);
            c.glBindTexture(c.GL_TEXTURE_2D, self.prev_tex);
            c.glActiveTexture(c.GL_TEXTURE0);
            // One quad over the whole output; positions are in 0..1 here (u_size is 1x1).
            const quad = [_]Vertex{
                .{ .x = 0, .y = 0, .u = 0, .v = 0 }, .{ .x = 1, .y = 0, .u = 1, .v = 0 }, .{ .x = 0, .y = 1, .u = 0, .v = 1 },
                .{ .x = 1, .y = 0, .u = 1, .v = 0 }, .{ .x = 1, .y = 1, .u = 1, .v = 1 }, .{ .x = 0, .y = 1, .u = 0, .v = 1 },
            };
            c.glVertexAttribPointer(0, 2, c.GL_FLOAT, c.GL_FALSE, @sizeOf(Vertex), &quad[0].x);
            c.glVertexAttribPointer(1, 2, c.GL_FLOAT, c.GL_FALSE, @sizeOf(Vertex), &quad[0].u);
            c.glDrawArrays(c.GL_TRIANGLES, 0, 6);
            // Keep this frame for the next one's motion blur.
            c.glBindTexture(c.GL_TEXTURE_2D, self.prev_tex);
            c.glCopyTexSubImage2D(c.GL_TEXTURE_2D, 0, 0, 0, 0, 0, w, h);
            self.prev_valid = true;
        } else {
            self.prev_valid = false;
        }
        c.glDisableVertexAttribArray(0);
        c.glDisableVertexAttribArray(1);
        c.glBindTexture(c.GL_TEXTURE_2D, 0);
        c.glUseProgram(0);
        c.glBindFramebuffer(c.GL_FRAMEBUFFER, 0);
        // The buffer goes to the display next: everything drawn must be done first.
        c.glFinish();

        // The software cursor (when the output has no hardware one) is drawn by wlroots on top.
        if (c.wlr_renderer_begin_buffer_pass(self.renderer, buffer, null)) |pass| {
            var full: c.pixman_region32_t = undefined;
            c.pixman_region32_init_rect(&full, 0, 0, @intCast(w), @intCast(h));
            defer c.pixman_region32_fini(&full);
            c.wlr_output_add_software_cursors_to_render_pass(output, pass, &full);
            if (!c.wlr_render_pass_submit(pass)) return false;
        }
        c.wlr_output_state_set_buffer(&state, buffer);
        extras.applyGamma(output, &state);
        return c.wlr_output_commit_state(output, &state);
    }
};

/// The cube: each visible face is the scene drawn with only that workspace's windows, put on a turning prism.
/// A flat change between two workspaces: each is drawn to its own texture, and the two are shown as slid, scaled
/// or turned rectangles.
fn drawSwitchImpl(self: *Gfx, painter: *Painter, lookup: render.Lookup, root: *c.wlr_scene_tree, cb: Cube, target: c.GLuint, w: i32, h: i32) void {
    var faces: [2]cube_mod.Face = undefined;
    const shown = cube_mod.transition(cb.style.?, cb.from, cb.to, cb.forward, cb.progress, &faces);
    for (faces[0..shown]) |f| {
        if (f.index >= 9 or !self.ensureFace(f.index, w, h)) return;
    }
    for (faces[0..shown]) |f| {
        c.glBindFramebuffer(c.GL_FRAMEBUFFER, self.face_fbo[f.index]);
        c.glViewport(0, 0, w, h);
        c.glClearColor(0, 0, 0, 1);
        c.glClear(c.GL_COLOR_BUFFER_BIT);
        c.glEnable(c.GL_BLEND);
        painter.fbo = self.face_fbo[f.index];
        cb.filter(f.index);
        render.walk(painter, lookup, &root.node, 0, 0, null);
        cb.filter(null);
    }
    painter.fbo = target;
    c.glBindFramebuffer(c.GL_FRAMEBUFFER, target);
    c.glViewport(0, 0, w, h);
    c.glClearColor(0, 0, 0, 1);
    c.glClear(c.GL_COLOR_BUFFER_BIT);
    c.glEnable(c.GL_BLEND);
    c.glBlendFunc(c.GL_ONE, c.GL_ONE_MINUS_SRC_ALPHA);
    c.glUseProgram(self.persp.id);
    c.glUniform3f(self.persp.tint, 1, 1, 1);
    c.glActiveTexture(c.GL_TEXTURE0);
    c.glUniform1i(self.persp.tex, 0);
    c.glUniform1f(self.persp.has_alpha, 0);
    for (faces[0..shown]) |f| {
        c.glBindTexture(c.GL_TEXTURE_2D, self.face_tex[f.index]);
        c.glUniform1f(self.persp.alpha, f.light);
        const Pv = extern struct { x: f32, y: f32, z: f32, w: f32, u: f32, v: f32 };
        var quad: [6]Pv = undefined;
        const order = [6]usize{ 0, 1, 2, 1, 3, 2 };
        for (order, 0..) |q, i| {
            const cv = f.corners[q];
            quad[i] = .{ .x = cv.x, .y = cv.y, .z = 0, .w = cv.w, .u = cv.u, .v = cv.v };
        }
        c.glVertexAttribPointer(0, 4, c.GL_FLOAT, c.GL_FALSE, @sizeOf(Pv), &quad[0].x);
        c.glVertexAttribPointer(1, 2, c.GL_FLOAT, c.GL_FALSE, @sizeOf(Pv), &quad[0].u);
        c.glDrawArrays(c.GL_TRIANGLES, 0, 6);
    }
}

fn drawCubeImpl(self: *Gfx, painter: *Painter, lookup: render.Lookup, root: *c.wlr_scene_tree, cb: Cube, target: c.GLuint, w: i32, h: i32) void {
    // `cube_mod.faces` needs three faces or more; the workspace count can drop (a reloaded config) while a turn is on.
    if (cb.style == null and cb.count < 3) return;
    if (cb.style != null) return drawSwitchImpl(self, painter, lookup, root, cb, target, w, h);
    var faces: [9]cube_mod.Face = undefined;
    const count = @min(cb.count, 9);
    const shown = cube_mod.faces(count, cb.pos, @floatFromInt(w), @floatFromInt(h), cb.tilt, false, &faces);
    var mirrors: [9]cube_mod.Face = undefined;
    const mirrored = cube_mod.faces(count, cb.pos, @floatFromInt(w), @floatFromInt(h), cb.tilt, true, &mirrors);
    for (faces[0..shown]) |f| {
        if (!self.ensureFace(f.index, w, h)) continue;
        c.glBindFramebuffer(c.GL_FRAMEBUFFER, self.face_fbo[f.index]);
        c.glViewport(0, 0, w, h);
        c.glClearColor(0, 0, 0, 1);
        c.glClear(c.GL_COLOR_BUFFER_BIT);
        c.glEnable(c.GL_BLEND);
        painter.fbo = self.face_fbo[f.index];
        cb.filter(f.index);
        render.walk(painter, lookup, &root.node, 0, 0, null);
        cb.filter(null);
    }
    painter.fbo = target;
    c.glBindFramebuffer(c.GL_FRAMEBUFFER, target);
    c.glViewport(0, 0, w, h);
    c.glClearColor(0, 0, 0, 1);
    c.glClear(c.GL_COLOR_BUFFER_BIT);
    c.glDisable(c.GL_BLEND);
    c.glUseProgram(self.persp.id);
    c.glUniform3f(self.persp.tint, 1, 1, 1);
    c.glActiveTexture(c.GL_TEXTURE0);
    c.glUniform1i(self.persp.tex, 0);
    c.glUniform1f(self.persp.has_alpha, 0);
    for (faces[0..shown]) |f| {
        c.glBindTexture(c.GL_TEXTURE_2D, self.face_tex[f.index]);
        c.glUniform1f(self.persp.alpha, f.light);
        const Pv = extern struct { x: f32, y: f32, z: f32, w: f32, u: f32, v: f32 };
        var quad: [6]Pv = undefined;
        const order = [6]usize{ 0, 1, 2, 1, 3, 2 };
        for (order, 0..) |q, i| {
            const cv = f.corners[q];
            quad[i] = .{ .x = cv.x, .y = cv.y, .z = 0, .w = cv.w, .u = cv.u, .v = cv.v };
        }
        c.glVertexAttribPointer(0, 4, c.GL_FLOAT, c.GL_FALSE, @sizeOf(Pv), &quad[0].x);
        c.glVertexAttribPointer(1, 2, c.GL_FLOAT, c.GL_FALSE, @sizeOf(Pv), &quad[0].u);
        c.glDrawArrays(c.GL_TRIANGLES, 0, 6);
    }
    // The top of the prism, when it is tipped far enough to be seen.
    var cap: [27]cube_mod.Vertex = undefined;
    const cap_n = cube_mod.topCap(count, cb.pos, @floatFromInt(w), @floatFromInt(h), cb.tilt, &cap);
    if (cap_n > 0) {
        if (self.cap_tex == 0) self.cap_tex = Gfx.makeSolid(34, 42, 62);
        c.glBindTexture(c.GL_TEXTURE_2D, self.cap_tex);
        c.glUniform1f(self.persp.alpha, 1);
        c.glUniform1f(self.persp.has_alpha, 0);
        const Pv = extern struct { x: f32, y: f32, z: f32, w: f32, u: f32, v: f32 };
        var quad: [27]Pv = undefined;
        for (0..cap_n) |i| quad[i] = .{ .x = cap[i].x, .y = cap[i].y, .z = 0, .w = cap[i].w, .u = cap[i].u, .v = cap[i].v };
        c.glVertexAttribPointer(0, 4, c.GL_FLOAT, c.GL_FALSE, @sizeOf(Pv), &quad[0].x);
        c.glVertexAttribPointer(1, 2, c.GL_FLOAT, c.GL_FALSE, @sizeOf(Pv), &quad[0].u);
        c.glDrawArrays(c.GL_TRIANGLES, 0, @intCast(cap_n));
    }
    // The floor reflection: the same faces mirrored below, faint.
    c.glEnable(c.GL_BLEND);
    c.glBlendFunc(c.GL_ONE, c.GL_ONE_MINUS_SRC_ALPHA);
    for (mirrors[0..mirrored]) |f| {
        if (self.face_tex[f.index] == 0) continue;
        c.glBindTexture(c.GL_TEXTURE_2D, self.face_tex[f.index]);
        c.glUniform1f(self.persp.alpha, f.light * 0.22);
        c.glUniform1f(self.persp.has_alpha, 0);
        const Pv = extern struct { x: f32, y: f32, z: f32, w: f32, u: f32, v: f32 };
        var quad: [6]Pv = undefined;
        const order = [6]usize{ 0, 1, 2, 1, 3, 2 };
        for (order, 0..) |q, i| {
            const cv = f.corners[q];
            quad[i] = .{ .x = cv.x, .y = cv.y, .z = 0, .w = cv.w, .u = cv.u, .v = cv.v };
        }
        c.glVertexAttribPointer(0, 4, c.GL_FLOAT, c.GL_FALSE, @sizeOf(Pv), &quad[0].x);
        c.glVertexAttribPointer(1, 2, c.GL_FLOAT, c.GL_FALSE, @sizeOf(Pv), &quad[0].u);
        c.glDrawArrays(c.GL_TRIANGLES, 0, 6);
    }
}

/// The scene walker's painter for GL: a quad (or, for a warped window, a grid) per rectangle and texture.
const Painter = struct {
    gfx: *Gfx,
    /// The output's size in pixels, its place in the layout, its scale.
    w: f32,
    h: f32,
    ox: f32,
    oy: f32,
    scale: f32,
    /// The framebuffer being drawn to (blurring switches away from it and back).
    fbo: c.GLuint = 0,

    /// Blurs what has been drawn so far inside the box (output pixels) and puts the result back, so a
    /// translucent window drawn next lies on a frosted background.
    fn blurBehind(self: *const Painter, bx0: f32, by0: f32, bx1: f32, by1: f32) void {
        const g = self.gfx;
        const iw: i32 = @intFromFloat(self.w);
        const ih: i32 = @intFromFloat(self.h);
        // Clamped as floats first: a window far off screen, or a wobble that went to infinity or NaN, must not
        // overflow the integer conversion (a NaN clamps to the lower bound).
        const x0: i32 = @intFromFloat(std.math.clamp(@floor(bx0), 0, self.w - 1));
        const y0: i32 = @intFromFloat(std.math.clamp(@floor(by0), 0, self.h - 1));
        const x1: i32 = @intFromFloat(std.math.clamp(@ceil(bx1), 1, self.w));
        const y1: i32 = @intFromFloat(std.math.clamp(@ceil(by1), 1, self.h));
        const rw = x1 - x0;
        const rh = y1 - y0;
        if (rw < 8 or rh < 8) return;
        if (!g.ensureBlur(iw, ih)) {
            // No blur on this driver at this size; `ensureBlur` left its own target bound, so go back to the frame.
            c.glBindFramebuffer(c.GL_FRAMEBUFFER, self.fbo);
            return;
        }
        c.glDisable(c.GL_BLEND);
        // The frame so far, into the copy.
        c.glBindFramebuffer(c.GL_FRAMEBUFFER, self.fbo);
        c.glBindTexture(c.GL_TEXTURE_2D, g.blur_src);
        c.glCopyTexSubImage2D(c.GL_TEXTURE_2D, 0, x0, y0, x0, y0, rw, rh);

        const fw: f32 = self.w;
        const fh: f32 = self.h;
        const hw: i32 = @divTrunc(rw, 2);
        const hh: i32 = @divTrunc(rh, 2);
        // Where the region sits in the full-size copy and in the half-size targets (which start at their corner).
        const src_u0 = @as(f32, @floatFromInt(x0)) / fw;
        const src_v0 = @as(f32, @floatFromInt(y0)) / fh;
        const src_u1 = @as(f32, @floatFromInt(x1)) / fw;
        const src_v1 = @as(f32, @floatFromInt(y1)) / fh;
        const half_w: f32 = @floatFromInt(@divTrunc(iw, 2) + 1);
        const half_h: f32 = @floatFromInt(@divTrunc(ih, 2) + 1);
        const hu1 = @as(f32, @floatFromInt(hw)) / half_w;
        const hv1 = @as(f32, @floatFromInt(hh)) / half_h;

        c.glUseProgram(g.blur.id);
        c.glUniform2f(g.blur.size, 1, 1);
        c.glUniform1i(g.blur.tex, 0);
        c.glActiveTexture(c.GL_TEXTURE0);
        var from: c.GLuint = g.blur_src;
        var which: usize = 0;
        var pass: u32 = 0;
        while (pass < g.blur_passes * 2) : (pass += 1) {
            const horizontal = pass % 2 == 0;
            const first = pass == 0;
            c.glBindFramebuffer(c.GL_FRAMEBUFFER, g.blur_fbo[which]);
            c.glViewport(0, 0, hw, hh);
            c.glBindTexture(c.GL_TEXTURE_2D, from);
            // The first pass reads the full-size copy (so it also halves the size); the rest read half-size targets.
            const u0r: f32 = if (first) src_u0 else 0;
            const v0r: f32 = if (first) src_v0 else 0;
            const u1r: f32 = if (first) src_u1 else hu1;
            const v1r: f32 = if (first) src_v1 else hv1;
            const texel_w: f32 = if (first) 1.0 / fw else 1.0 / half_w;
            const texel_h: f32 = if (first) 1.0 / fh else 1.0 / half_h;
            c.glUniform2f(g.blur.step, if (horizontal) texel_w * 1.5 else 0, if (horizontal) 0 else texel_h * 1.5);
            c.glUniform4f(g.blur.clamp, u0r + texel_w * 0.5, v0r + texel_h * 0.5, u1r - texel_w * 0.5, v1r - texel_h * 0.5);
            const quad = [_]Vertex{
                .{ .x = 0, .y = 0, .u = u0r, .v = v0r }, .{ .x = 1, .y = 0, .u = u1r, .v = v0r }, .{ .x = 0, .y = 1, .u = u0r, .v = v1r },
                .{ .x = 1, .y = 0, .u = u1r, .v = v0r }, .{ .x = 1, .y = 1, .u = u1r, .v = v1r }, .{ .x = 0, .y = 1, .u = u0r, .v = v1r },
            };
            c.glVertexAttribPointer(0, 2, c.GL_FLOAT, c.GL_FALSE, @sizeOf(Vertex), &quad[0].x);
            c.glVertexAttribPointer(1, 2, c.GL_FLOAT, c.GL_FALSE, @sizeOf(Vertex), &quad[0].u);
            c.glDrawArrays(c.GL_TRIANGLES, 0, 6);
            from = g.blur_tex[which];
            which = 1 - which;
        }
        // Back to the frame: the blurred region over the original.
        c.glBindFramebuffer(c.GL_FRAMEBUFFER, self.fbo);
        c.glViewport(0, 0, iw, ih);
        c.glUseProgram(g.tex.id);
        c.glUniform3f(g.tex.tint, 1, 1, 1);
        c.glUniform2f(g.tex.size, self.w, self.h);
        c.glUniform1f(g.tex.alpha, 1);
        c.glUniform1f(g.tex.has_alpha, 0);
        c.glUniform1i(g.tex.tex, 0);
        c.glBindTexture(c.GL_TEXTURE_2D, from);
        const fx0: f32 = @floatFromInt(x0);
        const fy0: f32 = @floatFromInt(y0);
        const fx1: f32 = @floatFromInt(x1);
        const fy1: f32 = @floatFromInt(y1);
        const quad = [_]Vertex{
            .{ .x = fx0, .y = fy0, .u = 0, .v = 0 }, .{ .x = fx1, .y = fy0, .u = hu1, .v = 0 }, .{ .x = fx0, .y = fy1, .u = 0, .v = hv1 },
            .{ .x = fx1, .y = fy0, .u = hu1, .v = 0 }, .{ .x = fx1, .y = fy1, .u = hu1, .v = hv1 }, .{ .x = fx0, .y = fy1, .u = 0, .v = hv1 },
        };
        c.glVertexAttribPointer(0, 2, c.GL_FLOAT, c.GL_FALSE, @sizeOf(Vertex), &quad[0].x);
        c.glVertexAttribPointer(1, 2, c.GL_FLOAT, c.GL_FALSE, @sizeOf(Vertex), &quad[0].u);
        c.glDrawArrays(c.GL_TRIANGLES, 0, 6);
        c.glEnable(c.GL_BLEND);
    }

    /// Layout coordinates (after the window transform) to output pixels.
    fn dev(self: *const Painter, x: f32, y: f32, xf: ?Xf) [2]f32 {
        var px = x;
        var py = y;
        if (xf) |t| {
            px = t.ax + (x - t.ax) * t.scale + t.tx;
            py = t.ay + (y - t.ay) * t.scale + t.ty;
        }
        return .{ (px - self.ox) * self.scale, (py - self.oy) * self.scale };
    }

    /// A soft rounded box of light or dark around a window (its shadow, its glow), device pixels; `hole` stays clear.
    fn softBox(self: *const Painter, box: [4]f32, hole: [4]f32, radius: f32, sigma: f32, color: [4]f32) void {
        const prog = self.gfx.shadow orelse return;
        const pad = sigma * 1.2 + 2;
        const x0 = box[0] - pad;
        const y0 = box[1] - pad;
        const x1 = box[2] + pad;
        const y1 = box[3] + pad;
        c.glUseProgram(prog.id);
        c.glUniform2f(prog.size, self.w, self.h);
        c.glUniform4f(prog.box, box[0], box[1], box[2], box[3]);
        c.glUniform4f(prog.hole, hole[0], hole[1], hole[2], hole[3]);
        c.glUniform1f(prog.radius, radius);
        c.glUniform1f(prog.sigma, sigma);
        c.glUniform4f(prog.color, color[0], color[1], color[2], color[3]);
        const quad = [_]Vertex{
            .{ .x = x0, .y = y0, .u = 0, .v = 0 }, .{ .x = x1, .y = y0, .u = 0, .v = 0 }, .{ .x = x0, .y = y1, .u = 0, .v = 0 },
            .{ .x = x1, .y = y0, .u = 0, .v = 0 }, .{ .x = x1, .y = y1, .u = 0, .v = 0 }, .{ .x = x0, .y = y1, .u = 0, .v = 0 },
        };
        c.glVertexAttribPointer(0, 2, c.GL_FLOAT, c.GL_FALSE, @sizeOf(Vertex), &quad[0].x);
        c.glVertexAttribPointer(1, 2, c.GL_FLOAT, c.GL_FALSE, @sizeOf(Vertex), &quad[0].u);
        c.glDrawArrays(c.GL_TRIANGLES, 0, 6);
    }

    /// Drawn before a window: its shadow, then its glow.
    pub fn underWindow(self: *const Painter, xf: Xf) void {
        const look = xf.look orelse return;
        if (xf.warp != null or xf.deform != null) return;
        const p0 = self.dev(look.x, look.y, xf);
        const p1 = self.dev(look.x + look.w, look.y + look.h, xf);
        const s = self.scale * xf.scale;
        const hole = [4]f32{ p0[0], p0[1], p1[0], p1[1] };
        if (look.shadow_alpha > 0 and look.shadow_size > 0) {
            const dy = look.shadow_dy * s;
            self.softBox(.{ p0[0], p0[1] + dy, p1[0], p1[1] + dy }, hole, look.radius * s, look.shadow_size * s, .{ 0, 0, 0, look.shadow_alpha * xf.alpha });
        }
        if (look.glow[3] > 0 and look.glow_size > 0) {
            self.softBox(hole, hole, look.radius * s, look.glow_size * s, .{ look.glow[0], look.glow[1], look.glow[2], look.glow[3] * xf.alpha });
        }
    }

    /// A solid rectangle (a shadow, a border) of a window that is bent: it is bent with the window.
    fn rectBent(self: *const Painter, x: f32, y: f32, w: f32, h: f32, color: [4]f32, xf: Xf) void {
        const cells = 8;
        var verts: [cells * cells * 6]Vertex = undefined;
        var n: usize = 0;
        const deform = xf.deform.?;
        const k: f32 = @floatFromInt(cells);
        for (0..cells) |j| {
            for (0..cells) |i| {
                const fi: f32 = @floatFromInt(i);
                const fj: f32 = @floatFromInt(j);
                const corners = [4][2]f32{ .{ fi / k, fj / k }, .{ (fi + 1) / k, fj / k }, .{ fi / k, (fj + 1) / k }, .{ (fi + 1) / k, (fj + 1) / k } };
                var v: [4]Vertex = undefined;
                for (corners, 0..) |cn, q| {
                    const m = deform.map(x + cn[0] * w, y + cn[1] * h);
                    const p = self.dev(m[0], m[1], xf);
                    v[q] = .{ .x = p[0], .y = p[1], .u = 0, .v = 0 };
                }
                for ([6]usize{ 0, 1, 2, 1, 3, 2 }) |t| {
                    verts[n] = v[t];
                    n += 1;
                }
            }
        }
        const g = self.gfx;
        const a = xf.alpha;
        c.glUseProgram(g.solid.id);
        c.glUniform2f(g.solid.size, self.w, self.h);
        c.glUniform4f(g.solid.color, color[0] * a, color[1] * a, color[2] * a, color[3] * a);
        c.glVertexAttribPointer(0, 2, c.GL_FLOAT, c.GL_FALSE, @sizeOf(Vertex), &verts[0].x);
        c.glVertexAttribPointer(1, 2, c.GL_FLOAT, c.GL_FALSE, @sizeOf(Vertex), &verts[0].u);
        c.glDrawArrays(c.GL_TRIANGLES, 0, @intCast(n));
    }

    pub fn rect(self: *const Painter, x: f32, y: f32, w: f32, h: f32, color: [4]f32, xf: ?Xf) void {
        const a: f32 = if (xf) |t| t.alpha else 1;
        if (xf != null and xf.?.deform != null) return self.rectBent(x, y, w, h, color, xf.?);
        const p0 = self.dev(x, y, xf);
        const p1 = self.dev(x + w, y + h, xf);
        const g = self.gfx;
        c.glUseProgram(g.solid.id);
        c.glUniform2f(g.solid.size, self.w, self.h);
        c.glUniform4f(g.solid.color, color[0] * a, color[1] * a, color[2] * a, color[3] * a);
        const quad = [_]Vertex{
            .{ .x = p0[0], .y = p0[1], .u = 0, .v = 0 }, .{ .x = p1[0], .y = p0[1], .u = 0, .v = 0 }, .{ .x = p0[0], .y = p1[1], .u = 0, .v = 0 },
            .{ .x = p1[0], .y = p0[1], .u = 0, .v = 0 }, .{ .x = p1[0], .y = p1[1], .u = 0, .v = 0 }, .{ .x = p0[0], .y = p1[1], .u = 0, .v = 0 },
        };
        c.glVertexAttribPointer(0, 2, c.GL_FLOAT, c.GL_FALSE, @sizeOf(Vertex), &quad[0].x);
        c.glVertexAttribPointer(1, 2, c.GL_FLOAT, c.GL_FALSE, @sizeOf(Vertex), &quad[0].u);
        c.glDrawArrays(c.GL_TRIANGLES, 0, 6);
    }

    /// A texture through a wobbly window's mesh: the quad becomes a grid, each corner displaced.
    fn drawWarped(self: *const Painter, xf: Xf, x: f32, y: f32, w: f32, h: f32, uv: [4]f32, turned: c.enum_wl_output_transform) void {
        // A bent window (an animation style) needs a finer grid than a wobbling one.
        const max_cells = 16;
        const cells: usize = if (xf.deform != null) max_cells else 8;
        var verts: [max_cells * max_cells * 6]Vertex = undefined;
        var n: usize = 0;
        for (0..cells) |j| {
            for (0..cells) |i| {
                const fi: f32 = @floatFromInt(i);
                const fj: f32 = @floatFromInt(j);
                const k: f32 = @floatFromInt(cells);
                const corners = [4][2]f32{ .{ fi / k, fj / k }, .{ (fi + 1) / k, fj / k }, .{ fi / k, (fj + 1) / k }, .{ (fi + 1) / k, (fj + 1) / k } };
                var v: [4]Vertex = undefined;
                for (corners, 0..) |cn, q| {
                    const lx = x + cn[0] * w;
                    const ly = y + cn[1] * h;
                    const p = if (xf.deform) |deform| blk: {
                        const m = deform.map(lx, ly);
                        break :blk self.dev(m[0], m[1], xf);
                    } else blk: {
                        const d = xf.warp.?.at(lx, ly);
                        break :blk self.dev(lx + d[0], ly + d[1], xf);
                    };
                    v[q] = texturedVertex(p[0], p[1], uv, turned, cn[0], cn[1]);
                }
                const tri = [6]usize{ 0, 1, 2, 1, 3, 2 };
                for (tri) |t| {
                    verts[n] = v[t];
                    n += 1;
                }
            }
        }
        c.glVertexAttribPointer(0, 2, c.GL_FLOAT, c.GL_FALSE, @sizeOf(Vertex), &verts[0].x);
        c.glVertexAttribPointer(1, 2, c.GL_FLOAT, c.GL_FALSE, @sizeOf(Vertex), &verts[0].u);
        c.glDrawArrays(c.GL_TRIANGLES, 0, @intCast(n));
    }

    pub fn texture(self: *const Painter, sb: *c.wlr_scene_buffer, tex: *c.wlr_texture, x: f32, y: f32, w: f32, h: f32, xf: ?Xf) void {
        if (!c.wlr_texture_is_gles2(tex)) return;
        if (xf != null and xf.?.blur) {
            var b0 = self.dev(x, y, xf);
            var b1 = self.dev(x + w, y + h, xf);
            if (xf.?.blur_rect) |br| {
                // Only behind the window itself, not behind its shadow.
                const r0 = self.dev(br[0], br[1], xf);
                const r1 = self.dev(br[0] + br[2], br[1] + br[3], xf);
                b0 = .{ @max(b0[0], r0[0]), @max(b0[1], r0[1]) };
                b1 = .{ @min(b1[0], r1[0]), @min(b1[1], r1[1]) };
            }
            if (b1[0] > b0[0] and b1[1] > b0[1]) self.blurBehind(b0[0], b0[1], b1[0], b1[1]);
        }
        var attribs: c.wlr_gles2_texture_attribs = std.mem.zeroes(c.wlr_gles2_texture_attribs);
        c.wlr_gles2_texture_get_attribs(tex, &attribs);
        const g = self.gfx;
        var prog = if (attribs.target == c.GL_TEXTURE_EXTERNAL_OES) (g.ext orelse return) else g.tex;
        // Rounded corners: only for an ordinary texture of a window that is not bent.
        const look: ?anim.Look = if (xf) |t| t.look else null;
        const rounded = look != null and look.?.radius > 0 and xf.?.warp == null and xf.?.deform == null and attribs.target != c.GL_TEXTURE_EXTERNAL_OES and g.round != null;
        if (rounded) prog = g.round.?;
        c.glUseProgram(prog.id);
        c.glUniform2f(prog.size, self.w, self.h);
        if (rounded) {
            const l = look.?;
            const q0 = self.dev(l.x, l.y, xf);
            const q1 = self.dev(l.x + l.w, l.y + l.h, xf);
            c.glUniform4f(prog.box, q0[0], q0[1], q1[0], q1[1]);
            c.glUniform1f(prog.radius, l.radius * self.scale * xf.?.scale);
        }
        c.glUniform1f(prog.alpha, sb.opacity * (if (xf) |t| t.alpha else 1));
        c.glUniform1f(prog.has_alpha, if (attribs.has_alpha) 1 else 0);
        const shade: f32 = 1 - (if (xf) |t| t.dim else 0);
        c.glUniform3f(prog.tint, shade, shade, shade);
        c.glActiveTexture(c.GL_TEXTURE0);
        c.glBindTexture(attribs.target, attribs.tex);
        c.glTexParameteri(attribs.target, c.GL_TEXTURE_MIN_FILTER, c.GL_LINEAR);
        c.glTexParameteri(attribs.target, c.GL_TEXTURE_MAG_FILTER, c.GL_LINEAR);
        c.glUniform1i(prog.tex, 0);

        // The part of the texture that shows (the whole of it unless the scene buffer crops).
        const tw: f32 = @floatFromInt(tex.*.width);
        const th: f32 = @floatFromInt(tex.*.height);
        var tu0: f32 = 0;
        var tv0: f32 = 0;
        var tu1: f32 = 1;
        var tv1: f32 = 1;
        if (sb.src_box.width > 0 and sb.src_box.height > 0) {
            tu0 = @floatCast(sb.src_box.x / tw);
            tv0 = @floatCast(sb.src_box.y / th);
            tu1 = @floatCast((sb.src_box.x + sb.src_box.width) / tw);
            tv1 = @floatCast((sb.src_box.y + sb.src_box.height) / th);
        }
        if (xf != null and (xf.?.warp != null or xf.?.deform != null)) {
            self.drawWarped(xf.?, x, y, w, h, .{ tu0, tv0, tu1, tv1 }, sb.transform);
            return;
        }
        const p0 = self.dev(x, y, xf);
        const p1 = self.dev(x + w, y + h, xf);
        const uv = [4]f32{ tu0, tv0, tu1, tv1 };
        const a = texturedVertex(p0[0], p0[1], uv, sb.transform, 0, 0);
        const b = texturedVertex(p1[0], p0[1], uv, sb.transform, 1, 0);
        const d = texturedVertex(p0[0], p1[1], uv, sb.transform, 0, 1);
        const e = texturedVertex(p1[0], p1[1], uv, sb.transform, 1, 1);
        const quad = [_]Vertex{ a, b, d, b, e, d };
        c.glVertexAttribPointer(0, 2, c.GL_FLOAT, c.GL_FALSE, @sizeOf(Vertex), &quad[0].x);
        c.glVertexAttribPointer(1, 2, c.GL_FLOAT, c.GL_FALSE, @sizeOf(Vertex), &quad[0].u);
        c.glDrawArrays(c.GL_TRIANGLES, 0, 6);
    }
};

/// Where in a buffer the point (p, q) of the surface is (both 0..1) when the program turned or flipped what it
/// drew (`wl_surface.set_buffer_transform`). The same mapping as wlr_fbox_transform, which the scene uses.
fn bufferPoint(transform: c.enum_wl_output_transform, p: f32, q: f32) [2]f32 {
    return switch (transform) {
        c.WL_OUTPUT_TRANSFORM_90 => .{ 1 - q, p },
        c.WL_OUTPUT_TRANSFORM_180 => .{ 1 - p, 1 - q },
        c.WL_OUTPUT_TRANSFORM_270 => .{ q, 1 - p },
        c.WL_OUTPUT_TRANSFORM_FLIPPED => .{ 1 - p, q },
        c.WL_OUTPUT_TRANSFORM_FLIPPED_90 => .{ q, p },
        c.WL_OUTPUT_TRANSFORM_FLIPPED_180 => .{ p, 1 - q },
        c.WL_OUTPUT_TRANSFORM_FLIPPED_270 => .{ 1 - q, 1 - p },
        else => .{ p, q },
    };
}

/// The corner of a textured shape at screen position (x, y) that shows the surface's point (p, q); `uv` is
/// the part of the buffer in use, as left, top, right, bottom.
fn texturedVertex(x: f32, y: f32, uv: [4]f32, transform: c.enum_wl_output_transform, p: f32, q: f32) Vertex {
    const at = bufferPoint(transform, p, q);
    return .{ .x = x, .y = y, .u = uv[0] + (uv[2] - uv[0]) * at[0], .v = uv[1] + (uv[3] - uv[1]) * at[1] };
}

test "buffer points agree with wlroots for every transform" {
    var transform: c.enum_wl_output_transform = c.WL_OUTPUT_TRANSFORM_NORMAL;
    while (transform <= c.WL_OUTPUT_TRANSFORM_FLIPPED_270) : (transform += 1) {
        for ([_][2]f32{ .{ 0, 0 }, .{ 1, 0 }, .{ 0, 1 }, .{ 0.25, 0.75 } }) |point| {
            const box: c.wlr_fbox = .{ .x = point[0], .y = point[1], .width = 0, .height = 0 };
            var turned: c.wlr_fbox = undefined;
            c.wlr_fbox_transform(&turned, &box, transform, 1, 1);
            const got = bufferPoint(transform, point[0], point[1]);
            try std.testing.expectApproxEqAbs(@as(f32, @floatCast(turned.x)), got[0], 1e-6);
            try std.testing.expectApproxEqAbs(@as(f32, @floatCast(turned.y)), got[1], 1e-6);
        }
    }
}

test "an unchanged frame needs no post pass" {
    const p: Post = .{};
    try std.testing.expect(!p.active());
    try std.testing.expect((Post{ .zoom = 2 }).active());
    try std.testing.expect((Post{ .m = fromRows(.{ -1, 0, 0, 0, -1, 0, 0, 0, -1 }), .off = .{ 1, 1, 1 } }).active());
}

test "a matrix given by rows is stored by columns" {
    const m = fromRows(.{ 1, 2, 3, 4, 5, 6, 7, 8, 9 });
    try std.testing.expectEqual(@as(f32, 2), m[3]);
    try std.testing.expectEqual(@as(f32, 4), m[1]);
}
