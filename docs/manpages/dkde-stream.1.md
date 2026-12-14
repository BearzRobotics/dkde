% DKDE-STREAM(1) Version 0.3.9-rc13 | DKDE Manual
% DKDE contributors
% 2026-12-13

# NAME
dkde-stream - show a Wayland output inside a terminal that draws kitty graphics, and send the terminal's keys and mouse back (the display half of dkde-run --inline)

# SYNOPSIS
dkde-stream [-h | --help] [-V | --version]

dkde-stream [**--fps** *N*] [**--stats**]

dkde-stream **--measure**

# DESCRIPTION
**dkde-stream** lets a graphical program run inside a terminal window, as a picture, instead of on a screen of its own. It is a Wayland client of a headless **dkde-compositor**(1) (started by **dkde-run --inline**; see **dkde-run**(1)). It copies each new frame of the compositor's output into a shared-memory segment, tells the terminal to show that segment with the kitty graphics protocol, and turns what the terminal reports (key presses, mouse movement, buttons, wheel, focus) into virtual keyboard and pointer input for the compositor.

Normally **dkde-run --inline** starts it; you do not run it yourself. Two uses on its own: **dkde-stream --measure** prints the picture area of the terminal, which **dkde-run** needs to size the headless output; and the keys described under KEYS apply while it runs.

The terminal must draw kitty graphics from shared memory (transmission **t=s**): kitty does, and so does dkconsole 0.7.0-rc5 or later. The program asks once, before drawing, and refuses to run if the terminal does not answer **OK** within 1.5 seconds, because every frame would otherwise pile up in */dev/shm*.

# CONVENTIONS
Bold represents literal commands, options, and keywords.
Italic or uppercase placeholders represent values supplied by the user.
[item] means optional; item... means repeatable; a | b means alternatives.

# OPTIONS
**-h**, **--help**
: Print help to standard output and exit 0.

**-V**, **--version**
: Print "dkde-stream VERSION" to standard output and exit 0.

**--fps** *N*
: Send at most *N* pictures a second. Integer 1 to 120; default 30. The value must be a separate word: **--fps=30** is accepted by the option check but then ignored (the default stays; see LIMITATIONS). A non-numeric value: "dkde-stream: bad --fps" and exit 1; outside 1 to 120: "dkde-stream: --fps must be 1 to 120" and exit 1. A missing value at the end of the line is ignored.

**--stats**
: Every 60 frames, write one line to standard error: "dkde-stream: *F* frames, *R* a second, copy *C* ms and send *S* ms a frame, *W*x*H*". For tuning.

**--measure**
: Print the terminal's picture area in pixels as *WIDTH*x*HEIGHT* and a newline to standard output, and exit 0. Needs only a terminal; no compositor. If the terminal reports no pixel size: "dkde-stream: the terminal does not report its size in pixels" and exit 1.

Options after a lone **--** are not special-cased; the program takes no operands. An unknown option is "dkde-stream: unknown option '*X*'" with "Try 'dkde-stream --help'." on standard error and exit 2.

# KEYS
While streaming, the terminal's keys go to the program in the compositor, with two exceptions:

**Ctrl+Q**
: Leaves, whatever the program is doing, with or without Shift or Alt held. The program never sees the key. It acts on the key press, so it works even when a program has grabbed the keyboard. (Raw mode is on: **Ctrl+C** is an ordinary key for the program, not an interrupt.)

**Shift+F8**
: Opens and closes the sound panel (Shift alone; with Ctrl or Alt the key goes to the program). The panel is drawn over the picture, and while it is open it takes every key and ignores the mouse. Keys held down when it opens are released for the program.

Keys in the sound panel:

Key	Effect
Up, Down	Choose a device in the current list.
Left, Right	Lower or raise the chosen device's volume by 5 percent (**wpctl set-volume ID 5%- / 5%+ -l 1.5**, at most 150 percent).
M	Mute or unmute (**wpctl set-mute ID toggle**).
Return	Make it the default (**wpctl set-default ID**).
Tab	Switch between outputs and inputs (also stops the level meter).
L	With an input chosen: show a live level bar. It records from the input with **pw-cat** at 8 kHz, mono, 16 bit, only while the bar is on, keeps nothing, and stops when the panel closes or the choice changes. "LISTENING" is shown.
Esc, Shift+F8	Close the panel.

The panel lists outputs and inputs from **wpctl status**, and the cameras (*/dev/video*, capture devices only) by name, with a reminder that Ctrl+Q leaves; a camera is chosen inside the program, not here. When no sound server answers: "No sound server answered (is wpctl installed and PipeWire running?)".

Shift+F8 was chosen because dkconsole keeps Shift+F1 to Shift+F5 for itself. Both keys are fixed in **dkde-stream** (not configurable). On a console without **--inline** the same Shift+F8 is handled by the compositor and opens Settings at the Sound page (see **dkde-run**(1)).

## Keyboard, mouse and other input
The terminal is switched to the kitty keyboard protocol (flags 11: key events with press, repeat and release, all keys as escape codes) with a fallback for plain terminals: plain bytes become key taps, ESC then a key becomes Alt plus the key, and a lone ESC (nothing following within 30 ms) becomes Escape. Letters, digits, punctuation, Return, Tab, Backspace, Space, Escape, arrows, Home, End, Page Up, Page Down, Insert, Delete, F1 to F12 and modifier keys are understood, on a **US keyboard layout only** (the virtual keyboard is created with the xkb layout **us**; other layouts and non-ASCII text are not turned into keys). Mouse: SGR reports with any-motion tracking; the cell the pointer is in becomes an absolute position on the output, left, middle and right buttons and the wheel (vertical and horizontal) are passed on; horizontal wheel movement is a wheel step with the horizontal axis. A terminal that loses a key's release leaves it "down": a key not mentioned again for 2.2 seconds is released by **dkde-stream** (modifiers excepted). When the terminal reports focus coming back, the picture is drawn again.

# OUTPUT
## The picture
For each new frame (the compositor reports damage with screencopy version 2 or later; older compositors are asked for a plain copy each time) the pixels are converted to RGBA with full alpha (supported shm formats: ARGB8888, XRGB8888, ABGR8888, XBGR8888; others are not shown), written into a new segment named */dkde-stream-PID-COUNTER* in */dev/shm* (mode 0600), and announced to the terminal with an escape sequence **ESC _ G a=T,f=32,t=s,...,i=7,p=1,C=1,c=COLUMNS,r=ROWS,q=2;NAME ESC \**: image id 7, placed at the top left, scaled to the terminal's text area (columns and rows from **TIOCGWINSZ**), with the cursor not moved. At most the last 8 segment names are remembered; each older one is deleted as a new one goes out and all of them at the end, so a terminal that ignores pictures (another console shown, screen blanked) does not fill memory. A still screen sends nothing, except that the picture is sent again at least every 5 seconds to cover a terminal that dropped it.

## The terminal
At start the terminal is put in raw mode and switched to the alternate screen (**ESC[?1049h**), the cursor hidden, mouse any-motion tracking (**1003**) with SGR coordinates (**1006**), focus reports (**1004**) and the kitty keyboard flags (**ESC[>11u**). At exit (also on SIGINT, SIGTERM or SIGHUP) the image is deleted, the modes are undone, the cursor is shown again and the original terminal settings are restored.

## Standard output and error
Standard output carries only the **--measure** result. Diagnostics and **--stats** lines go to standard error (while the terminal is in use, **dkde-run --inline** collects them in *~/.local/state/dkde-run-inline.log.err* and prints them after the terminal is restored).

# ENVIRONMENT
**WAYLAND_DISPLAY**, **XDG_RUNTIME_DIR**
: Name and place of the headless compositor's socket. Set by **dkde-run** for the program tree that starts **dkde-stream**.

**DKDE_TTY**
: Terminal device to draw on. **dkde-run --inline** sets it to the terminal it was started on, because the compositor's own session has none. Default */dev/tty*. If neither opens: "dkde-stream: no terminal to draw on (DKDE_TTY and /dev/tty cannot be opened)" and exit 1.

**DKDE_STREAM_FPS**
: Like **--fps**, and wins over it. A bad value is ignored (the option's or the default stays).

**DKDE_STREAM_STATS**
: Any value (even empty) switches **--stats** on.

**DKDE_STREAM_KEYLOG**
: A file name. What the terminal sent is appended to it, in hex, one line per read of up to 256 bytes (file created with mode 0600). For finding out why a key does nothing. The log can contain everything typed, including passwords, so delete it afterwards.

# FILES
*/dev/shm/dkde-stream-PID-COUNTER*
: The frame segments (POSIX shared memory, mode 0600, created exclusively). At most the last 8 exist at once; all are removed at exit.

*$DKDE_TTY* or */dev/tty*
: The terminal that is drawn on and read from.

*$DKDE_STREAM_KEYLOG*
: Only when the variable is set: the file named is created (mode 0600) if needed and appended to with what the terminal sends, in hex.

The program writes no configuration or state files. Where the log of a **dkde-run --inline** session goes is described in **dkde-run**(1) (*~/.local/state/dkde-run-inline.log* and *.log.err*; written by **dkde-run**, not by this program).

# EXIT STATUS
Status	Meaning
0	Left normally (Ctrl+Q, the compositor went away, the terminal closed or a termination signal), or **--measure** succeeded.
1	An error, with "dkde-stream: *message*" on standard error (listed under DIAGNOSTICS).
2	Unknown option.

# EXAMPLES
**The usual way.** **dkde-run --inline** starts a headless compositor, the program and **dkde-stream** for you, from a terminal that draws kitty graphics (kitty, or dkconsole 0.7.0-rc5 or later):

    dkde-run --inline dkde-calc

The calculator appears as a picture inside the terminal; the keyboard and mouse of the terminal work in it. **Ctrl+Q** leaves. No seat or display server is needed. See **dkde-run**(1).

**Measure the terminal.** Needs only a terminal, no compositor; this is what **dkde-run --inline** does first:

    dkde-stream --measure

prints something like **1280x704** (the picture area in pixels) to standard output and exits 0. In a terminal that does not report its size: "dkde-stream: the terminal does not report its size in pixels", exit 1. Use it in a script, for example **size=$(dkde-stream --measure) || exit 1**.

**Lower the load.** A slow terminal or a slow remote link does better with fewer pictures a second, and **--stats** shows what a frame costs. Inside a headless compositor that **dkde-run** has started (it sets **WAYLAND_DISPLAY** and **XDG_RUNTIME_DIR**), or by hand:

    dkde-stream --fps 15 --stats

Every 60 frames a line like "dkde-stream: 60 frames, 14 a second, copy 3 ms and send 9 ms a frame, 1280x704" is written to standard error. The same through the environment, which wins over **--fps**: **DKDE_STREAM_FPS=15 dkde-run --inline dkde-calc**. Use **--fps 15**, not **--fps=15**: the form with an equals sign is not applied (see LIMITATIONS). Started by hand outside such a compositor, it fails with "dkde-stream: cannot connect to the compositor".

**Find out why a key does nothing.**

    DKDE_STREAM_KEYLOG=/tmp/keys.log dkde-run --inline dkde-edit

Press the key, press Ctrl+Q, then **cat /tmp/keys.log**: each line holds the bytes the terminal sent, in hex. Warning: the file contains everything typed, passwords included; delete it with **rm /tmp/keys.log** when done.

**Draw on another terminal.** **DKDE_TTY** names the terminal device to use instead of the controlling terminal (for example when started from a script with no tty):

    DKDE_TTY=/dev/pts/3 dkde-stream --measure

measures the terminal on */dev/pts/3*. Changing the picture area of that terminal needs it to be a terminal that answers (a wrong device leaves "dkde-stream: no terminal to draw on" or the same size error). Write to a terminal only if it is yours.

**Options and errors.**

    dkde-stream --version        # prints "dkde-stream VERSION", exit 0
    dkde-stream --fps 500        # "dkde-stream: --fps must be 1 to 120", exit 1 (reported once it starts)
    dkde-stream --bogus          # "unknown option" message on standard error, exit 2

# DIAGNOSTICS
"dkde-stream: cannot connect to the compositor" / "no answer from the compositor"
: **WAYLAND_DISPLAY** does not name a running compositor. Run through **dkde-run --inline**.

"dkde-stream: the compositor cannot be captured (needs wl_shm, wlr-screencopy and an output)"
: The compositor lacks a protocol; dkde-compositor has them.

"dkde-stream: the compositor has no seat" / "has no wlr-virtual-pointer" / "has no virtual keyboard"
: Input could not be set up; same cause.

"dkde-stream: this terminal does not show pictures from shared memory (kitty graphics t=s); dkconsole 0.7.0-rc5 or kitty is needed"
: The terminal did not answer the probe. Use kitty or dkconsole 0.7.0-rc5 or later, or run **dkde-run** without **--inline** on a console.

"dkde-stream: no memory for a frame" / "no wl_shm pool" / "no wl_buffer"
: Shared memory or the compositor refused a buffer; check */dev/shm* space.

# SECURITY CONSIDERATIONS
The terminal and the compositor are trusted. Shared-memory names include the process id and a counter and are created exclusively with mode 0600 in */dev/shm*. Everything typed in the terminal is forwarded to the program (including passwords); **DKDE_STREAM_KEYLOG** stores it in clear. The sound panel runs **wpctl** and **pw-cat** as the user with ids taken from **wpctl status**; the microphone is recorded only while the level bar shows "LISTENING".

# RESOURCE USAGE
Each frame is copied and converted in software (width times height times 4 bytes, for example about 8 MB for a 1920 x 1080 picture) and the terminal draws it in software too, so a large terminal is slow; up to 8 segments exist at once. The picture is the size of the terminal's text area at start and does not follow a resize. A still screen costs almost nothing with screencopy version 2 or later.

# SIGNALS
Signal	Behaviour
SIGINT, SIGTERM, SIGHUP	Leave the loop, remove the image and segments, restore the terminal, exit 0.

# COMPATIBILITY
Linux only. Needs a terminal with kitty graphics shared-memory transmission and pixel size reporting (**TIOCGWINSZ** pixel fields), and a compositor with wl_shm, wlr-screencopy-unstable-v1 (up to version 3), wlr-virtual-pointer and virtual-keyboard. Not verified with terminals other than kitty and dkconsole.

# LIMITATIONS
US keyboard layout only. **--fps=N** (with an equals sign) passes the option check but is not applied; the value must be its own word (a defect; **DKDE_STREAM_FPS** works). Resize is not followed. Non-ASCII text cannot be typed. Only one output (the first one the compositor offers) is shown.

# TROUBLESHOOTING
The picture does not appear
: Check that the terminal supports kitty graphics from shared memory, then read *~/.local/state/dkde-run-inline.log* and *dkde-run-inline.log.err*.

A key does nothing
: Set **DKDE_STREAM_KEYLOG=/tmp/keys.log**, press it, and look at the bytes. Only keys in the list under KEYS are mapped.

Stuck key after switching consoles
: It is released automatically after about 2 seconds; or press and release it again.

# SEE ALSO
dkde-run(1), dkde-compositor(1), dkde-term(1)

# VERSION
Describes dkde-stream from DKDE 0.3.9-rc13 plus unreleased work. Licence GPL-2.0-or-later. Project: https://github.com/BearzRobotics/dkde
