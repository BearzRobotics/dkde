% DKDE-TERM(1) Version 0.3.9-rc13 | DKDE Manual
% DKDE contributors
% 2026-12-13

# NAME
dkde-term - terminal emulator (shell, tabs, split panes, drop-down terminal)

# SYNOPSIS
dkde-term [-h | --help] [-V | --version]

dkde-term [--dropdown] [-e COMMAND [ARG...]]

# DESCRIPTION
dkde-term is the DKDE terminal emulator. Terminal state is handled by libghostty-vt; text is drawn with Pango. It runs the user's shell, or the command given with **-e**. The terminal core is DKTermCore, an independent library.

Panes work as in Konsole. **Ctrl+Shift+(** (or **Alt+Shift+Plus**) splits the active pane left/right, **Ctrl+Shift+)** (or **Alt+Shift+Minus**) top/bottom; the new pane runs the same profile in the same folder. A split tab shows a title bar on each pane; drag one onto another pane to swap the two. **Ctrl+Shift+E** maximizes the active pane in its tab and brings the others back; **Ctrl+Shift+]** and **Ctrl+Shift+[** grow and shrink it; Panes > Equal Sizes evens them out; **Alt+Shift+arrows** move to the pane on that side. **Ctrl+Shift+W** closes the active pane (the tab when it is the last). A pane whose program ends closes itself, unless the profile says to keep it open. Closing a pane, tab or window in which a program is still running asks first.

Keys for the program: the menu titles (File, Edit, View, Panes, Tabs) have no Alt mnemonics by default, so **Alt+letter** is not taken by the window (Settings > Terminal > Alt menu shortcuts, or `menu-mnemonics = true` in term.toml(5), turns them on: Alt+F, E, V, P and T then open the menus); it is passed on to the program (vim's `<A-p>`-style mappings, readline's `M-f`, emacs). Only the shortcuts listed in term.toml(5) (Ctrl+Shift+letters, Alt+Shift+arrows and the few Ctrl+Alt keys) are the window's. To paste use **Ctrl+Shift+V** (or Edit > Paste, or the middle button); Ctrl+Alt+V is not bound, but `[shortcuts] paste` in term.toml(5) can move it.

Tabs: **Ctrl+Shift+T** opens one in the current folder; the arrow next to it lists the profiles and any toolbox or distrobox containers. Double-click a tab (or **Ctrl+Alt+S**) to rename it; drag it to reorder, onto another dkde-term window, or out of the window into a window of its own (Tabs > Detach Tab). A tab whose bell rings while it is not showing is marked. When started without a command, the windows, tabs, splits and folders of the last session come back (at most 8 windows, 32 tabs in a window and 16 panes in a tab; a folder that is gone is replaced by the home folder). Ending the program in its last tab (typing `exit`) keeps that tab in the session.

Selecting: double-click selects a word (a path or an address is one word), triple-click a line; dragging above or below the text scrolls it. In a full-screen program that does not use the mouse (less, man, vim), the mouse wheel moves with the arrow keys.

Text: addresses in the output are underlined under the mouse and open with **Ctrl+click**, as do links programs mark (OSC 8). The right-click menu copies, pastes, opens links and more. **Ctrl+Shift+F** finds text in the scrollback, optionally matching case, whole words or a regular expression, and highlights every match (in a very long scrollback, only the newest 50 000 lines are searched, and the count says so). Files dropped on the terminal are typed as quoted paths. **Ctrl+Shift+A** selects everything, **Ctrl+Shift+K** clears the scrollback, Edit > Reset fixes a terminal a program left in a strange state, and **Ctrl+Shift+S** saves the output (as an HTML page with its colours when the name ends in .html). Edit > Copy as HTML keeps the colours of the selection. **Ctrl+Plus**, **Ctrl+Minus** and **Ctrl+0** zoom.

Pasting text that would run commands by itself (several lines without bracketed paste, sudo, control characters) asks first. View > Read-Only stops typing into a pane. View > Monitor for Activity and Monitor for Silence send a notification when a pane you are not looking at prints or goes quiet; programs can send notifications too (OSC 9, OSC 777); their title always starts with "Terminal" and the pane's name, and what the program called its notice is the first line of the text.

With shell integration (on by default for bash and zsh) the shell marks its prompts: **Ctrl+Shift+Up** and **Ctrl+Shift+Down** jump between them, and a command that ran 10 seconds or more sends a notification when it ends while you look elsewhere.

Programs can show pictures with the Kitty graphics protocol (as kitten icat, chafa, timg, yazi and ranger do); PNG and raw pixels are accepted. Sixel graphics (img2sixel, chafa, lsix, mpv) and iTerm2 inline images (imgcat, OSC 1337; PNG and JPEG, with width and height in cells, pixels or percent) are shown too; GIF, WebP and BMP only with `images-extra-formats = true`, and `images = false` turns all pictures off. When a shell marks commands (OSC 133; bash and zsh do, and so do fish and nushell), a command that ran for `notify-after` seconds (10 by default, 0 turns it off) and ends while you are looking at another window or tab raises a desktop notice with its time and exit status. Progress (OSC 9;4) and program status (OSC 7501) reports show as a mark at the front of the tab's name. A program can read the clipboard (OSC 52 with `?`, Kitty's OSC 5522) only when the profile sets `osc52-read = true`, and only while its pane is in view; each read raises a notice, and the answer comes from a copy of the clipboard's text kept for this (up to 512 KB). With `allow-resize-requests = true` a program can resize the window (CSI 8 ; rows ; columns t). Both are off by default. Right-to-left text (Arabic, Hebrew and others) is shown right to left with its letters joined, within the cells it occupies.

The default colour scheme, **linux**, is the Linux console's own palette (black, red `AA0000`, brown, light grey `AAAAAA`, bright colours at `55` and `FF`), so programs look as they do on a text console. A profile's `color-scheme` picks another (campbell, solarized, dracula and others; see Settings), and `color-background`, `color-foreground` and `color-0` to `color-15` (each `#rrggbb`) change single colours of it; Settings > Terminal > Custom colours edits them.

A profile with `mode = "dkconsole"` (**Mode** in Settings) looks and works as **dkconsole**(1) does, from dkconsole's own settings: *~/.config/dkconsole/config.toml* over */etc/dkconsole/config.toml*. Normal mode is the default. The settings used are the font and font size, colours, padding, cursor, scrollback, the status bar and corner clock, the background picture, the scroll bar, the `bind-*` keys and the `[commands]` table. The profile's font, colour scheme, cursor, padding and opacity are then not used.

By default Shift+F1 or Ctrl+Alt+H shows the keys, and Ctrl+Shift+Space or Ctrl+Shift+X starts copy mode (arrows or h j k l move, v selects, y or Enter copies, Esc leaves). An `app` command opens its program as an ordinary window. A `run` command runs as you, in your desktop session's environment, starting in your home folder; if it fails a box says so. Commands still running are ended when their tab or window closes. A key the window already uses (such as Ctrl+Alt+S) does not reach dkconsole's table.

Zoom moves a bitmap font one size at a time. Not in this mode: dkconsole's screenshots, recording, screen blanking and its own drop-down terminal, which are the desktop's; right-to-left text; characters that neither its fonts nor dkconsole can draw show as boxes. The mode applies to new tabs, and a tab falls back to normal mode, with a log line, if it cannot start. The terminal panel in other programs is always normal.

**--dropdown** shows or hides the drop-down terminal, which slides down from the top of the screen, as tall as its share of the monitor it appears on (bound to **F12** in dkde's labwc settings).

Search terms: terminal, console, shell, command line, tty, tabs, split panes, Guake, Yakuake, Quake-style drop-down, tmux-like panes, colour scheme, Linux console colours.

# CONVENTIONS
Bold represents literal commands, options, and keywords.
Italic or uppercase placeholders represent values supplied by the user.
[item] means optional; item... means repeatable; a | b means alternatives.
-- ends option processing: everything after it is an operand, never an option.
Shortcut names such as Ctrl+Shift+T are the defaults; each can be changed in the [shortcuts] table of **term.toml**(5).

# OPTIONS
**--dropdown**
: Show the drop-down terminal, or hide it when it is showing. The first use starts a dedicated process; later uses only signal it (see DROP-DOWN TERMINAL). The drop-down window does not restore the previous session. Everything on the command line before **-e** is examined for **--dropdown**.

**-e** COMMAND [ARG...]
: Run COMMAND with its arguments in the first tab instead of the shell. Everything after **-e** belongs to the command and is not examined as an option, so **--help** after **-e** is passed to the command. The command is looked up in PATH. With **-e** the previous session is not restored. The window closes with the pane when the command ends unless the profile's **close-on-exit** says otherwise.

**-h**, **--help**
: Print help to standard output and exit with status 0.

**-V**, **--version**
: Print the version to standard output and exit with status 0.

**--**
: Ends option processing.

Toolkit options that GLib and GTK understand (**--gapplication-\***, **--gtk-\***, **--gdk-\***, **--g-fatal-\***) are tolerated by the option check. Any other option that starts with **-** ends the run with status 2.

There is no option to choose a profile, a directory or a configuration file: those come from **term.toml**(5). The strings **--containers**, **--no-color** and **--rcfile** that appear in the source are arguments dkde-term itself passes to other programs (toolbox, distrobox, bash); they are not options of dkde-term.

# DROP-DOWN TERMINAL
```text
  1st  dkde-term --dropdown          later  dkde-term --dropdown
        |                                    |
   restart with libgtk4-layer-shell     connect to
   preloaded (if installed)             $XDG_RUNTIME_DIR/dkde-term-dropdown.sock
        |                                    |  write "toggle\n"
   window across top of screen  <------------+  (show / hide), then exit
   listens on the socket
```
The first **--dropdown** starts itself again with **libgtk4-layer-shell.so.0** preloaded (searched in /usr/lib/x86_64-linux-gnu, /usr/lib64, /usr/lib, /usr/local/lib and /usr/lib/aarch64-linux-gnu). On Wayland compositors that support the layer-shell protocol it becomes an undecorated surface anchored to the top, left and right edges, as high as the **dropdown-height** percent of the first monitor, in the top layer, taking the keyboard on demand. Without the library or the protocol it is an ordinary undecorated window of that size. Pressing the shortcut when it is visible and active hides it; otherwise it is shown. The preload environment is removed again before shells are started. A stale socket file is deleted at start. Bind the command to a key in your compositor (F12 in DKDE's compositor and labwc settings).

# FILES
~/.config/dkde/term.toml
: Terminal settings, edited on the Terminal page of dkde-settings. Overlaid on the system copy. See **term.toml**(5). Re-read when it changes.

~/.local/state/dkde/term-session
: The windows, tabs, splits (with proportions) and folders of the last session, one line per window (`W`), tab (`T`), split (`S`) or pane (`V`). A file without `W` lines is one window. Rewritten atomically, a few seconds after the tabs change, when the last window closes, and on SIGTERM or SIGHUP; with **restore-session = false** (the default) it is written empty; it is read back only with **restore-session = true**. Honours XDG_STATE_HOME.

$XDG_RUNTIME_DIR/dkde-term-dropdown.sock
: Control socket of the running drop-down terminal.

$XDG_RUNTIME_DIR/dkde-term-dropdown.lock
: Held (flock) by the drop-down terminal from the moment it starts until it ends. Two **--dropdown** runs in quick succession, before the first has a socket, used to start two terminals; the second now waits up to three seconds for the first one's socket, asks it to toggle and ends. The lock is released by the system when the process ends, so a crash leaves nothing to clean up.

$XDG_DATA_DIRS/dkde/term.toml
: System defaults (see **term.toml**(5)).

$XDG_DATA_DIRS/dkde/term-shell/
: Shell integration for bash (bash.sh) and zsh (zsh/.zshrc).

$XDG_DATA_DIRS/dkde/style.css
: The stylesheet shared by every DKDE program. Anything in it can be overridden in ~/.config/dkde/style.css.

~/.config/dkde/dkde.toml
: Shared appearance (dark mode, accent colour, font).

~/.config/dkconsole/config.toml, /etc/dkconsole/config.toml
: Read only by profiles with **mode = "dkconsole"**.

# ENVIRONMENT
SHELL
: The shell started when the profile has no **command** and no **-e** is given; /bin/sh when unset. bash and zsh get shell integration unless the profile turns it off.

XDG_CONFIG_HOME, XDG_STATE_HOME, XDG_DATA_DIRS, XDG_RUNTIME_DIR
: Locations of the files above. XDG_RUNTIME_DIR holds the drop-down socket.

DKDE_DATA_DIR
: When set, the system defaults and shell integration are read from this directory instead of the data directories.

ZDOTDIR
: With zsh integration the program sets ZDOTDIR to dkde's data folder and passes your own value as DKDE_USER_ZDOTDIR so your .zshrc is still read.

TERM, COLORTERM
: The programs run in the terminal always get TERM=xterm-256color and COLORTERM=truecolor. The profile's **environment** key can change them.

LD_PRELOAD, DKDE_TERM_DROPDOWN_CHILD, DKDE_TERM_OLD_LD_PRELOAD
: Used internally by **--dropdown**; removed or restored before the shell starts.

Every other variable of dkde-term's own environment is passed on to the shell.

# EXIT STATUS
Status	Meaning
0	Normal exit, and **--help** and **--version**.
1	No window could be created (the reason is logged: "cannot create the window: ...").
2	An option was not recognised (message on standard error).
other	The status GApplication returned when it could not start, for example no display.

The status of the program run inside the terminal is shown in the pane (for the close-on-exit and notification features); it is not the exit status of dkde-term.

# EXAMPLES
Open a terminal running your shell (with **restore-session = true** in **[terminal]**, the tabs and splits of the last session come back):

```sh
dkde-term
```

Run one program instead of the shell. Everything after **-e** belongs to the program, so its own options are not read by dkde-term. With the default **close-on-exit = "always"** the window closes when the program ends; set **"never"** or **"success"** in the profile to read an error message:

```sh
dkde-term -e htop
dkde-term -e tail -f /var/log/syslog
dkde-term -e ssh -p 2222 admin@example.org
```

A program name or argument with spaces is one argument when quoted for your own shell, and reaches the program unchanged:

```sh
dkde-term -e less "$HOME/Documents/My Notes.txt"
```

Ask the program for its own help or version by putting the option after **-e**; without **-e** the option is dkde-term's:

```sh
dkde-term -e ls --help
dkde-term --version
```

Show or hide the drop-down terminal (the first call starts it; later calls only toggle it). Bind this command to a key in your compositor, F12 in DKDE's settings:

```sh
dkde-term --dropdown
```

Start the first window of the day from a script and check that it could start; status 1 means no window could be created and 2 an unknown option:

```sh
dkde-term -e true || echo "dkde-term failed with status $?" >&2
```

Profiles are not options: edit *~/.config/dkde/term.toml* (see **term.toml**(5)). This adds a profile with large text, a different colour scheme, one colour of its own, and a window that stays open when the program fails; it is chosen from the arrow next to the new-tab button, or made the default with **default-profile**:

```toml
[terminal]
default-profile = "Big"
dropdown-height = 60

["profile:Big"]
font = "Monospace 14"
color-scheme = "dracula"
color-1 = "#cc3333"
close-on-exit = "success"
```

Change a key (here split-right moves to Ctrl+Shift+D, and new-tab is unbound):

```toml
[shortcuts]
split-right = "<Control><Shift>d"
new-tab = ""
```

A profile that always runs a command, here a remote shell, in a given folder:

```toml
["profile:server"]
command = "ssh myserver"
directory = "/srv"
```

**Warning:** *~/.local/state/dkde/term-session* is rewritten by dkde-term; do not edit it while a window is open. By default tabs do not come back; set **restore-session = true** in **[terminal]** (Settings > Terminal > Reopen last tabs) to have them reopened. With the default **false** the saved file is written empty.

# SECURITY
* Pasting is checked: several lines without bracketed paste, a line break that would run the text at once, **sudo** and control characters ask for confirmation unless **paste-warning = false**.
* A program can write to the clipboard with OSC 52 (**osc52**, on by default; at most 100 000 bytes) and read it only with **osc52-read = true**, only while its pane is in view, with a notice each time. The clipboard can hold passwords: leave reading off unless needed (tmux or neovim over ssh).
* **allow-resize-requests** (off) lets a program resize the window.
* Files dropped on the terminal are typed as shell-quoted paths; nothing is run.
* A folder name with control characters is never written to the session file (it would otherwise add tabs with commands at the next start).
* The profile's **command** and **environment** are run as you; do not copy a term.toml from an untrusted source.

# LIMITATIONS
* Not unique: every start creates a window (no D-Bus service).
* Fonts and colour schemes apply to new tabs; opacity and the background picture change in open tabs at once.
* **Copy mode** (Ctrl+Shift+Space, or **copy-mode** in `[shortcuts]`): select and copy with the keyboard alone. A cursor appears where the program's cursor is. The arrows or **h j k l** move it (at the top or bottom of the screen they scroll the history), **w** and **b** go by words, **0** or Home and **$** or End to the start and end of the row, **g** and **G** to the top and bottom of the history, PageUp and PageDown by a screen. **v** or Space starts a selection (and ends it when pressed again), **V** selects whole lines, and **y** or Enter copies it and leaves; Esc or **q** leaves without copying. The letters are the ones the keys type, so they follow your layout. A mouse click or a change of the window's size also ends copy mode. Keys with Ctrl or Alt are not taken by it.
* **Background picture:** Settings, Terminal, Appearance has **Background picture** (a path), **Picture fit** (cover, contain, stretch, center, tile) and **Picture strength**. The picture is drawn over the background colour and under the text; it is not drawn in dkconsole mode. See `background-image` in term.toml(5).
* Not verified: behaviour with more than one monitor for the drop-down (the first monitor is used).
* The terminal emulation is provided by libghostty-vt; features it lacks are lacking here.
* A web address that runs to the last column of a row is not opened by Ctrl+click without asking, because the screen may have wrapped it and only the row is read; the question shows the address as read so it can be checked.
* A bare **-e** with no command starts the shell as without it. A command that cannot be started makes the program exit with status 1 and writes the reason only to the log (and nothing at all is shown in the window); a tab or split that cannot start its shell is not opened, also with only a log line.
* Windows line ends in pasted text (CR LF) are turned into plain line ends, so each line is one Enter. A paste of more than 4 MB is refused whole with a notice, and while the program's input is backed up (the child does not read), typed keys are dropped.
* Selecting text copies it to the clipboard (not only the primary selection) while **copy-on-select** is true, replacing what was there; set it false to copy only with Ctrl+Shift+C. Only the first 32 addresses of a row are made links.
* Save Output writes the output of the tab it was asked for, and nothing if that tab was closed while the dialog was open.
* The terminal is a drawing area: screen readers do not receive its text. The default colour scheme uses the Linux console colours, whose dark blue, red and magenta have low contrast on black; choose another scheme in Settings for better contrast.
* Colour values from the theme (**[theme.terminal]**) fill in any **color-scheme** and **color-** keys a profile leaves out, before the built-in defaults apply.
* The terminal library's complaints about unusual input are logged only for the first twenty, so output of binary data does not fill the log.
* Two **--dropdown** commands issued within the same instant, before the first process is listening, can start two drop-down windows.

# TROUBLESHOOTING
The terminal closes at once
: With **close-on-exit = "always"** a pane closes when its program ends, including a failing command. Set **"never"** or **"success"** to read the error.

Nothing happens at --dropdown
: Without gtk4-layer-shell a normal window appears. A warning "cannot restart with gtk4-layer-shell" means the re-execution failed.

Colours look different from a text console
: The default scheme **linux** matches the console. Another scheme or **color-N** overrides in the profile change it.

A colour key has no effect
: Values must be **#rrggbb** or **rgb(r, g, b)**; anything else is silently ignored and the scheme's colour stays.

A shortcut does not work
: "[shortcuts] ACTION = "..." is not a shortcut; using the default" is logged for an invalid GTK accelerator string (e.g. "<Control><Shift>d").

# SEE ALSO
**term.toml**(5), dkde-settings(1), dkde-help(1), dkconsole(1)

# VERSION
Describes dkde-term from DKDE 0.3.9-rc13 plus unreleased work. Licence GPL-2.0-or-later. Project: https://github.com/BearzRobotics/dkde
