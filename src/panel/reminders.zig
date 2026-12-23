// SPDX-License-Identifier: GPL-2.0-or-later
//! Calendar reminders (SPEC.md 5.6). dkde-calendar stores its events in
//! `calendar.toml`; the panel is always running, so it keeps one timer set for
//! the next reminder and sends a desktop notification when it falls due. No
//! cron or init-system timer is involved, and nothing wakes while no reminder
//! is pending.

const std = @import("std");
const glib = @import("glib2");
const gobject = @import("gobject2");
const gio = @import("gio2");
const common = @import("common");

const events = common.events;
const feeds = common.feeds;
const civil = common.civil;
const log = std.log.scoped(.reminders);

/// The longest the timer sleeps. Timers do not count time spent suspended, so
/// waking now and then and comparing with the wall clock catches up after a resume.
const max_sleep_seconds: i64 = 300;

/// A reminder that fell due this long ago or less is still worth showing.
const grace_minutes: i64 = 12 * 60;

pub const Reminders = struct {
    allocator: std.mem.Allocator,
    config: common.Config,
    /// dkde.toml: the optional online calendars (Settings, Online accounts).
    shared: common.Config,
    accounts: feeds.Accounts,
    list: events.List,
    /// The to-dos of calendar.toml: one with a due day and time rings when it falls due.
    todos: common.todos.List,
    timer: c_uint = 0,
    /// Watches the stamp of the online calendars' copies.
    stamp_monitor: ?*gio.FileMonitor = null,
    /// Everything due up to this minute has been sent.
    checked: i64,

    pub fn create(allocator: std.mem.Allocator) !*Reminders {
        const self = try allocator.create(Reminders);
        errdefer allocator.destroy(self);
        common.events.tz_hook = &common.zones.wallToLocal;
        var config = try common.Config.load(allocator, "calendar.toml");
        errdefer config.deinit();
        var shared = try common.Config.load(allocator, "dkde.toml");
        errdefer shared.deinit();
        var accounts = try feeds.loadAccounts(allocator, &shared);
        errdefer accounts.deinit();
        const list = try feeds.loadAll(allocator, &config, accounts.items, feeds.utcToLocal);
        var todo_list = common.todos.load(allocator, &config) catch common.todos.List{ .arena = std.heap.ArenaAllocator.init(allocator), .items = &.{} };
        errdefer todo_list.deinit();
        self.* = .{ .allocator = allocator, .config = config, .shared = shared, .accounts = accounts, .list = list, .todos = todo_list, .checked = startFrom(readChecked(allocator), nowMinutes().minute) };
        self.config.watch(Reminders, onFileChanged, self) catch |err|
            log.warn("calendar not watched: {s}", .{@errorName(err)});
        // An account switched on or off in Settings changes the reminders too.
        self.shared.watch(Reminders, onSharedChanged, self) catch |err|
            log.warn("accounts not watched: {s}", .{@errorName(err)});
        self.watchStamp();
        self.arm();
        return self;
    }

    pub fn destroy(self: *Reminders) void {
        if (self.timer != 0) _ = glib.Source.remove(self.timer);
        if (self.stamp_monitor) |mon| {
            _ = mon.cancel();
            mon.as(gobject.Object).unref();
        }
        self.list.deinit();
        self.todos.deinit();
        self.accounts.deinit();
        self.shared.deinit();
        self.config.deinit();
        self.allocator.destroy(self);
    }

    fn watchStamp(self: *Reminders) void {
        const path = common.paths.userStateFile(self.allocator, feeds.updated_stamp) catch return;
        defer self.allocator.free(path);
        // The folder has to be there for the file to be seen appearing.
        if (std.fs.path.dirname(path)) |dir| common.fsio.makePath(dir) catch {};
        const file = gio.File.newForPath(path);
        defer file.as(gobject.Object).unref();
        const mon = file.monitorFile(.{}, null, null) orelse return log.warn("online calendars not watched", .{});
        self.stamp_monitor = mon;
        _ = gio.FileMonitor.signals.changed.connect(mon, *Reminders, onStampChanged, self, .{});
    }

    fn onStampChanged(_: *gio.FileMonitor, _: *gio.File, _: ?*gio.File, event: gio.FileMonitorEvent, self: *Reminders) callconv(.c) void {
        switch (event) {
            .changes_done_hint, .created, .renamed, .moved_in => self.onFileChanged(),
            else => {},
        }
    }

    const Now = struct { minute: i64, second: i64 };

    fn nowMinutes() Now {
        const dt = glib.DateTime.newNowLocal() orelse return .{ .minute = 0, .second = 0 };
        defer dt.unref();
        const days = civil.daysFromCivil(dt.getYear(), @intCast(dt.getMonth()), @intCast(dt.getDayOfMonth()));
        return .{ .minute = days * 1440 + dt.getHour() * 60 + dt.getMinute(), .second = dt.getSecond() };
    }

    /// dkde.toml changed. It holds many settings; only a change to the online accounts
    /// is worth re-reading the events for.
    fn onSharedChanged(self: *Reminders) void {
        var accounts = feeds.loadAccounts(self.allocator, &self.shared) catch return;
        if (feeds.sameAccounts(self.accounts.items, accounts.items)) {
            accounts.deinit();
            return;
        }
        self.accounts.deinit();
        self.accounts = accounts;
        self.onFileChanged();
    }

    /// The calendar app changed its file, or an online calendar was updated (the
    /// file has reloaded already).
    fn onFileChanged(self: *Reminders) void {
        // What is due now is sent from the old list; an event added with a time
        // already past does not then ring.
        self.fireDue();
        const fresh = feeds.loadAll(self.allocator, &self.config, self.accounts.items, feeds.utcToLocal) catch |err| {
            log.warn("cannot read the events: {s}", .{@errorName(err)});
            return;
        };
        self.list.deinit();
        self.list = fresh;
        if (common.todos.load(self.allocator, &self.config)) |t| {
            self.todos.deinit();
            self.todos = t;
        } else |_| {}
        self.arm();
    }

    fn arm(self: *Reminders) void {
        if (self.timer != 0) {
            _ = glib.Source.remove(self.timer);
            self.timer = 0;
        }
        // Nothing in the 400 days looked at: look again later, or a reminder further
        // away than that is never set.
        var wait: i64 = max_sleep_seconds;
        var next_at: ?i64 = events.nextFire(self.list.items, self.checked, 400);
        if (common.todos.nextDue(self.todos.items, self.checked)) |t| next_at = if (next_at) |n| @min(n, t) else t;
        if (next_at) |next| {
            const now = nowMinutes();
            wait = std.math.clamp((next - now.minute) * 60 - now.second + 1, 1, max_sleep_seconds);
        }
        log.debug("next check in {d} s ({d} events, {d} to-dos)", .{ wait, self.list.items.len, self.todos.items.len });
        self.timer = glib.timeoutAddSeconds(@intCast(wait), onTimer, self);
    }

    fn onTimer(data: ?*anyopaque) callconv(.c) c_int {
        const self: *Reminders = @ptrCast(@alignCast(data.?));
        self.timer = 0; // returning false removes this source
        self.fireDue();
        self.arm();
        return 0;
    }

    fn fireDue(self: *Reminders) void {
        const now = nowMinutes().minute;
        // A clock that ran far ahead and was set right would otherwise keep every
        // reminder silent until real time caught up.
        self.checked = startFrom(self.checked, now);
        // The clock going back (summer time, travel) does not send things again.
        if (now <= self.checked) return;
        const from = @max(self.checked, now - grace_minutes);
        const fires = events.firesBetween(self.allocator, self.list.items, from, now) catch return;
        defer self.allocator.free(fires);
        const twelve = self.config.getBool("view", "twelve-hour", true);
        for (fires) |f| {
            send(&self.list.items[f.event], f.start, now, twelve);
            self.runHook("event", &self.list.items[f.event], f.start, now, twelve);
        }
        const due = common.todos.dueBetween(self.allocator, self.todos.items, from, now) catch &.{};
        defer if (due.len > 0) self.allocator.free(due);
        if (fires.len + due.len > 0) log.debug("{d} event and {d} to-do reminders due", .{ fires.len, due.len });
        for (due) |i| {
            sendTodo(&self.todos.items[i], now, twelve);
            self.runTodoHook(&self.todos.items[i], now, twelve);
        }
        self.checked = now;
        self.writeChecked();
    }

    /// Where to carry on from: where the last run got to, so that what came due
    /// while the panel was not running is still told (`fireDue` limits how far
    /// back). A mark more than a day ahead is a clock that was wrong.
    fn startFrom(saved: ?i64, now: i64) i64 {
        const last = saved orelse return now;
        return if (last > now + 1440) now else last;
    }

    fn readChecked(allocator: std.mem.Allocator) ?i64 {
        const path = common.paths.userStateFile(allocator, "reminders-checked") catch return null;
        defer allocator.free(path);
        const text = (common.fsio.readFile(allocator, path, 64) catch return null) orelse return null;
        defer allocator.free(text);
        return std.fmt.parseInt(i64, std.mem.trim(u8, text, " \n"), 10) catch null;
    }

    fn writeChecked(self: *Reminders) void {
        const path = common.paths.userStateFile(self.allocator, "reminders-checked") catch return;
        defer self.allocator.free(path);
        if (std.fs.path.dirname(path)) |dir| common.fsio.makePath(dir) catch {};
        var buf: [32]u8 = undefined;
        const text = std.fmt.bufPrint(&buf, "{d}\n", .{self.checked}) catch return;
        common.fsio.writeFileAtomic(path, text) catch {};
    }

    /// `text` as it fits in `buf`, cut between characters.
    fn fitted(buf: []u8, text: []const u8) [:0]const u8 {
        var end = @min(text.len, buf.len - 1);
        while (end > 0 and end < text.len and text[end] & 0xc0 == 0x80) end -= 1;
        @memcpy(buf[0..end], text[0..end]);
        buf[end] = 0;
        return buf[0..end :0];
    }

    /// The command a person set in dkde.toml `[reminders] command` (a list: the program and its own arguments), if any.
    /// dkde sends no email or text itself; this is where a person connects msmtp, ntfy, signal-cli or their own script.
    /// The program is started directly (no shell) with four arguments added: the kind ("event" or "task"), the
    /// title, when it is (as in the notification) and the place (empty for a task).
    fn hookCommand(self: *Reminders) ?[][]u8 {
        self.shared.reload() catch {};
        const list = self.shared.getStringList(self.allocator, "reminders", "command") catch return null;
        const l = list orelse return null;
        if (l.len == 0 or l[0].len == 0) {
            common.config.freeStringList(self.allocator, l);
            return null;
        }
        return l;
    }

    fn runHookWith(self: *Reminders, kind: []const u8, title: []const u8, when: []const u8, place: []const u8) void {
        const cmd = self.hookCommand() orelse return;
        defer common.config.freeStringList(self.allocator, cmd);
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(self.allocator);
        for (cmd) |part| argv.append(self.allocator, part) catch return;
        for ([_][]const u8{ kind, title, when, place }) |extra| argv.append(self.allocator, extra) catch return;
        if (!common.appinfo.trySpawn(self.allocator, argv.items, null)) log.warn("the reminder command could not be started: {s}", .{cmd[0]});
    }

    fn runHook(self: *Reminders, kind: []const u8, ev: *const events.Event, start: events.Date, now_minute: i64, twelve: bool) void {
        var wb: [96]u8 = undefined;
        var tb: [8]u8 = undefined;
        var db: [16]u8 = undefined;
        _ = now_minute;
        const when = if (ev.all_day)
            std.fmt.bufPrint(&wb, "{s}, all day", .{events.formatDate(&db, start)}) catch ""
        else
            std.fmt.bufPrint(&wb, "{s} at {s}", .{ events.formatDate(&db, start), events.formatClock(&tb, ev.start, twelve) }) catch "";
        self.runHookWith(kind, ev.title, when, ev.location);
    }

    fn runTodoHook(self: *Reminders, t: *const common.todos.Todo, now_minute: i64, twelve: bool) void {
        _ = now_minute;
        const day = t.due orelse return;
        var wb: [96]u8 = undefined;
        var tb: [8]u8 = undefined;
        var db: [16]u8 = undefined;
        const when = std.fmt.bufPrint(&wb, "{s} at {s}", .{ events.formatDate(&db, day), events.formatClock(&tb, t.due_time orelse 0, twelve) }) catch "";
        self.runHookWith("task", t.title, when, "");
    }

    fn sendTodo(t: *const common.todos.Todo, now_minute: i64, twelve: bool) void {
        var title_buf: [256]u8 = undefined;
        const title = fitted(&title_buf, if (t.title.len > 0) t.title else "Task");
        const day = t.due orelse return;
        var when_buf: [96]u8 = undefined;
        var tb: [8]u8 = undefined;
        var db: [16]u8 = undefined;
        const today = @divFloor(now_minute, 1440);
        const word: []const u8 = switch (day.days() - today) {
            0 => "Today",
            1 => "Tomorrow",
            else => events.formatDate(&db, day),
        };
        const when = std.fmt.bufPrint(&when_buf, "Task due {s} at {s}", .{ word, events.formatClock(&tb, t.due_time orelse 0, twelve) }) catch "Task due";
        var body_buf: [512]u8 = undefined;
        common.notify.send(title, fitted(&body_buf, when), "x-office-calendar");
    }

    fn send(ev: *const events.Event, start: events.Date, now_minute: i64, twelve: bool) void {
        var title_buf: [256]u8 = undefined;
        const title = fitted(&title_buf, if (ev.title.len > 0) ev.title else "Calendar event");

        var when_buf: [64]u8 = undefined;
        var tb: [8]u8 = undefined;
        const today = @divFloor(now_minute, 1440);
        const day_word: []const u8 = switch (start.days() - today) {
            0 => "Today",
            1 => "Tomorrow",
            else => "",
        };
        var db: [16]u8 = undefined;
        const when: []const u8 = if (day_word.len > 0) day_word else events.formatDate(&db, start);
        const when_text = if (ev.all_day)
            std.fmt.bufPrint(&when_buf, "{s}, all day", .{when}) catch ""
        else
            std.fmt.bufPrint(&when_buf, "{s} at {s}", .{ when, events.formatClock(&tb, ev.start, twelve) }) catch "";

        var body_buf: [512]u8 = undefined;
        var long_buf: [1024]u8 = undefined;
        const long = std.fmt.bufPrint(&long_buf, "{s}{s}{s}", .{ when_text, if (ev.location.len > 0) "\n" else "", ev.location[0..@min(ev.location.len, 900)] }) catch when_text;
        const body = fitted(&body_buf, long);
        common.notify.send(title, body, "x-office-calendar");
    }
};

test "reminders carry on from where they were, and long text is cut whole" {
    try std.testing.expectEqual(@as(i64, 100), Reminders.startFrom(null, 100));
    try std.testing.expectEqual(@as(i64, 40), Reminders.startFrom(40, 100));
    try std.testing.expectEqual(@as(i64, 130), Reminders.startFrom(130, 100));
    try std.testing.expectEqual(@as(i64, 100), Reminders.startFrom(100_000, 100));
    var buf: [5]u8 = undefined;
    try std.testing.expectEqualStrings("abc", Reminders.fitted(&buf, "abc\u{e9}f"));
}
