// SPDX-License-Identifier: GPL-2.0-or-later
//! What the Windows front ends share: the Win32 and GDI declarations, UTF-16
//! text, and the helpers that need nothing from the app that calls them.

const std = @import("std");
pub const wtext = @import("wtext.zig");

/// For text on its way to a window; nothing here keeps it.
const gpa = std.heap.page_allocator;

// ---- Win32 ---------------------------------------------------------------------------------

pub const HANDLE = ?*anyopaque;
pub const HWND = ?*anyopaque;
pub const HDC = ?*anyopaque;
pub const HGDI = ?*anyopaque;
pub const WPARAM = usize;
pub const LPARAM = isize;
pub const LRESULT = isize;
pub const WNDPROC = *const fn (HWND, u32, WPARAM, LPARAM) callconv(.winapi) LRESULT;

pub const RECT = extern struct { left: i32 = 0, top: i32 = 0, right: i32 = 0, bottom: i32 = 0 };
pub const POINT = extern struct { x: i32 = 0, y: i32 = 0 };
pub const MSG = extern struct { hwnd: HWND = null, message: u32 = 0, wParam: WPARAM = 0, lParam: LPARAM = 0, time: u32 = 0, pt: POINT = .{}, lPrivate: u32 = 0 };
pub const WNDCLASSEXW = extern struct {
    cbSize: u32 = @sizeOf(WNDCLASSEXW),
    style: u32 = 0,
    lpfnWndProc: WNDPROC,
    cbClsExtra: i32 = 0,
    cbWndExtra: i32 = 0,
    hInstance: HANDLE = null,
    hIcon: HANDLE = null,
    hCursor: HANDLE = null,
    hbrBackground: HANDLE = null,
    lpszMenuName: ?[*:0]const u16 = null,
    lpszClassName: [*:0]const u16,
    hIconSm: HANDLE = null,
};
pub const PAINTSTRUCT = extern struct { hdc: HDC = null, fErase: i32 = 0, rcPaint: RECT = .{}, fRestore: i32 = 0, fIncUpdate: i32 = 0, rgb: [32]u8 = undefined };
pub const SCROLLINFO = extern struct { size: u32 = @sizeOf(SCROLLINFO), mask: u32 = 0, min: i32 = 0, max: i32 = 0, page: u32 = 0, pos: i32 = 0, track: i32 = 0 };
pub const LOGFONTW = extern struct {
    height: i32 = -16,
    width: i32 = 0,
    escapement: i32 = 0,
    orientation: i32 = 0,
    weight: i32 = 400,
    italic: u8 = 0,
    underline: u8 = 0,
    strike: u8 = 0,
    charset: u8 = 1,
    out_precision: u8 = 0,
    clip_precision: u8 = 0,
    quality: u8 = 0,
    pitch_family: u8 = 0,
    face: [32]u16 = @splat(0),
};
pub const CHOOSEFONTW = extern struct {
    size: u32 = @sizeOf(CHOOSEFONTW),
    owner: HWND = null,
    dc: HDC = null,
    log_font: *LOGFONTW,
    point_size: i32 = 0,
    flags: u32 = 0,
    colors: u32 = 0,
    cust_data: isize = 0,
    hook: ?*anyopaque = null,
    template: ?[*:0]const u16 = null,
    instance: HANDLE = null,
    style: ?[*:0]u16 = null,
    font_type: u16 = 0,
    pad: u16 = 0,
    size_min: i32 = 0,
    size_max: i32 = 0,
};
pub const OPENFILENAMEW = extern struct {
    lStructSize: u32 = @sizeOf(OPENFILENAMEW),
    hwndOwner: HWND = null,
    hInstance: HANDLE = null,
    lpstrFilter: ?[*:0]const u16 = null,
    lpstrCustomFilter: ?[*]u16 = null,
    nMaxCustFilter: u32 = 0,
    nFilterIndex: u32 = 1,
    lpstrFile: [*]u16,
    nMaxFile: u32,
    lpstrFileTitle: ?[*]u16 = null,
    nMaxFileTitle: u32 = 0,
    lpstrInitialDir: ?[*:0]const u16 = null,
    lpstrTitle: ?[*:0]const u16 = null,
    Flags: u32 = 0,
    nFileOffset: u16 = 0,
    nFileExtension: u16 = 0,
    lpstrDefExt: ?[*:0]const u16 = null,
    lCustData: isize = 0,
    lpfnHook: ?*anyopaque = null,
    lpTemplateName: ?[*:0]const u16 = null,
    pvReserved: ?*anyopaque = null,
    dwReserved: u32 = 0,
    FlagsEx: u32 = 0,
};
pub const SYSTEMTIME = extern struct { year: u16, month: u16, dow: u16, day: u16, hour: u16, minute: u16, second: u16, ms: u16 };
pub const BITMAPINFOHEADER = extern struct { size: u32 = 40, width: i32 = 0, height: i32 = 0, planes: u16 = 1, bits: u16 = 32, compression: u32 = 0, image: u32 = 0, xppm: i32 = 0, yppm: i32 = 0, used: u32 = 0, important: u32 = 0 };

pub extern "user32" fn RegisterClassExW(*const WNDCLASSEXW) callconv(.winapi) u16;
pub extern "user32" fn CreateWindowExW(u32, [*:0]const u16, [*:0]const u16, u32, i32, i32, i32, i32, HWND, HANDLE, HANDLE, ?*anyopaque) callconv(.winapi) HWND;
pub extern "user32" fn DefWindowProcW(HWND, u32, WPARAM, LPARAM) callconv(.winapi) LRESULT;
pub extern "user32" fn ShowWindow(HWND, i32) callconv(.winapi) i32;
pub extern "user32" fn UpdateWindow(HWND) callconv(.winapi) i32;
pub extern "user32" fn GetMessageW(*MSG, HWND, u32, u32) callconv(.winapi) i32;
pub extern "user32" fn TranslateMessage(*const MSG) callconv(.winapi) i32;
pub extern "user32" fn DispatchMessageW(*const MSG) callconv(.winapi) LRESULT;
pub extern "user32" fn IsDialogMessageW(HWND, *MSG) callconv(.winapi) i32;
pub extern "user32" fn PostQuitMessage(i32) callconv(.winapi) void;
pub extern "user32" fn LoadCursorW(HANDLE, usize) callconv(.winapi) HANDLE;
pub extern "user32" fn BeginPaint(HWND, *PAINTSTRUCT) callconv(.winapi) HDC;
pub extern "user32" fn EndPaint(HWND, *const PAINTSTRUCT) callconv(.winapi) i32;
pub extern "user32" fn GetClientRect(HWND, *RECT) callconv(.winapi) i32;
pub extern "user32" fn InvalidateRect(HWND, ?*const RECT, i32) callconv(.winapi) i32;
pub extern "user32" fn FillRect(HDC, *const RECT, HGDI) callconv(.winapi) i32;
pub extern "user32" fn DrawTextW(HDC, [*]const u16, i32, *RECT, u32) callconv(.winapi) i32;
pub extern "user32" fn CreateMenu() callconv(.winapi) HANDLE;
pub extern "user32" fn CreatePopupMenu() callconv(.winapi) HANDLE;
pub extern "user32" fn AppendMenuW(HANDLE, u32, usize, ?[*:0]const u16) callconv(.winapi) i32;
pub extern "user32" fn SetMenu(HWND, HANDLE) callconv(.winapi) i32;
pub extern "user32" fn CheckMenuRadioItem(HANDLE, u32, u32, u32, u32) callconv(.winapi) i32;
pub extern "user32" fn GetWindowTextW(HWND, [*]u16, i32) callconv(.winapi) i32;
pub extern "user32" fn GetWindowTextLengthW(HWND) callconv(.winapi) i32;
pub extern "user32" fn SetWindowTextW(HWND, [*:0]const u16) callconv(.winapi) i32;
pub extern "user32" fn DestroyWindow(HWND) callconv(.winapi) i32;
pub extern "user32" fn SetFocus(HWND) callconv(.winapi) HWND;
pub extern "user32" fn SendMessageW(HWND, u32, WPARAM, LPARAM) callconv(.winapi) LRESULT;
pub extern "user32" fn TrackPopupMenu(HANDLE, u32, i32, i32, i32, HWND, ?*const RECT) callconv(.winapi) i32;
pub extern "user32" fn ClientToScreen(HWND, *POINT) callconv(.winapi) i32;
pub extern "user32" fn SetScrollInfo(HWND, i32, *const SCROLLINFO, i32) callconv(.winapi) i32;
pub extern "user32" fn SystemParametersInfoW(u32, u32, ?*anyopaque, u32) callconv(.winapi) i32;
pub extern "user32" fn GetDlgItem(HWND, i32) callconv(.winapi) HWND;
pub extern "user32" fn GetKeyState(i32) callconv(.winapi) i16;
pub extern "user32" fn GetDC(HWND) callconv(.winapi) HDC;
pub extern "user32" fn ReleaseDC(HWND, HDC) callconv(.winapi) i32;

pub extern "gdi32" fn CreateFontW(i32, i32, i32, i32, i32, u32, u32, u32, u32, u32, u32, u32, u32, [*:0]const u16) callconv(.winapi) HGDI;
pub extern "gdi32" fn SelectObject(HDC, HGDI) callconv(.winapi) HGDI;
pub extern "gdi32" fn DeleteObject(HGDI) callconv(.winapi) i32;
pub extern "gdi32" fn SetBkMode(HDC, i32) callconv(.winapi) i32;
pub extern "gdi32" fn SetTextColor(HDC, u32) callconv(.winapi) u32;
pub extern "gdi32" fn TextOutW(HDC, i32, i32, [*]const u16, i32) callconv(.winapi) i32;
pub extern "gdi32" fn CreateSolidBrush(u32) callconv(.winapi) HGDI;
pub extern "gdi32" fn CreatePen(i32, i32, u32) callconv(.winapi) HGDI;
pub extern "gdi32" fn Rectangle(HDC, i32, i32, i32, i32) callconv(.winapi) i32;
pub extern "gdi32" fn Ellipse(HDC, i32, i32, i32, i32) callconv(.winapi) i32;
pub extern "gdi32" fn Pie(HDC, i32, i32, i32, i32, i32, i32, i32, i32) callconv(.winapi) i32;
pub extern "gdi32" fn CreateCompatibleDC(HDC) callconv(.winapi) HDC;
pub extern "gdi32" fn CreateCompatibleBitmap(HDC, i32, i32) callconv(.winapi) HGDI;
pub extern "gdi32" fn BitBlt(HDC, i32, i32, i32, i32, HDC, i32, i32, u32) callconv(.winapi) i32;
pub extern "gdi32" fn DeleteDC(HDC) callconv(.winapi) i32;
pub extern "gdi32" fn AddFontMemResourceEx(*const anyopaque, u32, ?*anyopaque, *u32) callconv(.winapi) HANDLE;
pub extern "gdi32" fn GetDIBits(HDC, HGDI, u32, u32, ?*anyopaque, *BITMAPINFOHEADER, u32) callconv(.winapi) i32;
pub extern "user32" fn MessageBoxW(HWND, [*:0]const u16, [*:0]const u16, u32) callconv(.winapi) i32;
pub extern "user32" fn SetTimer(HWND, usize, u32, ?*anyopaque) callconv(.winapi) usize;
pub extern "user32" fn KillTimer(HWND, usize) callconv(.winapi) i32;
pub extern "user32" fn MoveWindow(HWND, i32, i32, i32, i32, i32) callconv(.winapi) i32;
pub extern "user32" fn ShowWindowAsync(HWND, i32) callconv(.winapi) i32;
pub extern "user32" fn CheckMenuItem(HANDLE, u32, u32) callconv(.winapi) u32;
pub extern "comdlg32" fn GetOpenFileNameW(*OPENFILENAMEW) callconv(.winapi) i32;
pub extern "comdlg32" fn GetSaveFileNameW(*OPENFILENAMEW) callconv(.winapi) i32;
pub extern "kernel32" fn GetSystemTime(*SYSTEMTIME) callconv(.winapi) void;
pub extern "kernel32" fn SystemTimeToTzSpecificLocalTime(?*anyopaque, *const SYSTEMTIME, *SYSTEMTIME) callconv(.winapi) i32;
pub extern "gdi32" fn StretchDIBits(HDC, i32, i32, i32, i32, i32, i32, i32, i32, *const anyopaque, *const BITMAPINFOHEADER, u32, u32) callconv(.winapi) i32;
pub extern "gdi32" fn SetStretchBltMode(HDC, i32) callconv(.winapi) i32;
pub extern "user32" fn OpenClipboard(HWND) callconv(.winapi) i32;
pub extern "user32" fn EmptyClipboard() callconv(.winapi) i32;
pub extern "user32" fn SetClipboardData(u32, HANDLE) callconv(.winapi) HANDLE;
pub extern "user32" fn CloseClipboard() callconv(.winapi) i32;
pub extern "kernel32" fn GlobalAlloc(u32, usize) callconv(.winapi) HANDLE;
pub extern "kernel32" fn GlobalLock(HANDLE) callconv(.winapi) ?*anyopaque;
pub extern "kernel32" fn GlobalUnlock(HANDLE) callconv(.winapi) i32;
pub extern "comdlg32" fn ChooseFontW(*CHOOSEFONTW) callconv(.winapi) i32;
pub extern "gdi32" fn GetGlyphIndicesW(HDC, [*]const u16, i32, [*]u16, u32) callconv(.winapi) u32;
pub extern "gdi32" fn ExtTextOutW(HDC, i32, i32, u32, ?*const RECT, [*]const u16, u32, ?[*]const i32) callconv(.winapi) i32;
pub extern "gdi32" fn IntersectClipRect(HDC, i32, i32, i32, i32) callconv(.winapi) i32;
pub extern "gdi32" fn SelectClipRgn(HDC, HGDI) callconv(.winapi) i32;
pub extern "gdi32" fn GetStockObject(i32) callconv(.winapi) HGDI;

pub extern "kernel32" fn GetModuleHandleW(?[*:0]const u16) callconv(.winapi) HANDLE;
pub extern "kernel32" fn GetLocalTime(*SYSTEMTIME) callconv(.winapi) void;
pub extern "kernel32" fn GetEnvironmentVariableW([*:0]const u16, ?[*]u16, u32) callconv(.winapi) u32;
pub extern "kernel32" fn CreateFileW([*:0]const u16, u32, u32, ?*anyopaque, u32, u32, HANDLE) callconv(.winapi) HANDLE;
pub extern "kernel32" fn WriteFile(HANDLE, [*]const u8, u32, *u32, ?*anyopaque) callconv(.winapi) i32;
pub extern "kernel32" fn CloseHandle(HANDLE) callconv(.winapi) i32;
pub extern "kernel32" fn ExitProcess(u32) callconv(.winapi) noreturn;

// Threads and locks, files, drag and drop, and the screen's scale.
pub const SRWLOCK = extern struct { ptr: ?*anyopaque = null };
pub const ThreadProc = *const fn (?*anyopaque) callconv(.winapi) u32;
pub extern "kernel32" fn CreateThread(?*anyopaque, usize, ThreadProc, ?*anyopaque, u32, ?*u32) callconv(.winapi) HANDLE;
pub extern "kernel32" fn CreateEventW(?*anyopaque, i32, i32, ?[*:0]const u16) callconv(.winapi) HANDLE;
pub extern "kernel32" fn SetEvent(HANDLE) callconv(.winapi) i32;
pub extern "kernel32" fn WaitForSingleObject(HANDLE, u32) callconv(.winapi) u32;
pub extern "kernel32" fn AcquireSRWLockExclusive(*SRWLOCK) callconv(.winapi) void;
pub extern "kernel32" fn ReleaseSRWLockExclusive(*SRWLOCK) callconv(.winapi) void;
pub extern "kernel32" fn GetFileSizeEx(HANDLE, *i64) callconv(.winapi) i32;
pub extern "kernel32" fn ReadFile(HANDLE, [*]u8, u32, *u32, ?*anyopaque) callconv(.winapi) i32;
pub extern "kernel32" fn GetWindowsDirectoryW([*]u16, u32) callconv(.winapi) u32;
pub extern "kernel32" fn GetCommandLineW() callconv(.winapi) [*:0]const u16;
pub extern "shell32" fn CommandLineToArgvW([*:0]const u16, *i32) callconv(.winapi) ?[*][*:0]const u16;
pub extern "shell32" fn DragAcceptFiles(HWND, i32) callconv(.winapi) void;
pub extern "shell32" fn DragQueryFileW(HANDLE, u32, ?[*]u16, u32) callconv(.winapi) u32;
pub extern "shell32" fn DragFinish(HANDLE) callconv(.winapi) void;
pub extern "user32" fn PostMessageW(HWND, u32, WPARAM, LPARAM) callconv(.winapi) i32;
pub extern "user32" fn GetScrollInfo(HWND, i32, *SCROLLINFO) callconv(.winapi) i32;
pub extern "user32" fn SetProcessDpiAwarenessContext(isize) callconv(.winapi) i32;
pub extern "user32" fn GetDpiForWindow(HWND) callconv(.winapi) u32;
pub extern "user32" fn SetWindowPos(HWND, HWND, i32, i32, i32, i32, u32) callconv(.winapi) i32;

pub const WM_DESTROY = 0x0002;
pub const WM_SIZE = 0x0005;
pub const WM_PAINT = 0x000F;
pub const WM_CLOSE = 0x0010;
pub const WM_ERASEBKGND = 0x0014;
pub const WM_KEYDOWN = 0x0100;
pub const WM_COMMAND = 0x0111;
pub const WM_LBUTTONDOWN = 0x0201;
pub const WM_MOUSEWHEEL = 0x020A;
pub const WM_VSCROLL = 0x0115;
pub const WM_TIMER = 0x0113;
pub const WS_CLIPCHILDREN = 0x02000000;
pub const ES_MULTILINE = 0x4;
pub const ES_AUTOVSCROLL = 0x40;
pub const ES_WANTRETURN = 0x1000;
pub const CBS_DROPDOWNLIST = 0x3;
pub const BS_AUTOCHECKBOX = 0x3;
pub const WM_HSCROLL = 0x0114;
pub const WS_VSCROLL = 0x00200000;
pub const WS_HSCROLL = 0x00100000;
pub const WM_SETFONT = 0x0030;
pub const WS_OVERLAPPEDWINDOW = 0x00CF0000;
pub const WS_CAPTION_SYSMENU = 0x00C00000 | 0x00080000;
pub const WS_CHILD = 0x40000000;
pub const WS_VISIBLE = 0x10000000;
pub const WS_TABSTOP = 0x00010000;
pub const WS_BORDER = 0x00800000;
pub const BS_DEFPUSHBUTTON = 0x1;
pub const MF_STRING = 0x0;
pub const MF_POPUP = 0x10;
pub const MF_SEPARATOR = 0x800;
pub const CW_USEDEFAULT: i32 = @bitCast(@as(u32, 0x80000000));

// ---- strings -----------------------------------------------------------------------------------

pub fn lit(comptime s: []const u8) [*:0]const u16 {
    @setEvalBranchQuota(100000);
    return std.unicode.utf8ToUtf16LeStringLiteral(s);
}

/// Never past the end of `buf`, whatever the length of `text`.
pub fn wide(buf: []u16, text: []const u8) []const u16 {
    return wtext.toWide(buf, text);
}

/// The whole of a text box, however long, in `a`'s memory. What is read here is
/// saved again: it must not be cut to the size of a buffer.
pub fn windowText(a: std.mem.Allocator, hwnd: HWND) []const u8 {
    const length: usize = @intCast(@max(GetWindowTextLengthW(hwnd), 0));
    const w = a.alloc(u16, length + 1) catch return "";
    const n: usize = @intCast(@max(GetWindowTextW(hwnd, w.ptr, @intCast(w.len)), 0));
    // At most three bytes for each unit.
    const out = a.alloc(u8, n * 3) catch return "";
    return wtext.fromWide(out, w[0..n]);
}

/// Puts the whole of `text` in a text box. False when there is no memory for it.
pub fn setWindowText(hwnd: HWND, text: []const u8) bool {
    const w = gpa.alloc(u16, text.len + 1) catch return false;
    defer gpa.free(w);
    _ = wtext.toWide(w, text);
    return SetWindowTextW(hwnd, @ptrCast(w.ptr)) != 0;
}

// ---- fonts and text ----------------------------------------------------------------------------

/// A font by family name, `size` in pixels, drawn with ClearType quality.
pub fn namedFont(family: [*:0]const u16, size: i32, weight: i32) HGDI {
    return CreateFontW(-size, 0, 0, 0, weight, 0, 0, 0, 1, 0, 0, 4, 0, family);
}

pub fn uiFont(size: i32, weight: i32) HGDI {
    return namedFont(lit("Segoe UI"), size, weight);
}

pub fn drawText(hdc: HDC, x: i32, y: i32, s: []const u8, color: u32) void {
    var buf: [256]u16 = undefined;
    const w = wide(&buf, s);
    _ = SetTextColor(hdc, color);
    _ = TextOutW(hdc, x, y, w.ptr, @intCast(w.len));
}

pub fn textWidth(hdc: HDC, s: []const u8) i32 {
    var buf: [256]u16 = undefined;
    const w = wide(&buf, s);
    var r: RECT = .{};
    _ = DrawTextW(hdc, w.ptr, @intCast(w.len), &r, 0x400 | 0x20 | 0x100); // DT_CALCRECT | DT_SINGLELINE | DT_NOPREFIX
    return r.right;
}

/// Wrapped text in `r`; returns the height it takes.
pub fn paragraph(hdc: HDC, r: *RECT, s: []const u8, color: u32) i32 {
    var buf: [1024]u16 = undefined;
    const w = wide(&buf, s);
    _ = SetTextColor(hdc, color);
    var calc = r.*;
    _ = DrawTextW(hdc, w.ptr, @intCast(w.len), &calc, 0x400 | 0x10 | 0x100); // DT_CALCRECT | DT_WORDBREAK | DT_NOPREFIX
    _ = DrawTextW(hdc, w.ptr, @intCast(w.len), r, 0x10 | 0x100);
    return calc.bottom - calc.top;
}

// ---- the clipboard, file dialogs and the environment --------------------------------------------

pub fn setClipboard(owner: HWND, text16: []const u16) void {
    if (OpenClipboard(owner) == 0) return;
    defer _ = CloseClipboard();
    _ = EmptyClipboard();
    const mem = GlobalAlloc(0x2, (text16.len + 1) * 2) orelse return; // GMEM_MOVEABLE
    const ptr: [*]u16 = @ptrCast(@alignCast(GlobalLock(mem) orelse return));
    @memcpy(ptr[0..text16.len], text16);
    ptr[text16.len] = 0;
    _ = GlobalUnlock(mem);
    _ = SetClipboardData(13, mem); // CF_UNICODETEXT
}

/// The Open or Save dialog. The chosen path in UTF-8, in `a`'s memory; null if cancelled.
pub fn pickPath(owner: HWND, a: std.mem.Allocator, save: bool, out: *[520]u16, filter: [*:0]const u16, ext: [*:0]const u16) ?[]const u8 {
    var ofn: OPENFILENAMEW = .{
        .hwndOwner = owner,
        .lpstrFilter = filter,
        .lpstrFile = out,
        .nMaxFile = 520,
        .lpstrDefExt = ext,
        .Flags = if (save) 0x2 | 0x800 | 0x8 else 0x1000 | 0x800 | 0x8,
    };
    const ok = if (save) GetSaveFileNameW(&ofn) else GetOpenFileNameW(&ofn);
    if (ok == 0) return null;
    var n: usize = 0;
    while (out[n] != 0) n += 1;
    var u8b: [1600]u8 = undefined;
    return a.dupe(u8, wtext.fromWide(&u8b, out[0..n])) catch null;
}

pub fn envNumber(name: [*:0]const u16) ?usize {
    var buf: [16]u16 = undefined;
    const n = GetEnvironmentVariableW(name, &buf, 16);
    if (n == 0 or n >= 16) return null;
    var text: [48]u8 = undefined;
    return std.fmt.parseInt(usize, wtext.fromWide(&text, buf[0..n]), 10) catch null;
}

// ---- test screenshots ---------------------------------------------------------------------------

/// Writes the bitmap to `path` as a .bmp and ends the program (the apps' screenshot test hook).
pub fn saveShot(path: [*:0]const u16, mem: HDC, bmp: HGDI, w: i32, h: i32) void {
    var info: BITMAPINFOHEADER = .{ .width = w, .height = -h };
    const bytes: usize = @intCast(w * h * 4);
    const pixels = std.heap.page_allocator.alloc(u8, bytes) catch return;
    defer std.heap.page_allocator.free(pixels);
    _ = GetDIBits(mem, bmp, 0, @intCast(h), pixels.ptr, &info, 0);
    const f = CreateFileW(path, 0x40000000, 0, null, 2, 0, null);
    var header: [54]u8 = @splat(0);
    header[0] = 'B';
    header[1] = 'M';
    std.mem.writeInt(u32, header[2..6], @intCast(54 + bytes), .little);
    std.mem.writeInt(u32, header[10..14], 54, .little);
    @memcpy(header[14..54], std.mem.asBytes(&info)[0..40]);
    var written: u32 = 0;
    _ = WriteFile(f, &header, 54, &written, null);
    _ = WriteFile(f, pixels.ptr, @intCast(bytes), &written, null);
    _ = CloseHandle(f);
    ExitProcess(0);
}

// ---- the mouse, text selection and saving (the PDF viewer) --------------------------------------

pub extern "user32" fn SetCapture(HWND) callconv(.winapi) HWND;
pub extern "user32" fn ReleaseCapture() callconv(.winapi) i32;
pub extern "user32" fn GetCursorPos(*POINT) callconv(.winapi) i32;
pub extern "user32" fn ScreenToClient(HWND, *POINT) callconv(.winapi) i32;
pub extern "user32" fn SetCursor(HANDLE) callconv(.winapi) HANDLE;
pub extern "user32" fn DestroyMenu(HANDLE) callconv(.winapi) i32;
pub extern "user32" fn GetDoubleClickTime() callconv(.winapi) u32;
pub extern "user32" fn GetMessageTime() callconv(.winapi) i32;
pub extern "gdi32" fn PatBlt(HDC, i32, i32, i32, i32, u32) callconv(.winapi) i32;
pub extern "kernel32" fn FlushFileBuffers(HANDLE) callconv(.winapi) i32;
pub extern "kernel32" fn ReplaceFileW([*:0]const u16, [*:0]const u16, ?[*:0]const u16, u32, ?*anyopaque, ?*anyopaque) callconv(.winapi) i32;
pub extern "kernel32" fn MoveFileExW([*:0]const u16, [*:0]const u16, u32) callconv(.winapi) i32;
pub extern "kernel32" fn DeleteFileW([*:0]const u16) callconv(.winapi) i32;
pub extern "kernel32" fn GetCurrentProcessId() callconv(.winapi) u32;
pub extern "kernel32" fn GetSystemTimeAsFileTime(*u64) callconv(.winapi) void;
pub extern "kernel32" fn GetTickCount64() callconv(.winapi) u64;

// ---- common controls, the shell, and a dialog for a password -----------------------------------

pub extern "user32" fn EnableWindow(HWND, i32) callconv(.winapi) i32;
pub extern "user32" fn GetWindowRect(HWND, *RECT) callconv(.winapi) i32;
pub extern "shell32" fn ShellExecuteW(HWND, ?[*:0]const u16, [*:0]const u16, ?[*:0]const u16, ?[*:0]const u16, i32) callconv(.winapi) HANDLE;
pub extern "comctl32" fn InitCommonControlsEx(*const extern struct { size: u32 = 8, classes: u32 }) callconv(.winapi) i32;

pub const NMHDR = extern struct { hwnd: HWND, id: usize, code: i32 };
pub const TVITEMW = extern struct { mask: u32 = 0, item: HANDLE = null, state: u32 = 0, state_mask: u32 = 0, text: ?[*]const u16 = null, text_max: i32 = 0, image: i32 = 0, selected_image: i32 = 0, children: i32 = 0, param: LPARAM = 0 };
/// The item is the larger TVITEMEXW to Windows: `rest` keeps its other fields zero.
pub const TVINSERTSTRUCTW = extern struct { parent: HANDLE, after: HANDLE, item: TVITEMW, rest: [6]u64 = @splat(0) };
pub const NMTREEVIEWW = extern struct { hdr: NMHDR, action: u32, old: TVITEMW, new: TVITEMW, drag: POINT };
pub const TVHITTESTINFO = extern struct { at: POINT, flags: u32 = 0, item: HANDLE = null };

var asked: enum { waiting, ok, cancel } = .waiting;

fn passwordProc(hwnd: HWND, msg: u32, wp: WPARAM, lp: LPARAM) callconv(.winapi) LRESULT {
    switch (msg) {
        WM_COMMAND => switch (wp & 0xFFFF) {
            1 => asked = .ok, // IDOK, also Enter
            2 => asked = .cancel, // IDCANCEL, also Escape
            else => {},
        },
        0x0010 => asked = .cancel, // WM_CLOSE
        else => return DefWindowProcW(hwnd, msg, wp, lp),
    }
    return 0;
}

/// Asks for a password over `owner`: its UTF-8 bytes in `out`, or null when the
/// user gives up. The caller wipes `out`; the copies made here are wiped here.
pub fn askPassword(owner: HWND, dpi: f64, title: [*:0]const u16, prompt: [*:0]const u16, out: []u8) ?[]u8 {
    const inst = GetModuleHandleW(null);
    const class = lit("DkdePassword");
    // Registering a second time fails, harmlessly.
    _ = RegisterClassExW(&.{ .lpfnWndProc = &passwordProc, .hInstance = inst, .hCursor = LoadCursorW(null, 32512), .hbrBackground = @ptrFromInt(16), .lpszClassName = class }); // COLOR_BTNFACE + 1
    const px = struct {
        fn f(v: f64, scale: f64) i32 {
            return @intFromFloat(v * scale);
        }
    }.f;
    const d = dpi / 96;
    var over: RECT = .{};
    _ = GetWindowRect(owner, &over);
    const w = px(380, d);
    const h = px(160, d);
    // A popup with a caption and a close box, in the dialog frame.
    const box = CreateWindowExW(0x1, class, title, 0x80000000 | 0x00C00000 | 0x00080000, over.left + @divTrunc(over.right - over.left - w, 2), over.top + @divTrunc(over.bottom - over.top - h, 3), w, h, owner, null, inst, null);
    if (box == null) return null;
    const font = uiFont(px(15, d), 400);
    defer _ = DeleteObject(font);
    const child = struct {
        fn make(parent: HWND, f: HANDLE, kind: [*:0]const u16, text: [*:0]const u16, style: u32, id: usize, x: i32, y: i32, cw: i32, ch: i32) HWND {
            const c = CreateWindowExW(0, kind, text, WS_CHILD | WS_VISIBLE | style, x, y, cw, ch, parent, @ptrFromInt(id), GetModuleHandleW(null), null);
            _ = SendMessageW(c, 0x30, @intFromPtr(f), 1); // WM_SETFONT
            return c;
        }
    }.make;
    _ = child(box, font, lit("STATIC"), prompt, 0, 100, px(16, d), px(12, d), px(340, d), px(22, d));
    // A border, Tab stop, hidden characters, scrolling.
    const edit = child(box, font, lit("EDIT"), lit(""), 0x00800000 | WS_TABSTOP | 0x20 | 0x80, 101, px(16, d), px(40, d), px(332, d), px(26, d));
    _ = SendMessageW(edit, 0x00C5, 127, 0); // EM_LIMITTEXT
    _ = child(box, font, lit("BUTTON"), lit("OK"), WS_TABSTOP | 0x1, 1, px(160, d), px(80, d), px(90, d), px(28, d));
    _ = child(box, font, lit("BUTTON"), lit("Cancel"), WS_TABSTOP, 2, px(258, d), px(80, d), px(90, d), px(28, d));
    asked = .waiting;
    _ = EnableWindow(owner, 0);
    _ = ShowWindow(box, 5);
    _ = SetFocus(edit);
    var msg: MSG = .{};
    while (asked == .waiting) {
        if (GetMessageW(&msg, null, 0, 0) <= 0) {
            PostQuitMessage(0); // for the loop outside
            asked = .cancel;
            break;
        }
        if (IsDialogMessageW(box, &msg) != 0) continue;
        _ = TranslateMessage(&msg);
        _ = DispatchMessageW(&msg);
    }
    var wide16: [128]u16 = @splat(0);
    const n: usize = @intCast(@max(0, GetWindowTextW(edit, &wide16, wide16.len)));
    _ = SetWindowTextW(edit, lit(""));
    // The owner is enabled before the box goes, so that it gets the focus back.
    _ = EnableWindow(owner, 1);
    _ = DestroyWindow(box);
    defer std.crypto.secureZero(u16, &wide16);
    if (asked != .ok) return null;
    var bytes: [384]u8 = undefined;
    defer std.crypto.secureZero(u8, &bytes);
    const text = wtext.fromWide(&bytes, wide16[0..n]);
    const len = @min(text.len, out.len);
    @memcpy(out[0..len], text[0..len]);
    return out[0..len];
}
