// SPDX-License-Identifier: GPL-2.0-or-later
//! The parts of the compositor with no display code in them, for the X11
//! window manager (src/xwm) to share: layout policy, shortcut parsing and
//! the settings file.
pub const layout = @import("layout.zig");
pub const keys = @import("keys.zig");
pub const detached = @import("detached.zig");
pub const config = @import("config.zig");
pub const developer = @import("developer.zig");
pub const place = @import("place.zig");
pub const rules = @import("rules.zig");
pub const geometry = @import("geometry.zig");
pub const anim = @import("anim.zig");
pub const filters = @import("filters.zig");
pub const gesture = @import("gesture.zig");
pub const fx = @import("fx.zig");
pub const cube = @import("cube.zig");
pub const snow = @import("snow.zig");
pub const nightlight = @import("nightlight.zig");
pub const zoomfit = @import("zoomfit.zig");
pub const corners = @import("corners.zig");
pub const shake = @import("shake.zig");
