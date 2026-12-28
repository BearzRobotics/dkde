% DKDE-COMPOSITOR(1) Version 0.3.9-rc32 | DKDE Manual
% dkde
% 2026

# NAME
dkde-compositor - DKDE's own Wayland compositor: window manager, display server and session host for the DKDE desktop

# SYNOPSIS
**dkde-compositor** [**-h** | **--help**] [**-V** | **--version**]

**dkde-compositor**

**dkde-compositor** **--kiosk** *COMMAND*

**dkde-compositor** **--app** *COMMAND*

# DESCRIPTION
A Wayland compositor on wlroots, for the DKDE desktop. It draws the screen, arranges windows (Wayland programs draw their own title bars; X11 programs get one from the compositor, see **TITLE BARS OF X11 PROGRAMS**), handles keyboard, mouse, touchpad and tablet input, and is the program every other graphical program of the session connects to. Search terms: window manager, display server, Wayland compositor, tiling, floating windows, snap to edge, virtual desktops, workspaces, screen lock host, Alt+Tab switcher, desktop effects, compiz.

It is a package of its own (**src/compositor**), built with the rest of DKDE or alone. It runs from a text console on DRM/KMS through seatd (or logind), nested inside another Wayland (or X11) session, or headless (**WLR_BACKENDS=headless**). It is the compositor that **dkde-session**(1) and the login screen run by default; **labwc** is the backup, used when this is not installed, fails as it starts, or is chosen. Ctrl+Alt+F1 to F12 switch consoles.

It serves xdg-shell (windows), layer-shell (the panel, wallpaper, launchers), foreign-toplevel management (the taskbar), ext-workspace, screencopy and ext-image-copy-capture (screenshots and recording), output management (**wlr-randr**, Settings > Display), session lock (swaylock, gtklock), idle notification, virtual keyboard and pointer, shortcut inhibiting, pointer constraints, tablets, input methods, security context (sandboxes), fractional scale, cursor shape, primary selection, and Xwayland (X11 programs, started when the first one connects).

```text
   keyboard, mouse,          +--------------------+        screens
   touchpad, tablet  ------> |  dkde-compositor   | ----> (DRM/KMS, nested
   (libinput, seatd)         |  wlroots, scene    |        window, headless)
                             +----+----------+----+
        Wayland clients           |          |          Xwayland (on demand)
   dkde-panel, apps, lock  <------+          +------>   X11 programs
   screen, screenshot tools
```

Windows float by default; **Super+T** switches to tiling (one master window on the left, the others stacked on the right) and back. **Super+Shift+T** cycles the arrangement (master and stack, columns, rows, bottom stack, grid, monocle); **Super+H/J/K/L** moves focus between tiles, with Shift swaps places, **Super+Shift+Return** makes a window the master and **Super+Ctrl+H/L** resizes it. **Alt+left-drag** moves a window, **Alt+right-drag** resizes it from the nearest corner. **Super+1** to **Super+9** switch workspace (virtual desktop), **Super+Shift+1** to **9** carry the focused window. The Super key alone opens the Start menu, **Super+E** opens the file manager, **Super+I** opens Settings, and the snap and window shortcuts of **dkde-snap**(1) work. Dragging a window to a screen edge snaps it. Settings and shortcuts are in **compositor.toml**(5), which lists every built-in shortcut.

Beyond the basics it manages windows with per-program rules, smart placement and edge magnetism, **put** (corner, edge or centre), sticky, above and below, show-desktop, per-window opacity, tab groups, a shelf for small thumbnails, and mouse gestures. Optional desktop effects, all off until switched on (Settings > Effects or **[effects]**), include window animations, Scale and Expo overviews, an Alt+Tab switcher with previews (strip or ring), and, with wlroots' GLES2 renderer, colour filters, a screen magnifier and lens, wobbly windows, blur, a desktop cube, motion blur, snow, water, fire and drawing on the screen. See **EFFECTS** below and **compositor.toml**(5).

# STARTUP AND THE SESSION PROGRAMS
After it is listening (it prints **dkde-compositor running on WAYLAND_DISPLAY=...** to its log) the compositor sets **WAYLAND_DISPLAY**, **DISPLAY** (the Xwayland display, when offered), **DKDE_SESSION_COMPOSITOR=dkde-compositor** and **DKDE_SESSION_PID** for the programs it starts, so **dkde-settings**(1) edits this file (shortcuts, desktops, keyboard, touchpad) and Log Off can end the session by sending SIGTERM to that process.

It then runs one shell script, either the built-in one or yours (see FILES), which starts the session programs:

```text
  dkde-compositor
   +-- sh dkde-autostart.XXXXXX   (or ~/.config/dkde/autostart)
        +-- loop: dkde-panel; sleep 1    restarts the panel while the session
        |                                lives
        +-- sh ~/.config/dkde/display.sh (if the file exists) display layout
        +-- loop: dkde-idle              stops trying after 5 quick failures
        |                                and sends a "Screen lock" warning
        +-- dkde-polkit                  only if pkexec is installed
        +-- pipewire, wireplumber,       only if pipewire is installed and no
            pipewire-pulse               socket exists yet (sound)
```
**dkde-session**(1) starts the compositor; the panel starts input methods and the freedesktop autostart apps itself (see **dkde-panel**(1)).

Output settings (resolution, scale, rotation, position) chosen with **wlr-randr** or Settings > Display are remembered by screen (connector, make, model, serial) for as long as the compositor runs, so a screen that comes back after a switch to another console is restored. They are not stored on disk by the compositor; **~/.config/dkde/display.sh**, when it exists (the display settings of dkde-settings use it), is run at sign-in by the built-in autostart script.

# TITLE BARS OF X11 PROGRAMS
Programs that run as root (**gparted** through pkexec) may open windows on the Xwayland display: the compositor adds root to its access list when Xwayland is ready. Root can already do anything the user can, so this grants it nothing new.

A program running through Xwayland (VLC, xterm and other older programs) expects the window manager to draw its title bar. The compositor draws one above the window: the title, then **minimize**, **maximize** or restore, and **close**. Its colours and font are the desktop's (**[appearance]** in **~/.config/dkde/dkde.toml**, as for **dkde-wm**(1)), and a change there applies at once.

Dragging the bar moves the window (a maximized or tiled window is let out under the pointer); a double click maximizes or restores it. The window is resized by taking hold just outside its left, right or bottom edge, a bottom corner, or the top of the bar (nothing is drawn there; not while maximized). Alt+drag works on the bar as on the window. Maximizing, snapping, tiling and the placement of new windows count the bar, a new window never starts with its bar above the screen, and a window cannot be dragged there. **Super+Shift+R** hides the content and leaves the bar (at once, without the rolling animation Wayland windows have).

There is no bar on: a program that asks for none (**_MOTIF_WM_HINTS**, as GTK programs with their own title bars do), menus, tooltips and other override-redirect windows, windows of type splash, dock, desktop, menu, notification, combo or drag-and-drop, a fullscreen window, and anything under **--app**. A Wayland window never gets one.

# SANDBOXED PROGRAMS AND THE LOCK SCREEN
A program connected through the security-context protocol (as a sandbox such as Flatpak does for its programs) is not offered screen capture (screencopy, ext-image-copy-capture), virtual keyboard or pointer, output management, window or workspace management, layer shell, session lock, data-control and gamma-control, input method, or the security-context protocol itself. Every other program is trusted with all of them: a program that runs unsandboxed under your account can record the screen and type into other windows.

While the screen is locked, only real keyboards and pointers reach it. What **wtype**, an on-screen keyboard or another virtual device sends is dropped, so an on-screen keyboard cannot be used to unlock. No shortcut action runs while locked, and a lock client that dies leaves the screen locked.

# OPTIONS
**--app** *COMMAND*
: Used by **dkde-run**(1): start only *COMMAND* (a shell command line), with its windows filling the screen (maximized; fullscreen only when the program itself asks) and X11 programs supported. The only shortcuts are Alt+Tab, Alt+Shift+Tab, Alt+F4, Shift+F8 (Settings on the Audio page) and the **[keys]** of **compositor.toml**. The compositor's own log is not redirected to the file the developer settings name, because what the program prints belongs to the terminal it was started from.

**--kiosk** *COMMAND*
: For a login screen: start only *COMMAND*, with no shortcuts (the settings add none either), no X11 programs and no moving windows with Alt. Console switching still works. *COMMAND* ends the compositor with **kill "$DKDE_SESSION_PID"**. **--kiosk** and **--app** with the same command differ only in that **--app** keeps X11 and a few shortcuts; the last one given wins.

**-h**, **--help**
: Print the help to standard output and exit with status 0.

**-V**, **--version**
: Print **dkde-compositor VERSION** to standard output and exit with status 0.

Options are read left to right; **--help** or **--version** end processing at once. **--kiosk** or **--app** need the following word as the command; given as the last word they are reported as an unknown option. Arguments that do not start with a dash are ignored. **--** is not special.

# ENVIRONMENT
**WAYLAND_DISPLAY**, **DISPLAY**, **DKDE_SESSION_COMPOSITOR**, **DKDE_SESSION_PID**
: Set by the compositor for the programs it starts (not read).

**DKDE_COMPOSITOR_CONFIG**
: The settings file, instead of **$XDG_CONFIG_HOME/dkde/compositor.toml** or **~/.config/dkde/compositor.toml**. Highest precedence; see **compositor.toml**(5).

**DKDE_DEBUG**
: Any value: log at debug level (the same as Settings > For developers).

**DKDE_DEBUG_AREAS**
: Comma or space separated area names (**pointer, keyboard, windows, compositing, startmenu, login**): extra detail messages for just those parts, instead of the **debug-areas** list in **developer.toml**. Re-read every couple of seconds.

**DKDE_NO_AUTOSTART**
: Any value: start no session programs (used by tests).

**DKDE_NO_XWAYLAND**
: Any value: do not offer Xwayland.

**DKDE_OUTPUT_SIZE**
: **WIDTHxHEIGHT**. The size of an output that has no modes of its own (the headless backend), as **dkde-run --inline** measures the terminal.

**DKDE_TTY**
: When set, key repeat of virtual keyboards is switched off (used by **dkde-run --inline**).

**WLR_BACKENDS**, **WLR_RENDERER**, **WLR_*** , **XKB_DEFAULT_***, **XDG_RUNTIME_DIR**, **XDG_CONFIG_HOME**, **XDG_STATE_HOME**, **HOME**
: Read as described in the wlroots, xkbcommon and XDG documentation. The effects marked GLES need **WLR_RENDERER=gles2** (the default on real hardware); with **pixman** they switch themselves off and the log says so. Variables in **~/.config/labwc/environment** (or under **XDG_CONFIG_HOME**) are read too, and fill in variables that are not already set. A wayland socket cannot be created without **XDG_RUNTIME_DIR**.

# FILES
**~/.config/dkde/compositor.toml**
: Settings; every key is optional and a wrong value is reported and replaced by its default. Watched for changes; **kill -HUP** reads it again. Fully documented in **compositor.toml**(5). A short taste:

    [windows]
    layout = "floating"       # or "tiling"
    placement = "smart"
    [workspaces]
    count = 4
    [keys]
    "W-Return" = "exec dkde-term"
    [[rules]]
    app_id = "mpv"
    floating = true

**~/.config/dkde/autostart**
: A shell script (run as **sh PATH**) that replaces the built-in session programs when it is readable. It is run once, with **DKDE_SESSION_PID** set; keep the panel and **dkde-idle** in it if you still want them. Not read under **--kiosk** (the kiosk command runs instead).

**$XDG_RUNTIME_DIR/dkde-autostart.XXXXXX**
: The built-in script, written under a new name at each start (the X's are made up by **mkstemp**; falls back to **/tmp** when XDG_RUNTIME_DIR is unset or has a quote in it) and removed when it has run. Nothing to edit: put your own script in *~/.config/dkde/autostart* to replace it.

**~/.config/dkde/developer.toml**
: **[developer]** **log-level** (**error, warn, info, debug**), **log-files** and **debug-areas**. With log files on, standard error also goes to **$XDG_STATE_HOME/dkde/dkde-compositor.log** (at 4 MiB, checked every minute, the newest part goes to **.1** and the file is emptied). Written by Settings > For developers.

**~/.local/state/dkde/window-geometry**
: Remembered window sizes and places (see **[windows] remember-geometry**).

**$XDG_RUNTIME_DIR/dkde-compositor-test.DISPLAY.sock**
: Only in a build made with **-Dtest-ipc** (never a release): a socket for tests to ask what windows exist and to wait for animation to settle, readable only by the same user. A normal build creates no such socket, and the **DKDE_TEST_SOCKET** variable is not set.

# EFFECTS
Each is a key in **[effects]** (true or false unless noted) and a switch in Settings > Effects. GLES: needs the GLES2 renderer. Shortcut keys are in **compositor.toml**(5).

**animations**, **animation-ms**
: Windows fade and grow when opened or restored, shrink when minimized, and fade when closed (parts need GLES). 50 to 2000 ms.

**scale**, **expo**
: Super+W shows every window of the workspace at once (click one or press Return, Escape leaves); Super+Shift+E shows every workspace as a tile (click a tile, or drag a window onto another tile).

**switcher** = "strip", "ring" or "coverflow"
: Alt+Tab shows window previews; Tab steps, Shift+Tab goes back, letting go of Alt goes to the window in front, Escape cancels.

**trailfocus**, **opacify**
: Windows further back in the focus order are more see-through; windows on top of the one the pointer is over turn see-through.

**shelf**, **groups**, **gestures**
: Super+Shift+S shrinks the window to a thumbnail at the bottom right (click it to bring it back). Super+G groups a window with the one below it into tabs (Super+] and Super+[ switch, Super+G again leaves). Holding Super and dragging with the right button draws a gesture; the defaults are L workspace-prev, R workspace-next, U maximize, D show-desktop, and **[gestures]** adds more.

**filter**, **zoom**, **lens**, **wobbly**, **blur**, **motion-blur**, **cube** (GLES)
: A whole-screen colour filter (negative, grayscale, sepia, high-contrast, protanopia, deuteranopia, tritanopia; Super+Ctrl+F steps through them); Super+= / Super+- / Super+0 magnify around the pointer; Super+M a magnifying lens; windows swing like jelly when dragged, snapped or maximized; translucent windows lie on a blurred background; a faint trail behind moving things; switching workspaces turns a cube (three to nine workspaces).

**snow**, **water**, **fire**, **paint** (GLES)
: Snow over the desktop; ripples from the pointer; Super+Shift+F flames at the pointer; Super+Shift+P draws on the screen (Escape stops, Super+Shift+C wipes). Super+P draws a ring around the pointer to find it.

# EXIT STATUS
| Status | Meaning |
|---|---|
| 0 | Normal exit: the session ended (SIGTERM, SIGINT, the **quit** action, the backend going away), or **--help** or **--version** was printed. |
| 2 | An option that starts with a dash is not recognised, or **--kiosk** or **--app** has no command after it. A short message is written to standard error. |
| 1 | The compositor could not start (no backend such as no DRM device or seat, no renderer, no allocator, a protocol could not be created, no socket, or the backend failed to start). Zig prints the name of the failing step (for example **error: NoBackend**) with a stack trace to standard error, and the wlroots log says why. |

# SIGNALS
| Signal | Behavior |
|---|---|
| SIGHUP | Read **compositor.toml** again and apply it (the keyboard, shortcuts, rules, effects, desktops). |
| SIGTERM, SIGINT | End the session cleanly: clients are disconnected, then the compositor exits with status 0. Settings' Log Off sends SIGTERM to **DKDE_SESSION_PID**. |

# EXAMPLES
**A private headless test.** This is how the project's own tests run the compositor. It draws on no screen, reads no input device, starts none of the session programs and touches nothing of your desktop; every folder is private and disposable.

    t=$(mktemp -d) && mkdir -m 700 "$t/run"
    env XDG_RUNTIME_DIR="$t/run" HOME="$t" XDG_CONFIG_HOME="$t/config" \
        XDG_STATE_HOME="$t/state" WLR_BACKENDS=headless \
        WLR_LIBINPUT_NO_DEVICES=1 WLR_RENDERER=pixman LIBSEAT_BACKEND=noop \
        DKDE_NO_AUTOSTART=1 DKDE_NO_XWAYLAND=1 DKDE_OUTPUT_SIZE=1280x720 \
        dkde-compositor 2>"$t/compositor.log" &
    pid=$!
    sleep 1; ls "$t/run"; grep running "$t/compositor.log"

The second command lists a **wayland-0** socket (and its **.lock** file), and the log contains **dkde-compositor running on WAYLAND_DISPLAY=wayland-0**. A Wayland program can now be pointed at it, still without touching the real session:

    WAYLAND_DISPLAY=wayland-0 XDG_RUNTIME_DIR="$t/run" dkde-term

(this one opens its window inside the headless output, which nothing displays). Stop the test with **kill "$pid"** (SIGTERM, exit status 0) and remove it with **rm -r "$t"**. **WLR_RENDERER=pixman** is the safe choice for tests; the GLES effects then switch themselves off and the log says so.

**Starting one program with nothing else.** On a text console (not inside a desktop), with seatd or logind running, only the command runs, filling the screen. When it ends the compositor ends:

    dkde-compositor --app 'dkde-term'

**--kiosk** is the same without shortcuts or X11 programs, as the login screen uses it (see **dkde-greeter-session**(8)):

    dkde-compositor --kiosk 'dkde-greeter-start'

Warning: from a text console these take over the display and the keyboard of that console. Ctrl+Alt+F1 to F12 still switch consoles, and **--app** also leaves with Alt+F4 when the program has the focus.

**Nested for a trial.** Started from a terminal inside a running Wayland (or X11) desktop, the compositor opens as a window and needs no seat. Use a private settings file so your real one is untouched:

    DKDE_COMPOSITOR_CONFIG=/tmp/trial.toml DKDE_NO_AUTOSTART=1 dkde-compositor

where */tmp/trial.toml* holds, for example, **[windows]** **layout = "tiling"** (see **compositor.toml**(5)). Without **DKDE_NO_AUTOSTART** this would also start a second panel and the other session programs inside the window.

**Applying a changed settings file** to the compositor of the current session, without signing out:

    kill -HUP "$DKDE_SESSION_PID"

(**DKDE_SESSION_PID** is set in programs the compositor started, such as a terminal opened from the panel.) Messages about wrong keys are written to the compositor's log. This changes the real session; it only re-reads the file.

**A session autostart of your own** replaces the built-in one, so it must start the panel and the idle watcher too. Save it as *~/.config/dkde/autostart*:

    #!/bin/sh
    while true; do dkde-panel; sleep 1; done &
    while true; do dkde-idle; sleep 2; done &
    command -v pkexec >/dev/null && dkde-polkit &
    dkde-term &

Warning: this file is run at every sign-in; a mistake in it can leave a session with no panel. Remove or rename it from a text console to return to the built-in programs.

**Asking what it is.**

    dkde-compositor --version     # prints "dkde-compositor VERSION", exit 0
    dkde-compositor --bogus       # message on standard error, exit 2

# DIAGNOSTICS
The log is wlroots-style text on standard error: **dkde-compositor VERSION starting (log level LEVEL)**, **output NAME added: WxH at MHz, scale S**, **dkde-compositor running on WAYLAND_DISPLAY=wayland-N**, settings messages as described in **compositor.toml**(5), and for developers **DKDE_DEBUG=1** adds debug lines. Messages worth knowing:

**effects: not using the GLES renderer; zoom and colour filters are off**
: The renderer is pixman. Start with **WLR_RENDERER=gles2** (needs working GL or GLES) if you want the GLES effects.

**output NAME: the saved mode was refused; trying its preferred one**
: The remembered mode did not work; the screen's preferred mode is used.

**output NAME added: ..., COULD NOT BE TURNED ON**
: The screen could not be enabled. Check cables, then **wlr-randr**.

**error: NoBackend**, **NoSocket**, **BackendStart**
: Printed on exit status 1. **NoBackend**: no DRM device, seat or parent display. Run from a console with seatd running, or nested inside another Wayland session. **NoSocket**: **XDG_RUNTIME_DIR** is missing or not writable. **BackendStart**: the backend (for DRM, usually seat access or a busy GPU) refused to start; see the lines above the error.

# SECURITY CONSIDERATIONS
The compositor trusts every client that is not marked as sandboxed (see above). Shortcuts and **autostart** run commands as the user; protect **~/.config/dkde/** accordingly. **exec** shortcuts whose command does not start with **dkde-** run with their output discarded so they cannot write into the compositor's log. The test socket exists only in test builds and is for the same user only.

# RESOURCE USAGE
Memory and CPU depend on the number and size of outputs and windows and on the effects enabled; the effects (blur, cube, motion blur, water, wobbly) cost GPU time. Not measured for this page. Window thumbnails for the switcher and Scale are made on demand.

# CONCURRENCY AND ATOMICITY
Single-threaded event loop. The settings file is re-read as a whole; windows already open keep the **[[rules]]** that applied when they opened. The remembered-geometry file is rewritten in place when a floating window closes and its geometry changed (not atomic; a crash during the write can leave it short, which only loses remembered sizes).

# COMPATIBILITY
Needs wlroots 0.19 or 0.20, libinput, xkbcommon, pango and cairo (title bars of X11 programs), and for X11 programs Xwayland. Runs on Linux. Wayland window decorations are always client-side (**xdg-decoration** is answered with client-side). The same **compositor.toml** also configures **dkde-wm**(1) for X11 sessions. Some effects are Wayland-only; see the table in **compositor.toml**(5).

# LIMITATIONS
A touch screen works as the program under the finger sees it: a touch focuses and raises the window it lands on, and the movement and the lift go to that same surface (up to ten fingers); the compositor's own pointer gestures (moving a window by Alt-drag, the overview, hot corners, the shelf) are not driven by touch, and the touch device is taken to cover the whole layout. Nothing is stored for outputs on disk. No window frames for Wayland programs: one without client-side title bars has none. The title bar of an X11 window does not answer to touch, has no menu, and is not part of the closing animation; a right or middle click on it does nothing but focus. No per-workspace or per-output settings.

# TROUBLESHOOTING
**Black screen or nothing starts from a console**
: Run it from a text console, not from inside another graphical session; make sure seatd (or logind) is running and you are in the right group; run **dkde-compositor** and read the first error line. Try **WLR_RENDERER=pixman** to rule out GL problems.

**My settings are ignored**
: Check the log for **[table] key** lines and see **compositor.toml**(5). A syntax error resets everything to default.

**A shortcut does nothing**
: The program in focus may have asked to inhibit shortcuts (a virtual machine or remote desktop window); no action runs while the screen is locked; **kill -HUP** the compositor to re-read the file.

**An effect is off**
: Check **WLR_RENDERER**, and the log line about the GLES renderer.

# SEE ALSO
dkde-session(1), dkde-panel(1), dkde-snap(1), dkde-settings(1), dkde-run(1), dkde-wm(1), dkde-xcomp(1), compositor.toml(5)

# AUTHOR
DKDE contributors.

# COPYRIGHT
SPDX-License-Identifier: GPL-2.0-or-later

# AVAILABILITY
Source code and issue tracker: https://github.com/BearzRobotics/dkde (releases and issues are under it).

# VERSION
This manual describes dkde-compositor 0.3.9-rc32 and the unreleased work after it.
