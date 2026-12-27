// SPDX-License-Identifier: GPL-2.0-or-later
//! Pictures that a program names by path (a notification, a tray item, an applet). Any program on the
//! session bus can name one, so a small file that claims enormous dimensions must not be decoded.

const std = @import("std");
const common = @import("common");
const pixbuf = @import("gdkpixbuf2");

/// The most a file may be.
pub const max_bytes = 4 * 1024 * 1024;
/// The most pixels an icon may have (2000 x 2000).
pub const max_pixels = 4_000_000;

pub fn pixelsOk(w: c_int, h: c_int) bool {
    return w > 0 and h > 0 and @as(i64, w) * h <= max_pixels;
}

/// Whether `path` is a plain file of sane size whose header says a sane picture.
pub fn safe(path: [:0]const u8) bool {
    if (!common.fsio.isPlainFileUnder(path, max_bytes)) return false;
    var w: c_int = 0;
    var h: c_int = 0;
    if (pixbuf.Pixbuf.getFileInfo(path.ptr, &w, &h) == null) return false;
    return pixelsOk(w, h);
}

test "the pixel cap" {
    try std.testing.expect(pixelsOk(64, 64));
    try std.testing.expect(pixelsOk(2000, 2000));
    try std.testing.expect(!pixelsOk(30000, 30000));
    try std.testing.expect(!pixelsOk(0, 10));
    try std.testing.expect(!pixelsOk(-1, 10));
}
