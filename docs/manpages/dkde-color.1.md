% DKDE-COLOR(1) Version 0.3.9-rc31 | DKDE Manual
% dkde
% 2026

# NAME
dkde-color - colour picker and mixer: sliders, hex code, eye dropper that picks a colour from the screen; copies hex, rgb() and hsl()

# SYNOPSIS
dkde-color [-h | --help] [-V | --version]

dkde-color

# DESCRIPTION
dkde-color is a small tool for working out and copying a colour: for a web page style sheet, a drawing program or a theme. You can mix a colour with the Red, Green and Blue sliders, type a hexadecimal code, or pick any pixel on the screen with the eye dropper. The colour is shown in a swatch and in three forms that can each be copied to the clipboard: hexadecimal (**#3584e4**), **rgb(53, 132, 228)** and **hsl(213, 76%, 55%)**.

It takes no operands and no options other than **--help** and **--version**; any operand is ignored. Each launch opens its own window. Nothing is saved between runs and the colour always starts as **#3584e4**. There is no opacity (alpha) channel and no palette.

```text
 +--------------------------------------------+
 |  swatch (the colour)                       |
 |  [ Pick from screen ]                      |
 |  Red   [-----o----------]  value           |
 |  Green [--------o-------]  value           |
 |  Blue  [-------------o--]  value           |
 |  Hex   [#3584e4        ]  [copy]  <- type here
 |  RGB   [rgb(53, 132, 228)] [copy]  read-only|
 |  HSL   [hsl(213, 76%, 55%)][copy]  read-only|
 +--------------------------------------------+
```

# CONVENTIONS
Bold represents literal commands, options, and keywords.
Italic or uppercase placeholders represent values supplied by the user.
[item] means optional; item... means repeatable; a | b means alternatives.
-- ends option processing: everything after it is an operand, never an option.

# OPTIONS
-h, --help
: Print help to standard output and exit with status 0.

-V, --version
: Print the program name and version to standard output and exit with status 0.

Any other option is rejected with **dkde-color: unknown option '--x'** on standard error and status 2.

# OPERANDS
None. Operands given are ignored.

# USING THE WINDOW
**Sliders.** Red, Green and Blue run from 0 to 255 in whole steps. Moving one updates the swatch and all three text forms.

**Hex box.** Editable. It accepts a six-digit code (**3584e4**, **3584E4**) or a three-digit short form (**35e** is **#3355ee**), with or without a leading **#**, with surrounding spaces ignored. As soon as the text is a valid colour the sliders, swatch, RGB and HSL boxes follow, without rewriting what you are typing. Text that is not a valid colour (for example five digits) is ignored and the previous colour stays, with no message. After a slider or the dropper changes the colour the box shows the code in lower case with a **#**.

**RGB and HSL boxes.** Read only. **RGB** shows **rgb(R, G, B)** with decimal values 0 to 255. **HSL** shows **hsl(H, S%, L%)** with the hue in whole degrees (0 to 360) and saturation and lightness in whole percent, each rounded to the nearest integer, so converting back may differ by one step in a channel. Select the text with the mouse, or use the button.

**Copy buttons.** Each box has a copy icon that puts exactly that box's text on the clipboard (for example **#3584e4**). On Wayland the clipboard may be lost when the program closes unless a clipboard manager keeps it; paste before closing.

**Pick from screen.** Hides the window, captures the primary screen after a moment (0.3 s), and shows the capture full screen and frozen. A magnifier (an 11 by 11 pixel patch drawn large, the centre pixel outlined) follows the pointer; click to take the colour of the pixel under the pointer, press **Esc** to give up. The window comes back and the colour, if any, is applied. The colour is the pixel of the captured picture as the compositor rendered it (including any scaling; not colour managed). Only the first screen is captured. The picker needs the **wlr-screencopy** protocol on Wayland (labwc, sway, dkde-compositor, other wlroots compositors; not GNOME or KDE) or an X11 session; otherwise the window's tooltip (hover over the window, not the button) says **This compositor does not support screen capture (wlr-screencopy).** and nothing else happens. If a capture fails the window simply returns.

# EXIT STATUS
| Status | Meaning |
|---|---|
| 0 | Normal exit; also **--help** and **--version** |
| 2 | An unknown option |

Failures such as a missing display are reported by the toolkit with its own non-zero status.

# ENVIRONMENT
WAYLAND_DISPLAY, DISPLAY, XDG_RUNTIME_DIR
: Select the display connection as for any GTK program; needed for the eye dropper.

DKDE_LOG, DKDE_LOG_FILE
: Logging level (**debug**, **info**, **warn**, **error**; default **warn**) and an extra log file.

DKDE_EXIT_AFTER_MS
: Test aid: quit normally after this many milliseconds.

# FILES
**$XDG_DATA_DIRS/dkde/style.css**
: The stylesheet shared by every DKDE program. Anything in it can be overridden in **~/.config/dkde/style.css**.

**~/.config/dkde/dkde.toml**
: Shared appearance (dark mode, accent colour, font); see dkde.toml(5). dkde-color has no settings of its own and writes no files.

# EXAMPLES
Get the hex code of a colour you see on a web page: open dkde-color, press **Pick from screen**, click the colour, then use the copy button next to **Hex**.

Convert a hex code to hsl(): paste **#ff8800** (or **ff8800**) into **Hex**; the HSL box reads **hsl(32, 100%, 50%)**.

Use the three-digit form: typing **f80** is the colour **#ff8800**.

# DIAGNOSTICS
The program prints no messages for bad input: an invalid hex text is ignored. The only message is a tooltip on the window (set when you press **Pick from screen**) when screen capture is not available (**This compositor does not support screen capture (wlr-screencopy).**).

# SECURITY CONSIDERATIONS
The eye dropper captures the whole screen into memory, shows it back to you and discards it when you finish; nothing is written to disk and nothing is sent anywhere. The capture protocol is privileged; a sandboxed program may be refused it by dkde-compositor.

# COMPATIBILITY
Wayland (wlroots compositors with wlr-screencopy for the dropper) and X11. The mixer works everywhere GTK 4 does. Colours are 8-bit sRGB values with no colour management; HSL is computed with the usual formula and rounded.

# LIMITATIONS
- No alpha channel, no palettes, no history, no named colours, no other models (HSV, CMYK, Lab) and no input in rgb() or hsl() form; only hex can be typed.
- The dropper picks from the first screen only and from one still capture, not from a live screen.
- The RGB and HSL boxes cannot be edited.

# SEE ALSO
dkde-snip(1), dkde-charmap(1), dkde-help(1), dkde.toml(5)

# AUTHOR
DKDE project contributors.

# COPYRIGHT
Copyright the DKDE contributors. SPDX-License-Identifier: GPL-2.0-or-later.

# AVAILABILITY
Source code and releases: https://github.com/BearzRobotics/dkde

Issue tracker: https://github.com/BearzRobotics/dkde/issues

# VERSION
This manual describes dkde-color 0.3.9-rc31.
