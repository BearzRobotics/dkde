% DKDE-SNAP(1) Version 0.3.9-rc33 | DKDE Manual
% dkde
% 2026

# NAME
dkde-snap - snap layouts: choose where the active window goes (tile a window to a half, third or quarter of the screen)

# SYNOPSIS
dkde-snap [-h | --help] [-V | --version]

dkde-snap

dkde-snap --assist LAYOUT,ZONE,X,Y,W,H

# DESCRIPTION
dkde-snap shows window arrangements over the screen (halves, two-thirds and a third, thirds, quarters, a half beside two quarters, top and bottom; by default four of the eight, see **FILES**) and puts the active window in the zone you click. It is bound to **Super+Z** by the DKDE compositor, window manager and labwc setups. Use it to tile windows with the mouse; the keyboard shortcuts **Super+Left**, **Super+Right**, **Super+Up** and **Super+Down** snap to halves without it in dkde-compositor's default key set.

The program does not move windows itself. A zone stands for one of 13 named **regions** (screen areas given in percent), and the program asks the window manager to put the active window in that region by pressing the region's own key chord (**Super+Ctrl+Alt+Shift+A**, **B**, ...) through the virtual keyboard of dkde-pointer(1), once the overlay has gone and focus has returned to the window. The key chords are the window manager's interface for this.

Running dkde-snap while it is already open closes it (the application is single-instance: the second start asks the first to quit). Esc, or a click on the dimmed background outside the card, also closes it.

```text
   Super+Z -> dkde-snap (overlay card)           window manager
        |
   click zone "right-half"
        |  overlay closes (the active window gets focus back)
        v
   spawn: dkde-pointer sleep 300 chord super+ctrl+alt+shift+b
        |
        v  virtual keyboard presses the chord
   labwc: SnapToRegion "right-half"   (rc.xml)
   dkde-compositor / dkde-wm: key W-C-A-S-b = "snap right-half"
```

# OPTIONS
-h, --help
: Print help to standard output and exit with status 0.

-V, --version
: Print the program name and version to standard output and exit with status 0.

--assist LAYOUT,ZONE,X,Y,W,H
: Snap assist, normally started by the compositor and window manager, not by hand. A window was just dropped on a zone of the layout card shown at the top edge during a drag. Six comma-separated decimal integers: LAYOUT is the index (0 to 7) of the layout in the order of the card (below), ZONE the index (from 0) of the zone of that layout that has just been filled, and X, Y, W, H the work area (the screen without panels) in pixels, relative to the screen's origin. dkde-snap shows, in each remaining empty zone, a small list headed **Choose a window for this space** of the other open windows (with icon and title); choosing one makes it the active window and presses the zone's key chord after a short delay (0.4 s). The overlay closes when every zone is filled, or on **Esc**. With a missing, malformed or out-of-range value the program exits at once without showing anything. The value must be the next argument (**--assist=VALUE** is refused: "unknown option", exit status 2). The list is built from the desktop's window list (through the shared desktop interface, for Wayland and X11).

Any other option is rejected with the message **dkde-snap: unknown option '--x'** on standard error and exit status 2.

# LAYOUTS
The layouts, in the order of the card (left to right, top row first) and the order of **--assist**'s LAYOUT index:

| Index | Zones (names of the regions) |
|---|---|
| 0 | left-half, right-half |
| 1 | left-two-thirds, right-third |
| 2 | left-third, right-two-thirds |
| 3 | left-third, middle-third, right-third |
| 4 | top-left, top-right, bottom-left, bottom-right |
| 5 | left-half, top-right, bottom-right |
| 6 | top-left, bottom-left, right-half |
| 7 | top-half, bottom-half |

The 13 regions, with the key that snaps to each in dkde's own compositor and window manager (and the default key in labwc's rc.xml):

| Region | Key | Region | Key |
|---|---|---|---|
| left-half | Super+Ctrl+Alt+Shift+A | left-two-thirds | ...+H |
| right-half | ...+B | right-two-thirds | ...+I |
| top-half | ...+C | top-left | ...+J |
| bottom-half | ...+D | top-right | ...+K |
| left-third | ...+E | bottom-left | ...+L |
| middle-third | ...+F | bottom-right | ...+M |
| right-third | ...+G | | |

The regions are in percent of the work area. Thirds are rounded to whole percents (33, 34, 33; two-thirds are 67 and start at 33).

# ENVIRONMENT
DKDE_SESSION_COMPOSITOR
: Set by the DKDE session. When it is **dkde-compositor** or **dkde-wm** the fixed keys above (letters **a** to **m** in the order of the region table) are used; for anything else (labwc) the key bound in **~/.config/labwc/rc.xml** to the region's **SnapToRegion** action is read, falling back to the default key.

DKDE_SNAP_CHILD
: Set by the program itself on its re-launch with the layer-shell library preloaded (see **FILES**); it prevents a second re-launch. Do not set it.

LD_PRELOAD
: **libgtk4-layer-shell.so.0** is added to it when the library is found in **/usr/lib/x86_64-linux-gnu**, **/usr/lib64**, **/usr/lib**, **/usr/local/lib** or **/usr/lib/aarch64-linux-gnu**.

WAYLAND_DISPLAY, DISPLAY, XDG_RUNTIME_DIR
: Select the display connection.

PATH
: **dkde-pointer** is found through it.

DKDE_LOG, DKDE_LOG_FILE
: Logging level and an extra log file.

# FILES
**~/.config/labwc/rc.xml**
: With labwc, holds the **&lt;regions&gt;** block (written by dkde-setup(1) and by dkde-settings(1) under Keyboard shortcuts > take over) and the **SnapToRegion** key bindings. If you rebind a region's key, dkde-snap follows it.

**compositor.toml**
: With dkde-compositor and dkde-wm, the keys **W-C-A-S-a** to **W-C-A-S-m** are bound to **snap REGION** here; see compositor.toml(5). dkde-snap reads only **[windows] snap-layout-choices** from this file, to decide which of the eight layouts the card shows: a list of numbers 1 to 8 in the order of the LAYOUTS table (default **[1, 5, 6, 7]**; numbers outside 1 to 8 are skipped; an empty list or one with no valid number shows all eight). It does not read the keys: it presses the fixed keys, so they must stay as they are.

**libgtk4-layer-shell.so.0**
: Optional library. When present and the compositor supports layer shell, the overlay is a layer-shell surface above everything including the panel, anchored to all four edges. Otherwise it is an ordinary undecorated window (900 by 560 pixels, or the size of the work area for **--assist**).

# EXIT STATUS
| Status | Meaning |
|---|---|
| 0 | Normal exit, including closing with Esc and a bad **--assist** value |
| 2 | Unknown option |

# EXAMPLES
Open the layout card (what Super+Z does):
```text
dkde-snap
```

Check that dkde-pointer is installed and can press the key for the right half (the active window must be in the foreground; this really presses the chord):
```text
dkde-pointer chord super+ctrl+alt+shift+b
```

Snap assist after a window was dropped on zone 0 of layout 0 on a 1920 by 1048 work area:
```text
dkde-snap --assist 0,0,0,0,1920,1048
```

# DIAGNOSTICS
**cannot snap: MESSAGE** (in the log)
: **dkde-pointer** could not be started (not in PATH). Install or fix PATH. The window then does not move.

**Choose a window for this space** with **No other windows are open.**
: Snap assist found no other window to offer.

Nothing happens when a zone is clicked: the compositor may not offer the virtual keyboard protocol (**no virtual keyboard: the compositor lacks zwp_virtual_keyboard_v1** is printed by dkde-pointer), or the key chord no longer matches the binding. With labwc, check that **rc.xml** has the regions and bindings (Settings > Keyboard shortcuts).

# SECURITY CONSIDERATIONS
The key presses are made by a helper that uses the virtual keyboard protocol, a privileged interface that sandboxed programs are not given. The chord is built from the region table and, with labwc, from a key name in the user's **rc.xml**; no shell is involved, the name is passed as an argument. The window titles shown in snap assist come from other programs and are shown as plain text.

# COMPATIBILITY
Wayland (dkde-compositor, labwc; layer shell recommended) and X11 (dkde-wm). Dragging a window to the top edge shows the layout card in dkde-compositor and dkde-wm, which then run **dkde-snap --assist**; labwc has no way to do that. On X11, snap assist asks dkde-wm directly (a client message to the root window) instead of pressing keys; the layout card itself presses keys through dkde-pointer(1), which needs a Wayland virtual keyboard, so choosing a zone from the card on X11 is not verified to work.

# LIMITATIONS
- Works on the active window only; the overlay covers the output it is shown on.
- Layouts are fixed; there is no way to edit them, only to choose which are shown.
- With labwc, the regions must exist in rc.xml.

# SEE ALSO
dkde-pointer(1), dkde-settings(1), dkde-setup(1), dkde-compositor(1), dkde-wm(1), compositor.toml(5)

# AUTHOR
DKDE project contributors.

# COPYRIGHT
Copyright the DKDE contributors. SPDX-License-Identifier: GPL-2.0-or-later.

# AVAILABILITY
Source code and releases: https://github.com/BearzRobotics/dkde

Issue tracker: https://github.com/BearzRobotics/dkde/issues

# VERSION
This manual describes dkde-snap 0.3.9-rc33.
