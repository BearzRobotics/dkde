// SPDX-License-Identifier: GPL-2.0-or-later
//! dkde-calc: the calculator (SPEC.md 5.6), on the lines of the Windows 7
//! calculator, GNOME Calculator, KCalc and Qalculate.
//!
//! - Exact arithmetic on fractions and big numbers (num.zig); an entry is an
//!   expression, a variable (x = 5), a function of one's own (f(x) = x² + 1)
//!   or an equation solved for its unknown (eval.zig). Enter works it out;
//!   "=" is part of what is typed.
//! - Standard, Scientific and Programmer keypads (Alt+1, 2, 3); memory keys;
//!   a preview of the result while typing; errors point at where they are.
//! - Panes: History with variables and functions (Ctrl+H), Unit Conversion
//!   (Ctrl+U, also "5 km in mi" in the entry), Date Calculation (Ctrl+E) and
//!   Graph (Ctrl+G).

const std = @import("std");
const statemerge = @import("statemerge.zig");
const cli = @import("cli");
const gdk = @import("gdk4");
const gio = @import("gio2");
const glib = @import("glib2");
const gobject = @import("gobject2");
const gtk = @import("gtk4");
const common = @import("common");

const num = @import("num.zig");
const eval = @import("eval.zig");
const units = @import("units.zig");
const convert = @import("convert.zig");
const rich = @import("rich.zig");
const dates = @import("dates.zig");
const graph_mod = @import("graph.zig");
const geometry_mod = @import("geometry.zig");
const learn_mod = @import("learn.zig");
const calccli = @import("calccli.zig");
const simplify = @import("simplify.zig");
const formulas = @import("formulas.zig");
const calculus = @import("calculus.zig");
const quantity = @import("quantity.zig");
const rates = @import("rates.zig");
const highlight = @import("highlight.zig");
const mathview = @import("mathview.zig");
const export_session = @import("export.zig");
const evaljob = @import("evaljob.zig");
const steps_mod = @import("steps.zig");
const progsteps = @import("progsteps.zig");
const function_info = @import("function_info.zig");
const pango = @import("pango1");

const t = common.tr;
/// Thousands are grouped with a narrow no-break space, which can never be
/// mistaken for the comma between a function's arguments.
const group_sep = "\u{202F}";

const Mode = enum { standard, scientific, programmer };
const Pane = enum { none, history, units, currency, dates, graph, geometry, formulas, steps, functions };

const Cmd = enum { insert, enter, clear, back, negate, reciprocal, mc, mr, ms, mplus, mminus, plot, fraction };

const Spec = struct {
    label: [:0]const u8,
    insert: []const u8 = "",
    cmd: Cmd = .insert,
    css: ?[:0]const u8 = null,
    tip: ?[:0]const u8 = null,
};

fn k(label: [:0]const u8, insert: []const u8) Spec {
    return .{ .label = label, .insert = insert };
}

fn op(label: [:0]const u8, insert: []const u8) Spec {
    return .{ .label = label, .insert = insert, .css = "dkde-calc-op" };
}

fn cmd(label: [:0]const u8, c: Cmd, tip: ?[:0]const u8) Spec {
    return .{ .label = label, .cmd = c, .css = "dkde-calc-op", .tip = tip };
}

const enter_key: Spec = .{ .label = "⏎", .cmd = .enter, .css = "dkde-calc-enter", .tip = "Work it out (Enter)" };

const standard_keys = [_][5]Spec{
    .{ cmd("C", .clear, "Clear (Esc)"), cmd("⌫", .back, "Delete the last character (BackSpace)"), op("(", "("), op(")", ")"), op("÷", "÷") },
    .{ k("7", "7"), k("8", "8"), k("9", "9"), op("×", "×"), op("√", "√(") },
    .{ k("4", "4"), k("5", "5"), k("6", "6"), op("−", "−"), op("x²", "²") },
    .{ k("1", "1"), k("2", "2"), k("3", "3"), op("+", "+"), op("%", "%") },
    .{ cmd("±", .negate, "Change the sign"), k("0", "0"), k(".", "."), .{ .label = "=", .insert = "=", .css = "dkde-calc-equals" }, enter_key },
    .{ cmd("a/b", .fraction, "Fraction: type the top, press Tab, type the bottom (a number just before the cursor becomes the top)"), op("xʸ", "^"), op("|x|", "abs("), op("π", "π"), cmd("1/x", .reciprocal, "Reciprocal") },
};

const scientific_keys = [_][5]Spec{
    .{ op("sin", "sin("), op("cos", "cos("), op("tan", "tan("), op("π", "π"), op("e", "e") },
    .{ op("asin", "asin("), op("acos", "acos("), op("atan", "atan("), op("x", "x"), op("ans", "ans") },
    .{ op("ln", "ln("), op("log", "log("), op("10ˣ", "10^"), op("eˣ", "e^"), op("xʸ", "^") },
    .{ op("∛", "∛("), op("n!", "!"), op("mod", " mod "), op("|x|", "abs("), cmd("1/x", .reciprocal, "Reciprocal") },
    .{ op("sinh", "sinh("), op("cosh", "cosh("), op("tanh", "tanh("), op(",", ", "), .{ .label = "Plot", .cmd = .plot, .css = "dkde-calc-op", .tip = "Draw the entry as a graph of x" } },
};

const programmer_keys = [_][5]Spec{
    .{ k("A", "A"), k("B", "B"), k("C", "C"), op("And", " and "), op("Or", " or ") },
    .{ k("D", "D"), k("E", "E"), k("F", "F"), op("Xor", " xor "), op("Not", "not ") },
    .{ op("Lsh", " << "), op("Rsh", " >> "), op("RoL", "rol("), op("RoR", "ror("), op("Mod", " mod ") },
};

const memory_keys = [_]Spec{
    cmd("MC", .mc, "Clear the memory"),
    cmd("MR", .mr, "Recall the memory"),
    cmd("MS", .ms, "Store the result in the memory"),
    cmd("M+", .mplus, "Add the result to the memory"),
    cmd("M−", .mminus, "Subtract the result from the memory"),
};

const HistoryItem = struct { expr: []u8, result: []u8 };

/// Fractions, powers and roots drawn typeset (View > Stacked Fractions).
var stacked_on: bool = true;

/// The formula in the entry: a built-in one or one of the user's own.
const Picked = union(enum) { builtin: usize, own: usize };

/// A field of the Formulas pane: a value for one letter.
const Field = struct { calc: *Calc, name: []u8, entry: *gtk.Entry };

const Key = struct { calc: *Calc, spec: *const Spec };

/// The height the window can use on the primary monitor: the screen less the title bar, menu, a panel and some margin.
fn screenRoom() c_int {
    const display = gdk.Display.getDefault() orelse return 600;
    const monitors = display.getMonitors();
    const item = monitors.getItem(0) orelse return 600;
    defer gobject.Object.unref(@ptrCast(@alignCast(item)));
    const monitor: *gdk.Monitor = @ptrCast(@alignCast(item));
    var rect: gdk.Rectangle = undefined;
    monitor.getGeometry(&rect);
    return @max(rect.f_height - 110, 300);
}

const Calc = struct {
    gpa: std.mem.Allocator,
    app: *gtk.Application,
    window: *gtk.ApplicationWindow,
    config: common.Config,
    session: eval.Session,

    entry: *gtk.Entry,
    expr_label: *gtk.Label,
    preview: *gtk.Label,
    /// View > Fraction Results: exact results are shown as a fraction.
    fraction_results: bool = false,
    /// The line being typed (or the result shown), typeset: fractions stacked with a bar.
    echo: *gtk.Box,
    /// The preview's result, typeset, shown in place of the preview label when it has a fraction in it.
    preview_math: *gtk.Box,
    memory_label: *gtk.Label,
    keypad: *gtk.Box,
    bases: *gtk.Box,
    bits: *gtk.Grid,
    side: *gtk.Stack,
    history_list: *gtk.ListBox,
    vars_list: *gtk.ListBox,
    graph: *graph_mod.Graph,
    geometry: *geometry_mod.Geometry,
    /// Made the first time the Learn view is shown: reading every lesson file would slow the start-up.
    learn: ?*learn_mod.Learn = null,
    /// The Learn view beside the panes (View > Learn); it does not replace the pane in view.
    learn_scroll: *gtk.ScrolledWindow,
    learn_open: bool = false,
    /// The Learn view in a window of its own (for a second screen), and the box it sits in there.
    learn_window: ?*gtk.Window = null,
    learn_box: ?*gtk.Box = null,
    formula_list: *gtk.ListBox,
    formula_form: *gtk.Box,
    formula_search: *gtk.SearchEntry,

    /// The entry holds a formula from the Formulas pane: Enter solves it.
    formula: ?Picked = null,
    /// The user's own formulas ("Save Entry as Formula").
    own_formulas: std.ArrayList([]u8) = .empty,
    formula_fields: std.ArrayList(Field) = .empty,
    /// The Formulas pane's Graph button, and what it would draw.
    formula_graph: ?*gtk.Button = null,
    graph_plan: ?struct { expr: []u8, y: []u8, x: []u8 } = null,

    mode: Mode = .standard,
    pane: Pane = .none,
    fn_text_buf: [160]u8 = undefined,
    /// The exact form (2√2) of the result being shown, for the line above the entry.
    exact_tail: ?[]const u8 = null,
    /// The tape of recent entries above the entry (View > Expanded).
    expanded: bool = false,
    tape_scroll: *gtk.ScrolledWindow = undefined,
    tape_list: *gtk.ListBox = undefined,
    /// The tape is at the newest line (set when it changes; scrolling up is free until the next change).
    tape_stick: bool = true,
    tape_timer: c_uint = 0,
    /// The calculator column, scrolled when it is taller than the screen allows.
    left_scroll: *gtk.ScrolledWindow = undefined,
    left_box: *gtk.Box = undefined,
    side_scroll: *gtk.ScrolledWindow = undefined,
    /// The right-click menu of a history line, and which line it is for.
    row_popover: ?*gtk.Popover = null,
    history_scroll: *gtk.ScrolledWindow = undefined,
    row_idle: c_uint = 0,
    row_index: usize = 0,
    angle: eval.Angle = .degrees,
    base: u8 = 10,
    word: u8 = 64,
    style: num.Style = .{ .group_sep = group_sep },

    /// The entry shows a result: typing a digit starts again, an operator goes on.
    fresh: bool = false,
    /// The last result, unformatted (to go on from).
    plain: ?[]u8 = null,
    /// The value of the last result or preview in programmer mode, for the bits.
    int_value: i128 = 0,
    memory: ?eval.Stored = null,
    /// The entry being worked out on another thread that the window waits for.
    pending: ?*evaljob.Pending = null,
    /// Every one still running, given-up ones too.
    jobs: std.ArrayList(*evaljob.Pending) = .empty,
    /// Rate tables replaced while a calculation that may be reading them ran.
    old_rates: std.ArrayList(std.heap.ArenaAllocator) = .empty,
    /// "Working… Cancel", shown for an answer that takes a while.
    busy_bar: ?common.busybar.BusyBar = null,
    busy_covers: ?*gtk.Widget = null,
    previewing: bool = false,
    /// The saved state as this calculator last read or wrote it (see statemerge.zig).
    saved_state: []const u8 = "",
    history: std.ArrayList(HistoryItem) = .empty,
    /// Up and Down in the entry go through the history.
    recall: ?usize = null,
    keys: std.ArrayList(*Key) = .empty,
    /// How many of `keys` belong to the memory row, which is made once: `setMode` frees only the ones after them.
    fixed_keys: usize = 0,
    /// Idle callbacks that rebuild a list; their ids, so that closing the window can take them back.
    vars_idle: c_uint = 0,
    formulas_idle: c_uint = 0,
    bit_buttons: [64]*gtk.Button = undefined,
    base_labels: [4]*gtk.Label = undefined,
    finished: bool = false,
    /// The entry is being set by the calculator, not typed in.
    quiet: bool = false,

    // Unit Conversion.
    unit_category: *gtk.DropDown = undefined,
    unit_from: *gtk.DropDown = undefined,
    unit_to: *gtk.DropDown = undefined,
    unit_value: *gtk.Entry = undefined,
    unit_result: *gtk.Label = undefined,
    // RPN mode: the stack, and where it is shown.
    rpn: bool = false,
    rpn_stack: std.ArrayList(eval.Stored) = .empty,
    rpn_box: *gtk.Box = undefined,
    rpn_labels: [4]*gtk.Label = undefined,
    // Functions.
    fn_search: *gtk.SearchEntry = undefined,
    fn_category: *gtk.DropDown = undefined,
    fn_list: *gtk.ListBox = undefined,
    fn_detail: *gtk.Label = undefined,
    /// The function_info entries the list shows now, in order.
    fn_shown: std.ArrayList(usize) = .empty,
    // Show Work.
    steps_box: *gtk.Box = undefined,
    // Currency.
    cur_from: *gtk.DropDown = undefined,
    cur_to: *gtk.DropDown = undefined,
    cur_value: *gtk.Entry = undefined,
    cur_result: *gtk.Label = undefined,
    cur_status: *gtk.Label = undefined,
    cur_button: *gtk.Button = undefined,
    /// The rates in use, in their own arena (quantity.zig points into it).
    rate_arena: ?std.heap.ArenaAllocator = null,
    /// The fetched rates (in rate_arena) and the ones typed in by hand (strings owned by gpa).
    fetched: []const quantity.Currency = &.{},
    manual: std.ArrayList(quantity.Currency) = .empty,
    cur_manual: *gtk.Entry = undefined,
    updating: bool = false,
    /// The rate fetch in flight; its owner is cleared when the window is destroyed.
    rate_job: ?*RateJob = null,
    /// The Currency pane exists (rates can load before it is built).
    cur_ready: bool = false,
    // Date Calculation.
    date_kind: *gtk.DropDown = undefined,
    date_system: *gtk.DropDown = undefined,
    date_sys: dates.System = .gregorian,
    date_fields: std.ArrayList(*DateField) = .empty,
    date_pages: *gtk.Stack = undefined,
    date_from: *gtk.Entry = undefined,
    date_to: *gtk.Entry = undefined,
    date_start: *gtk.Entry = undefined,
    date_sign: *gtk.DropDown = undefined,
    date_years: *gtk.SpinButton = undefined,
    date_months: *gtk.SpinButton = undefined,
    date_days: *gtk.SpinButton = undefined,
    date_result: *gtk.Label = undefined,

    pub fn create(gpa: std.mem.Allocator, app: *gtk.Application) !*Calc {
        const self = try gpa.create(Calc);
        errdefer gpa.destroy(self);
        self.* = .{
            .gpa = gpa,
            .app = app,
            .window = gtk.ApplicationWindow.new(app),
            .config = try common.Config.load(gpa, "calc.toml"),
            // Its own allocator: copies of it go to other threads and back.
            .session = .{ .gpa = std.heap.c_allocator },
            .entry = gtk.Entry.new(),
            .expr_label = gtk.Label.new(""),
            .preview = gtk.Label.new(""),
            .echo = gtk.Box.new(.vertical, 0),
            .preview_math = gtk.Box.new(.vertical, 0),
            .memory_label = gtk.Label.new(""),
            .keypad = gtk.Box.new(.horizontal, 8),
            .bases = gtk.Box.new(.vertical, 0),
            .bits = gtk.Grid.new(),
            .side = gtk.Stack.new(),
            .history_list = gtk.ListBox.new(),
            .vars_list = gtk.ListBox.new(),
            .graph = undefined,
            .geometry = undefined,
            .learn_scroll = gtk.ScrolledWindow.new(),
            .formula_list = gtk.ListBox.new(),
            .formula_form = gtk.Box.new(.vertical, 6),
            .formula_search = gtk.SearchEntry.new(),
        };
        eval.on_window_thread = true;
        self.graph = try graph_mod.Graph.create(gpa, &self.session);
        self.geometry = try geometry_mod.Geometry.create(gpa, self, useGeometryValue);
        self.readSettings();
        self.loadState();
        self.loadManualRates();
        self.loadRates();
        quantity.today_fn = &todayDays;

        const win = self.window.as(gtk.Window);
        win.setTitle(t("Calculator"));
        win.setDefaultSize(-1, -1);
        self.window.as(gtk.Widget).addCssClass("dkde");
        _ = common.header.create(win, "accessories-calculator", true);

        const menu_bar = self.buildMenus();

        // The display.
        const display = gtk.Box.new(.vertical, 2);
        display.as(gtk.Widget).addCssClass("dkde-calc-screen");
        // The tape: recent entries and answers, oldest at the top (View > Expanded).
        self.tape_scroll = gtk.ScrolledWindow.new();
        self.tape_list = gtk.ListBox.new();
        self.tape_scroll.setChild(self.tape_list.as(gtk.Widget));
        self.tape_scroll.setPolicy(.never, .automatic);
        self.tape_scroll.setMinContentHeight(170);
        const adj = self.tape_scroll.getVadjustment();
        _ = gtk.Adjustment.signals.changed.connect(adj, *Calc, &onTapeSized, self, .{});
        _ = gobject.Object.signals.notify.connect(adj, *Calc, &onTapeNotify, self, .{ .detail = "upper" });
        _ = gobject.Object.signals.notify.connect(adj, *Calc, &onTapeNotify, self, .{ .detail = "page-size" });
        self.tape_list.setSelectionMode(.none);
        self.tape_list.setActivateOnSingleClick(1);
        self.tape_list.as(gtk.Widget).addCssClass("dkde-calc-history");
        _ = gtk.ListBox.signals.row_activated.connect(self.tape_list, *Calc, &onTapeRow, self, .{});
        const tape_click = gtk.GestureClick.new();
        tape_click.as(gtk.GestureSingle).setButton(3);
        _ = gtk.GestureClick.signals.pressed.connect(tape_click, *Calc, &onTapeRightClick, self, .{});
        self.tape_list.as(gtk.Widget).addController(tape_click.as(gtk.EventController));
        self.tape_scroll.as(gtk.Widget).setTooltipText(t("Click a line to use its result."));
        self.tape_scroll.as(gtk.Widget).setVisible(@intFromBool(self.expanded));
        display.append(self.tape_scroll.as(gtk.Widget));
        const top = gtk.Box.new(.horizontal, 6);
        self.memory_label.as(gtk.Widget).addCssClass("dkde-calc-memory");
        self.memory_label.as(gtk.Widget).setTooltipText(t("A value is in the memory"));
        top.append(self.memory_label.as(gtk.Widget));
        self.expr_label.setXalign(1);
        self.expr_label.setEllipsize(.start);
        self.expr_label.setSelectable(1);
        self.expr_label.as(gtk.Widget).setHexpand(1);
        self.expr_label.as(gtk.Widget).addCssClass("dkde-calc-expr");
        top.append(self.expr_label.as(gtk.Widget));
        // RPN: the stack, newest at the bottom, just above the entry.
        self.rpn_box = gtk.Box.new(.vertical, 0);
        for (&self.rpn_labels) |*l| {
            l.* = gtk.Label.new("");
            l.*.setXalign(1);
            l.*.as(gtk.Widget).addCssClass("dkde-calc-expr");
            self.rpn_box.append(l.*.as(gtk.Widget));
        }
        self.rpn_box.as(gtk.Widget).setVisible(@intFromBool(self.rpn));
        display.append(self.rpn_box.as(gtk.Widget));
        display.append(top.as(gtk.Widget));
        self.entry.setAlignment(1);
        self.entry.as(gtk.Widget).addCssClass("dkde-calc-display");
        self.entry.setPlaceholderText("0");
        _ = gtk.Entry.signals.activate.connect(self.entry, *Calc, &onActivate, self, .{});
        _ = gtk.Editable.signals.changed.connect(self.entry.as(gtk.Editable), *Calc, &onChanged, self, .{});
        _ = gobject.Object.signals.notify.connect(self.entry, *Calc, &onCursorMoved, self, .{ .detail = "cursor-position" });
        // Above the entry: what is typed, typeset (a/b as a stacked fraction).
        self.echo.as(gtk.Widget).setHalign(.end);
        self.echo.as(gtk.Widget).setVisible(0);
        self.echo.as(gtk.Widget).addCssClass("dkde-calc-echo");
        display.append(self.echo.as(gtk.Widget));
        _ = gobject.Object.signals.notify.connect(self.entry, *Calc, &onEntryText, self, .{ .detail = "text" });
        display.append(self.entry.as(gtk.Widget));
        self.preview.setXalign(1);
        self.preview.setEllipsize(.end);
        self.preview.setSelectable(1);
        self.preview.as(gtk.Widget).addCssClass("dkde-calc-preview");
        display.append(self.preview.as(gtk.Widget));
        self.preview_math.as(gtk.Widget).setHalign(.end);
        self.preview_math.as(gtk.Widget).setVisible(0);
        display.append(self.preview_math.as(gtk.Widget));
        _ = gobject.Object.signals.notify.connect(self.preview, *Calc, &onPreviewLabel, self, .{ .detail = "label" });

        // Programmer: the value in every base, and its bits.
        self.buildBases();
        self.buildBits();

        const memory = gtk.Grid.new();
        memory.setColumnHomogeneous(1);
        memory.setColumnSpacing(4);
        for (&memory_keys, 0..) |*s, i| {
            const key = self.keyButton(s);
            // The memory row stays one key high; the keypad below takes the room.
            key.setVexpand(0);
            memory.attach(key, @intCast(i), 0, 1, 1);
        }
        self.fixed_keys = self.keys.items.len;

        self.keypad.as(gtk.Widget).setVexpand(1);
        self.keypad.setHomogeneous(0);

        const left = gtk.Box.new(.vertical, 8);
        common.widgets.margins(left.as(gtk.Widget), 10);
        left.as(gtk.Widget).setHexpand(1);
        self.left_box = left;
        left.append(display.as(gtk.Widget));
        left.append(self.bases.as(gtk.Widget));
        left.append(self.bits.as(gtk.Widget));
        left.append(memory.as(gtk.Widget));
        left.append(self.keypad.as(gtk.Widget));

        // The panes on the right.
        // Only the pane in view sets the window's least size (a stack takes the widest of all).
        self.side.setHhomogeneous(0);
        self.side.setVhomogeneous(0);
        self.side.as(gtk.Widget).setSizeRequest(210, -1);
        self.side.as(gtk.Widget).setMarginTop(10);
        self.side.as(gtk.Widget).setMarginBottom(10);
        self.side.as(gtk.Widget).setMarginEnd(10);
        self.side.as(gtk.Widget).setHexpand(1);
        _ = self.side.addNamed(self.buildHistory(), "history");
        _ = self.side.addNamed(self.buildUnits(), "units");
        _ = self.side.addNamed(self.buildCurrency(), "currency");
        _ = self.side.addNamed(self.buildDates(), "dates");
        _ = self.side.addNamed(self.graph.widget(), "graph");
        _ = self.side.addNamed(self.geometry.widget(), "geometry");
        _ = self.side.addNamed(self.buildFormulas(), "formulas");
        _ = self.side.addNamed(self.buildSteps(), "steps");
        _ = self.side.addNamed(self.buildFunctions(), "functions");

        const body = gtk.Box.new(.horizontal, 0);
        // The calculator's own column scrolls when the screen is too short for it (Programmer with the tape
        // open is taller than 720 pixels), so the keypad is never pushed off the bottom: it scrolls into view.
        const left_scroll = gtk.ScrolledWindow.new();
        left_scroll.setPolicy(.never, .automatic);
        left_scroll.setPropagateNaturalWidth(1);
        left_scroll.setPropagateNaturalHeight(1);
        left_scroll.setMinContentHeight(260);
        left_scroll.setMaxContentHeight(screenRoom());
        left_scroll.setChild(left.as(gtk.Widget));
        self.left_scroll = left_scroll;
        left_scroll.as(gtk.Widget).setHexpand(1);
        body.append(left_scroll.as(gtk.Widget));
        // The panes scroll sideways when the window is narrow, so it can still be snapped to half a screen.
        const side_scroll = gtk.ScrolledWindow.new();
        side_scroll.setPolicy(.automatic, .automatic);
        side_scroll.setMinContentWidth(210);
        // The window grows to fit the pane, so it is not left half visible behind a scroll bar.
        side_scroll.setPropagateNaturalWidth(1);
        side_scroll.setChild(self.side.as(gtk.Widget));
        self.side_scroll = side_scroll;
        side_scroll.as(gtk.Widget).setHexpand(1);
        body.append(side_scroll.as(gtk.Widget));
        // The Learn view stands beside whatever pane is open.
        self.learn_scroll.setPolicy(.never, .automatic);
        self.learn_scroll.setMinContentWidth(320);
        self.learn_scroll.setMinContentHeight(440);
        self.learn_scroll.as(gtk.Widget).setMarginTop(10);
        self.learn_scroll.as(gtk.Widget).setMarginBottom(10);
        self.learn_scroll.as(gtk.Widget).setMarginEnd(10);
        self.learn_scroll.as(gtk.Widget).setVisible(@intFromBool(self.learn_open));
        body.append(self.learn_scroll.as(gtk.Widget));
        body.as(gtk.Widget).setVexpand(1);

        const busy = common.busybar.BusyBar.create(t("Working\u{2026}"));
        _ = gtk.Button.signals.clicked.connect(busy.cancel, *Calc, &onCancelClicked, self, .{});
        self.busy_bar = busy;
        self.busy_covers = body.as(gtk.Widget);

        const root = gtk.Box.new(.vertical, 0);
        root.append(menu_bar);
        root.append(busy.widget());
        root.append(body.as(gtk.Widget));
        win.setChild(root.as(gtk.Widget));

        const keys = gtk.EventControllerKey.new();
        keys.as(gtk.EventController).setPropagationPhase(.capture);
        _ = gtk.EventControllerKey.signals.key_pressed.connect(keys, *Calc, &onKey, self, .{});
        self.window.as(gtk.Widget).addController(keys.as(gtk.EventController));

        _ = gtk.Window.signals.close_request.connect(win, *Calc, &onCloseRequest, self, .{});
        _ = gtk.Widget.signals.destroy.connect(self.window, *Calc, &onDestroy, self, .{});

        self.setMode(self.mode);
        self.showPane(self.pane);
        if (self.learn_open) self.ensureLearn().start();
        self.fitLayout();
        self.fillHistory();
        self.fillVars();
        self.updateMemory();
        _ = self.entry.as(gtk.Widget).grabFocus();
        return self;
    }

    pub fn present(self: *Calc) void {
        self.window.as(gtk.Window).present();
    }

    fn readSettings(self: *Calc) void {
        var buf: [32]u8 = undefined;
        self.mode = std.meta.stringToEnum(Mode, self.configString(&buf, "mode", "standard")) orelse .standard;
        self.pane = std.meta.stringToEnum(Pane, self.configString(&buf, "pane", "none")) orelse .none;
        self.angle = eval.Angle.parse(self.configString(&buf, "angle", "degrees"));
        const b = self.config.getInt("calc", "base", 10);
        self.base = if (b == 2 or b == 8 or b == 16) @intCast(b) else 10;
        const w = self.config.getInt("calc", "word-bits", 64);
        self.word = if (w == 8 or w == 16 or w == 32) @intCast(w) else 64;
        self.style.decimals = @intCast(std.math.clamp(self.config.getInt("calc", "decimals", 10), 0, 30));
        self.style.grouping = self.config.getBool("calc", "grouping", true);
        stacked_on = self.config.getBool("calc", "stacked-fractions", true);
        // Learn never starts open: it reads hundreds of lesson files, and the calculator should open at once.
        // (A developer picking a lesson with DKDE_LEARN_LESSON gets it open, for screenshots.)
        self.learn_open = std.c.getenv("DKDE_LEARN_LESSON") != null;
        self.fraction_results = self.config.getBool("calc", "fraction-results", false);
        self.expanded = self.config.getBool("calc", "expanded", false);
        self.rpn = self.config.getBool("calc", "rpn", false);
        self.style.notation = std.meta.stringToEnum(num.Notation, self.configString(&buf, "notation", "auto")) orelse .auto;
    }

    fn configString(self: *Calc, buf: []u8, key: [:0]const u8, default: []const u8) []const u8 {
        const v = self.config.getString(self.gpa, "calc", key, default) catch return default;
        defer self.gpa.free(v);
        const n = @min(v.len, buf.len);
        @memcpy(buf[0..n], v[0..n]);
        return buf[0..n];
    }

    /// `evalMode` for what is still worked out on the window's thread.
    fn windowMode(self: *const Calc) eval.Mode {
        var mode = self.evalMode();
        mode.time_ms = @min(mode.time_ms, eval.window_time_ms);
        return mode;
    }

    fn evalMode(self: *const Calc) eval.Mode {
        return .{
            .angle = self.angle,
            .programmer = self.mode == .programmer,
            .base = if (self.mode == .programmer) self.base else 10,
            .bits = self.word,
            .solve_only = self.formula != null,
            .time_ms = if (self.previewing) 200 else (eval.Mode{}).time_ms,
        };
    }

    fn buildMenus(self: *Calc) *gtk.Widget {
        const mb = common.menubar;
        const menus = [_]mb.Menu{
            .{ .label = "_File", .entries = &.{
                mb.item(t("_Open Session…"), "open-session", "<Control>o"),
                mb.item(t("_Save Session…"), "save-session", "<Control>s"),
                mb.item(t("Save _Figure…"), "save-figure", null),
                mb.item(t("Open F_igure…"), "open-figure", null),
                mb.item(t("_Export Session…"), "export-session", null),
                .separator,
                mb.item(t("_Close"), "close", "<Control>w"),
            } },
            .{ .label = "_Edit", .entries = &.{
                mb.item(t("_Copy Result"), "copy", "<Control><Shift>c"),
                mb.item(t("_Paste"), "paste", null),
                .separator,
                mb.item(t("C_lear"), "clear", null),
                .separator,
                mb.item("RPN: S_wap the Top Two", "rpn-swap", null),
                mb.item("RPN: _Drop the Top", "rpn-drop", null),
                mb.item("RPN: D_uplicate the Top", "rpn-dup", null),
                mb.item("RPN: Clear the _Stack", "rpn-clear", null),
                .separator,
                mb.item(t("Clear _History"), "clear-history", null),
                mb.item(t("Clear _Variables and Functions"), "clear-vars", null),
            } },
            .{ .label = "_View", .entries = &.{
                mb.checkKey(t("_Standard"), "mode-standard", self.mode == .standard, "<Alt>1"),
                mb.checkKey(t("S_cientific"), "mode-scientific", self.mode == .scientific, "<Alt>2"),
                mb.checkKey(t("_Programmer"), "mode-programmer", self.mode == .programmer, "<Alt>3"),
                .separator,
                mb.checkKey(t("E_xpanded Tape"), "expanded", self.expanded, "<Control>t"),
                mb.checkKey(t("_History"), "pane-history", self.pane == .history, "<Control>h"),
                mb.checkKey(t("_Unit Conversion"), "pane-units", self.pane == .units, "<Control>u"),
                mb.checkKey(t("_Currency"), "pane-currency", self.pane == .currency, "<Control>k"),
                mb.checkKey(t("_Date Calculation"), "pane-dates", self.pane == .dates, "<Control>e"),
                mb.checkKey(t("_Graph"), "pane-graph", self.pane == .graph, "<Control>g"),
                mb.checkKey(t("G_eometry"), "pane-geometry", self.pane == .geometry, "<Control><Shift>g"),
                mb.checkKey(t("_Learn"), "learn", self.learn_open, "<Control><Shift>l"),
                mb.checkKey(t("_Formulas"), "pane-formulas", self.pane == .formulas, "<Control><Shift>f"),
                mb.checkKey(t("Show _Work"), "pane-steps", self.pane == .steps, "<Control>l"),
                mb.checkKey(t("Fu_nctions"), "pane-functions", self.pane == .functions, "<Control><Shift>y"),
                mb.item(t("Update E_xchange Rates"), "update-rates", null),
                .separator,
                mb.check(t("_Degrees"), "angle-degrees", self.angle == .degrees),
                mb.check(t("_Radians"), "angle-radians", self.angle == .radians),
                mb.check(t("_Gradians"), "angle-gradians", self.angle == .gradians),
                .separator,
                mb.check("_RPN Mode (stack)", "rpn", self.rpn),
                mb.check(t("Digit G_rouping"), "grouping", self.style.grouping),
                mb.check(t("_Stacked Fractions"), "stacked", stacked_on),
                mb.check(t("Results as _Fractions"), "fraction-results", self.fraction_results),
                mb.check(t("Scientific _Notation"), "notation-scientific", self.style.notation == .scientific),
                mb.check(t("_Engineering Notation"), "notation-engineering", self.style.notation == .engineering),
                mb.dynamic("Decimal _Places", "decimals"),
            } },
        };
        const bar = mb.build(self.app, self.window, &menus, Calc, onMenuAction, self);
        const string_type = glib.VariantType.new("s");
        defer string_type.free();
        const action = gio.SimpleAction.new("decimals", string_type);
        _ = gio.SimpleAction.signals.activate.connect(action, *Calc, &onDecimals, self, .{});
        self.window.as(gio.ActionMap).addAction(action.as(gio.Action));
        action.as(gobject.Object).unref();
        if (mb.submenu(self.window, "decimals")) |m| {
            for ([_][:0]const u8{ "0", "2", "4", "6", "8", "10", "15", "20", "30" }) |d| {
                const it = gio.MenuItem.new(d, null);
                defer it.as(gobject.Object).unref();
                it.setActionAndTargetValue("win.decimals", glib.Variant.newString(d));
                m.appendItem(it);
            }
        }
        return bar.as(gtk.Widget);
    }

    // ---- keys ------------------------------------------------------------------------

    fn keyButton(self: *Calc, spec: *const Spec) *gtk.Widget {
        const button = gtk.Button.newWithLabel(spec.label);
        const w = button.as(gtk.Widget);
        w.addCssClass("dkde-calc-key");
        if (spec.css) |c| w.addCssClass(c);
        if (spec.cmd == .enter) w.addCssClass("suggested-action");
        if (spec.tip) |tip| w.setTooltipText(tip) else if (std.mem.eql(u8, spec.label, "=")) w.setTooltipText(t("Equals: for equations (2x + 3 = 11), variables (x = 5) and functions (f(x) = x² + 1)"));
        w.setFocusOnClick(0);
        w.setHexpand(1);
        w.setVexpand(1);
        // Keys that depend on the base or mode say what they are (not their label: C is also Clear).
        if (spec.cmd == .insert and spec.insert.len == 1 and std.ascii.isHex(spec.insert[0])) {
            var nb: [16]u8 = undefined;
            w.setName(std.fmt.bufPrintSentinel(&nb, "digit-{c}", .{spec.insert[0]}, 0) catch "");
        } else if (std.mem.eql(u8, spec.label, ".") or std.mem.eql(u8, spec.label, "√") or std.mem.eql(u8, spec.label, "x²") or std.mem.eql(u8, spec.label, "%")) {
            w.setName("not-programmer");
        }
        const key = self.gpa.create(Key) catch return w;
        key.* = .{ .calc = self, .spec = spec };
        self.keys.append(self.gpa, key) catch {};
        _ = gtk.Button.signals.clicked.connect(button, *Key, &onKeyClicked, key, .{});
        return w;
    }

    fn onKeyClicked(_: *gtk.Button, key: *Key) callconv(.c) void {
        key.calc.press(key.spec);
    }

    fn grid(self: *Calc, rows: anytype) *gtk.Grid {
        const g = gtk.Grid.new();
        g.setRowSpacing(4);
        g.setColumnSpacing(4);
        g.setRowHomogeneous(1);
        g.setColumnHomogeneous(1);
        g.as(gtk.Widget).setHexpand(1);
        g.as(gtk.Widget).setVexpand(1);
        for (rows, 0..) |*row, y| for (row, 0..) |*s, x| g.attach(self.keyButton(s), @intCast(x), @intCast(y), 1, 1);
        return g;
    }

    fn setMode(self: *Calc, mode: Mode) void {
        self.mode = mode;
        common.widgets.clear(self.keypad);
        // The memory row's keys were made before (the first `fixed_keys`): their buttons stay, so they stay.
        for (self.keys.items[self.fixed_keys..]) |key| self.gpa.destroy(key);
        self.keys.shrinkRetainingCapacity(self.fixed_keys);
        switch (mode) {
            .standard => {},
            .scientific => self.keypad.append(self.scientificPanel()),
            .programmer => self.keypad.append(self.programmerPanel()),
        }
        self.keypad.append(self.grid(&standard_keys).as(gtk.Widget));
        self.bases.as(gtk.Widget).setVisible(@intFromBool(mode == .programmer));
        self.bits.as(gtk.Widget).setVisible(@intFromBool(mode == .programmer));
        // Programmer mode already has the bases and the bits above the keypad; a tall tape would push the
        // keys off a small screen, so there it is a few lines, and the keypad keeps its room.
        self.tape_scroll.setMinContentHeight(if (mode == .programmer) 56 else 170);
        if (mode == .programmer) self.window.as(gtk.Widget).addCssClass("dkde-calc-compact") else self.window.as(gtk.Widget).removeCssClass("dkde-calc-compact");
        inline for (.{ "standard", "scientific", "programmer" }) |name| {
            common.menubar.setChecked(self.window, "mode-" ++ name, std.mem.eql(u8, @tagName(mode), name));
        }
        self.config.setString("calc", "mode", @tagName(mode)) catch {};
        self.window.as(gtk.Window).setDefaultSize(-1, -1);
        self.updateKeys();
        self.refreshPreview();
    }

    fn scientificPanel(self: *Calc) *gtk.Widget {
        const box = gtk.Box.new(.vertical, 4);
        box.as(gtk.Widget).setHexpand(1);
        // Degrees, radians, gradians, as in the Windows calculator.
        const angles = gtk.Box.new(.horizontal, 0);
        angles.as(gtk.Widget).addCssClass("linked");
        var first: ?*gtk.ToggleButton = null;
        inline for (.{ .{ "Deg", eval.Angle.degrees }, .{ "Rad", eval.Angle.radians }, .{ "Grad", eval.Angle.gradians } }) |p| {
            const b = gtk.ToggleButton.newWithLabel(p[0]);
            b.as(gtk.Widget).setHexpand(1);
            b.as(gtk.Widget).setFocusOnClick(0);
            if (first) |f| b.setGroup(f) else first = b;
            if (self.angle == p[1]) b.setActive(1);
            _ = gtk.ToggleButton.signals.toggled.connect(b, *Calc, &struct {
                fn f(tb: *gtk.ToggleButton, c: *Calc) callconv(.c) void {
                    if (tb.getActive() != 0) c.setAngle(p[1]);
                }
            }.f, self, .{});
            angles.append(b.as(gtk.Widget));
        }
        box.append(angles.as(gtk.Widget));
        box.append(self.grid(&scientific_keys).as(gtk.Widget));
        return box.as(gtk.Widget);
    }

    fn programmerPanel(self: *Calc) *gtk.Widget {
        const box = gtk.Box.new(.vertical, 4);
        box.as(gtk.Widget).setHexpand(1);
        const row = gtk.Box.new(.horizontal, 6);
        const bases = gtk.Box.new(.horizontal, 0);
        bases.as(gtk.Widget).addCssClass("linked");
        var first: ?*gtk.ToggleButton = null;
        inline for (.{ .{ "Hex", 16 }, .{ "Dec", 10 }, .{ "Oct", 8 }, .{ "Bin", 2 } }) |p| {
            const b = gtk.ToggleButton.newWithLabel(p[0]);
            b.as(gtk.Widget).setFocusOnClick(0);
            if (first) |f| b.setGroup(f) else first = b;
            if (self.base == p[1]) b.setActive(1);
            _ = gtk.ToggleButton.signals.toggled.connect(b, *Calc, &struct {
                fn f(tb: *gtk.ToggleButton, c: *Calc) callconv(.c) void {
                    if (tb.getActive() != 0) c.setBase(p[1]);
                }
            }.f, self, .{});
            bases.append(b.as(gtk.Widget));
        }
        row.append(bases.as(gtk.Widget));
        var words = [_:null]?[*:0]const u8{ "Qword (64)", "Dword (32)", "Word (16)", "Byte (8)" };
        const word = gtk.DropDown.newFromStrings(@ptrCast(&words));
        word.setSelected(switch (self.word) {
            8 => 3,
            16 => 2,
            32 => 1,
            else => 0,
        });
        word.as(gtk.Widget).setHexpand(1);
        word.as(gtk.Widget).setFocusOnClick(0);
        _ = gobject.Object.signals.notify.connect(word, *Calc, &onWord, self, .{ .detail = "selected" });
        row.append(word.as(gtk.Widget));
        box.append(row.as(gtk.Widget));
        box.append(self.grid(&programmer_keys).as(gtk.Widget));
        return box.as(gtk.Widget);
    }

    fn onWord(dd: *gtk.DropDown, _: *gobject.ParamSpec, self: *Calc) callconv(.c) void {
        self.word = switch (dd.getSelected()) {
            1 => 32,
            2 => 16,
            3 => 8,
            else => 64,
        };
        self.config.setInt("calc", "word-bits", self.word) catch {};
        self.int_value = num.wrap(self.int_value, self.word);
        self.showProgrammerValue();
        self.refreshPreview();
    }

    fn setAngle(self: *Calc, a: eval.Angle) void {
        self.angle = a;
        inline for (.{ "degrees", "radians", "gradians" }) |name| {
            common.menubar.setChecked(self.window, "angle-" ++ name, std.mem.eql(u8, @tagName(a), name));
        }
        self.config.setString("calc", "angle", @tagName(a)) catch {};
        self.refreshPreview();
    }

    fn setBase(self: *Calc, base: u8) void {
        const was = self.base;
        self.base = base;
        self.config.setInt("calc", "base", base) catch {};
        // A shown result is written again in the new base.
        if (self.fresh or std.mem.span(self.entry.as(gtk.Editable).getText()).len == 0 or was == base) {
            if (self.fresh) self.showResultText(self.int_value);
        }
        self.updateKeys();
        self.refreshPreview();
    }

    /// Digits that do not exist in the current base, and the point in
    /// programmer mode, are greyed out.
    fn updateKeys(self: *Calc) void {
        var child = self.keypad.as(gtk.Widget).getFirstChild();
        while (child) |c| : (child = c.getNextSibling()) self.updateKeysIn(c);
    }

    fn updateKeysIn(self: *Calc, w: *gtk.Widget) void {
        var child = w.getFirstChild();
        while (child) |c| : (child = c.getNextSibling()) {
            const name = std.mem.span(c.getName());
            if (std.mem.startsWith(u8, name, "digit-")) {
                const value = std.fmt.charToDigit(name[6], 16) catch 0;
                const base: u8 = if (self.mode == .programmer) self.base else 10;
                c.setSensitive(@intFromBool(value < base));
            } else if (std.mem.eql(u8, name, "not-programmer")) {
                c.setSensitive(@intFromBool(self.mode != .programmer));
            } else self.updateKeysIn(c);
        }
    }

    fn press(self: *Calc, spec: *const Spec) void {
        self.recall = null;
        switch (spec.cmd) {
            .insert => self.insert(spec.insert),
            .enter => self.calculate(),
            .clear => self.clear(),
            .back => self.backspace(),
            .fraction => self.insertFraction(),
            .negate => if (self.rpn) self.rpnUnary("-rpnb", "negate") else self.wrapEntry("−(", ")", true),
            .reciprocal => if (self.rpn) self.rpnUnary("1/rpnb", "1/x") else self.wrapEntry("1/(", ")", false),
            .mc => {
                if (self.memory) |m| m.deinit(self.gpa);
                self.memory = null;
                self.updateMemory();
            },
            .mr => if (self.memory) |m| {
                var arena = std.heap.ArenaAllocator.init(self.gpa);
                defer arena.deinit();
                const v = m.load(arena.allocator()) catch return;
                const text = self.plainText(arena.allocator(), v) catch return;
                self.insert(text);
            },
            .ms, .mplus, .mminus => self.memoryOp(spec.cmd),
            .plot => self.plotEntry(),
        }
        _ = self.entry.as(gtk.Widget).grabFocus();
        self.entry.as(gtk.Editable).setPosition(-1);
    }

    fn entryText(self: *Calc) []const u8 {
        return std.mem.span(self.entry.as(gtk.Editable).getText());
    }

    fn setEntry(self: *Calc, text: []const u8) void {
        // Whole, however long (2^100000 has 30,103 digits): an entry that showed a cut number would be edited and
        // worked out as another number.
        const z = std.fmt.allocPrintSentinel(std.heap.c_allocator, "{s}", .{text}, 0) catch return;
        defer std.heap.c_allocator.free(z);
        self.quiet = true;
        defer self.quiet = false;
        self.entry.as(gtk.Editable).setText(z);
        self.entry.as(gtk.Editable).setPosition(-1);
    }

    fn insert(self: *Calc, text: []const u8) void {
        if (self.rpn and self.rpnInsert(text)) return;
        if (self.fresh) {
            self.fresh = false;
            // After a result an operator goes on from it; anything else starts over.
            const goes_on = text.len > 0 and (std.mem.indexOfScalar(u8, "+−-×*÷/^²³!%=)", text[0]) != null or
                std.mem.startsWith(u8, text, "−") or std.mem.startsWith(u8, text, "×") or std.mem.startsWith(u8, text, "÷") or
                std.mem.startsWith(u8, text, "²") or std.mem.startsWith(u8, text, " "));
            self.setEntry(if (goes_on) (self.plain orelse "") else "");
            self.formula = null;
        }
        // A long value (MR of a number of thousands of digits) goes in whole.
        const z = std.fmt.allocPrintSentinel(std.heap.c_allocator, "{s}", .{text}, 0) catch return;
        defer std.heap.c_allocator.free(z);
        const editable = self.entry.as(gtk.Editable);
        var start: c_int = 0;
        var end: c_int = 0;
        if (editable.getSelectionBounds(&start, &end) != 0) editable.deleteText(start, end);
        var pos: c_int = editable.getPosition();
        editable.insertText(z, -1, &pos);
        editable.setPosition(pos);
    }

    /// The fraction template, like the n/d key of a TI: "()/()" with the cursor in the top. A number
    /// just before the cursor becomes the top, and the cursor goes to the bottom. Tab moves between the
    /// fields; the line above the entry shows them stacked.
    fn insertFraction(self: *Calc) void {
        if (self.rpn) return;
        if (self.fresh) {
            self.fresh = false;
            self.setEntry(self.plain orelse "");
            self.formula = null;
            self.entry.as(gtk.Editable).setPosition(-1);
        }
        const editable = self.entry.as(gtk.Editable);
        var s: c_int = 0;
        var e: c_int = 0;
        if (editable.getSelectionBounds(&s, &e) != 0) editable.deleteText(s, e);
        const text = self.entryText();
        const pos: usize = @intCast(@max(editable.getPosition(), 0));
        const here = byteOf(text, pos);
        var start = here;
        while (start > 0 and (std.ascii.isDigit(text[start - 1]) or text[start - 1] == '.')) start -= 1;
        var buf: [96]u8 = undefined;
        if (start < here and here - start < 60) {
            const top = text[start..here];
            const template = std.fmt.bufPrintSentinel(&buf, "({s})/()", .{top}, 0) catch return;
            const first = charsIn(text[0..start]);
            editable.deleteText(@intCast(first), @intCast(pos));
            var p: c_int = @intCast(first);
            editable.insertText(template, -1, &p);
            editable.setPosition(p - 1);
        } else {
            var p: c_int = @intCast(pos);
            editable.insertText("()/()", -1, &p);
            editable.setPosition(@as(c_int, @intCast(pos)) + 1);
        }
    }

    /// Tab inside a fraction template: from the top to the bottom, from the bottom to after it.
    fn fractionNext(self: *Calc) bool {
        const text = self.entryText();
        const editable = self.entry.as(gtk.Editable);
        const here = byteOf(text, @intCast(@max(editable.getPosition(), 0)));
        const close = std.mem.indexOfScalarPos(u8, text, here, ')') orelse return false;
        const target = if (std.mem.startsWith(u8, text[close + 1 ..], "/(")) close + 3 else close + 1;
        editable.setPosition(@intCast(charsIn(text[0..target])));
        return true;
    }

    /// The byte offset of character number `chars` of `text`.
    fn byteOf(text: []const u8, chars: usize) usize {
        var i: usize = 0;
        var n: usize = 0;
        while (i < text.len and n < chars) : (n += 1) i += std.unicode.utf8ByteSequenceLength(text[i]) catch 1;
        return i;
    }

    fn charsIn(text: []const u8) usize {
        return std.unicode.utf8CountCodepoints(text) catch text.len;
    }

    fn clear(self: *Calc) void {
        self.formula = null;
        self.setEntry("");
        self.expr_label.setText("");
        self.preview.setText("");
        self.fresh = false;
        self.recall = null;
    }

    fn backspace(self: *Calc) void {
        if (self.rpn and self.entryText().len == 0) return self.rpnDrop();
        if (self.fresh) return self.clear();
        const editable = self.entry.as(gtk.Editable);
        var start: c_int = 0;
        var end: c_int = 0;
        if (editable.getSelectionBounds(&start, &end) != 0) return editable.deleteText(start, end);
        const pos = editable.getPosition();
        if (pos > 0) editable.deleteText(pos - 1, pos);
    }

    /// "± " and "1/x" act on the whole entry (or the last result).
    fn wrapEntry(self: *Calc, before: []const u8, after: []const u8, toggle: bool) void {
        const text = if (self.fresh) (self.plain orelse "") else self.entryText();
        self.fresh = false;
        if (text.len == 0) return;
        // The entry is copied first: `text` may be the entry's own memory, which setEntry replaces.
        var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
        defer arena.deinit();
        const a = arena.allocator();
        if (toggle) {
            if (std.mem.startsWith(u8, text, "−(") and std.mem.endsWith(u8, text, ")")) return self.setEntry(a.dupe(u8, text["−(".len .. text.len - 1]) catch return);
            if (isPlainNumber(text)) {
                if (std.mem.startsWith(u8, text, "-")) return self.setEntry(a.dupe(u8, text[1..]) catch return);
                if (std.mem.startsWith(u8, text, "−")) return self.setEntry(a.dupe(u8, text["−".len..]) catch return);
                return self.setEntry(std.fmt.allocPrint(a, "-{s}", .{text}) catch return);
            }
        }
        self.setEntry(std.fmt.allocPrint(a, "{s}{s}{s}", .{ before, text, after }) catch return);
    }

    fn isPlainNumber(text: []const u8) bool {
        for (text, 0..) |c, i| {
            if (std.ascii.isDigit(c) or c == '.') continue;
            if (i == 0 and c == '-') continue;
            return false;
        }
        return text.len > 0;
    }

    // ---- working it out -------------------------------------------------------------------

    /// The entry without the narrow spaces that group digits.
    fn cleaned(a: std.mem.Allocator, text: []const u8) ![]u8 {
        return std.mem.replaceOwned(u8, a, text, group_sep, "");
    }

    /// An entry that starts with an operator goes on from the last answer, as on a TI:
    /// "+ 3" is "ans + 3". (A leading "-" stays a minus sign: "-3" is negative three.)
    fn withAns(self: *Calc, a: std.mem.Allocator, raw: []const u8) []const u8 {
        if (self.formula != null) return raw;
        const t0 = std.mem.trimStart(u8, raw, " ");
        if (t0.len == 0) return raw;
        const starts = [_][]const u8{ "+", "*", "/", "^", "×", "÷", "·", "²", "³" };
        for (starts) |lead| if (std.mem.startsWith(u8, t0, lead)) {
            if (self.session.ans == null and !self.session.rich.contains("ans")) return raw;
            return std.fmt.allocPrint(a, "ans {s}", .{t0}) catch raw;
        };
        return raw;
    }

    /// How long the window waits for an answer before it shows that it is working.
    const quick_ms = 150;

    fn calculate(self: *Calc) void {
        if (self.pending != null) return;
        if (self.rpn) return self.rpnEnter();
        var arena0 = std.heap.ArenaAllocator.init(self.gpa);
        defer arena0.deinit();
        const raw = self.withAns(arena0.allocator(), self.entryText());
        if (std.mem.trim(u8, raw, " ").len == 0) return;
        if (self.fresh) return; // the result of the last calculation: nothing new
        const job = evaljob.Pending.create(self, onWorkedOut) catch return;
        const handed_over = self.prepare(job, raw) catch false;
        if (!handed_over) job.destroy();
    }

    /// Fills `job` and starts it; false when there is nothing for it to do.
    fn prepare(self: *Calc, job: *evaljob.Pending, raw: []const u8) !bool {
        const a = job.arena.allocator();
        job.shown = try a.dupe(u8, raw);
        job.text = try cleaned(a, job.shown);
        job.expr = job.text;

        // With the Graph pane open, functions of x are drawn: "sin(x)", "y = x^2", "sin(x); cos(x)".
        if (self.pane == .graph and self.formula == null and self.mode != .programmer) {
            if (self.plotFunctions(a, job.text)) return false;
        }

        // "255 to hex", "0.75 to fraction", "360 to factors"; and "5 km in mi".
        if (self.mode != .programmer) {
            if (convert.request(job.text)) |req| {
                job.kind = .{ .convert = req };
                job.expr = req.expr;
            } else if (units.shortcut(job.text)) |req| {
                job.kind = .{ .shortcut = req };
                job.expr = req.amount;
            }
        }

        job.session.deinit();
        job.session = .{ .gpa = std.heap.c_allocator };
        job.session = try self.session.clone(std.heap.c_allocator);
        job.mode = self.evalMode();
        job.rates = quantity.currencies();
        try self.jobs.append(self.gpa, job);
        self.pending = job;
        if (job.job.start(quick_ms) == .running) {
            // `finish` comes from the main loop, so the job is still there.
            job.quick = false;
            self.showBusy(true);
        }
        return true;
    }

    fn showBusy(self: *Calc, on: bool) void {
        if (self.busy_bar) |bar| bar.show(on);
        // Nothing else changes the variables while a copy of them is away.
        if (self.busy_covers) |w| w.setSensitive(@intFromBool(!on));
        if (!on) _ = self.entry.as(gtk.Widget).grabFocus();
    }

    fn onCancelClicked(_: *gtk.Button, self: *Calc) callconv(.c) void {
        self.cancelCalculation();
    }

    /// Gives the running calculation up at once; its thread ends when it next looks.
    fn cancelCalculation(self: *Calc) void {
        const job = self.pending orelse return;
        job.job.abandoned = true;
        job.cancel.store(true, .monotonic);
        self.pending = null;
        self.showBusy(false);
        self.preview.as(gtk.Widget).removeCssClass("error");
        self.preview.setText(t("Cancelled."));
    }

    fn freeOldRates(self: *Calc) void {
        if (self.jobs.items.len > 0) return;
        for (self.old_rates.items) |*arena| arena.deinit();
        self.old_rates.clearRetainingCapacity();
    }

    fn onWorkedOut(base: *common.background.Job) void {
        const job: *evaljob.Pending = @fieldParentPtr("job", base);
        defer job.destroy();
        const self: *Calc = @ptrCast(@alignCast(job.owner orelse return));
        for (self.jobs.items, 0..) |other, i| if (other == job) {
            _ = self.jobs.swapRemove(i);
            break;
        };
        // After the answer is shown: it may name rates from a table since replaced.
        defer self.freeOldRates();
        if (base.abandoned) return;
        self.pending = null;
        if (!job.quick) self.showBusy(false);
        self.showAnswer(job);
    }

    /// The window's side of a finished calculation.
    fn showAnswer(self: *Calc, job: *evaljob.Pending) void {
        const a = job.arena.allocator();
        const text = job.text;
        const expr_copy = job.shown;
        // With Show Work open, the steps to the answer are written out too. They
        // are worked out here, so only for an answer that came quickly, and from
        // the variables as they were before it.
        if (self.pane == .steps) {
            if (job.quick) self.showSteps(a, text) else self.stepsMessage(t("This calculation takes too long for its steps to be written out."));
        }
        const p = job.problem;
        const outcome = job.result catch |e| return self.showError(e, p, text);
        // The copy, with what the calculation stored in it, takes the place of the variables.
        std.mem.swap(eval.Session, &self.session, &job.session);
        quantity.setUsed(job.used_rates);

        switch (job.kind) {
            .plain => {},
            .convert => |req| {
                const out_value = eval.plainValue(outcome) orelse return self.showError(error.Syntax, p, text);
                const sh = convert.apply(a, out_value, req.kind, self.style) catch |e| return self.showError(switch (e) {
                    error.OutOfMemory => error.OutOfMemory,
                    error.TooLarge => error.TooLarge,
                    else => error.Domain,
                }, p, text);
                return self.finishResultAs(expr_copy, sh.text, null, a, false);
            },
            .shortcut => |req| {
                const amount_value = eval.plainValue(outcome) orelse return self.showError(error.Syntax, p, text);
                const v = units.convert(req.from.category, req.from.unit, req.to.unit, amount_value.toFloat());
                const shown = num.format(a, .{ .approx = v }, self.style) catch return;
                const result = std.fmt.allocPrint(a, "{s} {s}", .{ shown, units.shortName(req.to) }) catch return;
                return self.finishResult(expr_copy, result, num.fromFloat(v) catch null, a);
            },
        }

        switch (outcome) {
            .value => |v| {
                const shown = self.displayText(a, v) catch return;
                self.finishResult(expr_copy, shown, v, a);
                self.noteRatesUsed(a);
            },
            .assigned => |s| {
                const shown = self.displayText(a, s.value) catch return;
                const line = std.fmt.allocPrint(a, "{s} = {s}", .{ s.name, shown }) catch return;
                self.finishResult(expr_copy, line, s.value, a);
                self.saveState();
                self.fillVars();
                self.graph.refresh();
            },
            .defined => |name| {
                self.addHistory(expr_copy, std.fmt.allocPrint(a, "{s} defined", .{name}) catch return);
                var buf: [128]u8 = undefined;
                self.expr_label.setText(std.fmt.bufPrintSentinel(&buf, "{s}", .{expr_copy}, 0) catch "");
                self.preview.setText(std.fmt.bufPrintSentinel(&buf, "{s} is defined: use it as {s}(…)", .{ name, name }, 0) catch "");
                self.setEntry("");
                self.saveState();
                self.fillVars();
                self.graph.refresh();
            },
            .solved => |s| {
                var parts: std.ArrayList(u8) = .empty;
                for (s.roots, 0..) |r, i| {
                    if (i > 0) parts.appendSlice(a, ";  ") catch return;
                    const shown = num.format(a, r, self.style) catch return;
                    // An exact form: x = −√2 ≈ −1.4142135624.
                    if (s.exact) |ex| if (i < ex.len and !r.isExact()) {
                        parts.print(a, "{s} = {s} ≈ {s}", .{ s.name, ex[i], shown }) catch return;
                        continue;
                    };
                    // In letters too when that says more: A = 9π ≈ 28.27.
                    if (s.form) |f| if (!r.isExact() and !std.mem.eql(u8, f, shown) and f.len < 60 and !looksNumeric(f)) {
                        parts.print(a, "{s} = {s} ≈ {s}", .{ s.name, f, shown }) catch return;
                        continue;
                    };
                    parts.print(a, "{s} {s} {s}", .{ s.name, if (r.isExact()) "=" else "≈", shown }) catch return;
                }
                if (s.more) parts.print(a, "   {s}", .{t("(the nearest to 0; there are more)")}) catch return;
                self.finishResult(expr_copy, parts.items, if (s.roots.len == 1) s.roots[0] else null, a);
                // The answer cannot be typed on from; Enter again does nothing.
                if (s.roots.len != 1) {
                    if (self.plain) |pl| self.gpa.free(pl);
                    self.plain = null;
                }
            },
            .truth => |yes| self.finishResult(expr_copy, if (yes) t("true") else t("false"), null, a),
            .system => |sy| {
                var parts: std.ArrayList(u8) = .empty;
                for (sy.names, sy.values, 0..) |nm, v, i| {
                    const shown = num.format(a, v, self.style) catch return;
                    parts.print(a, "{s}{s} {s} {s}", .{ if (i > 0) ";  " else "", nm, if (v.isExact()) "=" else "≈", shown }) catch return;
                }
                self.finishResultAs(expr_copy, parts.items, null, a, false);
                if (self.plain) |pl| self.gpa.free(pl);
                self.plain = null;
            },
            .uncertain => |u| {
                self.finishResultAs(expr_copy, u.text, null, a, true);
                self.session.setAns(u.value) catch {};
            },
            .symbolic => |sy| {
                const shown = self.displayText(a, sy.value) catch return;
                self.exact_tail = sy.text;
                self.finishResult(expr_copy, shown, sy.value, a);
            },
            .rich => |v| {
                self.finishRich(expr_copy, v, null, a);
                self.noteRatesUsed(a);
            },
            .rich_assigned => |s| {
                self.finishRich(expr_copy, s.value, s.name, a);
                self.fillVars();
            },
            .complex => |cx| {
                var parts: std.ArrayList(u8) = .empty;
                for (cx.re, cx.im, 0..) |re, im, i| {
                    if (i > 0) parts.appendSlice(a, ";  ") catch return;
                    const z = complexText(a, re, im, self.style) catch return;
                    if (cx.exact) |ex| if (i < ex.len) {
                        parts.print(a, "{s} = {s} ≈ {s}", .{ cx.name, ex[i], z }) catch return;
                        continue;
                    };
                    parts.print(a, "{s} = {s}", .{ cx.name, z }) catch return;
                }
                self.finishResult(expr_copy, parts.items, null, a);
                if (self.plain) |pl| self.gpa.free(pl);
                self.plain = null;
                self.preview.setText(t("No real solution: these are the complex ones (i = √−1)"));
            },
            .simplified => |x| {
                self.finishResult(expr_copy, x, null, a);
                if (self.plain) |pl| self.gpa.free(pl);
                self.plain = self.gpa.dupe(u8, x) catch null;
                var buf: [256]u8 = undefined;
                self.preview.setText(std.fmt.bufPrintSentinel(&buf, "{s}", .{t("Simplified: give the other letters values to work it out")}, 0) catch "");
            },
        }
    }

    /// "3 + 2i", "−14.3874945699i".
    fn complexText(a: std.mem.Allocator, re: f64, im: f64, style: num.Style) ![]u8 {
        const im_text = try num.format(a, .{ .approx = @abs(im) }, style);
        const im_part = if (std.mem.eql(u8, im_text, "1")) "" else im_text;
        if (re == 0) return std.fmt.allocPrint(a, "{s}{s}i", .{ if (im < 0) "−" else "", im_part });
        const re_text = try num.format(a, .{ .approx = re }, style);
        return std.fmt.allocPrint(a, "{s} {s} {s}i", .{ re_text, if (im < 0) "−" else "+", im_part });
    }

    fn looksNumeric(text: []const u8) bool {
        for (text) |c| if (!(std.ascii.isDigit(c) or c == '.' or c == '-' or c == ' ')) return false;
        return true;
    }

    fn displayText(self: *Calc, a: std.mem.Allocator, v: num.Number) ![]u8 {
        if (self.mode == .programmer) {
            const i = num.int128(v) orelse return num.format(a, v, self.style);
            return num.formatBase(a, i, self.base, self.word, false);
        }
        return num.format(a, v, self.style);
    }

    /// Text that can be typed back in (no grouping, plain point).
    fn plainText(self: *Calc, a: std.mem.Allocator, v: num.Number) ![]u8 {
        if (self.mode == .programmer) {
            const i = num.int128(v) orelse return error.Domain;
            return num.formatBase(a, i, self.base, self.word, false);
        }
        var style = self.style;
        style.grouping = false;
        // Enough digits to go on with.
        style.decimals = @max(style.decimals, 15);
        return num.format(a, v, style);
    }

    /// A complex number or matrix (typed back in as it is shown).
    fn finishRich(self: *Calc, expr: []const u8, v: rich.Value, name: ?[]const u8, a: std.mem.Allocator) void {
        const text = rich.format(a, v, self.style) catch return;
        const shown = if (name) |nm| std.fmt.allocPrint(a, "{s} = {s}", .{ nm, text }) catch return else text;
        self.finishResultMarked(expr, shown, null, a, std.mem.indexOfScalar(u8, expr, '=') == null, !rich.isExact(v));
        if (self.plain) |pl| self.gpa.free(pl);
        self.plain = self.gpa.dupe(u8, text) catch null;
    }

    fn finishResult(self: *Calc, expr: []const u8, shown: []const u8, value: ?num.Number, a: std.mem.Allocator) void {
        self.finishResultAs(expr, shown, value, a, std.mem.indexOfScalar(u8, expr, '=') == null);
    }

    fn finishResultAs(self: *Calc, expr: []const u8, shown: []const u8, value: ?num.Number, a: std.mem.Allocator, equals: bool) void {
        self.finishResultMarked(expr, shown, value, a, equals, false);
    }

    fn finishResultMarked(self: *Calc, expr: []const u8, shown_in: []const u8, value: ?num.Number, a: std.mem.Allocator, equals: bool, rounded: bool) void {
        var line_buf: [history_shown + 4]u8 = undefined;
        // "Results as fractions": an exact fraction is shown as 1/2 (stacked), not 0.5.
        var shown = shown_in;
        var as_fraction = false;
        if (self.fraction_results and self.mode != .programmer) if (value) |v| if (num.fraction(a, v) catch null) |f| {
            shown = f;
            as_fraction = true;
        };
        // The expression above, with "≈" when the result is rounded and the fraction when there is one.
        var tail: []const u8 = "";
        if (self.exact_tail) |exact| {
            // 2√2, π/4: the exact form beside the decimals.
            tail = std.fmt.allocPrint(a, "   (= {s})", .{exact}) catch "";
            self.exact_tail = null;
        } else if (value) |v| {
            if (num.fraction(a, v) catch null) |f| {
                if (self.mode != .programmer and !as_fraction) tail = std.fmt.allocPrint(a, "   (= {s})", .{f}) catch "";
            }
        }
        const approx = rounded or (if (value) |v| !v.isExact() else false);
        const mark: []const u8 = if (!equals) "" else if (approx) " ≈" else " =";
        // A long entry (or a long exact form) is cut, as the history rows cut it, not left blank.
        const line = std.fmt.allocPrint(a, "{s}{s}{s}", .{ expr, mark, tail }) catch "";
        self.expr_label.setText(shownText(&line_buf, line));
        self.preview.setText("");
        self.preview.as(gtk.Widget).removeCssClass("error");
        self.addHistory(expr, shown);
        if (self.plain) |pl| self.gpa.free(pl);
        self.plain = null;
        if (value) |v| {
            self.session.setAns(v) catch {};
            self.plain = if (self.plainText(a, v)) |pt| self.gpa.dupe(u8, pt) catch null else |_| null;
            if (num.int128(v)) |i| self.int_value = num.wrap(i, self.word);
            self.showProgrammerValue();
        }
        self.setEntry(shown);
        self.fresh = true;
        self.saveState();
    }

    /// The preview line: "= 42". A long result (1000! has 2,568 digits) is cut with an ellipsis, not left blank.
    fn setPreviewLine(self: *Calc, mark: []const u8, text: []const u8) void {
        const most = 1000;
        const cut = if (text.len > most) blk: {
            var n: usize = most;
            while (n > 0 and (text[n] & 0xC0) == 0x80) n -= 1;
            break :blk n;
        } else text.len;
        var buf: [most + 16]u8 = undefined;
        self.preview.setText(std.fmt.bufPrintSentinel(&buf, "{s} {s}{s}", .{ mark, text[0..cut], if (cut < text.len) "\u{2026}" else "" }, 0) catch "");
    }

    fn showResultText(self: *Calc, v: i128) void {
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const text = num.formatBase(a, v, self.base, self.word, false) catch return;
        if (self.plain) |pl| self.gpa.free(pl);
        self.plain = self.gpa.dupe(u8, text) catch null;
        self.setEntry(text);
        self.fresh = true;
    }

    fn showError(self: *Calc, e: eval.Error, p: eval.Problem, text: []const u8) void {
        var buf: [256]u8 = undefined;
        const message: [:0]const u8 = switch (e) {
            error.Syntax => t("Something is missing or out of place here"),
            error.DivisionByZero => t("Cannot divide by zero"),
            error.Domain => t("The result is undefined"),
            error.UnknownName => std.fmt.bufPrintSentinel(&buf, "Unknown name: {s}", .{p.name}, 0) catch "Unknown name",
            error.TooLarge => t("The number is too large"),
            error.NotInteger => t("Programmer mode works with whole numbers"),
            error.WrongArguments => std.fmt.bufPrintSentinel(&buf, "Wrong number of values for {s}", .{p.name}, 0) catch "Wrong number of values",
            error.TooManyUnknowns => std.fmt.bufPrintSentinel(&buf, "More than one unknown (also {s}): give the others values first", .{p.name}, 0) catch "More than one unknown",
            error.NoSolution => t("No real solution was found"),
            error.Recursion => t("A function uses itself without end"),
            error.Units => t("These units do not match: they measure different things"),
            error.NoRates => t("No exchange rates yet: choose View ▸ Update Exchange Rates"),
            error.PlusInfinity => t("The limit is ∞: the value grows without bound"),
            error.MinusInfinity => t("The limit is −∞: the value falls without bound"),
            error.OutOfMemory => t("Not enough memory"),
        };
        self.preview.setText(message);
        self.preview.as(gtk.Widget).addCssClass("error");
        // Select from where the problem is.
        if (e == error.Syntax or e == error.UnknownName or e == error.WrongArguments) {
            const at = @min(p.pos, text.len);
            const chars = std.unicode.utf8CountCodepoints(text[0..at]) catch at;
            self.entry.as(gtk.Editable).selectRegion(@intCast(chars), -1);
        }
    }

    fn onActivate(_: *gtk.Entry, self: *Calc) callconv(.c) void {
        self.calculate();
    }

    /// While typing: the result so far, under the entry.
    fn onChanged(_: *gtk.Editable, self: *Calc) callconv(.c) void {
        if (self.quiet) return;
        // Editing a shown result by hand goes on from it.
        self.fresh = false;
        self.refreshPreview();
        self.highlightEntry();
    }

    /// Typesets what is in the entry (above it), when it has something to stack.
    fn onEntryText(_: *gtk.Entry, _: *gobject.ParamSpec, self: *Calc) callconv(.c) void {
        self.updateEcho();
    }

    fn clearBox(box: *gtk.Box) void {
        common.widgets.clear(box);
    }

    fn updateEcho(self: *Calc) void {
        clearBox(self.echo);
        self.echo.as(gtk.Widget).setVisible(0);
        if (!stacked_on) return;
        const text = self.entryText();
        if (text.len == 0) return;
        if (mathview.MathView.create(std.heap.c_allocator, text, "dkde-calc-echo-line")) |w| {
            self.echo.append(w);
            self.echo.as(gtk.Widget).setVisible(1);
        }
    }

    /// A result with a fraction in it ("= 3/4") is shown stacked, in place of the plain preview line.
    fn onPreviewLabel(_: *gtk.Label, _: *gobject.ParamSpec, self: *Calc) callconv(.c) void {
        self.updatePreviewMath();
    }

    fn updatePreviewMath(self: *Calc) void {
        clearBox(self.preview_math);
        self.preview_math.as(gtk.Widget).setVisible(0);
        self.preview.as(gtk.Widget).setVisible(1);
        if (!stacked_on) return;
        const text = std.mem.span(self.preview.getText());
        if (!(std.mem.startsWith(u8, text, "= ") or std.mem.startsWith(u8, text, "\u{2248} "))) return;
        if (mathview.MathView.create(std.heap.c_allocator, text, "dkde-calc-preview")) |w| {
            self.preview_math.append(w);
            self.preview_math.as(gtk.Widget).setVisible(1);
            self.preview.as(gtk.Widget).setVisible(0);
        }
    }

    fn onCursorMoved(_: *gtk.Entry, _: *gobject.ParamSpec, self: *Calc) callconv(.c) void {
        self.highlightEntry();
    }

    /// Colours the entry's text by what each part is (see highlight.zig).
    fn highlightEntry(self: *Calc) void {
        const text = self.entryText();
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const chars: usize = @intCast(@max(self.entry.as(gtk.Editable).getPosition(), 0));
        var cursor: usize = 0;
        var seen: usize = 0;
        while (cursor < text.len and seen < chars) : (seen += 1) {
            cursor += std.unicode.utf8ByteSequenceLength(text[cursor]) catch 1;
        }
        const list = highlight.spans(a, text, cursor, &self.session) catch return;
        // Light text means a dark theme: lighter colours there.
        var fg: gdk.RGBA = undefined;
        self.entry.as(gtk.Widget).getStyleContext().getColor(&fg);
        const dark = fg.f_red * 0.3 + fg.f_green * 0.59 + fg.f_blue * 0.11 > 0.5;
        const attrs = pango.AttrList.new();
        defer attrs.unref();
        for (list) |sp| {
            const rgb: [3]u16 = switch (sp.kind) {
                .number => if (dark) .{ 0x7a00, 0xb800, 0xff00 } else .{ 0x0b00, 0x4f00, 0xc500 },
                .function => if (dark) .{ 0xd700, 0x9b00, 0xff00 } else .{ 0x7a00, 0x2a00, 0xa800 },
                .constant => if (dark) .{ 0xff00, 0xc200, 0x5c00 } else .{ 0xa800, 0x5c00, 0x0000 },
                .variable => if (dark) .{ 0x5c00, 0xd900, 0xc800 } else .{ 0x0000, 0x6b00, 0x5e00 },
                .unit => if (dark) .{ 0x6ee0, 0xd800, 0x7a00 } else .{ 0x1a00, 0x6a00, 0x2400 },
                .operator => if (dark) .{ 0xb000, 0xb000, 0xb000 } else .{ 0x6000, 0x6000, 0x6000 },
                .bracket => if (dark) .{ 0xb000, 0xb000, 0xb000 } else .{ 0x6000, 0x6000, 0x6000 },
                .bracket_match => if (dark) .{ 0xff00, 0xff00, 0xff00 } else .{ 0x0000, 0x0000, 0x0000 },
                .bracket_error => if (dark) .{ 0xff00, 0x6600, 0x6600 } else .{ 0xc800, 0x1400, 0x1400 },
            };
            const fgattr = pango.attrForegroundNew(rgb[0], rgb[1], rgb[2]);
            fgattr.f_start_index = @intCast(sp.start);
            fgattr.f_end_index = @intCast(sp.end);
            attrs.insert(fgattr);
            if (sp.kind == .bracket_match or sp.kind == .function) {
                const w = pango.attrWeightNew(.bold);
                w.f_start_index = @intCast(sp.start);
                w.f_end_index = @intCast(sp.end);
                attrs.insert(w);
            }
            if (sp.kind == .bracket_error) {
                const u = pango.attrUnderlineNew(.@"error");
                u.f_start_index = @intCast(sp.start);
                u.f_end_index = @intCast(sp.end);
                attrs.insert(u);
            }
        }
        self.entry.setAttributes(attrs);
    }

    fn refreshPreview(self: *Calc) void {
        // Worked out at every key: it gets a fraction of the time an answer does.
        self.previewing = true;
        defer self.previewing = false;
        if (self.fresh) return;
        self.preview.as(gtk.Widget).removeCssClass("error");
        const raw = self.entryText();
        if (std.mem.trim(u8, raw, " ").len == 0) return self.preview.setText("");
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const text = cleaned(a, self.withAns(a, raw)) catch return;
        if (self.mode != .programmer) if (convert.request(text)) |req| {
            var p: eval.Problem = .{};
            const st = eval.parse(a, req.expr, self.evalMode(), &p) catch return self.preview.setText("");
            if (st != .expr) return self.preview.setText("");
            var ev: eval.Eval = .{ .a = a, .session = &self.session, .mode = self.evalMode(), .problem = &p };
            const v = ev.eval(st.expr, null) catch return self.preview.setText("");
            // Trial division of a big number would hold the window up at every key: that waits for Enter.
            if (req.kind == .factors and v == .exact and v.exact.num.bitCountAbs() > 40) return self.preview.setText("");
            const sh = convert.apply(a, v, req.kind, self.style) catch return self.preview.setText("");
            var buf: [512]u8 = undefined;
            return self.preview.setText(std.fmt.bufPrintSentinel(&buf, "{s} {s}", .{ if (sh.approx) "≈" else "=", sh.text }, 0) catch "");
        };
        if (self.mode != .programmer) if (units.shortcut(text)) |req| {
            var p: eval.Problem = .{};
            const st = eval.parse(a, req.amount, self.evalMode(), &p) catch return self.preview.setText("");
            if (st != .expr) return self.preview.setText("");
            var ev: eval.Eval = .{ .a = a, .session = &self.session, .mode = self.evalMode(), .problem = &p };
            const v = ev.eval(st.expr, null) catch return self.preview.setText("");
            const shown = num.format(a, .{ .approx = units.convert(req.from.category, req.from.unit, req.to.unit, v.toFloat()) }, self.style) catch return;
            var buf: [256]u8 = undefined;
            return self.preview.setText(std.fmt.bufPrintSentinel(&buf, "= {s} {s}", .{ shown, units.shortName(req.to) }, 0) catch "");
        };
        var p: eval.Problem = .{};
        const st = eval.parse(a, text, self.evalMode(), &p) catch return self.preview.setText("");
        switch (st) {
            .equation => |eq| {
                const hint: [:0]const u8 = if (self.formula != null)
                    t("Enter works out the letter left empty (or simplifies the formula)")
                else if (eq.l.* == .name) t("Enter sets the variable or solves the equation") else if (eq.l.* == .call) t("Enter defines the function or solves the equation") else t("Enter solves the equation");
                self.preview.setText(hint);
            },
            .expr => |n| {
                var ev: eval.Eval = .{ .a = a, .session = &self.session, .mode = self.evalMode(), .problem = &p };
                if (self.mode != .programmer and rich.needs(n, &self.session)) {
                    var rr = rich.Rich.init(&ev);
                    const rv = rr.value(n, null) catch return self.preview.setText("");
                    const text2 = rich.format(a, rv, self.style) catch return;
                    return self.setPreviewLine(if (rich.isExact(rv)) "=" else "≈", text2);
                }
                const v = ev.eval(n, null) catch |e| {
                    if (e == error.Domain and self.mode != .programmer) {
                        var rr = rich.Rich.init(&ev);
                        if (rr.value(n, null)) |rv| {
                            const text2 = rich.format(a, rv, self.style) catch return;
                            return self.setPreviewLine(if (rich.isExact(rv)) "=" else "≈", text2);
                        } else |_| {}
                    }
                    if (e == error.UnknownName and self.mode != .programmer) {
                        const tidy = simplify.simplify(a, &ev, n) catch return self.preview.setText("");
                        var buf: [1024]u8 = undefined;
                        return self.preview.setText(std.fmt.bufPrintSentinel(&buf, "→ {s}", .{tidy}, 0) catch "");
                    }
                    return self.preview.setText("");
                };
                const shown = self.displayText(a, v) catch return;
                self.setPreviewLine(if (v.isExact()) "=" else "≈", shown);
                if (self.mode == .programmer) if (num.int128(v)) |i| {
                    self.int_value = num.wrap(i, self.word);
                    self.showProgrammerValue();
                };
            },
        }
    }

    // ---- memory ----------------------------------------------------------------------------

    /// The value to store: the last result, or what the entry works out to.
    fn currentValue(self: *Calc, a: std.mem.Allocator) ?num.Number {
        const text = if (self.fresh) (self.plain orelse return null) else self.entryText();
        if (std.mem.trim(u8, text, " ").len == 0) return null;
        const c = cleaned(a, text) catch return null;
        var p: eval.Problem = .{};
        // On the window's thread: the short time limit, not the 8 seconds an Enter may take.
        const st = eval.parse(a, c, self.windowMode(), &p) catch return null;
        if (st != .expr) return null;
        var ev: eval.Eval = .{ .a = a, .session = &self.session, .mode = self.windowMode(), .problem = &p };
        return ev.eval(st.expr, null) catch null;
    }

    fn memoryOp(self: *Calc, c: Cmd) void {
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const v = self.currentValue(a) orelse return;
        var result = v;
        if (c != .ms) {
            const old = if (self.memory) |m| (m.load(a) catch return) else (num.fromInt(a, 0) catch return);
            result = (if (c == .mplus) num.add(a, old, v) else num.sub(a, old, v)) catch return;
        }
        const stored = eval.Stored.of(self.gpa, result) catch return;
        if (self.memory) |m| m.deinit(self.gpa);
        self.memory = stored;
        self.updateMemory();
        self.saveState();
    }

    fn updateMemory(self: *Calc) void {
        self.memory_label.setText(if (self.memory != null) "M" else "");
    }

    // ---- programmer mode: bases and bits ------------------------------------------------------

    fn buildBases(self: *Calc) void {
        self.bases.as(gtk.Widget).addCssClass("dkde-calc-bases");
        const names = [_][:0]const u8{ "HEX", "DEC", "OCT", "BIN" };
        const values = [_]u8{ 16, 10, 8, 2 };
        for (names, values, 0..) |n, v, i| {
            const row = gtk.Box.new(.horizontal, 8);
            const name = gtk.Label.new(n);
            name.as(gtk.Widget).addCssClass("dim-label");
            name.as(gtk.Widget).setSizeRequest(36, -1);
            name.setXalign(0);
            const value = gtk.Label.new("0");
            value.setXalign(1);
            value.setSelectable(1);
            value.setEllipsize(.start);
            value.as(gtk.Widget).setHexpand(1);
            value.as(gtk.Widget).addCssClass("monospace");
            self.base_labels[i] = value;
            row.append(name.as(gtk.Widget));
            row.append(value.as(gtk.Widget));
            const button = gtk.Button.new();
            button.setChild(row.as(gtk.Widget));
            button.setHasFrame(0);
            button.as(gtk.Widget).setFocusOnClick(0);
            button.as(gtk.Widget).setTooltipText(t("Work in this base"));
            const BaseClick = struct {
                fn f(_: *gtk.Button, c: *Calc) callconv(.c) void {
                    _ = c;
                }
            };
            _ = BaseClick;
            _ = v;
            self.bases.append(button.as(gtk.Widget));
        }
    }

    fn buildBits(self: *Calc) void {
        self.bits.setColumnSpacing(0);
        self.bits.setRowSpacing(0);
        self.bits.as(gtk.Widget).addCssClass("dkde-calc-bits");
        self.bits.as(gtk.Widget).setHalign(.center);
        // Four rows of 16 bits, highest first, with a gap every four.
        for (0..64) |i| {
            const bit: u6 = @intCast(63 - i);
            const b = gtk.Button.newWithLabel("0");
            b.setHasFrame(0);
            b.as(gtk.Widget).setFocusOnClick(0);
            b.as(gtk.Widget).addCssClass("dkde-calc-bit");
            var tip: [32]u8 = undefined;
            b.as(gtk.Widget).setTooltipText(std.fmt.bufPrintSentinel(&tip, "Bit {d}", .{bit}, 0) catch null);
            self.bit_buttons[bit] = b;
            const row: c_int = @intCast(i / 16);
            const col: c_int = @intCast((i % 16) + (i % 16) / 4);
            self.bits.attach(b.as(gtk.Widget), col, row, 1, 1);
            _ = gtk.Button.signals.clicked.connect(b, *Calc, &onBit, self, .{});
            if (i % 16 == 15) {
                var nb: [8]u8 = undefined;
                const label = gtk.Label.new(std.fmt.bufPrintSentinel(&nb, "{d}", .{bit}, 0) catch "");
                label.as(gtk.Widget).addCssClass("dim-label");
                label.as(gtk.Widget).setMarginStart(6);
                self.bits.attach(label.as(gtk.Widget), 20, row, 1, 1);
            }
        }
    }

    fn onBit(button: *gtk.Button, self: *Calc) callconv(.c) void {
        for (self.bit_buttons, 0..) |b, i| {
            if (b != button) continue;
            if (i >= self.word) return;
            self.int_value = num.wrap(self.int_value ^ (@as(i128, 1) << @intCast(i)), self.word);
            self.showResultText(self.int_value);
            self.showProgrammerValue();
            return;
        }
    }

    fn showProgrammerValue(self: *Calc) void {
        if (self.mode != .programmer) return;
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const v = self.int_value;
        for ([_]u8{ 16, 10, 8, 2 }, 0..) |base, i| {
            const text = num.formatBase(a, v, base, self.word, true) catch continue;
            const z = a.dupeSentinel(u8, text, 0) catch continue;
            self.base_labels[i].setText(z);
            self.base_labels[i].as(gtk.Widget).getParent().?.getParent().?.setSensitive(1);
        }
        const mask: u128 = if (self.word >= 128) std.math.maxInt(u128) else (@as(u128, 1) << @intCast(self.word)) - 1;
        const u: u128 = @as(u128, @bitCast(v)) & mask;
        for (self.bit_buttons, 0..) |b, i| {
            b.setLabel(if (i < 128 and (u >> @intCast(i)) & 1 == 1) "1" else "0");
            b.as(gtk.Widget).setSensitive(@intFromBool(i < self.word));
        }
    }

    // ---- history, variables and functions ------------------------------------------------------

    fn buildHistory(self: *Calc) *gtk.Widget {
        const box = gtk.Box.new(.vertical, 6);
        const title = gtk.Label.new(t("History"));
        title.setXalign(0);
        title.as(gtk.Widget).addCssClass("heading");
        box.append(title.as(gtk.Widget));
        const scroll = gtk.ScrolledWindow.new();
        self.history_scroll = scroll;
        scroll.setChild(self.history_list.as(gtk.Widget));
        scroll.as(gtk.Widget).setVexpand(1);
        scroll.setPolicy(.never, .automatic);
        self.history_list.setSelectionMode(.none);
        self.history_list.setActivateOnSingleClick(1);
        self.history_list.as(gtk.Widget).addCssClass("dkde-calc-history");
        _ = gtk.ListBox.signals.row_activated.connect(self.history_list, *Calc, &onHistoryRow, self, .{});
        const history_click = gtk.GestureClick.new();
        history_click.as(gtk.GestureSingle).setButton(3);
        _ = gtk.GestureClick.signals.pressed.connect(history_click, *Calc, &onHistoryRightClick, self, .{});
        self.history_list.as(gtk.Widget).addController(history_click.as(gtk.EventController));
        box.append(scroll.as(gtk.Widget));
        const hint = gtk.Label.new(t("Click a line to use its result."));
        hint.setXalign(0);
        hint.as(gtk.Widget).addCssClass("dim-label");
        box.append(hint.as(gtk.Widget));
        const clear_button = gtk.Button.newWithLabel(t("Clear History"));
        clear_button.as(gtk.Widget).setTooltipText(t("Forget every calculation (variables and functions are kept)"));
        _ = gtk.Button.signals.clicked.connect(clear_button, *Calc, &onClearHistory, self, .{});
        box.append(clear_button.as(gtk.Widget));

        const vtitle = gtk.Label.new(t("Variables and Functions"));
        vtitle.setXalign(0);
        vtitle.as(gtk.Widget).addCssClass("heading");
        vtitle.as(gtk.Widget).setMarginTop(8);
        box.append(vtitle.as(gtk.Widget));
        const vscroll = gtk.ScrolledWindow.new();
        vscroll.setChild(self.vars_list.as(gtk.Widget));
        vscroll.setPolicy(.never, .automatic);
        vscroll.as(gtk.Widget).setSizeRequest(-1, 120);
        self.vars_list.setSelectionMode(.none);
        self.vars_list.setActivateOnSingleClick(1);
        _ = gtk.ListBox.signals.row_activated.connect(self.vars_list, *Calc, &onVarRow, self, .{});
        box.append(vscroll.as(gtk.Widget));
        const vhint = gtk.Label.new(t("Set one with x = 5 or f(x) = x² + 1."));
        vhint.setXalign(0);
        vhint.setWrap(1);
        vhint.setMaxWidthChars(40);
        vhint.as(gtk.Widget).addCssClass("dim-label");
        box.append(vhint.as(gtk.Widget));
        return box.as(gtk.Widget);
    }

    fn addHistory(self: *Calc, expr: []const u8, result: []const u8) void {
        const e = self.gpa.dupe(u8, expr) catch return;
        const r = self.gpa.dupe(u8, result) catch {
            self.gpa.free(e);
            return;
        };
        self.history.append(self.gpa, .{ .expr = e, .result = r }) catch {
            self.gpa.free(e);
            self.gpa.free(r);
            return;
        };
        const limit: usize = @intCast(std.math.clamp(self.config.getInt("calc", "history-size", 200), 0, 10000));
        while (self.history.items.len > limit) {
            const old = self.history.orderedRemove(0);
            self.gpa.free(old.expr);
            self.gpa.free(old.result);
        }
        self.fillHistory();
    }

    fn onClearHistory(_: *gtk.Button, self: *Calc) callconv(.c) void {
        self.onMenuAction("clear-history");
    }

    fn typesetLine(text: []const u8, css: [:0]const u8) ?*gtk.Widget {
        if (!stacked_on) return null;
        return mathview.MathView.create(std.heap.c_allocator, text, css);
    }

    /// The most of a line a history row shows: a label of thirty thousand digits, wrapped at forty, is a window that freezes.
    /// The row still holds the whole result (a click uses that).
    const history_shown = 4095;

    /// `text`, or its first 4095 bytes (whole characters) and an ellipsis.
    fn shownText(buf: *[history_shown + 4]u8, text: []const u8) [:0]const u8 {
        var n = @min(text.len, history_shown);
        if (n < text.len) while (n > 0 and (text[n] & 0xC0) == 0x80) : (n -= 1) {};
        @memcpy(buf[0..n], text[0..n]);
        var end = n;
        if (n < text.len) {
            const dots = "\u{2026}";
            @memcpy(buf[end..][0..dots.len], dots);
            end += dots.len;
        }
        buf[end] = 0;
        return buf[0..end :0];
    }

    fn historyRow(h: HistoryItem) *gtk.Widget {
        const box = gtk.Box.new(.vertical, 0);
        box.as(gtk.Widget).setMarginTop(4);
        box.as(gtk.Widget).setMarginBottom(4);
        var buf: [history_shown + 4]u8 = undefined;
        // A line with a fraction, a power or a root in it is typeset; the rest stays a label.
        if (typesetLine(h.expr, "dim-label")) |w| {
            box.append(w);
        } else {
            const e = gtk.Label.new(shownText(&buf, h.expr));
            e.setXalign(1);
            e.setWrap(1);
            e.setMaxWidthChars(40);
            e.setWrapMode(.word_char);
            e.as(gtk.Widget).addCssClass("dim-label");
            box.append(e.as(gtk.Widget));
        }
        if (typesetLine(h.result, "dkde-calc-history-result")) |w| {
            box.append(w);
        } else {
            const r = gtk.Label.new(shownText(&buf, h.result));
            r.setXalign(1);
            r.setWrap(1);
            r.setMaxWidthChars(40);
            r.setWrapMode(.word_char);
            r.as(gtk.Widget).addCssClass("dkde-calc-history-result");
            box.append(r.as(gtk.Widget));
        }
        return box.as(gtk.Widget);
    }

    fn fillHistory(self: *Calc) void {
        self.history_list.removeAll();
        self.tape_list.removeAll();
        // The History pane: newest first. The tape: oldest first, scrolled to the newest.
        var i = self.history.items.len;
        while (i > 0) {
            i -= 1;
            self.history_list.append(historyRow(self.history.items[i]));
        }
        for (self.history.items) |h| self.tape_list.append(historyRow(h));
        if (self.expanded) self.scrollTape();
    }

    fn scrollTape(self: *Calc) void {
        self.tape_stick = true;
        onTapeSized(self.tape_scroll.getVadjustment(), self);
        // Layout settles after this call: once more a moment later.
        if (self.tape_timer != 0) _ = glib.Source.remove(self.tape_timer);
        self.tape_timer = glib.timeoutAdd(60, onTapeLater, self);
    }

    fn onTapeLater(data: ?*anyopaque) callconv(.c) c_int {
        const self: *Calc = @ptrCast(@alignCast(data.?));
        self.tape_timer = 0;
        if (!self.tape_stick) return 0;
        // A value set while the view is being laid out is not drawn; set it again from here.
        const adj = self.tape_scroll.getVadjustment();
        adj.setValue(0);
        adj.setValue(adj.getUpper() - adj.getPageSize());
        return 0;
    }

    fn onTapeNotify(adj: *gtk.Adjustment, _: *gobject.ParamSpec, self: *Calc) callconv(.c) void {
        onTapeSized(adj, self);
    }

    /// The tape grew or was resized: stay at the newest line.
    fn onTapeSized(adj: *gtk.Adjustment, self: *Calc) callconv(.c) void {
        if (self.tape_stick) adj.setValue(adj.getUpper() - adj.getPageSize());
    }

    fn onTapeRightClick(_: *gtk.GestureClick, _: c_int, x: f64, y: f64, self: *Calc) callconv(.c) void {
        self.openRowMenu(self.tape_list, false, x, y);
    }

    fn onHistoryRightClick(_: *gtk.GestureClick, _: c_int, x: f64, y: f64, self: *Calc) callconv(.c) void {
        self.openRowMenu(self.history_list, true, x, y);
    }

    /// The menu for a line of the tape or the History pane.
    fn openRowMenu(self: *Calc, list: *gtk.ListBox, newest_first: bool, x: f64, y: f64) void {
        const row = list.getRowAtY(@intFromFloat(y)) orelse return;
        const index: usize = @intCast(row.getIndex());
        if (index >= self.history.items.len) return;
        self.row_index = if (newest_first) self.history.items.len - 1 - index else index;
        if (self.row_popover) |old| {
            old.as(gtk.Widget).unparent();
            self.row_popover = null;
        }
        const popover = gtk.Popover.new();
        popover.setHasArrow(0);
        const box = gtk.Box.new(.vertical, 0);
        const entries = .{
            .{ "Show work", onRowShowWork },
            .{ "Graph", onRowGraph },
            .{ "Use the expression", onRowUseExpr },
            .{ "Use the result", onRowUseResult },
            .{ "Copy the expression", onRowCopyExpr },
            .{ "Copy the result", onRowCopyResult },
            .{ "Remove from history", onRowRemove },
        };
        inline for (entries) |e| {
            const button = gtk.Button.newWithLabel(t(e[0]));
            button.as(gtk.Widget).addCssClass("flat");
            if (button.as(gtk.Button).getChild()) |c| c.setHalign(.start);
            _ = gtk.Button.signals.clicked.connect(button, *Calc, e[1], self, .{});
            box.append(button.as(gtk.Widget));
        }
        popover.setChild(box.as(gtk.Widget));
        // Not the list box itself: a child there would be taken for a row (and removeAll would never end).
        const holder: *gtk.Widget = if (newest_first) self.history_scroll.as(gtk.Widget) else self.tape_scroll.as(gtk.Widget);
        popover.as(gtk.Widget).setParent(holder);
        var hx: f64 = x;
        var hy: f64 = y;
        _ = list.as(gtk.Widget).translateCoordinates(holder, x, y, &hx, &hy);
        var rect: gdk.Rectangle = .{ .f_x = @intFromFloat(hx), .f_y = @intFromFloat(hy), .f_width = 1, .f_height = 1 };
        popover.setPointingTo(&rect);
        self.row_popover = popover;
        _ = gtk.Popover.signals.closed.connect(popover, *Calc, &onRowMenuClosed, self, .{});
        popover.popup();
    }

    /// The menu is done with: it comes off its parent once GTK has finished closing it.
    fn onRowMenuClosed(_: *gtk.Popover, self: *Calc) callconv(.c) void {
        if (self.row_idle == 0) self.row_idle = glib.idleAdd(releaseRowMenu, self);
    }

    fn releaseRowMenu(data: ?*anyopaque) callconv(.c) c_int {
        const self: *Calc = @ptrCast(@alignCast(data.?));
        self.row_idle = 0;
        if (self.row_popover) |p| {
            if (p.as(gtk.Widget).getParent() != null) p.as(gtk.Widget).unparent();
            self.row_popover = null;
        }
        return 0;
    }

    fn closeRowMenu(self: *Calc) void {
        if (self.row_popover) |p| p.popdown();
    }

    fn rowItem(self: *Calc) ?HistoryItem {
        if (self.row_index >= self.history.items.len) return null;
        return self.history.items[self.row_index];
    }

    fn onRowShowWork(_: *gtk.Button, self: *Calc) callconv(.c) void {
        self.closeRowMenu();
        const h = self.rowItem() orelse return;
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        self.showPane(.steps);
        self.showSteps(a, cleaned(a, h.expr) catch return);
    }

    fn onRowGraph(_: *gtk.Button, self: *Calc) callconv(.c) void {
        self.closeRowMenu();
        const h = self.rowItem() orelse return;
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const text = cleaned(a, h.expr) catch return;
        // The entry itself, or the expression it was worked out from.
        if (eval.graphable(a, &self.session, text, self.evalMode())) |g| {
            self.showPane(.graph);
            if (!self.graph.has(g)) self.graph.plot(g, null);
        } else {
            self.preview.as(gtk.Widget).removeCssClass("error");
            self.preview.setText(t("That entry is not a function of x, so there is nothing to graph."));
        }
    }

    fn onRowUseExpr(_: *gtk.Button, self: *Calc) callconv(.c) void {
        self.closeRowMenu();
        const h = self.rowItem() orelse return;
        self.fresh = false;
        self.setEntry(h.expr);
        _ = self.entry.as(gtk.Widget).grabFocus();
        self.entry.as(gtk.Editable).setPosition(-1);
    }

    fn onRowUseResult(_: *gtk.Button, self: *Calc) callconv(.c) void {
        self.closeRowMenu();
        if (self.rowItem()) |h| self.useHistoryResult(h);
    }

    fn copyText(self: *Calc, text: []const u8) void {
        const z = self.gpa.dupeSentinel(u8, text, 0) catch return;
        defer self.gpa.free(z);
        self.window.as(gtk.Widget).getClipboard().setText(z);
    }

    fn onRowCopyExpr(_: *gtk.Button, self: *Calc) callconv(.c) void {
        self.closeRowMenu();
        if (self.rowItem()) |h| self.copyText(h.expr);
    }

    fn onRowCopyResult(_: *gtk.Button, self: *Calc) callconv(.c) void {
        self.closeRowMenu();
        if (self.rowItem()) |h| self.copyText(h.result);
    }

    fn onRowRemove(_: *gtk.Button, self: *Calc) callconv(.c) void {
        self.closeRowMenu();
        if (self.row_index >= self.history.items.len) return;
        const old = self.history.orderedRemove(self.row_index);
        self.gpa.free(old.expr);
        self.gpa.free(old.result);
        self.fillHistory();
        self.saveState();
    }

    fn onTapeRow(_: *gtk.ListBox, row: *gtk.ListBoxRow, self: *Calc) callconv(.c) void {
        const index: usize = @intCast(row.getIndex());
        if (index >= self.history.items.len) return;
        self.useHistoryResult(self.history.items[index]);
    }

    fn onHistoryRow(_: *gtk.ListBox, row: *gtk.ListBoxRow, self: *Calc) callconv(.c) void {
        const index: usize = @intCast(row.getIndex());
        if (index >= self.history.items.len) return;
        self.useHistoryResult(self.history.items[self.history.items.len - 1 - index]);
    }

    /// Puts a history line's result into the entry (or in at the cursor).
    fn useHistoryResult(self: *Calc, h: HistoryItem) void {
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        const plain = cleaned(arena.allocator(), h.result) catch return;
        // A line such as "x = 5" or "km" results: only the number.
        const value = if (std.mem.lastIndexOf(u8, plain, "= ")) |eq| plain[eq + 2 ..] else plain;
        const first = std.mem.sliceTo(value, ' ');
        if (self.fresh or self.entryText().len == 0) {
            self.fresh = false;
            self.setEntry(first);
        } else self.insert(first);
        _ = self.entry.as(gtk.Widget).grabFocus();
        self.entry.as(gtk.Editable).setPosition(-1);
    }

    fn fillVars(self: *Calc) void {
        self.vars_list.removeAll();
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var it = self.session.vars.iterator();
        while (it.next()) |e| {
            const v = e.value_ptr.load(a) catch continue;
            const shown = num.format(a, v, self.style) catch continue;
            self.varRow(e.key_ptr.*, std.fmt.allocPrint(a, "{s} = {s}", .{ e.key_ptr.*, shown }) catch continue);
        }
        var rit = self.session.rich.iterator();
        while (rit.next()) |e| {
            if (std.mem.eql(u8, e.key_ptr.*, "ans")) continue;
            const v = e.value_ptr.load(a) catch continue;
            const shown = rich.format(a, v, self.style) catch continue;
            self.varRow(e.key_ptr.*, std.fmt.allocPrint(a, "{s} = {s}", .{ e.key_ptr.*, shown }) catch continue);
        }
        var fit = self.session.funcs.iterator();
        while (fit.next()) |e| {
            const params = std.mem.join(a, ", ", @ptrCast(e.value_ptr.params)) catch continue;
            self.varRow(e.key_ptr.*, std.fmt.allocPrint(a, "{s}({s}) = {s}", .{ e.key_ptr.*, params, e.value_ptr.body }) catch continue);
        }
    }

    fn varRow(self: *Calc, name: []const u8, text: []const u8) void {
        const box = gtk.Box.new(.horizontal, 6);
        // Names and bodies of any length (a name has no limit when typed): the widgets copy what they are given.
        const gpa = std.heap.c_allocator;
        const label_text = std.fmt.allocPrintSentinel(gpa, "{s}", .{text}, 0) catch return;
        defer gpa.free(label_text);
        const name_z = std.fmt.allocPrintSentinel(gpa, "{s}", .{name}, 0) catch return;
        defer gpa.free(name_z);
        const l = gtk.Label.new(label_text);
        l.setXalign(0);
        l.setEllipsize(.end);
        l.as(gtk.Widget).setHexpand(1);
        box.append(l.as(gtk.Widget));
        const del = gtk.Button.newFromIconName("edit-delete-symbolic");
        del.setHasFrame(0);
        del.as(gtk.Widget).setTooltipText(t("Forget it"));
        del.as(gtk.Widget).setName(name_z);
        _ = gtk.Button.signals.clicked.connect(del, *Calc, &onForget, self, .{});
        box.append(del.as(gtk.Widget));
        box.as(gtk.Widget).setName(name_z);
        self.vars_list.append(box.as(gtk.Widget));
    }

    fn onVarRow(_: *gtk.ListBox, row: *gtk.ListBoxRow, self: *Calc) callconv(.c) void {
        const child = row.getChild() orelse return;
        const name = std.mem.span(child.getName());
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        const text = if (self.session.funcs.contains(name)) std.fmt.allocPrint(arena.allocator(), "{s}(", .{name}) catch return else name;
        self.insert(text);
        _ = self.entry.as(gtk.Widget).grabFocus();
    }

    fn onForget(button: *gtk.Button, self: *Calc) callconv(.c) void {
        const name = std.mem.span(button.as(gtk.Widget).getName());
        // A copy: removing the entry frees the key this name may be read from, and the name may be of any length.
        const copy = self.gpa.dupe(u8, name) catch return;
        defer self.gpa.free(copy);
        _ = self.session.remove(copy);
        self.saveState();
        // Rebuilding the list destroys this button: do it when idle.
        if (self.vars_idle == 0) self.vars_idle = glib.idleAdd(refillVars, self);
        self.graph.refresh();
    }

    fn refillVars(data: ?*anyopaque) callconv(.c) c_int {
        const self: *Calc = @ptrCast(@alignCast(data.?));
        self.vars_idle = 0;
        self.fillVars();
        return 0;
    }

    // ---- unit conversion -------------------------------------------------------------------

    fn buildUnits(self: *Calc) *gtk.Widget {
        const box = gtk.Box.new(.vertical, 8);
        const title = gtk.Label.new(t("Unit Conversion"));
        title.setXalign(0);
        title.as(gtk.Widget).addCssClass("heading");
        box.append(title.as(gtk.Widget));

        var names: [units.categories.len + 1:null]?[*:0]const u8 = @splat(null);
        inline for (units.categories, 0..) |c, i| names[i] = @ptrCast((c.label ++ "\x00").ptr);
        self.unit_category = gtk.DropDown.newFromStrings(@ptrCast(&names));
        _ = gobject.Object.signals.notify.connect(self.unit_category, *Calc, &onUnitCategory, self, .{ .detail = "selected" });
        box.append(self.unit_category.as(gtk.Widget));

        const from_label = gtk.Label.new(t("From"));
        from_label.setXalign(0);
        box.append(from_label.as(gtk.Widget));
        self.unit_value = gtk.Entry.new();
        self.unit_value.as(gtk.Editable).setText("1");
        self.unit_value.as(gtk.Widget).addCssClass("dkde-calc-unit-value");
        _ = gtk.Editable.signals.changed.connect(self.unit_value.as(gtk.Editable), *Calc, &onUnitChanged, self, .{});
        box.append(self.unit_value.as(gtk.Widget));
        self.unit_from = gtk.DropDown.new(null, null);
        _ = gobject.Object.signals.notify.connect(self.unit_from, *Calc, &onUnitPick, self, .{ .detail = "selected" });
        box.append(self.unit_from.as(gtk.Widget));

        const swap = gtk.Button.newWithLabel("⇅");
        swap.as(gtk.Widget).setTooltipText(t("Swap the units"));
        swap.as(gtk.Widget).setHalign(.center);
        _ = gtk.Button.signals.clicked.connect(swap, *Calc, &onUnitSwap, self, .{});
        box.append(swap.as(gtk.Widget));

        const to_label = gtk.Label.new(t("To"));
        to_label.setXalign(0);
        box.append(to_label.as(gtk.Widget));
        self.unit_to = gtk.DropDown.new(null, null);
        _ = gobject.Object.signals.notify.connect(self.unit_to, *Calc, &onUnitPick, self, .{ .detail = "selected" });
        box.append(self.unit_to.as(gtk.Widget));
        self.unit_result = gtk.Label.new("");
        self.unit_result.setXalign(0);
        self.unit_result.setSelectable(1);
        self.unit_result.setWrap(1);
        self.unit_result.setMaxWidthChars(40);
        self.unit_result.as(gtk.Widget).addCssClass("dkde-calc-unit-result");
        box.append(self.unit_result.as(gtk.Widget));

        const hint = gtk.Label.new(t("In the calculator, type for example 5 km in mi or 100 °F to °C."));
        hint.setXalign(0);
        hint.setWrap(1);
        hint.setMaxWidthChars(40);
        hint.as(gtk.Widget).addCssClass("dim-label");
        hint.as(gtk.Widget).setVexpand(1);
        hint.as(gtk.Widget).setValign(.end);
        box.append(hint.as(gtk.Widget));
        self.fillUnits(0);
        return box.as(gtk.Widget);
    }

    fn fillUnits(self: *Calc, category: usize) void {
        const c = units.categories[category];
        var names: [32:null]?[*:0]const u8 = @splat(null);
        var bufs: [32][80]u8 = undefined;
        for (c.units, 0..) |un, i| {
            if (i >= 31) break;
            const label: [:0]const u8 = std.fmt.bufPrintSentinel(&bufs[i], "{s} ({s})", .{ un.label, un.names[0] }, 0) catch "?";
            names[i] = label.ptr;
        }
        const from_model = gtk.StringList.new(@ptrCast(&names));
        const to_model = gtk.StringList.new(@ptrCast(&names));
        self.unit_from.setModel(from_model.as(gio.ListModel));
        self.unit_to.setModel(to_model.as(gio.ListModel));
        from_model.as(gobject.Object).unref();
        to_model.as(gobject.Object).unref();
        self.unit_to.setSelected(@intCast(@min(1, c.units.len - 1)));
        self.convertUnits();
    }

    fn onUnitCategory(dd: *gtk.DropDown, _: *gobject.ParamSpec, self: *Calc) callconv(.c) void {
        const i = dd.getSelected();
        if (i < units.categories.len) self.fillUnits(i);
    }

    fn onUnitPick(_: *gtk.DropDown, _: *gobject.ParamSpec, self: *Calc) callconv(.c) void {
        self.convertUnits();
    }

    fn onUnitChanged(_: *gtk.Editable, self: *Calc) callconv(.c) void {
        self.convertUnits();
    }

    fn onUnitSwap(_: *gtk.Button, self: *Calc) callconv(.c) void {
        const f = self.unit_from.getSelected();
        self.unit_from.setSelected(self.unit_to.getSelected());
        self.unit_to.setSelected(f);
    }

    fn convertUnits(self: *Calc) void {
        const ci = self.unit_category.getSelected();
        if (ci >= units.categories.len) return;
        const c = units.categories[ci];
        const from = self.unit_from.getSelected();
        const to = self.unit_to.getSelected();
        if (from >= c.units.len or to >= c.units.len) return;
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const text = cleaned(a, std.mem.span(self.unit_value.as(gtk.Editable).getText())) catch return;
        var p: eval.Problem = .{};
        // Worked out at each key, on the window's thread: the short time limit.
        const unit_mode: eval.Mode = .{ .angle = self.angle, .time_ms = 200 };
        const st = eval.parse(a, text, unit_mode, &p) catch return self.unit_result.setText("");
        if (st != .expr) return self.unit_result.setText("");
        var ev: eval.Eval = .{ .a = a, .session = &self.session, .mode = unit_mode, .problem = &p };
        const v = ev.eval(st.expr, null) catch return self.unit_result.setText("");
        const r = units.convert(ci, from, to, v.toFloat());
        const shown = num.format(a, num.fromFloat(r) catch return self.unit_result.setText("—"), self.style) catch return;
        var buf: [256]u8 = undefined;
        self.unit_result.setText(std.fmt.bufPrintSentinel(&buf, "= {s} {s}", .{ shown, c.units[to].names[0] }, 0) catch "");
    }

    // ---- currencies -------------------------------------------------------------------------
    //
    // Rates come from rates.zig's sources only when View > Update Exchange Rates is
    // chosen; otherwise the last copy in the cache directory is used.

    /// Today (local), as days since 1970-01-01, for `today`.
    fn todayDays() i64 {
        const now = glib.DateTime.newNowLocal() orelse return 0;
        defer now.unref();
        return quantity.civilToDays(now.getYear(), @intCast(now.getMonth()), @intCast(now.getDayOfMonth()));
    }

    fn ratesPath(self: *Calc) ?[]u8 {
        return std.fmt.allocPrint(self.gpa, "{s}/dkde/calc-rates", .{std.mem.span(glib.getUserCacheDir())}) catch null;
    }

    /// Makes `fetched` (copied) plus the manual rates the rates in use.
    fn setRates(self: *Calc, fetched: []const quantity.Currency) void {
        var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
        const a = arena.allocator();
        const text = rates.serialize(a, fetched) catch return arena.deinit();
        const copy = rates.deserialize(a, text) catch return arena.deinit();
        const merged = rates.merge(a, copy, self.manual.items) catch return arena.deinit();
        const text2 = rates.serialize(a, merged) catch return arena.deinit();
        const table = rates.deserialize(a, text2) catch return arena.deinit();
        quantity.setCurrencies(table);
        self.fetched = copy;
        if (self.rate_arena) |*old| {
            var kept = old.*;
            // A calculation on another thread may still be reading it.
            if (self.jobs.items.len == 0) kept.deinit() else self.old_rates.append(self.gpa, kept) catch {};
        }
        self.rate_arena = arena;
        self.showRateStatus();
    }

    fn manualPath(self: *Calc) ?[:0]u8 {
        return self.statePath("calc-rates-manual");
    }

    fn loadManualRates(self: *Calc) void {
        const path = self.manualPath() orelse return;
        defer self.gpa.free(path);
        const text = (common.fsio.readFile(self.gpa, path, 1 << 20) catch null) orelse return;
        defer self.gpa.free(text);
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        const list = rates.deserialize(arena.allocator(), text) catch return;
        for (list) |c| self.putManual(c.code, c.usd, c.date) catch {};
    }

    fn saveManualRates(self: *Calc) void {
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        const text = rates.serialize(arena.allocator(), self.manual.items) catch return;
        const path = self.manualPath() orelse return;
        defer self.gpa.free(path);
        if (std.fs.path.dirname(path)) |dir| common.fsio.makePath(dir) catch {};
        common.fsio.writeFileAtomic(path, text) catch {};
    }

    fn dropManual(self: *Calc, code: []const u8) bool {
        for (self.manual.items, 0..) |c, i| if (std.mem.eql(u8, c.code, code)) {
            const old = self.manual.orderedRemove(i);
            self.gpa.free(old.usd);
            self.gpa.free(old.date);
            return true;
        };
        return false;
    }

    /// A rate typed in by hand for `code` (dollars per unit), replacing an earlier one.
    fn putManual(self: *Calc, code: []const u8, usd: []const u8, date: []const u8) !void {
        const canon = quantity.canonicalCode(code) orelse return error.Domain;
        _ = self.dropManual(canon);
        const u = try self.gpa.dupe(u8, usd);
        errdefer self.gpa.free(u);
        const d = try self.gpa.dupe(u8, date);
        errdefer self.gpa.free(d);
        const kind: quantity.Kind = if (std.mem.eql(u8, canon, "GBK")) .goldback else for (quantity.fiat_codes) |f| {
            if (std.mem.eql(u8, f, canon)) break .fiat;
        } else .crypto;
        try self.manual.append(self.gpa, .{ .code = canon, .kind = kind, .usd = u, .date = d, .source = "manual" });
    }

    /// Dollars per unit of `code` in the rates in use, as a number.
    fn usdOf(code: []const u8) ?f64 {
        for (quantity.currencies()) |c| if (std.mem.eql(u8, c.code, code)) {
            if (std.mem.indexOfScalar(u8, c.usd, '/')) |i| {
                const n = std.fmt.parseFloat(f64, c.usd[0..i]) catch return null;
                const dn = std.fmt.parseFloat(f64, c.usd[i + 1 ..]) catch return null;
                return n / dn;
            }
            return std.fmt.parseFloat(f64, c.usd) catch null;
        };
        return null;
    }

    /// "1 FROM = x TO", typed by hand: used instead of the fetched rate of FROM.
    fn setManualRate(self: *Calc) void {
        const from = currencyCode(self.cur_from.getSelected());
        const to = currencyCode(self.cur_to.getSelected());
        var buf: [200]u8 = undefined;
        if (std.mem.eql(u8, from, "USD")) return self.cur_status.setText(t("The dollar is the base of every rate; choose another currency to set."));
        if (std.mem.eql(u8, from, to)) return self.cur_status.setText(t("Choose two different currencies."));
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const typed = cleaned(a, std.mem.trim(u8, std.mem.span(self.cur_manual.as(gtk.Editable).getText()), " ")) catch return;
        const x = std.fmt.parseFloat(f64, typed) catch return self.cur_status.setText(t("Type the rate as a number, for example 1.0842."));
        if (!(x > 0) or !std.math.isFinite(x)) return self.cur_status.setText(t("The rate must be a number above zero."));
        const to_usd = usdOf(to) orelse return self.cur_status.setText(std.fmt.bufPrintSentinel(&buf, "No rate for {s} yet: update the rates, or set {s} by hand first.", .{ to, to }, 0) catch "");
        const product = x * to_usd;
        if (!(product > 0) or !std.math.isFinite(product)) return self.cur_status.setText(t("The rate must be a number above zero."));
        const usd = std.fmt.allocPrint(a, "{d}", .{product}) catch return;
        // rates.zig reads only plain numbers of up to 40 characters: anything else would be dropped without a word.
        if (usd.len > 40) return self.cur_status.setText(t("That rate is too large or too small to keep."));
        const when = rates.dateText(a, @divFloor(glib.getRealTime(), std.time.us_per_s)) catch "";
        self.putManual(from, usd, when) catch return;
        self.saveManualRates();
        self.setRates(self.fetched);
        self.cur_status.setText(std.fmt.bufPrintSentinel(&buf, "Manual rate set: 1 {s} = {s} {s}. The fetched rate is not used while it stays.", .{ from, typed, to }, 0) catch "");
        self.convertCurrency();
        self.refreshPreview();
    }

    fn clearManualRate(self: *Calc) void {
        const from = currencyCode(self.cur_from.getSelected());
        var buf: [160]u8 = undefined;
        if (!self.dropManual(from)) return self.cur_status.setText(std.fmt.bufPrintSentinel(&buf, "{s} has no manual rate.", .{from}, 0) catch "");
        self.saveManualRates();
        self.setRates(self.fetched);
        self.cur_status.setText(std.fmt.bufPrintSentinel(&buf, "Manual rate of {s} removed.", .{from}, 0) catch "");
        self.convertCurrency();
        self.refreshPreview();
    }

    fn onManualSet(_: *gtk.Button, self: *Calc) callconv(.c) void {
        self.setManualRate();
    }

    fn onManualClear(_: *gtk.Button, self: *Calc) callconv(.c) void {
        self.clearManualRate();
    }

    fn loadRates(self: *Calc) void {
        const path = self.ratesPath() orelse return;
        defer self.gpa.free(path);
        const text = (common.fsio.readFile(self.gpa, path, 1 << 20) catch null) orelse return;
        defer self.gpa.free(text);
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        const list = rates.deserialize(arena.allocator(), text) catch return;
        self.setRates(list);
    }

    fn saveRates(self: *Calc, a: std.mem.Allocator, list: []const quantity.Currency) void {
        const text = rates.serialize(a, list) catch return;
        const path = self.ratesPath() orelse return;
        defer self.gpa.free(path);
        if (std.fs.path.dirname(path)) |dir| common.fsio.makePath(dir) catch {};
        common.fsio.writeFileAtomic(path, text) catch {};
    }

    fn showRateStatus(self: *Calc) void {
        if (!self.cur_ready) return;
        const list = quantity.currencies();
        var buf: [320]u8 = undefined;
        var newest: []const u8 = "";
        for (list) |c| if (std.mem.order(u8, c.date, newest) == .gt) {
            newest = c.date;
        };
        const msg: [:0]const u8 = if (list.len == 0)
            t("No rates yet. Update them from View ▸ Update Exchange Rates.")
        else
            std.fmt.bufPrintSentinel(&buf, "{d} currencies{s}. Newest rate: {s}.", .{ list.len, if (self.manual.items.len > 0) " (some set by hand)" else "", newest }, 0) catch "";
        self.cur_status.setText(msg);
    }

    /// Under a result that used currencies: where the rates came from and when.
    fn noteRatesUsed(self: *Calc, a: std.mem.Allocator) void {
        const used = quantity.usedRates();
        if (used.len == 0) return;
        var line: std.ArrayList(u8) = .empty;
        line.appendSlice(a, "Rates: ") catch return;
        for (used, 0..) |c, i| {
            line.print(a, "{s}{s} {s} ({s})", .{ if (i > 0) "; " else "", c.code, c.date, c.source }) catch return;
        }
        const z = a.dupeSentinel(u8, line.items, 0) catch return;
        self.preview.setText(z);
    }

    const RateJob = struct {
        /// Null once the window is gone: the fetch then finishes into nothing.
        calc: ?*Calc,
        gpa: std.mem.Allocator,
        got: std.ArrayList(quantity.Currency) = .empty,
        errors: u8 = 0,
        arena: std.heap.ArenaAllocator,
    };

    fn updateRates(self: *Calc) void {
        if (self.updating) return;
        const job = self.gpa.create(RateJob) catch return;
        job.* = .{ .calc = self, .gpa = self.gpa, .arena = std.heap.ArenaAllocator.init(self.gpa) };
        const thread = std.Thread.spawn(.{}, rateWorker, .{job}) catch {
            job.arena.deinit();
            self.gpa.destroy(job);
            return self.cur_status.setText(t("Could not start the update."));
        };
        thread.detach();
        self.rate_job = job;
        self.updating = true;
        self.cur_button.as(gtk.Widget).setSensitive(0);
        self.cur_status.setText(t("Updating exchange rates…"));
    }

    fn rateWorker(job: *RateJob) void {
        const a = job.arena.allocator();
        const now = rates.dateText(a, @divFloor(glib.getRealTime(), std.time.us_per_s)) catch "";
        const Src = struct { url: []const u8, kind: u8 };
        const sources = [_]Src{
            .{ .url = rates.ecb_url, .kind = 0 },
            .{ .url = rates.coingecko_url, .kind = 1 },
            .{ .url = rates.goldback_url, .kind = 2 },
        };
        for (sources) |src| {
            const body = common.feeds.fetchWith(a, src.url, null, "*/*") catch {
                job.errors += 1;
                continue;
            };
            const list = switch (src.kind) {
                0 => rates.parseEcb(a, body),
                1 => rates.parseCoingecko(a, body, now),
                else => rates.parseGoldback(a, body),
            } catch {
                job.errors += 1;
                continue;
            };
            job.got.appendSlice(a, list) catch {};
        }
        _ = glib.idleAdd(rateDone, job);
    }

    fn rateDone(data: ?*anyopaque) callconv(.c) c_int {
        const job: *RateJob = @ptrCast(@alignCast(data.?));
        const gpa = job.gpa;
        defer {
            job.arena.deinit();
            gpa.destroy(job);
        }
        const self = job.calc orelse return 0;
        self.rate_job = null;
        self.updating = false;
        self.cur_button.as(gtk.Widget).setSensitive(1);
        if (job.got.items.len > 0) {
            const a = job.arena.allocator();
            if (rates.merge(a, self.fetched, job.got.items)) |merged| {
                self.setRates(merged);
                self.saveRates(a, merged);
            } else |_| {}
        }
        if (job.errors > 0) {
            var buf: [160]u8 = undefined;
            const msg = std.fmt.bufPrintSentinel(&buf, "{d} of 3 sources could not be read; the last rates are kept for those.", .{job.errors}, 0) catch "";
            self.cur_status.setText(msg);
        }
        self.convertCurrency();
        self.refreshPreview();
        return 0;
    }

    fn buildCurrency(self: *Calc) *gtk.Widget {
        const box = gtk.Box.new(.vertical, 8);
        const title = gtk.Label.new(t("Currency"));
        title.setXalign(0);
        title.as(gtk.Widget).addCssClass("heading");
        box.append(title.as(gtk.Widget));

        var names: [quantity.fiat_codes.len + quantity.crypto_list.len + 2:null]?[*:0]const u8 = @splat(null);
        var n: usize = 0;
        inline for (quantity.fiat_codes, quantity.fiat_names) |c, nm| {
            names[n] = @ptrCast((c ++ " (" ++ nm ++ ")\x00").ptr);
            n += 1;
        }
        inline for (quantity.crypto_list) |c| {
            names[n] = @ptrCast((c.code ++ " (" ++ c.name ++ ")\x00").ptr);
            n += 1;
        }
        names[n] = "GBK (Goldback)";
        self.cur_value = gtk.Entry.new();
        self.cur_value.as(gtk.Editable).setText("1");
        _ = gtk.Editable.signals.changed.connect(self.cur_value.as(gtk.Editable), *Calc, &onCurrencyChanged, self, .{});
        box.append(self.cur_value.as(gtk.Widget));
        self.cur_from = gtk.DropDown.newFromStrings(@ptrCast(&names));
        self.cur_to = gtk.DropDown.newFromStrings(@ptrCast(&names));
        self.cur_to.setSelected(1);
        _ = gobject.Object.signals.notify.connect(self.cur_from, *Calc, &onCurrencyPick, self, .{ .detail = "selected" });
        _ = gobject.Object.signals.notify.connect(self.cur_to, *Calc, &onCurrencyPick, self, .{ .detail = "selected" });
        box.append(self.cur_from.as(gtk.Widget));
        box.append(self.cur_to.as(gtk.Widget));
        self.cur_result = gtk.Label.new("");
        self.cur_result.setXalign(0);
        self.cur_result.setSelectable(1);
        self.cur_result.setWrap(1);
        box.append(self.cur_result.as(gtk.Widget));
        const manual_label = gtk.Label.new(t("Manual rate: 1 of the first currency equals this many of the second"));
        manual_label.setXalign(0);
        manual_label.setWrap(1);
        manual_label.setMaxWidthChars(40);
        box.append(manual_label.as(gtk.Widget));
        const manual_row = gtk.Box.new(.horizontal, 6);
        self.cur_manual = gtk.Entry.new();
        self.cur_manual.setPlaceholderText(t("rate"));
        self.cur_manual.as(gtk.Widget).setHexpand(1);
        manual_row.append(self.cur_manual.as(gtk.Widget));
        const set_button = gtk.Button.newWithLabel(t("Set"));
        _ = gtk.Button.signals.clicked.connect(set_button, *Calc, &onManualSet, self, .{});
        manual_row.append(set_button.as(gtk.Widget));
        const clear_button = gtk.Button.newWithLabel(t("Clear"));
        clear_button.as(gtk.Widget).setTooltipText(t("Remove the manual rate of the first currency"));
        _ = gtk.Button.signals.clicked.connect(clear_button, *Calc, &onManualClear, self, .{});
        manual_row.append(clear_button.as(gtk.Widget));
        box.append(manual_row.as(gtk.Widget));
        self.cur_button = gtk.Button.newWithLabel(t("Update exchange rates"));
        _ = gtk.Button.signals.clicked.connect(self.cur_button, *Calc, &onCurrencyUpdate, self, .{});
        box.append(self.cur_button.as(gtk.Widget));
        self.cur_status = gtk.Label.new("");
        self.cur_status.setXalign(0);
        self.cur_status.setWrap(1);
        self.cur_status.setMaxWidthChars(40);
        self.cur_status.as(gtk.Widget).addCssClass("dim-label");
        box.append(self.cur_status.as(gtk.Widget));
        const hint = gtk.Label.new(t("In the calculator, type for example 100 USD to EUR, 0.5 BTC in USD or 3 goldback to USD. Rates are fetched only when you update them."));
        hint.setXalign(0);
        hint.setWrap(1);
        hint.setMaxWidthChars(40);
        hint.as(gtk.Widget).addCssClass("dim-label");
        hint.as(gtk.Widget).setVexpand(1);
        hint.as(gtk.Widget).setValign(.end);
        box.append(hint.as(gtk.Widget));
        self.cur_ready = true;
        self.showRateStatus();
        self.convertCurrency();
        return box.as(gtk.Widget);
    }

    fn onCurrencyChanged(_: *gtk.Editable, self: *Calc) callconv(.c) void {
        self.convertCurrency();
    }
    fn onCurrencyPick(_: *gtk.DropDown, _: *gobject.ParamSpec, self: *Calc) callconv(.c) void {
        self.convertCurrency();
    }
    fn onCurrencyUpdate(_: *gtk.Button, self: *Calc) callconv(.c) void {
        self.updateRates();
    }

    fn currencyCode(i: u32) []const u8 {
        if (i < quantity.fiat_codes.len) return quantity.fiat_codes[i];
        const j = i - quantity.fiat_codes.len;
        if (j < quantity.crypto_list.len) return quantity.crypto_list[j].code;
        return "GBK";
    }

    fn convertCurrency(self: *Calc) void {
        if (!self.cur_ready) return;
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const amount = cleaned(a, std.mem.span(self.cur_value.as(gtk.Editable).getText())) catch return;
        if (amount.len == 0) return self.cur_result.setText("");
        const text = std.fmt.allocPrint(a, "({s}) {s} to {s}", .{ amount, currencyCode(self.cur_from.getSelected()), currencyCode(self.cur_to.getSelected()) }) catch return;
        var p: eval.Problem = .{};
        // Worked out at each key.
        var mode = self.evalMode();
        mode.time_ms = 200;
        const out = eval.run(a, &self.session, text, mode, &p) catch |e| {
            return self.cur_result.setText(if (e == error.NoRates) t("No exchange rates yet.") else "");
        };
        switch (out) {
            .value => |v| {
                const shown = self.displayText(a, v) catch return;
                self.cur_result.setText(a.dupeSentinel(u8, shown, 0) catch return);
            },
            .rich => |v| {
                const shown = rich.format(a, v, self.style) catch return;
                self.cur_result.setText(a.dupeSentinel(u8, shown, 0) catch return);
            },
            else => self.cur_result.setText(""),
        }
    }

    // ---- date calculation -------------------------------------------------------------------
    //
    // In any calendar dkde-calendar knows. Dates are typed in the calendar's
    // own numbering; the calendar picker (Gregorian) converts into it, and
    // each date is described under its field, with its Gregorian date.

    fn buildDates(self: *Calc) *gtk.Widget {
        const box = gtk.Box.new(.vertical, 8);
        const title = gtk.Label.new(t("Date Calculation"));
        title.setXalign(0);
        title.as(gtk.Widget).addCssClass("heading");
        box.append(title.as(gtk.Widget));

        var names: [dates.all_systems.len + 1:null]?[*:0]const u8 = @splat(null);
        for (dates.all_systems, 0..) |sys, i| names[i] = sys.label().ptr;
        self.date_system = gtk.DropDown.newFromStrings(@ptrCast(&names));
        var buf: [32]u8 = undefined;
        self.date_sys = dates.System.parse(self.configString(&buf, "date-calendar", "gregorian"));
        for (dates.all_systems, 0..) |sys, i| if (sys == self.date_sys) self.date_system.setSelected(@intCast(i));
        self.date_system.as(gtk.Widget).setTooltipText(t("The calendar the dates are written in"));
        box.append(self.date_system.as(gtk.Widget));

        var kinds = [_:null]?[*:0]const u8{ "Time between two dates", "Add to or subtract from a date" };
        self.date_kind = gtk.DropDown.newFromStrings(@ptrCast(&kinds));
        box.append(self.date_kind.as(gtk.Widget));

        const today = dates.calsys.fromCivil(self.date_sys, todayCivil());
        self.date_pages = gtk.Stack.new();
        // Between two dates.
        const between = gtk.Box.new(.vertical, 6);
        self.date_from = self.dateField(between, t("From"), today);
        self.date_to = self.dateField(between, t("To"), today);
        _ = self.date_pages.addNamed(between.as(gtk.Widget), "between");
        // Adding.
        const adding = gtk.Box.new(.vertical, 6);
        self.date_start = self.dateField(adding, t("From"), today);
        var signs = [_:null]?[*:0]const u8{ "Add", "Subtract" };
        self.date_sign = gtk.DropDown.newFromStrings(@ptrCast(&signs));
        _ = gobject.Object.signals.notify.connect(self.date_sign, *Calc, &onDateDrop, self, .{ .detail = "selected" });
        adding.append(self.date_sign.as(gtk.Widget));
        const amounts = gtk.Grid.new();
        amounts.setColumnSpacing(6);
        amounts.setRowSpacing(4);
        inline for (.{ .{ "Years", "date_years" }, .{ "Months", "date_months" }, .{ "Days", "date_days" } }, 0..) |p, i| {
            const l = gtk.Label.new(p[0]);
            l.setXalign(0);
            const sb = gtk.SpinButton.newWithRange(0, 100000, 1);
            sb.as(gtk.Widget).setHexpand(1);
            _ = gtk.SpinButton.signals.value_changed.connect(sb, *Calc, &onDateSpin, self, .{});
            @field(self, p[1]) = sb;
            amounts.attach(l.as(gtk.Widget), 0, @intCast(i), 1, 1);
            amounts.attach(sb.as(gtk.Widget), 1, @intCast(i), 1, 1);
        }
        adding.append(amounts.as(gtk.Widget));
        _ = self.date_pages.addNamed(adding.as(gtk.Widget), "add");
        box.append(self.date_pages.as(gtk.Widget));

        self.date_result = gtk.Label.new("");
        self.date_result.setXalign(0);
        self.date_result.setWrap(1);
        self.date_result.setMaxWidthChars(40);
        self.date_result.setSelectable(1);
        self.date_result.as(gtk.Widget).addCssClass("dkde-calc-unit-result");
        box.append(self.date_result.as(gtk.Widget));
        // Connected last: the handlers read the widgets above.
        _ = gobject.Object.signals.notify.connect(self.date_kind, *Calc, &onDateKind, self, .{ .detail = "selected" });
        _ = gobject.Object.signals.notify.connect(self.date_system, *Calc, &onDateSystem, self, .{ .detail = "selected" });
        self.workDates();
        return box.as(gtk.Widget);
    }

    fn todayCivil() dates.calsys.Date {
        const now = glib.DateTime.newNowLocal() orelse return .{ .year = 2000, .month = 1, .day = 1 };
        defer now.unref();
        return .{ .year = @intCast(now.getYear()), .month = @intCast(now.getMonth()), .day = @intCast(now.getDayOfMonth()) };
    }

    const DateField = struct { calc: *Calc, entry: *gtk.Entry, popover: *gtk.Popover, about: *gtk.Label };

    /// A date entry (in the chosen calendar), a calendar to pick from, and
    /// the date described under it.
    fn dateField(self: *Calc, box: *gtk.Box, label: [:0]const u8, initial: dates.Ymd) *gtk.Entry {
        const l = gtk.Label.new(label);
        l.setXalign(0);
        box.append(l.as(gtk.Widget));
        const row = gtk.Box.new(.horizontal, 4);
        const entry = gtk.Entry.new();
        var buf: [32]u8 = undefined;
        entry.as(gtk.Editable).setText(std.fmt.bufPrintSentinel(&buf, "{s}", .{dates.write(buf[16..], initial)}, 0) catch "");
        entry.setPlaceholderText(t("year-month-day"));
        entry.as(gtk.Widget).setHexpand(1);
        row.append(entry.as(gtk.Widget));
        const button = gtk.MenuButton.new();
        button.setIconName("x-office-calendar-symbolic");
        button.as(gtk.Widget).setTooltipText(t("Choose on a (Gregorian) calendar"));
        const popover = gtk.Popover.new();
        const calendar = gtk.Calendar.new();
        popover.setChild(calendar.as(gtk.Widget));
        button.setPopover(popover);
        row.append(button.as(gtk.Widget));
        box.append(row.as(gtk.Widget));
        const about = gtk.Label.new("");
        about.setXalign(0);
        about.setWrap(1);
        about.setMaxWidthChars(40);
        about.as(gtk.Widget).addCssClass("dim-label");
        box.append(about.as(gtk.Widget));
        const field = self.gpa.create(DateField) catch return entry;
        field.* = .{ .calc = self, .entry = entry, .popover = popover, .about = about };
        self.date_fields.append(self.gpa, field) catch {};
        _ = gtk.Calendar.signals.day_selected.connect(calendar, *DateField, &onCalendarDay, field, .{});
        _ = gtk.Editable.signals.changed.connect(entry.as(gtk.Editable), *Calc, &onDateChanged, self, .{});
        return entry;
    }

    fn onCalendarDay(cal: *gtk.Calendar, field: *DateField) callconv(.c) void {
        const d = cal.getDate();
        defer d.unref();
        const civil_date: dates.calsys.Date = .{ .year = @intCast(d.getYear()), .month = @intCast(d.getMonth()), .day = @intCast(d.getDayOfMonth()) };
        var buf: [32]u8 = undefined;
        const text = dates.write(&buf, dates.calsys.fromCivil(field.calc.date_sys, civil_date));
        var zb: [32]u8 = undefined;
        field.entry.as(gtk.Editable).setText(std.fmt.bufPrintSentinel(&zb, "{s}", .{text}, 0) catch return);
        field.popover.popdown();
    }

    /// The calendar changed: the same days, written in the new one.
    fn onDateSystem(dd: *gtk.DropDown, _: *gobject.ParamSpec, self: *Calc) callconv(.c) void {
        const i = dd.getSelected();
        if (i >= dates.all_systems.len) return;
        const old = self.date_sys;
        const new = dates.all_systems[i];
        for (self.date_fields.items) |f| {
            const v = dates.parse(old, std.mem.span(f.entry.as(gtk.Editable).getText())) orelse continue;
            const moved = dates.calsys.fromCivil(new, dates.calsys.toCivil(old, v));
            var buf: [32]u8 = undefined;
            var zb: [32]u8 = undefined;
            self.date_sys = new;
            f.entry.as(gtk.Editable).setText(std.fmt.bufPrintSentinel(&zb, "{s}", .{dates.write(&buf, moved)}, 0) catch continue);
        }
        self.date_sys = new;
        self.config.setString("calc", "date-calendar", new.name()) catch {};
        self.workDates();
    }

    fn onDateKind(dd: *gtk.DropDown, _: *gobject.ParamSpec, self: *Calc) callconv(.c) void {
        self.date_pages.setVisibleChildName(if (dd.getSelected() == 0) "between" else "add");
        self.workDates();
    }

    fn onDateDrop(_: *gtk.DropDown, _: *gobject.ParamSpec, self: *Calc) callconv(.c) void {
        self.workDates();
    }

    fn onDateChanged(_: *gtk.Editable, self: *Calc) callconv(.c) void {
        self.workDates();
    }

    fn onDateSpin(_: *gtk.SpinButton, self: *Calc) callconv(.c) void {
        self.workDates();
    }

    /// "Tuesday, Heshvan 20, 5787 (2026-11-11)".
    fn describeDate(self: *Calc, buf: []u8, v: dates.Ymd) []const u8 {
        const civil_date = dates.calsys.toCivil(self.date_sys, v);
        var db: [256]u8 = undefined;
        const d = dates.calsys.describe(&db, self.date_sys, civil_date);
        if (self.date_sys == .gregorian) return std.fmt.bufPrint(buf, "{s}", .{d}) catch "";
        return std.fmt.bufPrint(buf, "{s}  ({d}-{d:0>2}-{d:0>2} Gregorian)", .{ d, civil_date.year, civil_date.month, civil_date.day }) catch "";
    }

    fn workDates(self: *Calc) void {
        var buf: [512]u8 = undefined;
        const sys = self.date_sys;
        // Each date described under its field.
        for (self.date_fields.items) |f| {
            if (dates.parse(sys, std.mem.span(f.entry.as(gtk.Editable).getText()))) |v| {
                f.about.setText(std.fmt.bufPrintSentinel(&buf, "{s}", .{self.describeDate(buf[256..], v)}, 0) catch "");
            } else {
                f.about.setText(t("Not a date in this calendar (year-month-day)"));
            }
        }
        const kind = self.date_kind.getSelected();
        if (kind == 0) {
            const a = dates.parse(sys, std.mem.span(self.date_from.as(gtk.Editable).getText())) orelse return self.date_result.setText("");
            const b = dates.parse(sys, std.mem.span(self.date_to.as(gtk.Editable).getText())) orelse return self.date_result.setText("");
            const s = dates.between(sys, a, b);
            if (s.total_days == 0) return self.date_result.setText(t("The same day"));
            var parts: [3][]const u8 = undefined;
            var n: usize = 0;
            var pbuf: [3][32]u8 = undefined;
            inline for (.{ .{ s.years, "year" }, .{ s.months, "month" }, .{ s.days, "day" } }) |p| {
                if (p[0] != 0) {
                    parts[n] = std.fmt.bufPrint(&pbuf[n], "{d} {s}{s}", .{ p[0], p[1], if (p[0] == 1) "" else "s" }) catch "";
                    n += 1;
                }
            }
            var joined: [160]u8 = undefined;
            var w: std.Io.Writer = .fixed(&joined);
            for (parts[0..n], 0..) |p, i| {
                if (i > 0) w.writeAll(", ") catch {};
                w.writeAll(p) catch {};
            }
            const weeks = @divFloor(s.total_days, 7);
            const extra = @mod(s.total_days, 7);
            self.date_result.setText(std.fmt.bufPrintSentinel(&buf, "{s}\n{d} days in all ({d} weeks and {d} days)", .{ w.buffered(), s.total_days, weeks, extra }, 0) catch "");
        } else {
            const start = dates.parse(sys, std.mem.span(self.date_start.as(gtk.Editable).getText())) orelse return self.date_result.setText("");
            const sign: i64 = if (self.date_sign.getSelected() == 1) -1 else 1;
            const y: i64 = @intFromFloat(self.date_years.getValue());
            const m: i64 = @intFromFloat(self.date_months.getValue());
            const d: i64 = @intFromFloat(self.date_days.getValue());
            const r = dates.add(sys, start, sign * y, sign * m, sign * d);
            var wb: [32]u8 = undefined;
            var db: [300]u8 = undefined;
            self.date_result.setText(std.fmt.bufPrintSentinel(&buf, "{s}\n{s}", .{ dates.write(&wb, r), self.describeDate(&db, r) }, 0) catch "");
        }
    }

    // ---- formulas ----------------------------------------------------------------------------

    fn buildFormulas(self: *Calc) *gtk.Widget {
        const box = gtk.Box.new(.vertical, 6);
        const title = gtk.Label.new(t("Formulas"));
        title.setXalign(0);
        title.as(gtk.Widget).addCssClass("heading");
        box.append(title.as(gtk.Widget));
        self.formula_search.setPlaceholderText(t("Search formulas (area, speed, interest…)"));
        _ = gtk.SearchEntry.signals.search_changed.connect(self.formula_search, *Calc, &onFormulaSearch, self, .{});
        box.append(self.formula_search.as(gtk.Widget));
        const scroll = gtk.ScrolledWindow.new();
        scroll.setChild(self.formula_list.as(gtk.Widget));
        scroll.setPolicy(.never, .automatic);
        scroll.as(gtk.Widget).setSizeRequest(-1, 200);
        scroll.as(gtk.Widget).setVexpand(1);
        self.formula_list.setSelectionMode(.single);
        self.formula_list.setActivateOnSingleClick(1);
        self.formula_list.setHeaderFunc(formulaHeader, self, null);
        self.formula_list.setFilterFunc(formulaFilter, self, null);
        _ = gtk.ListBox.signals.row_activated.connect(self.formula_list, *Calc, &onFormulaRow, self, .{});
        box.append(scroll.as(gtk.Widget));
        self.formula_form.as(gtk.Widget).setMarginTop(6);
        box.append(self.formula_form.as(gtk.Widget));
        const save = gtk.Button.newWithLabel(t("Save Entry as Formula"));
        save.as(gtk.Widget).setTooltipText(t("Keep the equation in the entry (such as P = U·I) among My Formulas"));
        _ = gtk.Button.signals.clicked.connect(save, *Calc, &onSaveFormula, self, .{});
        box.append(save.as(gtk.Widget));
        self.fillFormulaList();
        self.showFormHint();
        return box.as(gtk.Widget);
    }

    fn formulaText(self: *Calc, p: Picked) []const u8 {
        return switch (p) {
            .builtin => |i| formulas.all[i].text,
            .own => |i| if (i < self.own_formulas.items.len) self.own_formulas.items[i] else "",
        };
    }

    /// Rows: the built-in formulas, then My Formulas. A row's name is its index
    /// ("b3", "u0"); the group shows as a header.
    fn fillFormulaList(self: *Calc) void {
        self.formula_list.removeAll();
        var buf: [256]u8 = undefined;
        var nbuf: [16]u8 = undefined;
        for (formulas.all, 0..) |f, i| {
            const name = std.fmt.bufPrintSentinel(&nbuf, "b{d}", .{i}, 0) catch continue;
            self.formulaRow(std.fmt.bufPrintSentinel(&buf, "{s}\n{s}", .{ f.name, f.text }, 0) catch continue, name, false);
        }
        for (self.own_formulas.items, 0..) |f, i| {
            const name = std.fmt.bufPrintSentinel(&nbuf, "u{d}", .{i}, 0) catch continue;
            self.formulaRow(std.fmt.bufPrintSentinel(&buf, "{s}", .{f}, 0) catch continue, name, true);
        }
    }

    /// A row named before it is added, so the group headers see its name.
    fn formulaRow(self: *Calc, text: [:0]const u8, name: [:0]const u8, own: bool) void {
        const row = gtk.ListBoxRow.new();
        row.as(gtk.Widget).setName(name);
        const box = gtk.Box.new(.horizontal, 6);
        const l = gtk.Label.new(text);
        l.setXalign(0);
        l.as(gtk.Widget).setHexpand(1);
        l.as(gtk.Widget).setMarginTop(3);
        l.as(gtk.Widget).setMarginBottom(3);
        box.append(l.as(gtk.Widget));
        if (own) {
            const del = gtk.Button.newFromIconName("edit-delete-symbolic");
            del.setHasFrame(0);
            del.as(gtk.Widget).setTooltipText(t("Remove this formula"));
            _ = gtk.Button.signals.clicked.connect(del, *Calc, &onRemoveFormula, self, .{});
            box.append(del.as(gtk.Widget));
        }
        row.setChild(box.as(gtk.Widget));
        self.formula_list.append(row.as(gtk.Widget));
    }

    fn rowPick(row: *gtk.ListBoxRow) ?Picked {
        const name = std.mem.span(row.as(gtk.Widget).getName());
        if (name.len < 2) return null;
        const i = std.fmt.parseInt(usize, name[1..], 10) catch return null;
        return if (name[0] == 'b') .{ .builtin = i } else .{ .own = i };
    }

    fn onFormulaSearch(_: *gtk.SearchEntry, self: *Calc) callconv(.c) void {
        self.formula_list.invalidateFilter();
        self.formula_list.invalidateHeaders();
    }

    /// A formula shows when every word typed is in its name, group or text.
    fn formulaFilter(row: *gtk.ListBoxRow, data: ?*anyopaque) callconv(.c) c_int {
        const self: *Calc = @ptrCast(@alignCast(data.?));
        const query = std.mem.span(self.formula_search.as(gtk.Editable).getText());
        if (std.mem.trim(u8, query, " ").len == 0) return 1;
        const p = rowPick(row) orelse return 1;
        const name, const group, const text = switch (p) {
            .builtin => |i| .{ formulas.all[i].name, formulas.all[i].group, formulas.all[i].text },
            .own => |i| .{ "", "My Formulas", if (i < self.own_formulas.items.len) self.own_formulas.items[i] else "" },
        };
        var words = std.mem.tokenizeScalar(u8, query, ' ');
        while (words.next()) |w| {
            if (std.ascii.findIgnoreCase(name, w) == null and std.ascii.findIgnoreCase(group, w) == null and std.mem.indexOf(u8, text, w) == null) return 0;
        }
        return 1;
    }

    fn formulaHeader(row: *gtk.ListBoxRow, before: ?*gtk.ListBoxRow, data: ?*anyopaque) callconv(.c) void {
        _ = data;
        const group = groupOf(row);
        const prev_group: []const u8 = if (before) |b| groupOf(b) else "";
        if (std.mem.eql(u8, group, prev_group)) return row.setHeader(null);
        var buf: [64]u8 = undefined;
        const l = gtk.Label.new(std.fmt.bufPrintSentinel(&buf, "{s}", .{group}, 0) catch "");
        l.setXalign(0);
        l.as(gtk.Widget).addCssClass("heading");
        l.as(gtk.Widget).setMarginTop(8);
        l.as(gtk.Widget).setMarginStart(4);
        row.setHeader(l.as(gtk.Widget));
    }

    fn groupOf(row: *gtk.ListBoxRow) []const u8 {
        const p = rowPick(row) orelse return "";
        return switch (p) {
            .builtin => |i| if (i < formulas.all.len) formulas.all[i].group else "",
            .own => "My Formulas",
        };
    }

    fn onFormulaRow(_: *gtk.ListBox, row: *gtk.ListBoxRow, self: *Calc) callconv(.c) void {
        const p = rowPick(row) orelse return;
        self.pickFormula(p);
    }

    fn dropGraphPlan(self: *Calc) void {
        if (self.graph_plan) |gp| {
            self.gpa.free(gp.expr);
            self.gpa.free(gp.y);
            self.gpa.free(gp.x);
        }
        self.graph_plan = null;
    }

    /// A formula can be drawn when one side is a single letter left empty and
    /// exactly one other letter is empty: that one goes along the x axis.
    fn planGraph(self: *Calc, a: std.mem.Allocator, ev: *eval.Eval, l: *eval.Node, r: *eval.Node) void {
        self.dropGraphPlan();
        var empty: std.ArrayList([]const u8) = .empty;
        for (self.formula_fields.items) |f| {
            if (std.mem.trim(u8, std.mem.span(f.entry.as(gtk.Editable).getText()), " ").len == 0) empty.append(a, f.name) catch return;
        }
        const button = self.formula_graph orelse return;
        defer {
            button.as(gtk.Widget).setSensitive(@intFromBool(self.graph_plan != null));
            button.as(gtk.Widget).setTooltipText(if (self.graph_plan != null)
                t("Draw the formula: the first empty letter up, the other along")
            else
                t("To draw a formula, leave empty the letter on its own on one side and one other letter"));
        }
        if (empty.items.len != 2) return;
        for ([_][2]*eval.Node{ .{ l, r }, .{ r, l } }) |sides| {
            if (sides[0].* != .name) continue;
            const y = sides[0].name.text;
            const x = for (empty.items) |e| {
                if (!std.mem.eql(u8, e, y)) break e;
            } else continue;
            const is_empty = for (empty.items) |e| {
                if (std.mem.eql(u8, e, y)) break true;
            } else false;
            if (!is_empty or !calculus.uses(sides[1], x)) continue;
            const x_node = a.create(eval.Node) catch return;
            x_node.* = .{ .name = .{ .text = "x", .pos = 0 } };
            const along = calculus.substitute(a, sides[1], x, x_node) catch return;
            const text = simplify.print(a, ev, along) catch return;
            self.graph_plan = .{
                .expr = self.gpa.dupe(u8, text) catch return,
                .y = self.gpa.dupe(u8, y) catch return,
                .x = self.gpa.dupe(u8, x) catch return,
            };
            return;
        }
    }

    fn onFormulaGraph(_: *gtk.Button, self: *Calc) callconv(.c) void {
        const gp = self.graph_plan orelse return;
        var buf: [256]u8 = undefined;
        const note = std.fmt.bufPrint(&buf, "{s} up, {s} along (x)", .{ gp.y, gp.x }) catch "";
        // The graph pane replaces this one; the formula stays in the entry.
        self.showPane(.graph);
        self.graph.plot(gp.expr, .{ .y = gp.y, .x = gp.x });
        self.graph.note(note);
    }

    fn clearFields(self: *Calc) void {
        self.dropGraphPlan();
        for (self.formula_fields.items) |f| self.gpa.free(f.name);
        self.formula_fields.clearRetainingCapacity();
        common.widgets.clear(self.formula_form);
    }

    fn showFormHint(self: *Calc) void {
        const hint = gtk.Label.new(t("Pick a formula: it goes into the entry, and its letters get fields here. Fill in what you know and press Enter: the one left empty is worked out. With several left empty, the formula is simplified as far as it goes."));
        hint.setXalign(0);
        hint.setWrap(1);
        hint.setMaxWidthChars(40);
        hint.as(gtk.Widget).addCssClass("dim-label");
        self.formula_form.append(hint.as(gtk.Widget));
    }

    /// Puts the formula in the entry and makes a field for each of its letters.
    fn pickFormula(self: *Calc, p: Picked) void {
        self.clearFields();
        const text = self.formulaText(p);
        if (text.len == 0) return;
        self.formula = p;
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        // Its letters, in the order of the built-in descriptions (or as they appear).
        var names: std.ArrayList([]const u8) = .empty;
        var whats: std.ArrayList([]const u8) = .empty;
        var defaults: std.ArrayList([]const u8) = .empty;
        switch (p) {
            .builtin => |i| for (formulas.all[i].vars) |v| {
                names.append(a, v.name) catch return;
                whats.append(a, v.what) catch return;
                defaults.append(a, v.default) catch return;
            },
            .own => {
                var pr: eval.Problem = .{};
                const st = eval.parse(a, text, .{}, &pr) catch return;
                switch (st) {
                    .equation => |eq| {
                        collectNames(a, eq.l, &names) catch return;
                        collectNames(a, eq.r, &names) catch return;
                    },
                    .expr => |n| collectNames(a, n, &names) catch return,
                }
                for (names.items) |_| {
                    whats.append(a, "") catch return;
                    defaults.append(a, "") catch return;
                }
            },
        }
        var buf: [256]u8 = undefined;
        const heading = gtk.Label.new(std.fmt.bufPrintSentinel(&buf, "{s}", .{text}, 0) catch "");
        heading.setXalign(0);
        heading.as(gtk.Widget).addCssClass("dkde-calc-formula");
        self.formula_form.append(heading.as(gtk.Widget));
        const g = gtk.Grid.new();
        g.setColumnSpacing(8);
        g.setRowSpacing(4);
        for (names.items, whats.items, defaults.items, 0..) |name, what, default, row| {
            const nl = gtk.Label.new(std.fmt.bufPrintSentinel(&buf, "{s}", .{name}, 0) catch "");
            nl.setXalign(1);
            nl.as(gtk.Widget).addCssClass("dkde-calc-formula-letter");
            const entry = gtk.Entry.new();
            entry.as(gtk.Widget).setHexpand(1);
            entry.setPlaceholderText(if (what.len > 0) (std.fmt.bufPrintSentinel(&buf, "{s}", .{what}, 0) catch null) else t("value"));
            if (default.len > 0) entry.as(gtk.Editable).setText(std.fmt.bufPrintSentinel(&buf, "{s}", .{default}, 0) catch "");
            entry.as(gtk.Widget).setTooltipText(if (what.len > 0) (std.fmt.bufPrintSentinel(&buf, "{s}: {s}", .{ name, what }, 0) catch null) else null);
            g.attach(nl.as(gtk.Widget), 0, @intCast(row), 1, 1);
            g.attach(entry.as(gtk.Widget), 1, @intCast(row), 1, 1);
            const owned = self.gpa.dupe(u8, name) catch continue;
            self.formula_fields.append(self.gpa, .{ .calc = self, .name = owned, .entry = entry }) catch {
                self.gpa.free(owned);
                continue;
            };
            _ = gtk.Editable.signals.changed.connect(entry.as(gtk.Editable), *Calc, &onFieldChanged, self, .{});
            // Enter in a field works the formula out, as in the entry.
            _ = gtk.Entry.signals.activate.connect(entry, *Calc, &onFieldActivate, self, .{});
        }
        self.formula_form.append(g.as(gtk.Widget));
        const buttons = gtk.Box.new(.horizontal, 6);
        const clear_button = gtk.Button.newWithLabel(t("Clear the Values"));
        _ = gtk.Button.signals.clicked.connect(clear_button, *Calc, &onClearFields, self, .{});
        buttons.append(clear_button.as(gtk.Widget));
        const graph_button = gtk.Button.newWithLabel(t("Graph"));
        _ = gtk.Button.signals.clicked.connect(graph_button, *Calc, &onFormulaGraph, self, .{});
        buttons.append(graph_button.as(gtk.Widget));
        self.formula_graph = graph_button;
        self.formula_form.append(buttons.as(gtk.Widget));
        self.updateFormulaEntry();
        if (self.formula_fields.items.len > 0) _ = self.formula_fields.items[0].entry.as(gtk.Widget).grabFocus();
    }

    fn collectNames(a: std.mem.Allocator, n: *const eval.Node, out: *std.ArrayList([]const u8)) !void {
        switch (n.*) {
            .number => {},
            .name => |nm| {
                if (eval.isConstant(nm.text)) return;
                for (out.items) |o| if (std.mem.eql(u8, o, nm.text)) return;
                try out.append(a, nm.text);
            },
            .unary => |u| try collectNames(a, u.arg, out),
            .binary => |b| {
                try collectNames(a, b.l, out);
                try collectNames(a, b.r, out);
            },
            .call => |c| for (c.args) |x| try collectNames(a, x, out),
        }
    }

    fn onFieldChanged(_: *gtk.Editable, self: *Calc) callconv(.c) void {
        self.updateFormulaEntry();
    }

    fn onFieldActivate(_: *gtk.Entry, self: *Calc) callconv(.c) void {
        self.updateFormulaEntry();
        self.calculate();
    }

    fn onClearFields(_: *gtk.Button, self: *Calc) callconv(.c) void {
        for (self.formula_fields.items) |f| f.entry.as(gtk.Editable).setText("");
    }

    /// The formula with the values filled in so far, in the entry.
    fn updateFormulaEntry(self: *Calc) void {
        const p = self.formula orelse return;
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const text = self.formulaText(p);
        var pr: eval.Problem = .{};
        const st = eval.parse(a, text, .{}, &pr) catch return;
        var ev: eval.Eval = .{ .a = a, .session = &self.session, .mode = self.evalMode(), .problem = &pr };
        if (st == .equation) {
            const l = self.substitute(a, st.equation.l) catch return;
            const r = self.substitute(a, st.equation.r) catch return;
            self.planGraph(a, &ev, l, r);
        }
        const filled = switch (st) {
            .equation => |eq| std.fmt.allocPrint(a, "{s} = {s}", .{
                simplify.print(a, &ev, self.substitute(a, eq.l) catch return) catch return,
                simplify.print(a, &ev, self.substitute(a, eq.r) catch return) catch return,
            }) catch return,
            .expr => |n| simplify.print(a, &ev, self.substitute(a, n) catch return) catch return,
        };
        // Setting the entry would otherwise drop the formula (it is not typed by hand).
        const keep = self.formula;
        self.fresh = false;
        self.setEntry(filled);
        self.formula = keep;
        self.refreshPreview();
    }

    /// A copy of `n` with each letter that has a value in its field replaced by it.
    fn substitute(self: *Calc, a: std.mem.Allocator, n: *const eval.Node) !*eval.Node {
        const out = try a.create(eval.Node);
        switch (n.*) {
            .name => |nm| {
                for (self.formula_fields.items) |f| {
                    if (!std.mem.eql(u8, f.name, nm.text)) continue;
                    const raw = std.mem.trim(u8, std.mem.span(f.entry.as(gtk.Editable).getText()), " ");
                    if (raw.len == 0) break;
                    const value = cleaned(a, raw) catch break;
                    var pr: eval.Problem = .{};
                    return eval.parseExpr(a, value, .{}, &pr) catch break;
                }
                out.* = n.*;
            },
            .number => out.* = n.*,
            .unary => |u| out.* = .{ .unary = .{ .op = u.op, .arg = try self.substitute(a, u.arg) } },
            .binary => |b| out.* = .{ .binary = .{ .op = b.op, .l = try self.substitute(a, b.l), .r = try self.substitute(a, b.r) } },
            .call => |c| {
                var args = try a.alloc(*eval.Node, c.args.len);
                for (c.args, 0..) |x, i| args[i] = try self.substitute(a, x);
                out.* = .{ .call = .{ .name = c.name, .args = args, .pos = c.pos } };
            },
        }
        return out;
    }

    fn onSaveFormula(_: *gtk.Button, self: *Calc) callconv(.c) void {
        const text = std.mem.trim(u8, self.entryText(), " ");
        if (text.len == 0 or self.fresh) {
            self.preview.setText(t("Type a formula such as P = U·I in the entry first"));
            return;
        }
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        var pr: eval.Problem = .{};
        _ = eval.parse(arena.allocator(), text, .{}, &pr) catch {
            self.preview.setText(t("The entry is not a formula the calculator understands"));
            return;
        };
        for (self.own_formulas.items) |f| if (std.mem.eql(u8, f, text)) return;
        const owned = self.gpa.dupe(u8, text) catch return;
        self.own_formulas.append(self.gpa, owned) catch {
            self.gpa.free(owned);
            return;
        };
        self.fillFormulaList();
        self.saveState();
        self.preview.setText(t("Saved among My Formulas"));
    }

    fn onRemoveFormula(button: *gtk.Button, self: *Calc) callconv(.c) void {
        // The button's row says which formula.
        var w: ?*gtk.Widget = button.as(gtk.Widget);
        while (w) |x| : (w = x.getParent()) {
            if (gobject.typeCheckInstanceIsA(@ptrCast(x), gtk.ListBoxRow.getGObjectType()) == 0) continue;
            const p = rowPick(@ptrCast(@alignCast(x))) orelse return;
            if (p != .own or p.own >= self.own_formulas.items.len) return;
            self.gpa.free(self.own_formulas.orderedRemove(p.own));
            if (self.formula) |f| if (f == .own) {
                self.formula = null;
                self.clearFields();
                self.showFormHint();
            };
            self.saveState();
            if (self.formulas_idle == 0) self.formulas_idle = glib.idleAdd(refillFormulas, self);
            return;
        }
    }

    fn refillFormulas(data: ?*anyopaque) callconv(.c) c_int {
        const self: *Calc = @ptrCast(@alignCast(data.?));
        self.formulas_idle = 0;
        self.fillFormulaList();
        return 0;
    }

    // ---- RPN ---------------------------------------------------------------------------------------

    fn setRpn(self: *Calc, on: bool) void {
        self.rpn = on;
        self.config.setBool("calc", "rpn", on) catch {};
        self.rpn_box.as(gtk.Widget).setVisible(@intFromBool(on));
        common.menubar.setChecked(self.window, "rpn", on);
        self.fresh = false;
        self.rpnRefresh();
    }

    fn rpnRefresh(self: *Calc) void {
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const n = self.rpn_stack.items.len;
        for (&self.rpn_labels, 0..) |label, i| {
            // The top of the stack is the last label.
            const from_top = self.rpn_labels.len - 1 - i;
            if (from_top >= n) {
                label.setText("");
                continue;
            }
            const v = self.rpn_stack.items[n - 1 - from_top].load(a) catch {
                label.setText("?");
                continue;
            };
            const shown = self.displayText(a, v) catch "?";
            const line = std.fmt.allocPrintSentinel(a, "{d}:  {s}", .{ from_top + 1, shown }, 0) catch continue;
            label.setText(line);
        }
    }

    fn rpnPush(self: *Calc, v: num.Number) void {
        if (self.rpn_stack.items.len >= 64) {
            const old = self.rpn_stack.orderedRemove(0);
            old.deinit(self.gpa);
        }
        const stored = eval.Stored.of(self.gpa, v) catch return;
        self.rpn_stack.append(self.gpa, stored) catch stored.deinit(self.gpa);
        self.rpnRefresh();
    }

    fn rpnPop(self: *Calc, a: std.mem.Allocator) ?num.Number {
        const stored = self.rpn_stack.pop() orelse return null;
        defer stored.deinit(self.gpa);
        return stored.load(a) catch null;
    }

    /// The entry worked out as a number; null (and the error shown) when it is not one.
    fn rpnEntryValue(self: *Calc, a: std.mem.Allocator) ?num.Number {
        const raw = self.entryText();
        const text = cleaned(a, raw) catch return null;
        var p: eval.Problem = .{};
        const out = eval.run(a, &self.session, text, self.windowMode(), &p) catch |e| {
            self.showError(e, p, text);
            return null;
        };
        return eval.plainValue(out) orelse {
            self.showError(error.Syntax, p, text);
            return null;
        };
    }

    /// Enter: the entry goes on the stack; with nothing typed, the top is copied.
    fn rpnEnter(self: *Calc) void {
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        self.preview.as(gtk.Widget).removeCssClass("error");
        if (std.mem.trim(u8, self.entryText(), " ").len == 0) return self.rpnDuplicate();
        const v = self.rpnEntryValue(a) orelse return;
        self.rpnPush(v);
        self.setEntry("");
        self.preview.setText("");
    }

    /// Puts a typed entry on the stack first (when there is one).
    fn rpnFlushEntry(self: *Calc, a: std.mem.Allocator) bool {
        if (std.mem.trim(u8, self.entryText(), " ").len == 0) return true;
        const v = self.rpnEntryValue(a) orelse return false;
        self.rpnPush(v);
        self.setEntry("");
        return true;
    }

    fn rpnDuplicate(self: *Calc) void {
        if (self.rpn_stack.items.len == 0) return;
        const top = self.rpn_stack.items[self.rpn_stack.items.len - 1];
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        const v = top.load(arena.allocator()) catch return;
        self.rpnPush(v);
    }

    fn rpnDrop(self: *Calc) void {
        const old = self.rpn_stack.pop() orelse return;
        old.deinit(self.gpa);
        self.rpnRefresh();
    }

    fn rpnSwap(self: *Calc) void {
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        if (!self.rpnFlushEntry(a)) return;
        const n = self.rpn_stack.items.len;
        if (n < 2) return;
        std.mem.swap(eval.Stored, &self.rpn_stack.items[n - 1], &self.rpn_stack.items[n - 2]);
        self.rpnRefresh();
    }

    fn rpnClear(self: *Calc) void {
        for (self.rpn_stack.items) |x| x.deinit(self.gpa);
        self.rpn_stack.clearRetainingCapacity();
        self.rpnRefresh();
    }

    /// Works `expression` out with the top operands bound to rpna (below) and rpnb (top), and puts
    /// the answer back; `label` is what goes in the history.
    fn rpnApply(self: *Calc, expression: []const u8, binary: bool, label: []const u8) void {
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        self.preview.as(gtk.Widget).removeCssClass("error");
        if (!self.rpnFlushEntry(a)) return;
        const need: usize = if (binary) 2 else 1;
        if (self.rpn_stack.items.len < need) {
            self.preview.as(gtk.Widget).addCssClass("error");
            self.preview.setText(t("Not enough numbers on the stack"));
            return;
        }
        const b = self.rpnPop(a) orelse return;
        const lower: ?num.Number = if (binary) self.rpnPop(a) else null;
        self.session.setVar("rpnb", b) catch {};
        if (lower) |l| self.session.setVar("rpna", l) catch {};
        defer {
            _ = self.session.remove("rpna");
            _ = self.session.remove("rpnb");
        }
        var p: eval.Problem = .{};
        const out = eval.run(a, &self.session, expression, self.windowMode(), &p) catch |e| {
            // Put the operands back so that nothing is lost.
            if (lower) |l| self.rpnPush(l);
            self.rpnPush(b);
            return self.showError(e, p, label);
        };
        const v = eval.plainValue(out) orelse {
            if (lower) |l| self.rpnPush(l);
            self.rpnPush(b);
            return self.showError(error.Syntax, p, label);
        };
        self.rpnPush(v);
        // The history shows the operands and the answer.
        const shown_b = self.displayText(a, b) catch "?";
        const shown_v = self.displayText(a, v) catch "?";
        const line = if (lower) |l| std.fmt.allocPrint(a, "{s} {s} {s}", .{ self.displayText(a, l) catch "?", shown_b, label }) catch return else std.fmt.allocPrint(a, "{s} {s}", .{ shown_b, label }) catch return;
        self.addHistory(line, shown_v);
        self.session.setAns(v) catch {};
        self.preview.setText("");
        self.saveState();
    }

    fn rpnUnary(self: *Calc, expression: []const u8, label: []const u8) void {
        self.rpnApply(expression, false, label);
    }

    /// A keypad or typed insertion in RPN mode: operators and functions act on the stack, π and e
    /// are put on it. Returns false for anything that is just text for the entry.
    fn rpnInsert(self: *Calc, text: []const u8) bool {
        const eql = std.mem.eql;
        if (eql(u8, text, "+") or eql(u8, text, "−") or eql(u8, text, "-") or eql(u8, text, "×") or eql(u8, text, "*") or
            eql(u8, text, "÷") or eql(u8, text, "/") or eql(u8, text, "^"))
        {
            const op_text: []const u8 = if (eql(u8, text, "+")) "+" else if (eql(u8, text, "−") or eql(u8, text, "-")) "-" else if (eql(u8, text, "×") or eql(u8, text, "*")) "*" else if (eql(u8, text, "^")) "^" else "/";
            var buf: [32]u8 = undefined;
            const expression = std.fmt.bufPrint(&buf, "rpna {s} rpnb", .{op_text}) catch return false;
            const label: []const u8 = if (eql(u8, op_text, "*")) "×" else if (eql(u8, op_text, "/")) "÷" else if (eql(u8, op_text, "-")) "−" else op_text;
            self.rpnApply(expression, true, label);
            return true;
        }
        if (eql(u8, text, "²")) {
            self.rpnUnary("rpnb^2", "x²");
            return true;
        }
        if (eql(u8, text, "!")) {
            self.rpnUnary("rpnb!", "!");
            return true;
        }
        if (eql(u8, text, "%")) {
            self.rpnUnary("rpnb/100", "%");
            return true;
        }
        if (eql(u8, text, "π") or eql(u8, text, "e")) {
            var arena = std.heap.ArenaAllocator.init(self.gpa);
            defer arena.deinit();
            const a = arena.allocator();
            if (!self.rpnFlushEntry(a)) return true;
            var p: eval.Problem = .{};
            const out = eval.run(a, &self.session, text, self.windowMode(), &p) catch return true;
            if (eval.plainValue(out)) |v| self.rpnPush(v);
            return true;
        }
        // sin(, ln(, √(: a function of the top.
        if (text.len > 1 and text[text.len - 1] == '(') {
            const name = text[0 .. text.len - 1];
            var buf: [64]u8 = undefined;
            if (eql(u8, name, "√")) {
                self.rpnUnary("sqrt(rpnb)", "√");
                return true;
            }
            if (name.len < 16 and eval.isBuiltin(name)) {
                const expression = std.fmt.bufPrint(&buf, "{s}(rpnb)", .{name}) catch return false;
                self.rpnUnary(expression, name);
                return true;
            }
        }
        return false;
    }

    // ---- the function browser --------------------------------------------------------------------

    const fn_categories = blk: {
        @setEvalBranchQuota(200_000);
        var list: [24][]const u8 = undefined;
        var n: usize = 0;
        for (function_info.all) |info| {
            var seen = false;
            for (list[0..n]) |c| if (std.mem.eql(u8, c, info.category)) {
                seen = true;
            };
            if (!seen) {
                list[n] = info.category;
                n += 1;
            }
        }
        std.mem.sort([]const u8, list[0..n], {}, struct {
            fn lt(_: void, x: []const u8, y: []const u8) bool {
                return std.mem.lessThan(u8, x, y);
            }
        }.lt);
        const out = list[0..n].*;
        break :blk out;
    };

    fn buildFunctions(self: *Calc) *gtk.Widget {
        const box = gtk.Box.new(.vertical, 6);
        const title = gtk.Label.new(t("Functions"));
        title.setXalign(0);
        title.as(gtk.Widget).addCssClass("heading");
        box.append(title.as(gtk.Widget));
        self.fn_search = gtk.SearchEntry.new();
        self.fn_search.as(gtk.Widget).setTooltipText(t("Search by name or what it does"));
        _ = gtk.SearchEntry.signals.search_changed.connect(self.fn_search, *Calc, &onFunctionsFilter, self, .{});
        box.append(self.fn_search.as(gtk.Widget));
        var names: [fn_categories.len + 2:null]?[*:0]const u8 = @splat(null);
        names[0] = "All";
        inline for (fn_categories, 0..) |c, i| names[i + 1] = @ptrCast((c ++ "\x00").ptr);
        self.fn_category = gtk.DropDown.newFromStrings(@ptrCast(&names));
        _ = gobject.Object.signals.notify.connect(self.fn_category, *Calc, &onFunctionsCategory, self, .{ .detail = "selected" });
        box.append(self.fn_category.as(gtk.Widget));
        self.fn_list = gtk.ListBox.new();
        self.fn_list.setSelectionMode(.single);
        self.fn_list.setActivateOnSingleClick(1);
        _ = gtk.ListBox.signals.row_activated.connect(self.fn_list, *Calc, &onFunctionRow, self, .{});
        _ = gtk.ListBox.signals.row_selected.connect(self.fn_list, *Calc, &onFunctionSelected, self, .{});
        const scroll = gtk.ScrolledWindow.new();
        scroll.setPolicy(.never, .automatic);
        scroll.as(gtk.Widget).setVexpand(1);
        scroll.setChild(self.fn_list.as(gtk.Widget));
        box.append(scroll.as(gtk.Widget));
        self.fn_detail = gtk.Label.new(t("Click a function to put it in the entry."));
        self.fn_detail.setXalign(0);
        self.fn_detail.setWrap(1);
        self.fn_detail.setMaxWidthChars(44);
        self.fn_detail.as(gtk.Widget).addCssClass("dim-label");
        box.append(self.fn_detail.as(gtk.Widget));
        self.fillFunctions();
        return box.as(gtk.Widget);
    }

    /// Does `hay` have `needle` in it, ignoring case (ASCII)?
    fn containsFold(hay: []const u8, needle: []const u8) bool {
        if (needle.len == 0) return true;
        if (hay.len < needle.len) return false;
        var i: usize = 0;
        while (i + needle.len <= hay.len) : (i += 1) {
            if (std.ascii.eqlIgnoreCase(hay[i .. i + needle.len], needle)) return true;
        }
        return false;
    }

    fn onFunctionsFilter(_: *gtk.SearchEntry, self: *Calc) callconv(.c) void {
        self.fillFunctions();
    }

    fn onFunctionsCategory(_: *gtk.DropDown, _: *gobject.ParamSpec, self: *Calc) callconv(.c) void {
        self.fillFunctions();
    }

    fn fillFunctions(self: *Calc) void {
        self.fn_list.removeAll();
        self.fn_shown.clearRetainingCapacity();
        const wanted = std.mem.span(self.fn_search.as(gtk.Editable).getText());
        const cat_index = self.fn_category.getSelected();
        for (function_info.all, 0..) |info, i| {
            if (cat_index > 0 and cat_index - 1 < fn_categories.len and !std.mem.eql(u8, info.category, fn_categories[cat_index - 1])) continue;
            if (wanted.len > 0) {
                var hit = containsFold(info.title, wanted) or containsFold(info.description, wanted);
                for (info.names) |n| if (containsFold(n, wanted)) {
                    hit = true;
                };
                if (!hit) continue;
            }
            self.fn_shown.append(self.gpa, i) catch return;
            var buf: [256]u8 = undefined;
            const row = gtk.Box.new(.vertical, 0);
            row.as(gtk.Widget).setMarginTop(3);
            row.as(gtk.Widget).setMarginBottom(3);
            const sig = gtk.Label.new(self.functionSignature(&buf, info));
            sig.setXalign(0);
            sig.setEllipsize(.end);
            sig.setMaxWidthChars(30);
            sig.as(gtk.Widget).addCssClass("dkde-calc-step-math");
            const what = gtk.Label.new(self.zText(info.title));
            what.setXalign(0);
            what.setEllipsize(.end);
            what.setMaxWidthChars(30);
            what.as(gtk.Widget).addCssClass("dim-label");
            row.append(sig.as(gtk.Widget));
            row.append(what.as(gtk.Widget));
            self.fn_list.append(row.as(gtk.Widget));
        }
    }

    /// A text as a C string that stays valid for the label that copies it right away.
    fn zText(self: *Calc, text: []const u8) [:0]const u8 {
        const slot = &self.fn_text_buf;
        const n = @min(text.len, slot.len - 1);
        @memcpy(slot[0..n], text[0..n]);
        slot[n] = 0;
        return slot[0..n :0];
    }

    /// "circle(radius)": the name and its arguments.
    fn functionSignature(_: *Calc, buf: []u8, info: function_info.Info) [:0]const u8 {
        var out: std.ArrayList(u8) = .initBuffer(buf[0 .. buf.len - 1]);
        out.appendSliceBounded(info.names[0]) catch {};
        out.appendSliceBounded("(") catch {};
        for (info.args, 0..) |arg, i| {
            if (i > 0) out.appendSliceBounded(", ") catch {};
            out.appendSliceBounded(arg) catch {};
        }
        out.appendSliceBounded(")") catch {};
        buf[out.items.len] = 0;
        return buf[0..out.items.len :0];
    }

    fn onFunctionRow(_: *gtk.ListBox, row: *gtk.ListBoxRow, self: *Calc) callconv(.c) void {
        const index: usize = @intCast(row.getIndex());
        if (index >= self.fn_shown.items.len) return;
        const info = function_info.all[self.fn_shown.items[index]];
        var buf: [96]u8 = undefined;
        const text = std.fmt.bufPrint(&buf, "{s}(", .{info.names[0]}) catch return;
        if (self.fresh) {
            self.fresh = false;
            self.setEntry("");
        }
        self.insert(text);
        _ = self.entry.as(gtk.Widget).grabFocus();
        self.entry.as(gtk.Editable).setPosition(-1);
    }

    fn onFunctionSelected(_: *gtk.ListBox, row: ?*gtk.ListBoxRow, self: *Calc) callconv(.c) void {
        const r = row orelse return;
        const index: usize = @intCast(r.getIndex());
        if (index >= self.fn_shown.items.len) return;
        const info = function_info.all[self.fn_shown.items[index]];
        var buf: [600]u8 = undefined;
        var alias: [160]u8 = undefined;
        var alias_text: []const u8 = "";
        if (info.names.len > 1) {
            var out: std.ArrayList(u8) = .initBuffer(&alias);
            out.appendSliceBounded("  Also: ") catch {};
            for (info.names[1..], 0..) |n, i| {
                if (i > 0) out.appendSliceBounded(", ") catch {};
                out.appendSliceBounded(n) catch {};
            }
            alias_text = out.items;
        }
        const msg = std.fmt.bufPrintSentinel(&buf, "{s}{s}", .{ info.description, alias_text }, 0) catch return;
        self.fn_detail.setText(msg);
    }

    // ---- show your work ------------------------------------------------------------------------

    fn buildSteps(self: *Calc) *gtk.Widget {
        const box = gtk.Box.new(.vertical, 8);
        const title = gtk.Label.new(t("Show Your Work"));
        title.setXalign(0);
        title.as(gtk.Widget).addCssClass("heading");
        box.append(title.as(gtk.Widget));
        const scroll = gtk.ScrolledWindow.new();
        // Wide working scrolls sideways: the window must still be able to take half a screen.
        scroll.setPolicy(.automatic, .automatic);
        scroll.setMinContentWidth(340);
        scroll.as(gtk.Widget).setVexpand(1);
        self.steps_box = gtk.Box.new(.vertical, 10);
        self.steps_box.as(gtk.Widget).setMarginEnd(6);
        scroll.setChild(self.steps_box.as(gtk.Widget));
        box.append(scroll.as(gtk.Widget));
        const button = gtk.Button.newWithLabel(t("Show steps for the entry"));
        _ = gtk.Button.signals.clicked.connect(button, *Calc, &onShowSteps, self, .{});
        box.append(button.as(gtk.Widget));
        self.stepsMessage(t("Work out an entry, or press the button, to see the steps written out as on paper."));
        return box.as(gtk.Widget);
    }

    fn stepsMessage(self: *Calc, text: [:0]const u8) void {
        common.widgets.clear(self.steps_box);
        const label = gtk.Label.new(text);
        label.setXalign(0);
        label.setWrap(1);
        label.setMaxWidthChars(40);
        label.as(gtk.Widget).addCssClass("dim-label");
        self.steps_box.append(label.as(gtk.Widget));
    }

    fn onShowSteps(_: *gtk.Button, self: *Calc) callconv(.c) void {
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        // A result is on show: its entry is the last in the history.
        const raw = if (self.fresh and self.history.items.len > 0) self.history.items[self.history.items.len - 1].expr else self.entryText();
        const text = cleaned(a, raw) catch return;
        self.showSteps(a, text);
    }

    fn showSteps(self: *Calc, a: std.mem.Allocator, text: []const u8) void {
        if (std.mem.trim(u8, text, " ").len == 0) return self.stepsMessage(t("Type an entry first."));
        const ctx: steps_mod.Ctx = .{ .a = a, .session = &self.session, .mode = self.windowMode() };
        const result = if (self.mode == .programmer) progsteps.explain(ctx, text) else steps_mod.explain(ctx, text);
        const found = result catch {
            return self.stepsMessage(t("The steps could not be worked out for this entry."));
        } orelse {
            return self.stepsMessage(if (self.mode == .programmer)
                t("No written-out steps for this entry. In Programmer mode they are written for whole-number expressions: arithmetic, AND, OR, XOR, NOT and shifts, with the answer in every base.")
            else
                t("No written-out steps for this kind of entry yet. They are written for arithmetic, fractions and roots, equations, expanding and factoring, derivatives and pairs of linear equations."));
        };
        common.widgets.clear(self.steps_box);
        // Written like a page of working: the lines of mathematics in a column, each with a short
        // note beside it saying what was done to reach it.
        const work = gtk.Grid.new();
        work.setColumnSpacing(18);
        work.setRowSpacing(6);
        for (found, 0..) |st, i| {
            const row: c_int = @intCast(i);
            const math = gtk.Label.new(a.dupeSentinel(u8, st.math, 0) catch continue);
            math.setXalign(0);
            math.setYalign(0);
            math.setSelectable(1);
            math.as(gtk.Widget).addCssClass("dkde-calc-step-math");
            work.attach(math.as(gtk.Widget), 0, row, 1, 1);
            const note_text: [:0]const u8 = if (i == 0) t("Given") else (a.dupeSentinel(u8, st.note, 0) catch continue);
            if (note_text.len > 0) {
                const note = gtk.Label.new(note_text);
                note.setXalign(0);
                note.setYalign(0);
                note.setWrap(1);
                note.setMaxWidthChars(30);
                note.as(gtk.Widget).setHexpand(1);
                note.as(gtk.Widget).addCssClass("dim-label");
                work.attach(note.as(gtk.Widget), 1, row, 1, 1);
            }
        }
        self.steps_box.append(work.as(gtk.Widget));
    }

    // ---- graph ----------------------------------------------------------------------------

    /// Draws each ;-separated part of the entry that is a function of x, if all of them are.
    fn plotFunctions(self: *Calc, a: std.mem.Allocator, text: []const u8) bool {
        const parts = eval.splitTop(a, text, ';') catch return false;
        var found: std.ArrayList([]const u8) = .empty;
        for (parts) |part| {
            if (std.mem.trim(u8, part, " ").len == 0) continue;
            const g = eval.graphable(a, &self.session, part, self.evalMode()) orelse return false;
            found.append(a, g) catch return false;
        }
        if (found.items.len == 0) return false;
        var added: usize = 0;
        var skipped: usize = 0;
        for (found.items) |g| {
            if (self.graph.has(g)) continue;
            if (self.graph.room() == 0) {
                skipped += 1;
                continue;
            }
            self.graph.plot(g, null);
            added += 1;
        }
        var buf: [200]u8 = undefined;
        const msg = if (skipped > 0)
            std.fmt.bufPrintSentinel(&buf, "The graph holds six functions: {d} not added. Remove one first.", .{skipped}, 0) catch ""
        else if (added == 0)
            std.fmt.bufPrintSentinel(&buf, "Already in the graph.", .{}, 0) catch ""
        else
            std.fmt.bufPrintSentinel(&buf, "Added {d} function{s} to the graph.", .{ added, if (added == 1) "" else "s" }, 0) catch "";
        self.preview.as(gtk.Widget).removeCssClass("error");
        self.preview.setText(msg);
        return true;
    }

    fn plotEntry(self: *Calc) void {
        const text = if (self.fresh) "" else self.entryText();
        self.showPane(.graph);
        if (std.mem.trim(u8, text, " ").len > 0) self.graph.plot(text, null);
    }

    // ---- panes and menus --------------------------------------------------------------------

    /// A number clicked in the Geometry pane goes into the entry.
    fn useGeometryValue(ctx: *anyopaque, text: []const u8) void {
        const self: *Calc = @ptrCast(@alignCast(ctx));
        self.insert(text);
        _ = self.entry.as(gtk.Widget).grabFocus();
    }

    fn learnRun(ctx: *anyopaque, ops: []const @import("figure.zig").Op) void {
        const self: *Calc = @ptrCast(@alignCast(ctx));
        // Lessons draw plain figures: no lengths written on them, and the view fitted to the figure.
        self.geometry.lengths.setActive(0);
        self.geometry.runOps(ops);
        self.geometry.syncThreeD();
        self.geometry.fitToFigure();
    }

    fn learnClear(ctx: *anyopaque) void {
        const self: *Calc = @ptrCast(@alignCast(ctx));
        self.geometry.clearCanvas();
    }

    /// A calculator line of a lesson goes into the entry, replacing what was there.
    fn learnUseCalc(ctx: *anyopaque, text: []const u8) void {
        const self: *Calc = @ptrCast(@alignCast(ctx));
        self.setEntry(text);
        self.fresh = false;
        self.entry.as(gtk.Editable).setPosition(-1);
        _ = self.entry.as(gtk.Widget).grabFocus();
    }

    /// A lesson step's functions are plotted in the Graph pane.
    fn learnGraph(ctx: *anyopaque, exprs: []const []const u8) void {
        const self: *Calc = @ptrCast(@alignCast(ctx));
        if (self.pane != .graph) self.showPane(.graph);
        for (exprs) |e| if (!self.graph.has(e)) self.graph.plot(e, null);
    }

    /// Learn moves to a window of its own and back. The calculator keeps the Geometry and Graph panes, so a
    /// lesson on a second screen still draws its figure beside the calculator.
    fn learnToggleWindow(ctx: *anyopaque) void {
        const self: *Calc = @ptrCast(@alignCast(ctx));
        if (self.learn_window) |w| return w.close();
        const l = self.ensureLearn();
        self.learn_scroll.setChild(null);
        const box = gtk.Box.new(.vertical, 0);
        inline for (.{ "setMarginTop", "setMarginBottom", "setMarginStart", "setMarginEnd" }) |m| @field(gtk.Widget, m)(box.as(gtk.Widget), 10);
        box.append(l.widget());
        const sc = gtk.ScrolledWindow.new();
        sc.setPolicy(.never, .automatic);
        sc.setChild(box.as(gtk.Widget));
        const win = gtk.Window.new();
        win.setTitle(t("Learn"));
        win.setDefaultSize(480, 720);
        win.as(gtk.Widget).addCssClass("dkde");
        win.setChild(sc.as(gtk.Widget));
        _ = gtk.Window.signals.close_request.connect(win, *Calc, &onLearnWindowClose, self, .{});
        self.learn_window = win;
        self.learn_box = box;
        self.learn_scroll.as(gtk.Widget).setVisible(0);
        self.learn_open = true;
        common.menubar.setChecked(self.window, "learn", true);
        self.fitLayout();
        self.window.as(gtk.Window).setDefaultSize(-1, -1);
        win.present();
    }

    /// The lessons came in: the window takes the size the full view needs.
    fn learnLoaded(ctx: *anyopaque) void {
        const self: *Calc = @ptrCast(@alignCast(ctx));
        self.window.as(gtk.Window).setDefaultSize(-1, -1);
    }

    /// Closing the Learn window puts the view back beside the calculator.
    fn onLearnWindowClose(_: *gtk.Window, self: *Calc) callconv(.c) c_int {
        const l = self.learn orelse return 0;
        if (self.learn_box) |box| box.remove(l.widget());
        self.learn_scroll.setChild(l.widget());
        self.learn_window = null;
        self.learn_box = null;
        self.learn_scroll.as(gtk.Widget).setVisible(@intFromBool(self.learn_open));
        self.fitLayout();
        self.window.as(gtk.Window).setDefaultSize(-1, -1);
        return 0;
    }

    /// A lesson step asks for a mode (programmer with a base and word size, say); the panel is rebuilt to match.
    fn learnSetMode(ctx: *anyopaque, mode: []const u8, base: u8, bits: u8) void {
        const self: *Calc = @ptrCast(@alignCast(ctx));
        if (base == 2 or base == 8 or base == 10 or base == 16) self.base = base;
        if (bits == 8 or bits == 16 or bits == 32 or bits == 64) self.word = bits;
        const m: Mode = if (mode.len > 0) (std.meta.stringToEnum(Mode, mode) orelse self.mode) else if (base != 0 or bits != 0) .programmer else self.mode;
        const kept = self.mode;
        self.setMode(m);
        // A lesson's mode is for the lesson; the mode saved for the next start stays the user's own.
        self.config.setString("calc", "mode", @tagName(kept)) catch {};
        self.updateKeys();
        self.refreshPreview();
    }

    /// A lesson draws on the Geometry canvas, so it is shown beside the Learn view.
    fn learnShowCanvas(ctx: *anyopaque) void {
        const self: *Calc = @ptrCast(@alignCast(ctx));
        if (self.pane != .geometry) self.showPane(.geometry);
    }

    fn ensureLearn(self: *Calc) *learn_mod.Learn {
        if (self.learn) |l| return l;
        const l = learn_mod.Learn.create(self.gpa, .{ .ctx = self, .run = learnRun, .clear = learnClear, .show_canvas = learnShowCanvas, .use_calc = learnUseCalc, .graph = learnGraph, .set_mode = learnSetMode, .toggle_window = learnToggleWindow, .loaded = learnLoaded }) catch @panic("learn");
        self.learn = l;
        self.learn_scroll.setChild(l.widget());
        return l;
    }

    /// Shows or hides the Learn view. The other panes stay as they are.
    fn setLearn(self: *Calc, on: bool) void {
        self.learn_open = on;
        self.learn_scroll.as(gtk.Widget).setVisible(@intFromBool(on and self.learn_window == null));
        if (self.learn_window) |w| {
            if (on) w.present() else w.close();
        }
        if (on) self.ensureLearn().start();
        common.menubar.setChecked(self.window, "learn", on);
        self.fitLayout();
        self.window.as(gtk.Window).setDefaultSize(-1, -1);
    }

    /// With a pane or Learn beside it the calculator keeps to its own size (smaller keys, no growing), so the
    /// room goes to the pane; alone it fills the window as before.
    fn fitLayout(self: *Calc) void {
        const beside = self.pane != .none or (self.learn_open and self.learn_window == null);
        // The keys are always slim and never stretch with the window (a big window gets room for panes, not
        // bigger keys); alone, the calculator sits in the middle of whatever width it is given.
        self.window.as(gtk.Widget).addCssClass("dkde-calc-panes");
        self.left_scroll.as(gtk.Widget).setHexpand(@intFromBool(!beside));
        self.keypad.as(gtk.Widget).setVexpand(0);
        self.left_box.as(gtk.Widget).setValign(.start);
        self.left_box.as(gtk.Widget).setHalign(if (beside) .fill else .center);
    }

    fn showPane(self: *Calc, pane: Pane) void {
        self.pane = pane;
        const w = self.side.as(gtk.Widget);
        w.setVisible(@intFromBool(pane != .none));
        // The scrolled window around the panes goes too, or it leaves an empty grey strip.
        self.side_scroll.as(gtk.Widget).setVisible(@intFromBool(pane != .none));
        if (pane != .none) self.side.setVisibleChildName(@tagName(pane));
        inline for (.{ "history", "units", "currency", "dates", "graph", "geometry", "formulas", "steps", "functions" }) |name| {
            common.menubar.setChecked(self.window, "pane-" ++ name, std.mem.eql(u8, @tagName(pane), name));
        }
        self.config.setString("calc", "pane", @tagName(pane)) catch {};
        self.fitLayout();
        // The window shrinks back when the pane closes.
        self.window.as(gtk.Window).setDefaultSize(-1, -1);
    }

    fn onMenuAction(self: *Calc, action: []const u8) void {
        // A menu may change the variables, which a running calculation has a copy of.
        self.cancelCalculation();
        const eql = std.mem.eql;
        if (eql(u8, action, "close")) return self.window.as(gtk.Window).close();
        if (eql(u8, action, "save-session")) return self.sessionDialog(true);
        if (eql(u8, action, "save-figure")) return self.figureDialog(true);
        if (eql(u8, action, "open-figure")) return self.figureDialog(false);
        if (eql(u8, action, "open-session")) return self.sessionDialog(false);
        if (eql(u8, action, "export-session")) return self.exportDialog();
        if (eql(u8, action, "update-rates")) return self.updateRates();
        if (eql(u8, action, "rpn")) return self.setRpn(!self.rpn);
        if (eql(u8, action, "rpn-swap")) return self.rpnSwap();
        if (eql(u8, action, "rpn-drop")) return self.rpnDrop();
        if (eql(u8, action, "rpn-dup")) return self.rpnDuplicate();
        if (eql(u8, action, "rpn-clear")) return self.rpnClear();
        if (eql(u8, action, "copy")) return self.copyResult();
        if (eql(u8, action, "paste")) {
            _ = self.entry.as(gtk.Widget).activateAction("clipboard.paste", null);
            return;
        }
        if (eql(u8, action, "clear")) return self.clear();
        if (eql(u8, action, "clear-history")) {
            for (self.history.items) |h| {
                self.gpa.free(h.expr);
                self.gpa.free(h.result);
            }
            self.history.clearRetainingCapacity();
            self.fillHistory();
            self.saveState();
            return;
        }
        if (eql(u8, action, "clear-vars")) {
            while (self.session.vars.count() > 0) _ = self.session.remove(self.session.vars.keys()[0]);
            while (self.session.funcs.count() > 0) _ = self.session.remove(self.session.funcs.keys()[0]);
            self.fillVars();
            self.saveState();
            self.graph.refresh();
            return;
        }
        if (std.mem.startsWith(u8, action, "mode-")) return self.setMode(std.meta.stringToEnum(Mode, action[5..]) orelse .standard);
        if (eql(u8, action, "learn")) return self.setLearn(!self.learn_open);
        if (std.mem.startsWith(u8, action, "pane-")) {
            const p = std.meta.stringToEnum(Pane, action[5..]) orelse .none;
            return self.showPane(if (p == self.pane) .none else p);
        }
        if (std.mem.startsWith(u8, action, "angle-")) return self.setAngle(eval.Angle.parse(action[6..]));
        if (eql(u8, action, "expanded")) {
            self.expanded = !self.expanded;
            self.config.setBool("calc", "expanded", self.expanded) catch {};
            self.tape_scroll.as(gtk.Widget).setVisible(@intFromBool(self.expanded));
            common.menubar.setChecked(self.window, "expanded", self.expanded);
            if (self.expanded) self.scrollTape();
            self.window.as(gtk.Window).setDefaultSize(-1, -1);
            return;
        }
        if (eql(u8, action, "fraction-results")) {
            self.fraction_results = !self.fraction_results;
            self.config.setBool("calc", "fraction-results", self.fraction_results) catch {};
            common.menubar.setChecked(self.window, "fraction-results", self.fraction_results);
            return;
        }
        if (eql(u8, action, "stacked")) {
            stacked_on = !stacked_on;
            self.config.setBool("calc", "stacked-fractions", stacked_on) catch {};
            common.menubar.setChecked(self.window, "stacked", stacked_on);
            self.updateEcho();
            self.updatePreviewMath();
            return self.fillHistory();
        }
        if (eql(u8, action, "grouping")) {
            self.style.grouping = !self.style.grouping;
            self.config.setBool("calc", "grouping", self.style.grouping) catch {};
            return self.refreshPreview();
        }
        if (std.mem.startsWith(u8, action, "notation-")) {
            const n = std.meta.stringToEnum(num.Notation, action[9..]) orelse .auto;
            self.style.notation = if (self.style.notation == n) .auto else n;
            common.menubar.setChecked(self.window, "notation-scientific", self.style.notation == .scientific);
            common.menubar.setChecked(self.window, "notation-engineering", self.style.notation == .engineering);
            self.config.setString("calc", "notation", @tagName(self.style.notation)) catch {};
            return self.refreshPreview();
        }
    }

    fn onDecimals(_: *gio.SimpleAction, param: ?*glib.Variant, self: *Calc) callconv(.c) void {
        const v = param orelse return;
        const d = std.fmt.parseInt(u8, std.mem.span(v.getString(null)), 10) catch return;
        self.style.decimals = d;
        self.config.setInt("calc", "decimals", d) catch {};
        self.refreshPreview();
    }

    fn copyResult(self: *Calc) void {
        const text = if (self.fresh) (self.plain orelse self.entryText()) else self.entryText();
        // The whole result, however long.
        const z = std.fmt.allocPrintSentinel(std.heap.c_allocator, "{s}", .{text}, 0) catch return;
        defer std.heap.c_allocator.free(z);
        self.window.as(gtk.Widget).getClipboard().setText(z);
    }

    /// Enter works anywhere in the window; typing goes to the entry even
    /// when a key has the focus; Up and Down go through the history.
    fn onKey(_: *gtk.EventControllerKey, keyval: c_uint, _: c_uint, state: gdk.ModifierType, self: *Calc) callconv(.c) c_int {
        if (self.pending != null) {
            if (keyval == gdk.KEY_Escape) {
                self.cancelCalculation();
                return 1;
            }
            // Shortcuts still work; typing waits.
            return @intFromBool(!state.control_mask and !state.alt_mask);
        }
        const focus = self.window.as(gtk.Window).getFocus();
        const in_main = focus != null and (focus.? == self.entry.as(gtk.Widget) or focus.?.isAncestor(self.entry.as(gtk.Widget)) != 0);
        const in_other_field = focus != null and !in_main and gobject.typeCheckInstanceIsA(@ptrCast(focus.?), gtk.Text.getGObjectType()) != 0;
        if (in_other_field) return 0;
        const plain_key = !state.control_mask and !state.alt_mask;
        // RPN: +, −, ×, ÷ and ^ work on the stack at once.
        if (self.rpn and plain_key and in_main) {
            const typed: ?[]const u8 = switch (keyval) {
                gdk.KEY_plus, gdk.KEY_KP_Add => "+",
                gdk.KEY_asterisk, gdk.KEY_KP_Multiply => "×",
                gdk.KEY_slash, gdk.KEY_KP_Divide => "÷",
                gdk.KEY_asciicircum => "^",
                gdk.KEY_minus, gdk.KEY_KP_Subtract => if (self.entryText().len > 0 and !std.mem.endsWith(u8, self.entryText(), "e") or self.rpn_stack.items.len >= 2) "−" else null,
                else => null,
            };
            if (typed) |op_text| {
                if (self.rpnInsert(op_text)) return 1;
            }
        }
        switch (keyval) {
            gdk.KEY_Return, gdk.KEY_KP_Enter, gdk.KEY_ISO_Enter => {
                if (!plain_key) return 0;
                self.calculate();
                return 1;
            },
            gdk.KEY_Escape => {
                self.clear();
                return 1;
            },
            gdk.KEY_Tab => if (in_main and plain_key and self.fractionNext()) return 1,
            gdk.KEY_slash => if (in_main and state.control_mask and !state.alt_mask) {
                self.insertFraction();
                return 1;
            },
            gdk.KEY_Up, gdk.KEY_Down => if (in_main and plain_key) {
                self.recallHistory(keyval == gdk.KEY_Up);
                return 1;
            },
            else => {},
        }
        if (!in_main and plain_key) {
            const ch = gdk.keyvalToUnicode(keyval);
            if (ch >= 0x20 and ch != 0x7f) {
                var buf: [4]u8 = undefined;
                const n = std.unicode.utf8Encode(@intCast(ch), &buf) catch return 0;
                _ = self.entry.as(gtk.Widget).grabFocus();
                self.entry.as(gtk.Editable).setPosition(-1);
                self.insert(buf[0..n]);
                return 1;
            }
            if (keyval == gdk.KEY_BackSpace) {
                self.backspace();
                return 1;
            }
        }
        return 0;
    }

    fn recallHistory(self: *Calc, older: bool) void {
        const n = self.history.items.len;
        if (n == 0) return;
        if (self.recall) |r| {
            if (older) {
                if (r > 0) self.recall = r - 1;
            } else if (r + 1 < n) {
                self.recall = r + 1;
            } else {
                self.recall = null;
                self.fresh = false;
                return self.setEntry("");
            }
        } else if (older) self.recall = n - 1 else return;
        self.fresh = false;
        self.setEntry(self.history.items[self.recall.?].expr);
    }

    // ---- what is kept ----------------------------------------------------------------------

    // ---- sessions saved to a file ---------------------------------------------------------

    fn sessionDialog(self: *Calc, saving: bool) void {
        const filters = gio.ListStore.new(gtk.FileFilter.getGObjectType());
        defer filters.as(gobject.Object).unref();
        const filter = gtk.FileFilter.new();
        filter.setName(t("Calculator sessions"));
        filter.addPattern("*.dkcalc");
        filters.append(filter.as(gobject.Object));
        filter.as(gobject.Object).unref();
        const parent = self.window.as(gtk.Window);
        if (saving) {
            common.filepicker.show(.{ .kind = .save, .parent = parent, .initial_name = "session.dkcalc", .filters = filters.as(gio.ListModel) }, Calc, onSessionSaved, self);
        } else {
            common.filepicker.show(.{ .kind = .open, .parent = parent, .filters = filters.as(gio.ListModel) }, Calc, onSessionOpened, self);
        }
    }

    /// File > Save Figure… / Open Figure…: the Geometry figure as a lesson file (TOML), which Learn can also list.
    fn figureDialog(self: *Calc, saving: bool) void {
        const filters = gio.ListStore.new(gtk.FileFilter.getGObjectType());
        defer filters.as(gobject.Object).unref();
        const filter = gtk.FileFilter.new();
        filter.setName(t("Figures"));
        filter.addPattern("*.toml");
        filters.append(filter.as(gobject.Object));
        filter.as(gobject.Object).unref();
        const parent = self.window.as(gtk.Window);
        if (saving) {
            common.filepicker.show(.{ .kind = .save, .parent = parent, .initial_name = "figure.toml", .filters = filters.as(gio.ListModel) }, Calc, onFigureSaved, self);
        } else {
            common.filepicker.show(.{ .kind = .open, .parent = parent, .filters = filters.as(gio.ListModel) }, Calc, onFigureOpened, self);
        }
    }

    fn onFigureSaved(self: *Calc, files: []const *gio.File) void {
        if (files.len == 0) return;
        const file = files[0];
        const path = file.getPath() orelse return;
        defer glib.free(path);
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var full: []const u8 = std.mem.span(path);
        if (!std.ascii.endsWithIgnoreCase(full, ".toml")) full = std.fmt.allocPrint(a, "{s}.toml", .{full}) catch return;
        const base = std.fs.path.stem(full);
        const text = self.geometry.scene.figureToml(a, base) catch return self.preview.setText(t("The figure could not be saved."));
        common.fsio.writeFileAtomic(full, text) catch return self.preview.setText(t("The figure could not be saved."));
        self.preview.setText(t("Figure saved."));
    }

    fn onFigureOpened(self: *Calc, files: []const *gio.File) void {
        if (files.len == 0) return;
        const file = files[0];
        const path = file.getPath() orelse return;
        defer glib.free(path);
        const text = (common.fsio.readFile(self.gpa, std.mem.span(path), 4 << 20) catch null) orelse return self.preview.setText(t("The figure could not be read."));
        defer self.gpa.free(text);
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        var problems: std.ArrayList([]const u8) = .empty;
        const got = @import("lessonfile.zig").parseLesson(arena.allocator(), text, std.mem.span(path), &problems) orelse return self.preview.setText(t("The figure could not be read."));
        if (self.pane != .geometry) self.showPane(.geometry);
        self.geometry.clearCanvas();
        for (got.lesson.steps) |step| self.geometry.runOps(step.ops);
        self.geometry.syncThreeD();
        self.geometry.fitToFigure();
        self.preview.setText(t("Figure opened."));
    }

    /// File > Export Session…: the history, variables and functions as plain text or HTML.
    fn exportDialog(self: *Calc) void {
        const filters = gio.ListStore.new(gtk.FileFilter.getGObjectType());
        defer filters.as(gobject.Object).unref();
        inline for (.{ .{ "Plain text", "*.txt" }, .{ "HTML page", "*.html" } }) |f| {
            const filter = gtk.FileFilter.new();
            filter.setName(t(f[0]));
            filter.addPattern(f[1]);
            filters.append(filter.as(gobject.Object));
            filter.as(gobject.Object).unref();
        }
        common.filepicker.show(.{ .kind = .save, .parent = self.window.as(gtk.Window), .initial_name = "session.txt", .filters = filters.as(gio.ListModel) }, Calc, onExportSaved, self);
    }

    fn onExportSaved(self: *Calc, files: []const *gio.File) void {
        if (files.len == 0) return;
        const file = files[0];
        const path = file.getPath() orelse return;
        defer glib.free(path);
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const failed = t("The session could not be exported.");
        var full: []const u8 = std.mem.span(path);
        // No extension: plain text.
        if (std.fs.path.extension(full).len == 0) full = std.fmt.allocPrint(a, "{s}.txt", .{full}) catch return;
        const body = self.exportBody(a, export_session.formatOf(full)) orelse return self.preview.setText(failed);
        common.fsio.writeFileAtomic(full, body) catch return self.preview.setText(failed);
        self.preview.setText(t("Session exported."));
    }

    fn exportBody(self: *Calc, a: std.mem.Allocator, format: export_session.Format) ?[]const u8 {
        var entries: std.ArrayList(export_session.Entry) = .empty;
        for (self.history.items) |h| entries.append(a, .{ .expr = h.expr, .result = h.result }) catch return null;
        var vars: std.ArrayList(export_session.Named) = .empty;
        var it = self.session.vars.iterator();
        while (it.next()) |e| {
            const v = e.value_ptr.load(a) catch continue;
            vars.append(a, .{ .name = e.key_ptr.*, .value = num.format(a, v, self.style) catch continue }) catch return null;
        }
        var rit = self.session.rich.iterator();
        while (rit.next()) |e| {
            if (std.mem.eql(u8, e.key_ptr.*, "ans")) continue;
            const v = e.value_ptr.load(a) catch continue;
            vars.append(a, .{ .name = e.key_ptr.*, .value = rich.format(a, v, self.style) catch continue }) catch return null;
        }
        var funcs: std.ArrayList(export_session.Named) = .empty;
        var fit = self.session.funcs.iterator();
        while (fit.next()) |e| {
            const params = std.mem.join(a, ", ", @ptrCast(e.value_ptr.params)) catch continue;
            funcs.append(a, .{ .name = std.fmt.allocPrint(a, "{s}({s})", .{ e.key_ptr.*, params }) catch continue, .value = e.value_ptr.body }) catch return null;
        }
        const now = glib.DateTime.newNowLocal();
        defer if (now) |n| n.unref();
        var when: []const u8 = "";
        if (now) |n| if (n.format("%Y-%m-%d %H:%M")) |f| {
            defer glib.free(f);
            when = a.dupe(u8, std.mem.span(f)) catch "";
        };
        const session: export_session.Session = .{ .when = when, .entries = entries.items, .variables = vars.items, .functions = funcs.items };
        return switch (format) {
            .text => export_session.text(a, session) catch null,
            .html => export_session.html(a, session) catch null,
        };
    }

    fn onSessionSaved(self: *Calc, files: []const *gio.File) void {
        if (files.len == 0) return;
        const file = files[0];
        const path = file.getPath() orelse return;
        defer glib.free(path);
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        const text = self.stateText(arena.allocator()) orelse return self.preview.setText(t("The session could not be saved."));
        var full: []const u8 = std.mem.span(path);
        const named = if (std.ascii.endsWithIgnoreCase(full, ".dkcalc")) full else (std.fmt.allocPrint(arena.allocator(), "{s}.dkcalc", .{full}) catch return);
        full = named;
        common.fsio.writeFileAtomic(full, text) catch return self.preview.setText(t("The session could not be saved."));
        self.preview.setText(t("Session saved."));
    }

    fn onSessionOpened(self: *Calc, files: []const *gio.File) void {
        if (files.len == 0) return;
        // A calculation away from the window holds a copy of the variables that is about to be replaced.
        self.cancelCalculation();
        const file = files[0];
        const path = file.getPath() orelse return;
        defer glib.free(path);
        const text = (common.fsio.readFile(self.gpa, std.mem.span(path), max_state_read) catch null) orelse return self.preview.setText(t("The session could not be read."));
        defer self.gpa.free(text);
        if (!export_session.isSessionFile(text)) return self.preview.setText(t("This is not a saved calculator session. Nothing was changed."));
        if (!self.backUpState()) return self.preview.setText(t("The session was not opened: what is here now could not be backed up first."));
        self.resetState();
        self.applyState(text);
        self.fillHistory();
        self.fillVars();
        self.graph.refresh();
        self.saveState();
        self.preview.setText(t("Session opened. What was here before is saved as calc-state-before-open.dkcalc in the dkde state folder."));
    }

    /// Keeps what opening a session is about to replace.
    fn backUpState(self: *Calc) bool {
        const path = self.statePath("calc-state-before-open.dkcalc") orelse return false;
        defer self.gpa.free(path);
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        const text = self.stateText(arena.allocator()) orelse return false;
        if (std.fs.path.dirname(path)) |dir| common.fsio.makePath(dir) catch return false;
        common.fsio.writeFileAtomic(path, text) catch return false;
        return true;
    }

    fn statePath(self: *Calc, name: []const u8) ?[:0]u8 {
        return common.paths.userStateFile(self.gpa, name) catch null;
    }

    /// History, variables, functions, the last answer and the memory, in
    /// $XDG_STATE_HOME/dkde/calc-state: one tab-separated record per line.
    fn saveState(self: *Calc) void {
        const path = self.statePath("calc-state") orelse return;
        defer self.gpa.free(path);
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const mine = self.stateText(a) orelse return;
        if (std.fs.path.dirname(path)) |dir| common.fsio.makePath(dir) catch {};
        // Another calculator may be saving to the same file: one at a time, and
        // each adds what it changed to what the file holds now.
        const lock = common.config.lockFile(path);
        defer if (lock >= 0) {
            _ = std.c.close(lock);
        };
        // Unreadable is not empty: writing now would lose what the file holds.
        const theirs = (common.fsio.readFile(a, path, max_state_read) catch return self.stateProblem(t("Not saved: the saved state cannot be read. It is left as it is."))) orelse "";
        const merged = statemerge.merge(a, self.saved_state, mine, theirs) catch return;
        const fitted = statemerge.fit(a, merged, max_state) catch return;
        common.fsio.writeFileAtomic(path, fitted.text) catch return self.stateProblem(t("The history and variables could not be saved."));
        self.keepAsSaved(mine);
        if (fitted.left_out) self.stateProblem(t("Some values are too large to keep for the next start."));
    }

    /// The most that is written to the state file, and the most that is read
    /// back (more, for a file another version wrote).
    const max_state = 64 << 20;
    const max_state_read = 256 << 20;

    fn stateProblem(self: *Calc, message: [*:0]const u8) void {
        std.log.warn("{s}", .{message});
        self.preview.setText(message);
    }

    /// Remembers `text` as what this calculator last read or wrote.
    fn keepAsSaved(self: *Calc, text: []const u8) void {
        const copy = self.gpa.dupe(u8, text) catch return;
        self.gpa.free(self.saved_state);
        self.saved_state = copy;
    }

    /// The whole session as text (the state file's records).
    fn stateText(self: *Calc, a: std.mem.Allocator) ?[]const u8 {
        var out: std.ArrayList(u8) = .empty;
        for (self.history.items) |h| out.print(a, "h\t{s}\t{s}\n", .{ oneLine(a, h.expr), oneLine(a, h.result) }) catch return null;
        var it = self.session.vars.iterator();
        while (it.next()) |e| out.print(a, "v\t{s}\t{s}\n", .{ e.key_ptr.*, e.value_ptr.text(a) catch continue }) catch return null;
        var rit = self.session.rich.iterator();
        while (rit.next()) |e| {
            if (std.mem.eql(u8, e.key_ptr.*, "ans")) continue;
            out.print(a, "r\t{s}\t{s}\n", .{ e.key_ptr.*, e.value_ptr.text(a) catch continue }) catch return null;
        }
        var fit = self.session.funcs.iterator();
        while (fit.next()) |e| {
            const params = std.mem.join(a, ",", @ptrCast(e.value_ptr.params)) catch continue;
            out.print(a, "f\t{s}\t{s}\t{s}\n", .{ e.key_ptr.*, params, oneLine(a, e.value_ptr.body) }) catch return null;
        }
        if (self.session.ans) |s| out.print(a, "a\t{s}\n", .{s.text(a) catch ""}) catch return null;
        if (self.memory) |m| out.print(a, "m\t{s}\n", .{m.text(a) catch ""}) catch return null;
        for (self.own_formulas.items) |f| out.print(a, "u\t{s}\n", .{oneLine(a, f)}) catch return null;
        return out.items;
    }

    fn oneLine(a: std.mem.Allocator, s: []const u8) []const u8 {
        const r1 = std.mem.replaceOwned(u8, a, s, "\t", " ") catch return s;
        return std.mem.replaceOwned(u8, a, r1, "\n", " ") catch r1;
    }

    fn loadState(self: *Calc) void {
        const path = self.statePath("calc-state") orelse return;
        defer self.gpa.free(path);
        const text = (common.fsio.readFile(self.gpa, path, max_state_read) catch
            return self.stateProblem(t("The saved history and variables could not be read. The file is left as it is."))) orelse return;
        defer self.gpa.free(text);
        self.applyState(text);
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        if (self.stateText(arena.allocator())) |loaded| self.keepAsSaved(loaded);
    }

    /// Forgets the history, variables, functions, answer and memory. My Formulas
    /// stay: they are the user's own library, not part of one session.
    fn resetState(self: *Calc) void {
        for (self.history.items) |h| {
            self.gpa.free(h.expr);
            self.gpa.free(h.result);
        }
        self.history.clearRetainingCapacity();
        while (self.session.vars.count() > 0) _ = self.session.remove(self.session.vars.keys()[0]);
        while (self.session.rich.count() > 0) _ = self.session.remove(self.session.rich.keys()[0]);
        while (self.session.funcs.count() > 0) _ = self.session.remove(self.session.funcs.keys()[0]);
        if (self.session.ans) |s| s.deinit(self.session.gpa);
        self.session.ans = null;
        if (self.memory) |mm| mm.deinit(self.gpa);
        self.memory = null;
    }

    fn applyState(self: *Calc, text: []const u8) void {
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |raw_line| {
            // A file edited on Windows ends its lines with \r\n.
            const line = std.mem.trimEnd(u8, raw_line, "\r");
            var f = std.mem.splitScalar(u8, line, '\t');
            const kind = f.next() orelse continue;
            if (std.mem.eql(u8, kind, "h")) {
                const e = f.next() orelse continue;
                const r = f.next() orelse continue;
                // The history is kept to 10000 entries elsewhere; a file with more is cut here, or it
                // would build a row for every one.
                if (self.history.items.len >= 10000) continue;
                const ed = self.gpa.dupe(u8, e) catch continue;
                const rd = self.gpa.dupe(u8, r) catch {
                    self.gpa.free(ed);
                    continue;
                };
                self.history.append(self.gpa, .{ .expr = ed, .result = rd }) catch {
                    self.gpa.free(ed);
                    self.gpa.free(rd);
                };
            } else if (std.mem.eql(u8, kind, "v")) {
                const name = f.next() orelse continue;
                const stored = eval.Stored.fromText(self.session.gpa, f.next() orelse continue) catch continue;
                // A name written twice: the later value, in the place of the first.
                if (self.session.vars.getPtr(name)) |there| {
                    there.deinit(self.session.gpa);
                    there.* = stored;
                    continue;
                }
                const key = self.session.gpa.dupe(u8, name) catch {
                    stored.deinit(self.session.gpa);
                    continue;
                };
                self.session.vars.put(self.session.gpa, key, stored) catch {
                    self.session.gpa.free(key);
                    stored.deinit(self.session.gpa);
                };
            } else if (std.mem.eql(u8, kind, "r")) {
                const name = f.next() orelse continue;
                const stored = rich.Stored.fromText(self.session.gpa, f.next() orelse continue) catch continue;
                // A name written twice: the later value, in the place of the first.
                if (self.session.rich.getPtr(name)) |there| {
                    there.deinit(self.session.gpa);
                    there.* = stored;
                    continue;
                }
                const key = self.session.gpa.dupe(u8, name) catch {
                    stored.deinit(self.session.gpa);
                    continue;
                };
                self.session.rich.put(self.session.gpa, key, stored) catch {
                    self.session.gpa.free(key);
                    stored.deinit(self.session.gpa);
                };
            } else if (std.mem.eql(u8, kind, "f")) {
                const name = f.next() orelse continue;
                const params_text = f.next() orelse continue;
                const body = f.next() orelse continue;
                if (params_text.len == 0 or body.len == 0) continue;
                var params: [16][]const u8 = undefined;
                var n: usize = 0;
                var pit = std.mem.splitScalar(u8, params_text, ',');
                while (pit.next()) |p| {
                    if (n == params.len) break;
                    params[n] = p;
                    n += 1;
                }
                self.session.define(name, params[0..n], body) catch {};
            } else if (std.mem.eql(u8, kind, "u")) {
                const f_text = f.next() orelse continue;
                // A session's formulas join the ones already there.
                for (self.own_formulas.items) |have| {
                    if (std.mem.eql(u8, have, f_text)) break;
                } else {
                    const owned = self.gpa.dupe(u8, f_text) catch continue;
                    self.own_formulas.append(self.gpa, owned) catch self.gpa.free(owned);
                }
            } else if (std.mem.eql(u8, kind, "a") or std.mem.eql(u8, kind, "m")) {
                // The last answer belongs to the variables; the memory to the window.
                const owner = if (kind[0] == 'a') self.session.gpa else self.gpa;
                const stored = eval.Stored.fromText(owner, f.next() orelse continue) catch continue;
                if (kind[0] == 'a') {
                    if (self.session.ans) |s| s.deinit(self.session.gpa);
                    self.session.ans = stored;
                } else {
                    if (self.memory) |m| m.deinit(self.gpa);
                    self.memory = stored;
                }
            }
        }
    }

    // ---- closing -------------------------------------------------------------------------

    fn onCloseRequest(_: *gtk.Window, self: *Calc) callconv(.c) c_int {
        if (self.learn_window) |w| w.close();
        if (!self.finished) {
            self.finished = true;
        }
        return 0;
    }

    fn onDestroy(_: *gtk.ApplicationWindow, self: *Calc) callconv(.c) void {
        if (self.rate_job) |job| job.calc = null;
        const still_running = self.jobs.items.len > 0;
        for (self.jobs.items) |job| {
            job.owner = null;
            job.job.abandoned = true;
            job.cancel.store(true, .monotonic);
        }
        self.jobs.deinit(self.gpa);
        self.pending = null;
        self.busy_bar = null;
        self.busy_covers = null;
        if (!still_running) for (self.old_rates.items) |*arena| arena.deinit();
        self.old_rates.deinit(self.gpa);
        for (self.keys.items) |key| self.gpa.destroy(key);
        self.keys.deinit(self.gpa);
        for (self.date_fields.items) |f| self.gpa.destroy(f);
        self.date_fields.deinit(self.gpa);
        for (self.history.items) |h| {
            self.gpa.free(h.expr);
            self.gpa.free(h.result);
        }
        self.history.deinit(self.gpa);
        self.gpa.free(self.saved_state);
        if (self.plain) |p| self.gpa.free(p);
        if (self.memory) |m| m.deinit(self.gpa);
        for (self.own_formulas.items) |f| self.gpa.free(f);
        self.own_formulas.deinit(self.gpa);
        self.dropGraphPlan();
        // The widgets are already gone: only the names are freed.
        for (self.formula_fields.items) |f| self.gpa.free(f.name);
        self.formula_fields.deinit(self.gpa);
        self.graph.destroy();
        self.geometry.destroy();
        if (self.learn) |l| l.destroy();
        // The exchange rates: the table in use, the arena behind it, and the rates typed in by hand.
        quantity.setCurrencies(&.{});
        // A thread still running reads them until the program ends.
        if (!still_running) if (self.rate_arena) |*arena| arena.deinit();
        for (self.manual.items) |c| {
            self.gpa.free(c.usd);
            self.gpa.free(c.date);
        }
        self.manual.deinit(self.gpa);
        self.fn_shown.deinit(self.gpa);
        for (self.rpn_stack.items) |x| x.deinit(self.gpa);
        self.rpn_stack.deinit(self.gpa);
        if (self.tape_timer != 0) _ = glib.Source.remove(self.tape_timer);
        if (self.row_idle != 0) _ = glib.Source.remove(self.row_idle);
        if (self.vars_idle != 0) _ = glib.Source.remove(self.vars_idle);
        if (self.formulas_idle != 0) _ = glib.Source.remove(self.formulas_idle);
        if (self.row_popover) |p| if (p.as(gtk.Widget).getParent() != null) p.as(gtk.Widget).unparent();
        self.session.deinit();
        self.config.deinit();
        self.gpa.destroy(self);
    }
};

pub const std_options: std.Options = .{ .logFn = common.log.logFn, .log_level = .debug };

pub fn main(init: std.process.Init.Minimal) !void {
    // Subcommands run without a window (calccli.zig) and take their own options.
    if (calccli.dispatch(init.args)) |status| std.process.exit(status);
    cli.handle(init.args, .{
        .name = "dkde-calc",
        .summary = "exact calculator: equations, units, currencies, dates, graphs",
        .usage = "(window)\n       dkde-calc eval [OPTIONS] EXPR...\n       dkde-calc steps EXPR\n       dkde-calc render LESSON.toml [--step N | --each] [--size WxH] -o OUT\n       dkde-calc check-lessons [DIR...]",
        .options =
        \\Without a subcommand the calculator window opens. The subcommands below
        \\run without a window and must be the first argument. They do not
        \\understand --help; this text is their reference.
        \\
        \\SUBCOMMANDS:
        \\  eval EXPR...        Work out each EXPR in one session (ans, variables and
        \\                      functions carry over) and print the answers to stdout.
        \\  steps EXPR          Print the written-out solution of one entry
        \\                      (numbered note, then the working).
        \\  render LESSON.toml  Draw a lesson's figure to a PNG or SVG file.
        \\  check-lessons [DIR...]
        \\                      Load every lesson (default: the installed and your
        \\                      own lesson folders) and run each step.
        \\
        \\EVAL OPTIONS (take effect for the entries after them):
        \\  -v                  Print "EXPR<TAB>= answer" instead of the answer.
        \\  --decimals N        Digits after the point, at most (default 10; a value
        \\                      that is not a number gives 10).
        \\  --rad | --grad      Angles in radians or gradians (default degrees).
        \\  --solve             Treat "A = ..." as an equation to solve, never as
        \\                      a variable to store (as the Formulas pane does).
        \\  --programmer        Whole numbers in a fixed-size word.
        \\  --base N            Programmer base: 2, 8, 10 or 16 (default 10).
        \\  --bits N            Programmer word: 8, 16, 32 or 64 (default 64).
        \\
        \\RENDER OPTIONS:
        \\  -o FILE             Output, .png or .svg (required).
        \\  --step N            Draw the figure as of step N (default: the last).
        \\  --each              One file per step: OUT-1.png, OUT-2.png, ...
        \\  --size WxH          Picture size in pixels (default 640x480).
        \\
        \\EXIT STATUS: 0 success; 1 an entry failed or a lesson has problems;
        \\2 usage error. Errors go to stderr.
        \\
        \\EXAMPLES:
        \\  dkde-calc eval '2+2' 'ans*3'
        \\  dkde-calc eval -v --decimals 4 '5 km in mi' '255 to hex'
        \\  dkde-calc eval --programmer --base 16 --bits 8 'FF+1'
        \\  dkde-calc steps '2x+3=11'
        \\  dkde-calc render lesson.toml --each --size 800x600 -o fig.png
        \\
        \\Settings: ~/.config/dkde/calc.toml     Manual: man dkde-calc,
        \\man dkde-calc-guide, man calc.toml
        ,
    });
    try common.runapp.run("org.dkde.calc", Calc, init);
}

test {
    _ = @import("statemerge.zig");
    _ = @import("evaljob.zig");
    _ = @import("calccli.zig");
    _ = @import("typeset.zig");
    _ = @import("mathview.zig");
    _ = @import("graph.zig");
    _ = @import("geom.zig");
    _ = @import("figure.zig");
    _ = @import("lessonfile.zig");
    _ = @import("num.zig");
    _ = @import("eval.zig");
    _ = @import("units.zig");
    _ = @import("dates.zig");
    _ = @import("simplify.zig");
    _ = @import("calculus.zig");
    _ = @import("formulas.zig");
    _ = @import("letters.zig");
    _ = @import("accuracy_test.zig");
    _ = @import("qalc_reference_test.zig");
    _ = @import("functions.zig");
    _ = @import("convert.zig");
    _ = @import("rich.zig");
    _ = @import("quantity.zig");
    _ = @import("highlight.zig");
    _ = @import("export.zig");
    _ = @import("bigreal.zig");
    _ = @import("symbolic.zig");
    _ = @import("algebra.zig");
    _ = @import("steps.zig");
    _ = @import("progsteps.zig");
    _ = @import("library.zig");
    _ = @import("uncertain.zig");
    _ = @import("linalg.zig");
    _ = @import("stats.zig");
    _ = @import("integral.zig");
    _ = @import("ode.zig");
    _ = @import("series.zig");
    _ = @import("laplace.zig");
    _ = @import("rates.zig");
    _ = @import("scene.zig");
}
