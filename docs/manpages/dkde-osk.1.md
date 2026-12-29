% DKDE-OSK(1) Version 0.3.9-rc33 | DKDE Manual
% DKDE contributors
% 2026-12-23

# NAME
dkde-osk - on-screen keyboard for the login screen and the desktop (virtual keyboard, touch screen typing, keyboard layouts, custom layouts)

# SYNOPSIS
dkde-osk [**toggle** | **show** | **hide**] [**--layout** *ID*]

dkde-osk **type** *CHORD*...

dkde-osk [-h | --help] [-V | --version]

# DESCRIPTION
dkde-osk draws a keyboard along the bottom of the screen. Pressing a key types it into the program that has the keyboard focus, as a real keyboard would, so it works with a mouse or a touch screen. It is made for both the login screen (**dkde-greeter**(1) has a keyboard button) and the normal desktop (the quick-settings flyout of **dkde-panel**(1) has one, and the Start menu entry **On-Screen Keyboard** runs it). Search terms: virtual keyboard, touch keyboard, accessibility, tablet, kiosk, keyboard layouts, Cyrillic, custom keyboard layout.

The keyboard window is a layer-shell surface that never takes the keyboard focus, so the password box or text field keeps it while you press keys. On Wayland keys are sent through the **zwp_virtual_keyboard_v1** protocol with the keymap of the layout on screen; the compositor must offer it (**dkde-compositor** and labwc do), or the keyboard shows a message instead of keys. On X11 (**dkde-wm**, or any window manager that honours EWMH docks) the window is a dock along the bottom of the first monitor that never takes the focus, with a strut so windows keep clear, and keys are typed with the XTEST extension: each key is sent as its keysym on a spare keycode, so the character typed does not depend on the X server's own layout. The program is started the same way on both.

Only one runs at a time: starting it again acts on the running one. A first start shows the keyboard; later, **toggle** is the default.

# CONVENTIONS
Bold represents literal commands, options, buttons and keywords.
Italic or uppercase placeholders represent values supplied by the user.
[item] means optional; a | b means alternatives.

# THE KEYBOARD
The top row has the layout button (see LAYOUTS), **Esc**, **F1** to **F12**, **Home**, **End**, **Del** and a button that hides the keyboard. Below are the five rows of a PC keyboard, drawn with what the layout types on each key.

Modifiers are latched, because a finger cannot hold one down. **Shift**, **Ctrl**, **Alt**, **AltGr** and the **Super** key (the diamond) tapped once cover the next key only. **Shift** tapped twice stays on until it is tapped again. **Caps** is a lock: tap to turn on, tap to turn off. A latched modifier is shown highlighted, and the key caps change with Shift, Caps and AltGr. For a shortcut tap **Ctrl**, then the letter.

A key goes down when pressed and up when let go, so the program's own key repeat works when a key is held.

# LAYOUTS
The layout button at the top left names the layout on screen and opens a list of them with a search box. The list shows, in this order, the layouts named in **[osk] layouts** of dkde.toml (or, with none named, the ones your real keyboard is set to), your own layout files, and then every layout and variant the system's xkb data has (hundreds: **us**, **gb**, **de**, **fr**, **ru**, **de(nodeadkeys)**, **us(dvorak)**, **us(colemak)** and so on). Type in the search box to narrow it; the real keyboard types there while the list is open. Choosing one switches at once and is remembered as **[osk] layout**.

A layout is named as xkb names it: **de**, or **de(nodeadkeys)** for a variant, or **custom:NAME** for your own file. Layouts you put in **~/.config/xkb** (see **xkeyboard-config**) work too, since the keymap is compiled by libxkbcommon. Dead keys are shown as the mark they add and work as on a real keyboard.

## Custom layouts
A custom layout is a text file **~/.config/dkde/osk/NAME.layout** (also read from **osk/** in the DKDE data folders), up to 64 KiB. Lines starting with **#** are comments.

    name = Greek
    row = <tab> ς/Σ ε/Ε ρ/Ρ τ/Τ υ/Υ θ/Θ ι/Ι ο/Ο π/Π <back>
    row = <caps> α/Α σ/Σ δ/Δ φ/Φ γ/Γ η/Η ξ/Ξ κ/Κ λ/Λ <enter>
    row = <shift> ζ/Ζ χ/Χ ψ/Ψ ω/Ω β/Β ν/Ν μ/Μ . , <shift>
    row = <ctrl> <alt> <space>

**name** is a title. Each **row** is a row of keys separated by spaces. A key is one character, which it types plain and, if it is an ASCII letter, as a capital with Shift; or **plain/shifted** for two characters (**é/É**, **1/!**). **/** alone is a slash. The usual keys are **<shift> <back> <enter> <space> <tab> <caps> <ctrl> <alt>**. A character is one Unicode character: any script, including ones no system layout has. At most 6 rows of 20 keys and 160 characters. A file with a mistake is refused whole (the log says why) and the standard **us** layout is shown instead.

The keyboard builds a keymap of its own for such a file, so the characters are typed whatever the system's layout is. **Settings > Keyboard > On-screen keyboard** has a button that opens the folder.

# OPTIONS
## Global options
-h, --help
: Print the usage text to standard output and exit with status 0.

-V, --version
: Print "dkde-osk VERSION" to standard output and exit with status 0.

## Options and commands
**toggle**
: Show the keyboard, or hide it when it is showing. The default when one is already running.

**show**, **hide**
: Show or hide it.

**type** *CHORD*...
: Type key chords through the virtual keyboard and exit, without showing the keyboard or touching a running one. A chord is modifiers and one key joined by **+**: **ctrl**, **shift**, **alt**, **super**, then a letter, a digit, **F1** to **F12**, or one of **Return**, **Escape**, **Tab**, **space**, **BackSpace**, **Insert**, **Delete**, **Home**, **End**, **PageUp**, **PageDown**, **Up**, **Down**, **Left**, **Right**, **comma**, **period**, **slash**, **minus**, **equal**. The key is named by its place on a US keyboard (the keymap sent is **us**), so **ctrl+shift+9** is the key that prints 9, with Shift. The window that has the keyboard focus gets the keys, one chord every 0.3 seconds. On Wayland they go through the virtual keyboard; with only **DISPLAY** set (X11) they are sent with XTEST as the server's own keys (keycode = evdev code + 8, the usual for Xorg), with the modifiers pressed as keys, so a program sees Control and Shift held. For scripts and tests that must press the keys a person would. Every chord is checked before anything is typed.

**--layout** *ID*, **--layout=***ID*
: Use this layout: an xkb name such as **us**, **de** or **de(nodeadkeys)**, or **custom:NAME**. On a running keyboard it switches layout. A name that is not a layout name is ignored.

# OPERANDS
The words **toggle**, **show** and **hide** (one of them), or **type** followed by chords. Any other operand, including a lone **--**, is a usage error (the message **usage: dkde-osk [toggle|show|hide] [--layout ID]** on standard error, status 2).

# OUTPUT
Nothing on standard output. Messages go to standard error and to the DKDE log.

# EXIT STATUS
| Status | Meaning |
|---|---|
| 0 | Done. |
| 1 | The keyboard could not start, or **type** found no virtual keyboard to type with. |
| 2 | An option or operand is not recognised, or a chord of **type** is not a key chord. |

# ENVIRONMENT
**WAYLAND_DISPLAY**, **DISPLAY**
: The compositor (Wayland) or X server to draw on and type through; GTK chooses.

**XKB_CONFIG_ROOT**
: Where the xkb data is, for the list of layouts (default **/usr/share/X11/xkb**).

**DKDE_DATA_DIR**
: An extra folder searched for **osk/NAME.layout** and for the stylesheet.

# FILES
**~/.config/dkde/dkde.toml** (**[osk]**)
: **layouts** (list; default empty, meaning the real keyboard's), **layout** (the one on screen; set by the keyboard), **key-height** (pixels, 24 to 120; default 48) and **reserve-space** (keep other windows clear of the keyboard; default true). See **dkde.toml**(5).

**~/.config/dkde/osk/NAME.layout**
: Your own layouts.

# EXAMPLES
Show the keyboard, or hide it:

    dkde-osk toggle

Press Ctrl+Shift+T in the focused window (this types into whatever has the focus):

    dkde-osk type ctrl+shift+t

Start on the Dvorak layout:

    dkde-osk show --layout "us(dvorak)"

Use your own layout from **~/.config/dkde/osk/greek.layout**:

    dkde-osk show --layout custom:greek

# DIAGNOSTICS
This compositor cannot type for the on-screen keyboard (no virtual keyboard)
: The compositor does not offer **zwp_virtual_keyboard_v1**. Use **dkde-compositor** or labwc.

The X server has no XTEST extension, so the keyboard cannot type
: Enable XTEST in the X server (it is on by default; some servers turn it off for security).

The on-screen keyboard cannot reach the compositor
: There is no Wayland compositor or X server to connect to.

no such layout: ID
: xkb has no layout of that name; the **us** layout is shown. Check the name with **localectl list-x11-keymap-layouts** or the list in the layout button.

custom layout NAME: ERROR
: The file has a mistake (**BadKey** a key that is not one character or **plain/shifted**; **TooManyRows**, **TooManyKeys**, **TooManyChars**; **NoRows** no **row =** line). Fix it and choose the layout again.

# LIMITATIONS
On X11 the layout list's search box takes real-keyboard input only on a window manager that gives a dock the focus when asked; touch-only users can pick from the list without searching. The keyboard does not appear by itself when a text field is focused: it is shown with the button or **dkde-osk toggle**. Keys are sent as keyboard keys, not as text, so a program that reads only text input (an input method) may ignore it. There are no emoji, number pad or word suggestions; a custom layout can hold any characters you like.

# SECURITY
The keyboard types as you, into whatever has the focus, so a program that can run **dkde-osk** can already do what any program of yours can. A custom layout file is read as data (at most 64 KiB, regular files only, a name with a **/** or **..** is refused) and only ever turned into a keymap. It sends nothing over the network and runs no other program.

# SEE ALSO
dkde-greeter(1), dkde-panel(1), dkde-settings(1), dkde.toml(5)

# AUTHOR
DKDE contributors.

# LICENSE
GPL-2.0-or-later. The version 2 text is in the LICENSE file of the source code.

# AVAILABILITY
Source code: https://github.com/BearzRobotics/dkde

# VERSION
This manual describes dkde-osk 0.3.9-rc33.
