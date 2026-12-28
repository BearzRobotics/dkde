% DKDE-SNIP(1) Version 0.3.9-rc31 | DKDE Manual
% dkde
% 2026

# NAME
dkde-snip - screenshot tool: capture the screen or an area, draw on it, copy or save it (screen capture, snipping tool, scrolling screenshot)

# SYNOPSIS
dkde-snip [-h | --help] [-V | --version]

dkde-snip [--gui | gui] [--area X,Y,W,H] [--delay SECONDS]

dkde-snip --full [--delay SECONDS]

dkde-snip --region [--delay SECONDS]

dkde-snip --window [--delay SECONDS]

dkde-snip --scroll-region X,Y,W,H [--delay SECONDS]

# DESCRIPTION
dkde-snip takes screenshots of the screen, lets you choose an area, mark it up and either copy it to the clipboard or save it as a PNG file. It is what the **Print** key runs.

On Wayland it captures through the **wlr-screencopy** protocol (labwc, sway, dkde-compositor and other wlroots-based compositors; GNOME and KDE do not offer it, and the program then says **This compositor does not support screen capture (wlr-screencopy).**). On X11 (dkde-wm and other X11 desktops) it reads the screen through the X server. Only the first output (monitor) is captured and shown. Capturing a single window is not offered: the protocols used give no window geometry, and the option **--window** is the name of the small control window (see below), not a window capture.

```text
   Print key ----> dkde-snip              Shift+Print ----> dkde-snip --full
        |                                           |
        v                                           v
  capture whole output (after --delay + 0.3 s)   capture whole output
        |                                           |
        v                                           v
  frozen full-screen EDITOR                     save PNG + copy + show window
  drag area -> tools -> Enter | Ctrl+S | Esc
        |
        +--> copy      : clipboard + notification
        +--> save      : PNG in <Pictures>/Screenshots + clipboard + notice
        +--> scroll    : scroll the page under the area, stitch one tall picture
```

# MODES
The modes are chosen by one option; if several are given the **last** one wins.

**Editor** (default; **--gui**, or the bare word **gui**)
: The screen is captured and shown full screen and frozen. Drag a rectangle to choose the area. The result is announced by a desktop notification; no window remains. This is the mode started by **Print**.

**--full**
: Captures the whole output immediately (after the delay), saves it, puts it on the clipboard, and shows the result in the small window with the message **Saved to PATH and copied to the clipboard.** (started by **Shift+Print**).

**--region**
: Shows the frozen screen and lets you drag a rectangle with no tools; on release the area is cropped, saved and copied, and the small window shows it. **Esc** cancels (**Capture cancelled.**). A click without a drag keeps waiting.

**--window**
: Opens the small control window instead of capturing at once. It has **Full screen**, **Region** and **Scrolling** buttons, a **Delay (s)** box (0 to 60), the **File** menu (**Full Screen** with **Print**, **Region** with **Shift+Print**, **Scrolling Region**, **Close** with **Ctrl+W**) and a preview. The window hides itself while capturing so that it is not in the picture. The name is historical: it does not capture a window.

**--scroll-region X,Y,W,H**
: Scrolling capture of that rectangle, without asking for it on screen (see **SCROLLING CAPTURE**). Invalid coordinates are ignored, and the mode stays what it was.

# OPTIONS
-h, --help
: Print help to standard output and exit with status 0.

-V, --version
: Print the program name and version to standard output and exit with status 0.

--gui, gui
: Start the editor (this is also the default).

--full
: Capture the whole screen at once.

--region
: Pick a region on a frozen picture of the screen.

--window
: Open the small control window with the capture buttons.

--area X,Y,W,H
: Start the editor with this area already chosen. X and Y are the area's left and top, W and H its width and height, as decimal integers in **pixels of the captured picture** (not scaled points). W and H must be greater than zero. A value that does not parse is **ignored without a message**. It is used only by the editor; the other modes ignore it. The area can still be resized and moved.

--delay SECONDS
: Wait this many seconds before the capture, so that you can open a menu or tooltip. A non-negative decimal integer; the program accepts up to 60 (a larger number is used as 60), the same as the control window's box. Invalid values mean 0 (and override the **delay** key of snip.toml(5)). Default: 0, or the **delay** key of snip.toml when it is set. The program always waits at least 0.3 seconds so that the compositor has removed its own window.

--scroll-region X,Y,W,H
: Scrolling capture of this rectangle, in pixels of the captured picture; W and H greater than zero.

Every option that takes a value takes it from the next argument. The form **--delay=5** is refused with "unknown option '--delay=5'" and exit status 2: write **--delay 5**. The same holds for **--area** and **--scroll-region**.

# THE EDITOR
Drag on the frozen screen to choose an area (smaller than 6 pixels does not count; a click clears it). Drag the area's edge or corner handles to resize it and, with the pointer tool, drag inside it to move it. The toolbar floats beside the area. Choosing the whole screen: **Ctrl+A**.

**Tools** (buttons at the left of the bar; the name of a button is shown inside the editor when the pointer is over it)

| Tool | Effect |
|---|---|
| Select and move the area | Resize and move the chosen area; start a new area by dragging outside it |
| Pen | Freehand line |
| Line | Straight line |
| Arrow | Line with an arrow head |
| Rectangle | Outline of a rectangle |
| Ellipse | Outline of an ellipse |
| Highlighter | Translucent (40 percent) wide stroke, five times the thickness |
| Pixelate | Replaces the dragged rectangle of the frozen screen with blocks of its average colour; blocks are at least 16 pixels, so text under it cannot be read back |
| Text | Click, type one line, **Enter** or a click elsewhere keeps it, **Esc** drops it |
| Numbered marker | Click to drop a numbered circle: 1, 2, 3... Undoing one frees its number |

Drawing is confined to the chosen area. Nine colours are offered (red, orange, yellow, green, cyan, blue, purple, white, black); click one to choose it. The **thickness** (1 to 40, default 3) changes with the mouse wheel over the picture or the colour strip, and with **]** (thicker) and **[** (thinner).

**The bar can be moved.** At its left edge is a dotted grip (a column of dots); drag it to put the bar anywhere on the screen. It is kept whole inside the screen so it can always be grabbed again, and it stays where you put it while the area changes, in its one-row shape. Without moving it, the bar sits below the area, above it, or inside (compact, stacked) when there is no room. **Button names** appear in the editor itself, centred below the bar (above if there is no room), because ordinary tooltips can land off the screen over a full-screen window.

**Actions** (buttons at the right of the bar and keys)

| Action | Key | Effect |
|---|---|---|
| Undo | Ctrl+Z | Remove the last drawn item (unlimited) |
| Redo | Ctrl+Shift+Z, Ctrl+Y | Bring it back; drawing something new drops what could be redone |
| Scrolling capture (the arrow button) | | Capture the area as a scrolling page (see below) |
| Save | Ctrl+S | Write a PNG into the Screenshots folder, copy to the clipboard, notify |
| Copy | Enter, Ctrl+C | Copy the picture to the clipboard only, notify |
| Cancel | Esc | Close without any result (the first Esc closes a text being typed) |

The arrow keys move the area by one pixel; with **Shift** they grow or shrink it from the bottom right. Save, Copy and the scroll button need a chosen area. The saved picture is the chosen area with the drawing on it, at the screen's own pixel resolution.

# SCROLLING CAPTURE
Use it for a long web page or document that does not fit the screen. dkde-snip captures the area, then turns the mouse wheel over it one notch at a time (through the **wlr-virtual-pointer** protocol on Wayland, the XTEST extension on X11), captures again after the page settles (about 0.45 s), finds how far the content moved by comparing the middle band of the pictures (at least 97 percent of the rows must agree), and appends only the new rows. A fixed header or footer inside the area does not stop it. It ends when the page stops moving (after a few repeated tries), when the match is lost, after 150 pictures, or at 16000 rows (the limit of the texture the picture is saved from). The result is saved and copied as in the editor. Without **wlr-virtual-pointer** the message is **This compositor does not allow scrolling windows for you (wlr-virtual-pointer is missing).**

The pointer is moved over the middle of the area and must not be touched, and the window under it must scroll with the wheel. Programs that animate heavily may fail to match; the message **Nothing could be captured from that region.** means the area was outside the screen.

# OUTPUT
Saved pictures are PNG files, written into the folder named by the **save-folder** key of snip.toml(5) when it is set, otherwise into the **Screenshots** folder of the user's Pictures directory (**XDG_PICTURES_DIR** as set in **~/.config/user-dirs.dirs**, for example **~/Pictures/Screenshots**; the home directory is used if no Pictures directory is set), created if missing. The file name is **Screenshot-YYYY-MM-DD-HH-MM-SS.png** in local time. If the name exists, **Screenshot-... (2).png**, **(3).png**, and so on are used (up to 999), so two shots in one second are both kept. If the file cannot be written a notification (or the status line in the control window) says **The file could not be written. The picture is on the clipboard.** and the clipboard still holds it.

The program writes nothing to standard output or standard error except log lines (see **ENVIRONMENT**) and the unknown-option message.

After **Copy** or **Save** the program stays alive without a window until something else is copied or half an hour has passed, because on Wayland a clipboard picture exists only while its owner runs. Do not kill it if you still want to paste.

# EXIT STATUS
| Status | Meaning |
|---|---|
| 0 | Normal end, including a cancelled capture and a capture that failed (the reason is shown in the control window or a notification) |
| 2 | Unknown option (message on standard error) |

Other nonzero values come from the toolkit when the application cannot start (for example no display).

# ENVIRONMENT
WAYLAND_DISPLAY, DISPLAY, XDG_RUNTIME_DIR
: Select the display connection as for any GTK program.

XDG_CONFIG_HOME, HOME
: Location of **user-dirs.dirs**, which names the Pictures folder, and of the shared appearance files.

DKDE_LOG, DKDE_LOG_FILE
: Logging level (**debug**, **info**, **warn**, **error**; default **warn**) and an extra log file.

DKDE_SNIP_DEBUG_DIR
: Debugging aid for scrolling capture: when a frame cannot be matched, the previous and current crops are written as **prev.png** and **cur.png** into this existing directory.

DKDE_EXIT_AFTER_MS
: Test aid: quit normally after this many milliseconds.

# FILES
**&lt;Pictures&gt;/Screenshots/Screenshot-DATE-TIME.png**
: Saved screenshots, as above.

**$XDG_DATA_DIRS/dkde/style.css**
: The stylesheet shared by every DKDE program. Anything in it can be overridden in **~/.config/dkde/style.css**.

**~/.config/dkde/snip.toml**
: The delay before a capture and the folder screenshots are saved in; see snip.toml(5).

**~/.config/dkde/dkde.toml**
: Shared appearance (dark mode, accent colour, font); see dkde.toml(5).

# EXAMPLES
Take the editor (what Print does), then copy the area with Enter:
```text
dkde-snip
```

Capture the whole screen after five seconds, to catch a menu you must open first, and save it:
```text
dkde-snip --delay 5 --full
```

Open the editor on a fixed area, 800 by 600 pixels from the top left, for a repeatable crop:
```text
dkde-snip --area 0,0,800,600
```

Take a scrolling screenshot of the left half of a 1920 by 1080 screen, with no picker (the window to scroll must be there, under that area):
```text
dkde-snip --scroll-region 0,0,960,1080 --delay 3
```

Print key bindings are installed by the session (**Print** runs **dkde-snip**, **Shift+Print** runs **dkde-snip --full**); see dkde-settings(1) to change them.

# DIAGNOSTICS
**This compositor does not support screen capture (wlr-screencopy).**
: The compositor does not implement the protocol. Use a wlroots-based compositor, or X11.

**The compositor refused the capture.** / **The compositor used a pixel format dkde-snip cannot read.**
: The capture request failed, for example because the screen is locked.

**Could not show the screenshot editor.** / **Could not show the region selector.**
: A window could not be created; check the display and the log.

**Cannot create the Screenshots folder.**
: The folder could not be created. The picture is still on the clipboard.

**Could not save the screenshot.**
: The PNG could not be written (disk full, permissions).

**This compositor does not allow scrolling windows for you (wlr-virtual-pointer is missing).** / **No input seat found.** / **Could not create the virtual pointer.**
: Scrolling capture cannot turn the wheel.

**Capture cancelled.**
: You pressed Esc in the region selector.

# SECURITY CONSIDERATIONS
A screenshot can contain anything on the screen, including passwords and private messages. The capture protocol is privileged: a compositor may refuse it to sandboxed programs, and when the program is run inside the sandbox of dkde-compositor it may not be allowed (see dkde-compositor(1)). Scrolling capture sends real wheel events through a virtual pointer. The pixelate tool irreversibly replaces pixels in the saved picture. Screenshots are saved with normal user file permissions in the user's Pictures folder and are not uploaded anywhere: the program makes no network connections.

# CONCURRENCY AND ATOMICITY
Several instances can run at once (the application is non-unique). File names are made unique at the time they are chosen; two instances in the same second could in principle choose the same name.

# SIGNALS
No handlers of its own are installed; SIGTERM and SIGINT end the program without saving anything.

# COMPATIBILITY
Wayland with wlr-screencopy (and wlr-virtual-pointer for scrolling capture) or X11 (XTEST for scrolling). With several monitors only the first is captured; on X11 the picture of all monitors is cut to the first. Output is PNG only.

# LIMITATIONS
- No window capture and no capture of other monitors.
- Invalid coordinates and delay values are ignored silently.
- The **--option=value** form is refused ("unknown option", exit status 2); write the value as the next argument.
- Scrolling capture needs a window that scrolls with a wheel step and content that does not animate. It ends at 16000 rows, at 150 wheel steps or when the stitched picture reaches 256 MiB, whichever comes first.
- The PNG is written on a thread of its own, so a large picture does not freeze the window; the status line or the notification says so when it is done.
- Edits cannot be reopened after saving.

# TROUBLESHOOTING
Nothing happens or the editor never appears: run **dkde-snip** from a terminal with **DKDE_LOG=debug** and read the messages; on Wayland check that the compositor has wlr-screencopy.

The editor shows my screen but cropped to one monitor: only the first output is captured.

The screenshot is missing: the file is in **Screenshots** under your Pictures folder; run **xdg-user-dir PICTURES** to see where that is.

I can paste the screenshot but not for long: dkde-snip must keep running on Wayland; wait until you have pasted.

# SEE ALSO
dkde-view(1), dkde-color(1), dkde-pointer(1), dkde-help(1), dkde.toml(5), snip.toml(5)

# AUTHOR
DKDE project contributors.

# COPYRIGHT
Copyright the DKDE contributors. SPDX-License-Identifier: GPL-2.0-or-later.

# AVAILABILITY
Source code and releases: https://github.com/BearzRobotics/dkde

Issue tracker: https://github.com/BearzRobotics/dkde/issues

# VERSION
This manual describes dkde-snip 0.3.9-rc31, including the movable toolbar and in-window button names added after rc12.
