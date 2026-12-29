% DKDE-POINTER(1) Version 0.3.9-rc33 | DKDE Manual
% dkde
% 2026

# NAME
dkde-pointer - move and click a virtual pointer, press keys and chords through a virtual keyboard on a Wayland compositor (a test and automation tool)

# SYNOPSIS
dkde-pointer [-h | --help] [-V | --version]

dkde-pointer [--size WxH] COMMAND [ARGUMENT...] [COMMAND [ARGUMENT...]]...

# DESCRIPTION
dkde-pointer is a development aid and a building block. It creates a virtual pointer (the **wlr-virtual-pointer** protocol) and, when a key command is used, a virtual keyboard (**zwp_virtual_keyboard_v1**) on the running Wayland compositor and plays the commands given on the command line, in order. Use it to test hover, click, drag and scroll behaviour and keyboard shortcuts without hands, to script a demonstration, or to take screenshots of menus and tooltips. dkde-snap(1) uses it to press the key of a snap region.

It is not part of the desktop proper and is installed only because the build installs every component. It works on Wayland compositors that offer the protocols (labwc, sway, dkde-compositor); it does not work on X11, GNOME or KDE Wayland sessions. Because it injects input, sandboxed programs are refused it by dkde-compositor. The pointer and keyboard it makes are separate devices: the user's real devices are not affected.

# CONVENTIONS
Bold represents literal commands, options, and keywords.
Italic or uppercase placeholders represent values supplied by the user.
[item] means optional; item... means repeatable; a | b means alternatives.
-- ends option processing where supported (see **LIMITATIONS**).
Key names are lower case.

# OPTIONS
-h, --help
: Print help to standard output and exit with status 0.

-V, --version
: Print the program name and version to standard output and exit with status 0.

--size WxH
: The size in pixels of the output that the coordinates of **move** refer to, written **WIDTHxHEIGHT** with decimal integers (**1920x1080**). The value is given as the next argument. It applies to **move** commands that come **after** it and can be repeated to change it. The compositor scales the position to the real output, so the numbers need not be the true resolution; they only set the fraction of the screen. Default: 1280x720. An invalid value, or a width or height of 0, gives **dkde-pointer: bad --size**, exit status 1. **--size=WxH** is refused ("unknown option '--size=WxH'", exit status 2).

# COMMANDS
Commands are the operands; they run left to right and each waits for the compositor to take the previous one. Arguments are never interpreted by a shell.

move X Y
: Move the pointer to the point X, Y of the output size given by **--size**. X and Y are unsigned decimal integers (a bad value gives **bad x** or **bad y**). The position is absolute, as a fraction of the output size given by **--size**; which output it lands on is the compositor's decision (not verified for several outputs).

click [left | right | middle]
: Press and release a button with 60 ms between. The button is optional (default **left**) and is taken only if the next word is exactly one of those names; any other next word is read as the next command.

press [left | right | middle]
: Press the button and keep it held. Use with **move** and **release** to drag.

release [left | right | middle]
: Release a held button.

scroll N
: Turn the vertical wheel by N notches (each 15 units). Positive N scrolls down, negative N scrolls up (**scroll -3**). N is a decimal integer from -10000 to 10000 (more gives **bad scroll**). A bare negative number is an operand, not an option.

chord KEYS
: Press keys on the virtual keyboard. KEYS is one or more key names joined by **+**. All but the last are held down (modifiers are reported to the compositor as pressed), the last is pressed for 50 ms and released, then the held keys are released in reverse order. A single key name taps that key. Example: **ctrl+shift+escape**, **super+z**, **f11**.

tap KEYS
: The same as **chord**.

hold KEYS
: Like **chord**, but the modifiers stay down after the last key is tapped, so a switcher that is shown while Alt is held can be driven: `hold alt+tab hold alt+tab letgo` opens the Alt+Tab switcher, steps once and lets go of Alt. A modifier that is already held is not pressed again. Held keys are released by **letgo**. End a script with **letgo**.

letgo
: Releases the modifiers that **hold** kept down. Does nothing when none are.

sleep MS
: Wait MS milliseconds (a decimal integer, at most 3600000) after the compositor has taken the earlier commands. Use it to let animations or program starts finish between commands.

**Key names**: modifiers **ctrl**, **shift**, **alt**, **super**; **escape**, **tab**, **return**, **space**, **equal** (the + key), **minus**, **delete**, **backspace**, **home**, **end**; **left**, **right**, **up**, **down**; **f1** to **f12**; letters **a** to **z**; digits **0** to **9**. Names are written in lower case (capitals are accepted as the same key); others give **unknown key: NAME** and exit status 1. Only keys of a US layout are produced (the keymap is **pc+us+inet(evdev)**), so other punctuation and other layouts cannot be typed. A key command with no virtual keyboard support gives **no virtual keyboard: the compositor lacks zwp_virtual_keyboard_v1**.

# EXIT STATUS
| Status | Meaning |
|---|---|
| 0 | All commands ran |
| 1 | A command failed or the compositor does not provide what is needed: **cannot connect to the compositor**, **no answer from the compositor**, **the compositor has no wlr-virtual-pointer**, **no seat**, **no virtual keyboard**, **unknown command**, **unknown key**, or a bad number. Commands before the failure have already acted. |
| 2 | An option the program does not know, for example **--bogus** (a bare negative number such as **-3** is an operand, not an option) |

# ENVIRONMENT
WAYLAND_DISPLAY, XDG_RUNTIME_DIR
: Used to connect to the compositor in the usual way. No connection gives **cannot connect to the compositor**.

DKDE_POINTER_TIMES
: When set to any value, each **move** prints **pointer-move TIMESTAMP** (milliseconds on a monotonic clock) to standard error, for measuring latency in tests.

DKDE_LOG, DKDE_LOG_FILE
: Logging level and an extra log file.

# FILES
None are read or written. A key map is created in memory (an anonymous memory file) and given to the compositor.

# EXAMPLES
Right-click in the middle of a 1920 by 1080 screen (for example to open a context menu to photograph):
```text
dkde-pointer --size 1920x1080 move 960 540 click right
```

Drag from one point to another:
```text
dkde-pointer move 100 100 press move 400 300 release
```

Scroll down five notches after a pause of half a second:
```text
dkde-pointer sleep 500 scroll 5
```

Press Ctrl+Shift+Escape and then, after a second, tap the Super key alone:
```text
dkde-pointer chord ctrl+shift+escape sleep 1000 tap super
```

Press the snap chord for the right half of the screen on dkde's compositor (the active window moves):
```text
dkde-pointer sleep 300 chord super+ctrl+alt+shift+b
```

In a script, test whether the compositor supports it:
```text
if dkde-pointer sleep 0; then echo supported; else echo "no virtual pointer"; fi
```

# DIAGNOSTICS
**dkde-pointer: cannot connect to the compositor**
: No Wayland display. Run it inside a Wayland session, or set **WAYLAND_DISPLAY**.

**dkde-pointer: the compositor has no wlr-virtual-pointer**
: The compositor does not provide the protocol (GNOME, KDE, and sandboxed use under dkde-compositor).

**dkde-pointer: no virtual keyboard: the compositor lacks zwp_virtual_keyboard_v1**
: Key commands need that protocol.

**dkde-pointer: unknown command: WORD**
: The word is not a command, a command is missing its argument, or an option was given in the **--size=WxH** form.

**dkde-pointer: unknown key: NAME**
: The key name is not in the list above.

**dkde-pointer: bad x**, **bad y**, **bad scroll**, **bad sleep**, **bad --size**
: A number is not a valid unsigned (or, for scroll, signed) decimal integer.

# SECURITY CONSIDERATIONS
dkde-pointer can click, drag and type into any window. The input it injects is treated like real input and can confirm dialogs or type commands into a terminal. Run it only for yourself, and never against a window you have not looked at. The DKDE compositor does not give virtual pointer and keyboard protocols to sandboxed programs. Commands are checked before they are used, there is no shell, and text typed by it is limited to the keys listed above.

# CONCURRENCY AND ATOMICITY
Its input is mixed with real input. Do not touch the keyboard or mouse while a script runs. Held buttons and keys are released at the end of a **chord**, but a **press** without a **release** is left to the compositor to clean up when the program exits (its virtual pointer is destroyed).

# COMPATIBILITY
Wayland compositors with wlr-virtual-pointer v1 or v2 and zwp-virtual-keyboard v1. Linux input codes are used for keys. US keyboard layout only.

# LIMITATIONS
- A word beginning with a dash that is not a bare negative number is rejected as an unknown option. The arguments after **--** are not run as commands (**--** is treated as an unknown command).
- No absolute coordinates beyond the **--size** ratio, no relative moves, no text typing beyond key names, no mouse buttons other than left, right and middle, no horizontal scroll.
- On an error the commands already run are not undone.

# SEE ALSO
dkde-snap(1), dkde-snip(1), dkde-compositor(1), dkde-help(1)

# AUTHOR
DKDE project contributors.

# COPYRIGHT
Copyright the DKDE contributors. SPDX-License-Identifier: GPL-2.0-or-later.

# AVAILABILITY
Source code and releases: https://github.com/BearzRobotics/dkde

Issue tracker: https://github.com/BearzRobotics/dkde/issues

# VERSION
This manual describes dkde-pointer 0.3.9-rc33.
