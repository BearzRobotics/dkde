// SPDX-License-Identifier: GPL-2.0-or-later
//! A timer that runs only while a page is on screen. Pages whose state changes without the window (a
//! connection another program adds, a Bluetooth device that connects, a sound device that is plugged in)
//! start it when they are mapped and stop it when they are not: a hidden page costs nothing, and a visible
//! one looks again every few seconds. The page keeps one `Poll` in its own struct.

const glib = @import("glib2");

pub const Poll = struct {
    source: c_uint = 0,
    seconds: c_uint,
    tick: *const fn (*anyopaque) void,
    data: *anyopaque,

    /// Starts the timer (a second call does nothing). Call from the page's map handler.
    pub fn start(self: *Poll) void {
        if (self.source == 0) self.source = glib.timeoutAddSeconds(self.seconds, onTimer, self);
    }

    /// Stops it. Call from the unmap and destroy handlers.
    pub fn stop(self: *Poll) void {
        if (self.source != 0) _ = glib.Source.remove(self.source);
        self.source = 0;
    }

    fn onTimer(data: ?*anyopaque) callconv(.c) c_int {
        const self: *Poll = @ptrCast(@alignCast(data.?));
        self.tick(self.data);
        return 1;
    }
};
