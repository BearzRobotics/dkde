% DKDE-WM(1) Version 0.3.9-rc31 | DKDE Manual
% dkde
% 2026

# NAME
dkde-wm - DKDE's own X11 window manager (experimental)

# SYNOPSIS
**dkde-wm**

**dkde-wm** [**-h** | **--help**] [**-V** | **--version**]

# DESCRIPTION
A window manager for X11 (Xorg or XLibre), written against plain XCB. It arranges, moves, resizes, focuses and switches between the windows of X11 programs, publishes the desktop information that taskbars and pagers need, and runs the keyboard shortcuts of the DKDE desktop. It is the X11 counterpart of **dkde-compositor**(1), which does the same on Wayland. Search terms: X11 window manager, Xorg, XLibre, EWMH, tiling, snap, virtual desktops, workspaces, hotkeys, window frames, title bar.

It is a package of its own (**src/xwm**), built with the rest of DKDE or alone. It does no compositing: shadows, fades, blur, the cube and colour filters come from **dkde-xcomp**(1), the compositing manager that **dkde-session --x11** starts next to it. It shares its layout, shortcut, rule and settings code with **dkde-compositor**, so the same **compositor.toml**(5) applies. Only one window manager can run on an X display; if another one holds it, dkde-wm says so and exits.

Start a session with **dkde-session --x11**(1); starting dkde-wm by hand on a test display works too (see EXAMPLES).

```text
   keyboard, mouse                X clients (programs)
        |                                |
        v   key grabs, button grabs      v   map / configure requests
   +--------------------------------------------+
   |                  dkde-wm                   |  <-- compositor.toml (watched)
   +--------------------------------------------+  <-- dkde.toml (accent, font)
        |  EWMH properties, frames, focus        |
        v                                        v
   dkde-panel, taskbars                   _DKDE_COMP_ACTION message
   (clients of EWMH)                              |
                                                  v
                                            dkde-xcomp (effects)
```

**Windows and frames.** A window that draws its own frame (GTK's client-side decorations, or Motif hints asking for no decoration) is left alone: DKDE's programs draw their own title bars. Any other window is put in a frame drawn by dkde-wm: a title bar with the window's title and minimize, maximize and close buttons, and a 4 px edge to resize from. The bar uses the accent colour from **~/.config/dkde/dkde.toml** (**[appearance]** **accent**, **dark**, **font**) while the window has the focus and grey (dark grey with **dark = true**) otherwise; a change of accent, dark mode or font in Settings applies at once. Dragging the title bar moves the window, a double click maximizes or restores it, and the edges and corners resize. Frames are drawn with cairo and pango. A window's minimum and maximum size (WM_NORMAL_HINTS) are kept, and one that cannot change size floats.

**Moving and workspaces.** Windows float by default; **Super+T** switches the workspace to tiling and back. **Super+Shift+T** cycles the arrangement (master and stack, columns, rows, bottom stack, grid, monocle); **Super+H/J/K/L** moves focus between tiles, with Shift swaps places, **Super+Shift+Return** makes a window the master and **Super+Ctrl+H/L** resizes it. **Alt+left-drag** moves a window and **Alt+right-drag** resizes it from the nearest corner. **Super+1** to **Super+9** switch workspace, **Super+Shift+1** to **9** carry the focused window, **Alt+F4** closes, and **Super+Left/Right/Up/Down** snap to halves. Tapping **Super** alone runs **dkde-panel msg toggle-menu** (the Start menu). The complete default shortcut list is in **compositor.toml**(5).

**Shared with the Wayland compositor.** It follows **dkde-compositor** for everything that needs no compositing: **[[rules]]** (matched on WM_CLASS instance or class and the title), **placement** (cascade, center, smart, pointer), **snap-windows** (dragged windows meet the edges of the screen and of other windows), edge snapping while dragging, remembered window sizes (**remember-geometry**), the key actions **put**, **sticky**, **above**, **below**, **show-desktop**, **group**, **next-tab**, **prev-tab**, tab groups (a coloured strip above the group's window, made of small windows of dkde's), mouse gestures (Super and the right button; **[effects] gestures** and **[gestures]**), **focus = "follow"** (focus follows the mouse, without raising), and window opacity (**inactive-opacity**, **trailfocus**, **opacify**, **opacity-up**, **opacity-down** and a rule's **opacity**), which is set as _NET_WM_WINDOW_OPACITY for a compositing manager (**dkde-xcomp**(1), or picom) to apply.

**Roll-up and hot corners.** The **rollup** action (Super+Shift+R) makes the focused window **[windows] rollup-height** pixels high (16 to 120; its program's minimum height is ignored while it is rolled up) and the same action restores it; a fullscreen window is not rolled. With a **[corners]** table in compositor.toml, dkde-wm looks at the pointer ten times a second and runs the action of the screen corner (**top-left**, **top-right**, **bottom-left**, **bottom-right**) that the pointer has stayed in for **delay-ms** (within 3 pixels of the very corner; once per visit; a corner that touches another screen does not count). It wakes only while a corner is set.

**Shake to find the pointer** (**[input] shake_to_find**, **shake_size**): while the mouse is shaken hard the pointer is hidden and a large arrow follows it, then shrinks away. It is a plain arrow, not the pointer theme's.

**Client-drawn shadows.** A window that keeps an invisible margin for its own shadow and resize edges (**_GTK_FRAME_EXTENTS**, as GTK programs do while something composites) is placed, snapped and maximized by what is seen of it, and can be resized by dragging in that margin.

**Effects.** dkde-wm sends the key actions **zoom-in**, **zoom-out**, **zoom-reset**, **zoom-window**, **next-filter**, **show-pointer** and **lens** to **dkde-xcomp** as a **_DKDE_COMP_ACTION** ClientMessage on the root window; when no compositing manager owns **_NET_WM_CM_S0** it logs once that you need to start one. Scale, Expo, the switcher's previews, wobbly windows, fire, painting and the shelf are only in the Wayland compositor: their actions do nothing here and dkde-wm says so once in its log.

**Standards.** ICCCM (delete and take-focus protocols, WM_STATE, WM_NORMAL_HINTS, synthetic ConfigureNotify) and EWMH: _NET_SUPPORTED, _NET_SUPPORTING_WM_CHECK, _NET_CLIENT_LIST and _NET_CLIENT_LIST_STACKING, _NET_ACTIVE_WINDOW, _NET_NUMBER_OF_DESKTOPS, _NET_CURRENT_DESKTOP, _NET_DESKTOP_NAMES, _NET_DESKTOP_GEOMETRY, _NET_DESKTOP_VIEWPORT, _NET_WORKAREA, _NET_WM_DESKTOP, _NET_WM_STATE (fullscreen, maximized, hidden, above, skip-taskbar), window types (dock, desktop, dialog), _NET_WM_STRUT and _NET_WM_STRUT_PARTIAL, _NET_CLOSE_WINDOW and _NET_WM_MOVERESIZE, so taskbars written for EWMH work. It also answers a private **_DKDE_SNAP_REGION** ClientMessage on the root window (sent by **dkde-snap**(1)'s snap assist) to put the focused window in a region.

# OPTIONS
Only the first argument is examined.

**--help**, **-h**
: Print usage to standard output and exit with status 0.

**--version**
: Print **dkde-wm VERSION** to standard output and exit with status 0. (**-V** is accepted too.)

Any other argument, whether or not it starts with a dash, is reported as **dkde-wm: unknown option ARG** on standard error and ends the program with status 2. dkde-wm takes no operands.

# ENVIRONMENT
**DISPLAY**
: The X display to manage. Without it, or when it cannot be reached, dkde-wm exits with status 1.

**DKDE_COMPOSITOR_CONFIG**
: The settings file, instead of **$XDG_CONFIG_HOME/dkde/compositor.toml** or **~/.config/dkde/compositor.toml**. See **compositor.toml**(5).

**DKDE_DEBUG**
: Any value: log the events handled (map, configure, unmap, destroy requests and client messages).

**XDG_CONFIG_HOME**, **XDG_STATE_HOME**, **HOME**
: Where **dkde.toml**, **compositor.toml** and the remembered window sizes live.

**DKDE_SESSION_COMPOSITOR**, **DKDE_SESSION_PID**
: Set by dkde-wm for the programs it starts: **dkde-wm** and its process id. **dkde-settings**(1) uses them to find the configuration and to log off (SIGTERM ends the session). They are set, not read.

# FILES
**~/.config/dkde/compositor.toml**
: Watched: a change (from dkde-settings or an editor) applies at once, including the desktops, the shortcuts and the keyboard layout (**[input]** layout, variant, options and key repeat, through **setxkbmap** and **xset**). Settings: **[windows]**, **[workspaces]**, **[keys]**, **[[rules]]**, **[gestures]**, **[effects]**; see **compositor.toml**(5). **[input]** natural_scrolling, tap_to_click and pointer_speed do not apply; X11 input is set with **xinput**. If **DKDE_COMPOSITOR_CONFIG** is set, that file.

**~/.config/dkde/dkde.toml**
: **[appearance]** **accent** (#rrggbb), **dark** (boolean) and **font** (a Pango font description, up to 96 bytes) for the frames. Watched; a missing file or a bad value keeps the defaults (accent #3584e4, light).

**~/.config/dkde/developer.toml**
: **[developer]** **log-level** and **log-files**; with log files on, standard error also goes to **$XDG_STATE_HOME/dkde/dkde-wm.log**.

**~/.local/state/dkde/window-geometry**
: Remembered sizes and places of floating windows, shared with dkde-compositor.

# EXIT STATUS
| Status | Meaning |
|---|---|
| 0 | Normal exit: SIGTERM or SIGINT, the X connection ended, or **--help** or **--version** was printed. |
| 1 | Cannot connect to the X server (**cannot connect to the X server (is DISPLAY set?)**), or another window manager is already running (**another window manager is already running**). |
| 2 | An argument was given that is not **--help**, **-h**, **--version** or **-V**. |

# SIGNALS
| Signal | Behavior |
|---|---|
| SIGTERM, SIGINT | End the session: windows hidden on other workspaces or minimized are shown again so the next window manager can find them, then dkde-wm exits. Settings' Log Off sends SIGTERM to **DKDE_SESSION_PID**. |
| SIGCHLD | Ignored (children are never waited for, so they do not become zombies). |
| SIGHUP | Re-read **compositor.toml** and the look (**dkde.toml**) now, as **dkde-reload**(1) asks; it works also when the file cannot be watched. The program keeps running. |

# MONITORS AND FRAMES
With RandR each monitor has its own work area (a panel reduces only the monitor it stands on), new windows open on the monitor the pointer is on, and tiling, maximize, fullscreen and snap act per monitor. Dragging a window onto another monitor moves it there. The screen follows XRandR changes: windows are laid out again and floating windows pulled back onto their monitor. Workspaces are shared by all monitors.

# LOGS AND DIAGNOSTICS
Messages go to standard error with a time stamp and the prefix **dkde-wm:**; under **dkde-session --x11** that is **~/.local/state/dkde/session.log**. At start, and whenever RandR reports a change, it writes the screen size and one line per monitor (size, position, work area). Send that file with the output of **xrandr --verbose** when a multi-monitor layout misbehaves.

**dkde-wm: cannot connect to the X server (is DISPLAY set?)**
: There is no X server at **DISPLAY**, or you are not allowed to use it. Check **echo $DISPLAY** and **xauth**.

**dkde-wm: another window manager is already running**
: Only one client can select substructure redirection on the root. Stop the other one (or use **xprop -root _NET_SUPPORTING_WM_CHECK** and **xprop -id ID _NET_WM_NAME** to see which).

**dkde-wm: PATH: MESSAGE**
: A problem with **compositor.toml**; see DIAGNOSTICS in **compositor.toml**(5).

**dkde-wm: [input] layout X: only letters, digits and ,:()+-. are accepted**
: The keyboard layout contained characters that are not allowed to reach the shell.

**dkde-wm: unknown key name in a shortcut: NAME**
: A **[keys]** entry names a key that X does not know.

**dkde-wm: that action is a visual effect: start dkde-xcomp ...**
: A key such as Super+= or Super+Ctrl+F needs the compositing manager.

# EXAMPLES
Try it on a scratch display, without touching your session (needs **Xvfb** and **xterm**; the display number is a placeholder):

```text
Xvfb :77 -screen 0 1280x800x24 &
DISPLAY=:77 dkde-wm &
DISPLAY=:77 xterm &
```
Stop it with **kill** of the PID you started; SIGTERM shows the hidden windows again before exit. Do not run this on your real display while another window manager is running.

Use a copy of the settings, leaving your own file alone:

```text
DKDE_COMPOSITOR_CONFIG=$HOME/wm-test.toml DISPLAY=:77 dkde-wm
```

# SECURITY CONSIDERATIONS
Like any X11 window manager it sees every window's properties, and any X client can read the keyboard or the screen; dkde-wm does not change that. **exec** shortcuts run commands as you, so protect **compositor.toml**. Keyboard layout, variant and options from the file are passed to **setxkbmap** through the shell only if they contain nothing but letters, digits and ,:()+-. and the layout is quoted.

# CONCURRENCY AND ATOMICITY
Single-threaded. The settings file is re-read as a whole; after a syntax error, or while the file is missing, the settings in use stay (**compositor.toml**(5)). A restart of dkde-wm adopts the windows that already exist.

# COMPATIBILITY
Linux with an X server that has the RandR extension (without it a single screen is used and logged **(no RandR)**). Needs libxcb, libxkbcommon, cairo and pango. The panel runs on X11 under dkde-wm through EWMH (bars are dock windows with struts, the wallpaper is a desktop window). Experimental: not tested on real hardware with several monitors (a unit test and a single screen only), no per-monitor workspaces.

# LIMITATIONS
**[input]** pointer settings are not applied. No effects without **dkde-xcomp**. Scale, Expo, the Alt+Tab previews, wobbly windows, the shelf, fire and paint do not exist on X11.

# TROUBLESHOOTING
**Shortcuts do nothing**
: Another program may have grabbed the key, or the key name in **[keys]** is wrong (look for **unknown key name** in the log). Edit the file and save; it is applied at once.

**Windows have no title bar**
: Programs that draw their own bar (GTK, DKDE's programs) are not framed; this is intended.

**Opacity settings have no effect**
: dkde-wm only sets _NET_WM_WINDOW_OPACITY; **dkde-xcomp** (or picom) must be running to apply it.

# SEE ALSO
dkde-compositor(1), dkde-xcomp(1), dkde-reload(1), dkde-session(1), dkde-panel(1), dkde-snap(1), compositor.toml(5)

# COPYRIGHT
SPDX-License-Identifier: GPL-2.0-or-later

# AVAILABILITY
Source code and issue tracker: https://github.com/BearzRobotics/dkde

# VERSION
This manual describes dkde-wm 0.3.9-rc31 and the unreleased work after it.
