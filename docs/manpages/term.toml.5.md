% TERM.TOML(5) Version 0.3.9-rc32 | DKDE Manual
% DKDE contributors
% 2026-12-13

# NAME
term.toml - configuration of the DKDE terminal (dkde-term), its profiles and shortcuts

# SYNOPSIS
~/.config/dkde/term.toml

$XDG_DATA_DIRS/dkde/term.toml (system defaults)

# DESCRIPTION
term.toml holds the settings of **dkde-term**(1) and of the terminal panel that dkde-files and dkde-edit embed. It is TOML. The Terminal page of dkde-settings edits it; it can also be edited by hand. Search terms: terminal profile, colour scheme, Linux console colours, custom colours, palette, scrollback, shortcuts, keybindings, font, opacity, transparency, paste warning, OSC 52 clipboard.

The file has a **[terminal]** table for the whole program, a **[shortcuts]** table for key bindings, and one table per profile named **["profile:NAME"]** (the quotes are required because of the colon). A profile is a bundle of start-up and appearance settings; each tab or pane runs one profile.

# FILE LOCATION AND PRECEDENCE
```text
  built-in default in the program        (lowest)
        |
  $DKDE_DATA_DIR/term.toml  or  <prefix>/share/dkde/term.toml
  or the first $XDG_DATA_DIRS/dkde/term.toml          system defaults
        |
  ~/.config/dkde/term.toml  ($XDG_CONFIG_HOME/dkde/)  your file (highest)
```
Keys missing from your file take the system value, then the built-in default shown below. The system file deliberately lists no profiles, because a profile defined there could not be deleted by you. A profile that does not exist is simply a profile with every default; the default profile name is "dksh" and needs no table.

Validation: a value of the wrong type is ignored with a warning in the log ("term.toml: [group] key: expected an integer, found string; using default"); integers outside 32 bits are ignored; most numbers are clamped (ranges below). A quoted number or boolean is **not** accepted for numeric or boolean keys. A malformed file (syntax error) is reported with file, line and column, the defaults are used and the file is never overwritten until it is fixed. Unknown keys are kept and ignored. The file is watched: changes made by Settings or by hand are noticed at once, but only opacity changes reach open tabs; fonts, colours and the rest apply to new tabs. dkde-term never writes **width** or **height** to this file; the size a window was left at is kept in *$XDG_STATE_HOME/dkde/window-term* (see **[window-memory]** in dkde.toml(5)).

# [terminal]
| Key | Type | Default | Meaning |
|---|---|---|---|
| default-profile | string | "dksh" | Profile of new tabs and windows. |
| scrollback-lines | integer | 10000 | Lines of history per terminal; values outside 0 to 1 000 000 are brought into that range. Also used by embedded terminal panels. |
| menu-mnemonics | boolean | false | When true, the menu titles have Alt mnemonics (Alt+F File, Alt+E Edit, Alt+V View, Alt+P Panes, Alt+T Tabs) and those keys open the menus instead of reaching the program. Read when a window opens; Settings > Terminal > Alt menu shortcuts. |
| restore-session | boolean | false | Reopen the windows, tabs, splits and folders of the last session when started without a command (at most 8 windows, 32 tabs per window, 16 panes per tab); when false the saved session is emptied. An instance started with **-e** neither restores nor writes it. |
| pane-headers | boolean | true | Title bar on each pane of a split tab. |
| dropdown-height | integer | 45 | Height of the drop-down terminal in percent of the screen, clamped to 10-95. |
| width, height | integer | 900, 560 | Size of a new window in pixels (at least 300 by 200). The size to start at. Never written by the program; unset, the window opens as it was last left (**[window-memory]** in dkde.toml(5)). A profile's columns and rows override them. |

# [shortcuts]
**dkde-settings**(1) edits this table: Settings > Apps > Terminal shortcuts. Each key is an action name and each value a GTK accelerator string such as "<Control><Shift>d". An empty string "" removes the shortcut; a value that is not a valid accelerator is ignored with a warning and the default stays. Actions and their defaults:

| Action | Default | Action | Default |
|---|---|---|---|
| new-tab | Ctrl+Shift+T | split-right | Ctrl+Shift+( |
| new-window | Ctrl+Shift+N | split-down | Ctrl+Shift+) |
| close-pane | Ctrl+Shift+W | maximize-pane | Ctrl+Shift+E |
| close-tab | none | grow-pane | Ctrl+Shift+] |
| save-output | Ctrl+Shift+S | shrink-pane | Ctrl+Shift+[ |
| quit | Ctrl+Shift+Q | equal-panes | none |
| copy | Ctrl+Shift+C | focus-left/right/up/down | Alt+Shift+arrow |
| copy-html | none | rename-tab | Ctrl+Alt+S |
| paste | Ctrl+Shift+V | move-tab-left | Ctrl+Shift+PageUp |
| select-all | Ctrl+Shift+A | move-tab-right | Ctrl+Shift+PageDown |
| find | Ctrl+Shift+F | detach-tab | none |
| clear-scrollback | Ctrl+Shift+K | next-tab | Ctrl+PageDown |
| reset | none | prev-tab | Ctrl+PageUp |
| read-only | none | fullscreen | F11 |
| preferences | Ctrl+, | monitor-activity | none |
| zoom-in | Ctrl++ | monitor-silence | none |
| zoom-out | Ctrl+- | zoom-reset | Ctrl+0 |
| prompt-previous | Ctrl+Shift+Up | prompt-next | Ctrl+Shift+Down |
| page-up | Shift+PageUp | page-down | Shift+PageDown |
| paste-selection | Shift+Insert | copy-mode | Ctrl+Shift+Space |

Older keys stay valid in addition: Alt+Shift++ (split-right), Alt+Shift+- (split-down), Ctrl+= , Ctrl+keypad-plus (zoom-in), Ctrl+keypad-minus (zoom-out). They apply only while the action has no entry of its own in [shortcuts]; giving it one, even "", ends them. prompt-previous, prompt-next, page-up, page-down and paste-selection act only while the terminal itself has the focus.

**Keys that programs in the terminal also want.** A shortcut here is caught before the program sees it. The ones most often missed are Ctrl+PageUp and Ctrl+PageDown (next-tab, prev-tab; some editors and tmux setups use them), Ctrl+0, Ctrl+- and Ctrl++ (zoom; Ctrl+- is also undo in some editors), Shift+PageUp, Shift+PageDown and Shift+Insert, and Ctrl+Shift+arrows. To give one back to the program, set its action to "" (for example **next-tab = ""**). The terminal panel in dkde-files and dkde-edit has no [shortcuts] table; it keeps Ctrl+Shift+C, Ctrl+Shift+V, Ctrl+Shift+Space (copy mode), Ctrl+Shift+Up and Down, Shift+PageUp and PageDown and Shift+Insert.

# ["profile:NAME"]
NAME is shown in the profile menu. Keys left out use the defaults.

| Key | Type | Default | Meaning |
|---|---|---|---|
| command | string | "" | Program and arguments, split as a shell would (quotes allowed): "ssh myserver". Empty runs $SHELL (/bin/sh if unset). If the text cannot be split it is run as one program name. |
| directory | string | "" | Starting folder; a leading `~` is the home folder. Empty is the home folder; a folder that does not exist is replaced by it, with a line in the log. New tabs and splits made from a tab use that tab's current folder instead. |
| font | string | "Monospace 11" | Pango font description. |
| color-scheme | string | "linux" | linux, campbell, one-half-dark, one-half-light, solarized-dark, solarized-light, tango-dark, tango-light, breeze, xterm, dracula, gruvbox-dark, nord, monokai, tomorrow-night, catppuccin-mocha. Case-insensitive; an unknown name gives linux. A scheme file of your own (see SCHEME FILES) can be named here too. |
| color-background | string | "" | Override of the scheme's background. |
| color-foreground | string | "" | Override of the scheme's text colour. |
| color-0 ... color-15 | string | "" | Override of ANSI colour N (0-7 normal: black, red, green, brown/yellow, blue, magenta, cyan, light grey; 8-15 their bright forms). |
| cursor-style | string | "block" | block, bar or underline (anything else is block). |
| title | string | "" | Fixed tab title; empty follows the program's. |
| icon | string | "" | Icon name or image path on the tab. |
| tab-color | string | "" | CSS colour of the tab's top edge (#e74856, orange); empty none. |
| environment | string | "" | Extra variables, NAME=value pairs separated by ";" (spaces around each pair are trimmed; so a value cannot contain ";"). Applied after TERM=xterm-256color and COLORTERM=truecolor and may override them. |
| startup | string | "windowed" | windowed, maximized or fullscreen (first tab of a window). |
| close-on-exit | string | "always" | When the program ends: always closes the pane, success closes it only for exit status 0 (not for a failure or a signal), never keeps it open to read the output. |
| osc52 | boolean | true | Programs may set the clipboard (OSC 52); at most 100 000 bytes. |
| osc52-notice | boolean | true | Show a notice when a program sets the clipboard (at most one every 10 seconds). |
| images | boolean | true | Show pictures that programs send (Kitty graphics, sixel, iTerm2 inline images). When false they are ignored and no picture memory is kept. |
| images-extra-formats | boolean | false | Also decode GIF, WebP and BMP in iTerm2 inline images. They are decoded by gdk-pixbuf in the program itself, from bytes any program in the pane can send, so they are off by default; PNG and JPEG always work. Raw Kitty pictures (RGB, RGBA) and Kitty PNG are not affected. |
| osc52-read | boolean | false | Programs may read the clipboard (OSC 52 "?", Kitty OSC 5522), only while the pane is in view, with a notice each time. |
| allow-resize-requests | boolean | false | Programs may resize the window (CSI 8 ; rows ; columns t). |
| opacity | integer | 100 | Percent, clamped to 20-100; below 100 the background is see-through. |
| background-image | string | "" | A picture (PNG, JPEG or anything gdk-pixbuf reads; `~/` is the home folder) drawn behind the text, over the background colour. Empty: none. A picture that cannot be read is left out, with a line in the log; the file must be a regular file of at most 64 MiB, and is decoded no larger than 3840 pixels on a side. |
| background-image-fit | string | "cover" | How the picture fills the pane: **cover** (fills it, the overflow is cut), **contain** (all of it, bars at the sides), **stretch**, **center** (its own size) or **tile**. Anything else is cover. |
| background-image-opacity | integer | 40 | Percent, clamped to 0-100: how strongly the picture shows over the background colour. Multiplied by `opacity`, so a see-through terminal shows the picture see-through too. |
| columns, rows | integer | 0 | Start size in character cells (clamped 0-500 and 0-300); both must be above 0 to apply. |
| padding | integer | 4 | Pixels around the text, clamped to 0-40. |
| copy-on-select | boolean | false | Selecting text copies it to the clipboard (replacing what was there), not only the primary selection. Off by default: a highlight then never replaces what you copied in another window; copy with Ctrl+Shift+C. |
| paste-warning | boolean | true | Ask before a paste that would run commands by itself (several lines, sudo, control characters). |
| notify-after | integer | 10 | Seconds a command must run before a notice says it finished while you look elsewhere; 0 turns it off; clamped 0-86400. Needs a shell that marks commands (OSC 133). |
| shell-integration | boolean | true | Teach bash and zsh to mark prompts and report long commands. Ignored when command is set or -e is used. |

## Colours
Colour values are "#rrggbb" or "rgb(r, g, b)" with 0-255 components. Anything else (including an empty value) changes nothing. The built-in **linux** scheme is the Linux console's palette:

```text
  0 000000 black    4 0000AA blue     8  555555   12 5555FF
  1 AA0000 red      5 AA00AA magenta  9  FF5555   13 FF55FF
  2 00AA00 green    6 00AAAA cyan     10 55FF55   14 55FFFF
  3 AA5500 brown    7 AAAAAA grey     11 FFFF55   15 FFFFFF
  background 000000, text AAAAAA
```
Settings > Terminal > Custom colours edits these keys (see SCHEME FILES to keep a set of colours under a name).

## Scheme files
A colour scheme of your own is a file `NAME.toml` in `~/.config/dkterm/schemes` (or `$XDG_CONFIG_HOME/dkterm/schemes`), `/etc/dkterm/schemes` or `/usr/share/dkterm/schemes`; name it in **color-scheme**. The user's directory wins over the system's, and a file named like a built-in scheme replaces it. A file over 4096 bytes, or one that does not follow this shape, is ignored whole:

```toml
name = "my-scheme"        # optional: the file's name without .toml is used when missing
background = "#101010"
foreground = "#d0d0d0"
ansi = [                  # exactly 16: normal 0-7, then bright 8-15
  "#000000", "#cc0000", "#00cc00", "#cccc00", "#0000cc", "#cc00cc", "#00cccc", "#cccccc",
  "#555555", "#ff5555", "#55ff55", "#ffff55", "#5555ff", "#ff55ff", "#55ffff", "#ffffff",
]
```
A scheme sets colours 0-15 only; the 256-colour palette stays xterm's. Settings lists the files' names with the built-in ones. Under Terminal > Custom colours, **Save as scheme** writes the colours shown (the chosen scheme with your single-colour changes) to `~/.config/dkterm/schemes/NAME.toml`, chooses it for the profile and drops the single-colour changes. The name is letters, digits, `-`, `_` and `.`, up to 48; an existing file is replaced only after you agree.

# EXAMPLES
A profile that starts a remote shell, in the console colours with red tweaked:

```toml
[terminal]
default-profile = "Server"
scrollback-lines = 50000

[shortcuts]
split-right = "<Control><Shift>d"
new-tab = ""

["profile:Server"]
command = "ssh myserver"
close-on-exit = "success"
color-scheme = "linux"
color-1 = "#cc2222"
tab-color = "orange"
```

# SECURITY
command and environment are executed as you; the file lives in your home. Do not enable osc52-read unless needed: any program in the pane (including a remote one) could read the clipboard.

# SEE ALSO
dkde-term(1), dkde-settings(1)
