% DKDE-XCOMP(1) Version 0.3.9-rc32 | DKDE Manual
% dkde
% 2026

# NAME
dkde-xcomp - DKDE's X11 compositing manager: window transparency, fades, blur, desktop cube, zoom and colour filters on X11 (experimental)

# SYNOPSIS
**dkde-xcomp**

**dkde-xcomp** [**-h** | **--help**] [**-V** | **--version**]

# DESCRIPTION
A compositing manager for X11, written against plain XCB with EGL and GLES2 for the drawing. It runs next to a window manager (**dkde-wm**(1), or any that sets _NET_WM_WINDOW_OPACITY and the EWMH desktop properties) and gives X11 the optional effects that **dkde-compositor**(1) has on Wayland. It is a separate package (**src/xcomp**) so the rest of DKDE builds without X11 development files. **dkde-session --x11** starts it after dkde-wm. Search terms: compositor for X11, transparency, translucent windows, opacity, fade, blur, drop shadow (not done), picom replacement, screen magnifier, colour filter, colour blindness simulation, desktop cube.

It composes only while a setting needs it: **[effects]** animations, blur, cube, snow, zoom, lens, water, motion-blur, trailfocus or opacify, a **filter** other than none, **[windows] inactive-opacity** below 1, or a **[[rules]]** opacity. With none of those it only waits (no redirection, no overlay window, no GL), and the X server draws the windows as usual. Turning the last one off stops it composing, and the log says **not compositing (no effect needs it now)**. A filter, zoom, lens or the pointer finder started with a key keeps it composing while they are on.

```text
  compositor.toml (watched)           dkde-wm
        |                                |  _NET_WM_WINDOW_OPACITY, desktops,
        v                                |  _DKDE_COMP_ACTION (zoom, filter ...)
  +-------------------------------------------------------------------+
  |  dkde-xcomp   idle ---- a setting or a key needs it ----> active  |
  |   (waits)    <-------- nothing needs it any more -----------      |
  +-------------------------------------------------------------------+
        |  active: redirect every child of the root (Composite, manual),
        |  take the overlay window, draw with EGL + GLES2, input shape empty
        v
   screen shows the composed picture; the pointer reaches the windows
```

What it does: window opacity (_NET_WM_WINDOW_OPACITY, applied for real), fades and growing when windows open and close (**animations**, **animation-ms**), blur behind see-through windows (**blur**), the desktop cube when switching workspace (**cube**, three or more desktops), a colour filter (**filter**), the screen magnifier (**zoom**), the lens (**lens**), water ripples (**water**), motion blur (**motion-blur**, **motion-blur-amount**), the weather (**weather**, **weather-amount**, **weather-speed**; **snow = true** is the same as **weather = "snow"**; fireflies are drawn as plain soft dots here), and the pointer finder, and trailing focus and see-through-on-top (**trailfocus**, **opacify**, which dkde-wm turns into opacity). Also: the styles of opening and closing a window (**open-style**, **close-effect** with slide, tv, genie, dream, spin, flip, fall, accordion or random; **burn** and **shatter** fade here), a soft shadow, rounded corners and a glow around the window with the focus (**shadow-size**, **shadow-strength**, **corner-radius**, **focus-glow**, **focus-glow-color**; a window that fills the screen has none), dimming of the window a dialog belongs to (**dim-parent**, from WM_TRANSIENT_FOR), the changes between desktops (**workspace-switch** with cube, slide, zoom, cover, fade or flip, **switch-speed**; the cube needs three or more desktops), night light (**night-light**, **night-light-temperature**, **night-light-start**, **night-light-end**), **blur-strength**, **zoom-step**, and zooming onto the active window (**zoom-window**). The keys are dkde-wm's, which sends the action to dkde-xcomp: **Super+=**, **Super+-**, **Super+0**, **Super+Shift+Z**, **Super+Ctrl+F**, **Super+P** and **Super+M**. Scale, Expo, the Alt+Tab previews (strip, ring and cover-flow), wobbly windows (**wobble-stiffness**, **wobble-friction**), the shelf, fire and painting are only in the Wayland compositor. Roll-up (**rollup-height**) and hot corners (**[corners]**) are done by dkde-wm, not by dkde-xcomp. Not done on X11: fractional scaling and full-screen unredirection. A screen too large for the offscreen picture is shown without the effects that need one; if drawing keeps failing, compositing is turned off. A bent or fading window is drawn without its shadow and rounded corners while it moves.

# OPTIONS
Only the first argument is examined. dkde-xcomp takes no operands.

**--help**, **-h**
: Print usage to standard output and exit with status 0.

**--version**
: Print **dkde-xcomp VERSION** to standard output and exit with status 0. (**-V** is accepted too.)

Any other argument is reported as **dkde-xcomp: unknown option ARG** on standard error and the program exits with status 2.

# ENVIRONMENT
**DISPLAY**
: The X display (and so the screen, **_NET_WM_CM_Sn**) to composite.

**DKDE_COMPOSITOR_CONFIG**
: Settings file instead of **$XDG_CONFIG_HOME/dkde/compositor.toml** or **~/.config/dkde/compositor.toml**; see **compositor.toml**(5).

**DKDE_DEBUG**
: Any value: debug log (window pictures fetched, windows seen).

**DKDE_XCOMP_DUMP**, **XDG_RUNTIME_DIR**
: Where the SIGUSR1 frame picture is written (see SIGNALS).

**XDG_CONFIG_HOME**, **XDG_STATE_HOME**, **HOME**
: Where the settings and the log file live.

The EGL and Mesa environment variables (for example **LIBGL_ALWAYS_SOFTWARE**, **EGL_PLATFORM**) apply to the drawing; they are not read by dkde-xcomp itself.

# FILES
**~/.config/dkde/compositor.toml**
: The same file as dkde-compositor and dkde-wm read, watched: a change applies at once. A missing or unreadable file at startup means all effects off; later, the settings in use stay. The **[effects]**, **[windows]** (**inactive-opacity**) and **[[rules]]** (**opacity**) keys matter here; see **compositor.toml**(5) for their meaning, ranges and defaults. A problem in the file is logged as **PATH: MESSAGE**.

**~/.config/dkde/dkde.toml**
: Read for **[accessibility] reduce-motion**, which the effects follow.

**~/.config/dkde/developer.toml**
: **[developer]** **log-level**, **log-files**; with log files on, standard error also goes to **$XDG_STATE_HOME/dkde/dkde-xcomp.log**.

# EXIT STATUS
| Status | Meaning |
|---|---|
| 0 | Normal exit: SIGTERM or SIGINT, the X connection ended, **--help** or **--version**, or another compositing manager took over (**another compositing manager took over; ending**). |
| 1 | Could not start: no X server (**cannot connect to the X server**), a missing extension (**the X server has no Composite extension**, **Composite is older than 0.2 (no overlay window)**, **the X server has no Damage extension**, **the X server has no XFixes extension**), or another compositing manager owns the screen (**another compositing manager is already running**, **dkde-xcomp is already running**, **another dkde-xcomp took the screen**). |
| 2 | An argument that is not **--help**, **-h**, **--version** or **-V**. |

When GL cannot be started later (for example **cannot start GLES2 drawing on the overlay window: not compositing**) the program does not exit: it stays running without compositing and tries again after the next settings change.

# SIGNALS
| Signal | Behavior |
|---|---|
| SIGTERM, SIGINT | Stop: compositing is switched off cleanly (windows are un-redirected, the overlay released) and the program exits with status 0. |
| SIGUSR1 | A test aid: while compositing, the next finished frame is written as a PPM picture of the screen to **$DKDE_XCOMP_DUMP**, or else **$XDG_RUNTIME_DIR/dkde-xcomp-frame.ppm** (mode 0600, never through a symbolic link). |

# DIAGNOSTICS
Messages go to standard error with a time stamp and **dkde-xcomp:**; under **dkde-session --x11** that is **~/.local/state/dkde/session.log**.

**dkde-xcomp: compositing a WxH screen (N windows)**
: Compositing started.

**dkde-xcomp: the X server has no Composite extension: not compositing**
: Stays running, idle. Start the X server with the Composite extension enabled (**xdpyinfo | grep -i composite**).

**dkde-xcomp: cannot start GLES2 drawing on the overlay window: not compositing**
: EGL or GLES2 failed on the display. Install Mesa's EGL and GLES2 drivers, or try **LIBGL_ALWAYS_SOFTWARE=1** to use software GL.

**dkde-xcomp: window ID: a N-bit picture is not handled**
: A window with a colour depth other than 24 or 32 bits; it is not drawn.

**dkde-xcomp: another compositing manager is already running**
: Another program owns **_NET_WM_CM_S0** (picom, xcompmgr, a desktop's own). Only one may run per screen: stop it first.

# EXAMPLES
Switch on translucent inactive windows: put this in **~/.config/dkde/compositor.toml** and save; dkde-xcomp starts compositing at once and stops again when the line is removed.

```toml
[windows]
inactive-opacity = 0.9
```

Run by hand on a scratch display (the display number is a placeholder; needs Xvfb started with **+extension Composite**):

```text
Xvfb :77 -screen 0 1280x800x24 +extension Composite &
DISPLAY=:77 dkde-wm &
DISPLAY=:77 dkde-xcomp &
```

# SECURITY CONSIDERATIONS
The compositing manager sees the pixels of every window (it fetches them with GetImage); like any X11 program it needs no extra permission to do so. It reads the settings files only; the one thing it writes is the SIGUSR1 test picture of the screen, into the user's own runtime folder.

# RESOURCE USAGE
Idle: no GL, no redirection. Active: every window picture is fetched with GetImage when Damage reports a change (only the damaged rectangle after the first full fetch) and uploaded to a texture, so the cost grows with window size and the rate of change; frames are drawn at most every 8 ms and only when something changed or an animation runs. Not measured.

# CONCURRENCY AND ATOMICITY
**_NET_WM_CM_S0** is owned only while an effect needs compositing, so programs do not draw shadow margins that nothing would show; **_DKDE_XCOMP_S0** is owned for as long as the program runs, and **dkde-wm** sends its requests to it. Single-threaded. Only one compositing manager can own **_NET_WM_CM_S0**; two starting at once resolve in favour of the one the X server says owns it, and the other exits with status 1.

# COMPATIBILITY
Needs the Composite extension (0.2 or later), Damage, XFixes and an EGL with the XCB platform (Mesa has it). It works with any X server (Xvfb, software GL included), because window pictures are fetched with GetImage; on a real GPU a texture-from-pixmap path would be faster and is not written yet. Tested under Xvfb and on a real Xorg in a virtual machine (modesetting, software EGL); not tried on a real GPU, with several monitors, or with high-DPI scaling.

# LIMITATIONS
Does not handle changes of the screen size while composing. No drop shadows. The frames dkde-wm draws are part of the windows' pictures; its own fades are not shown during the cube's turn.

# TROUBLESHOOTING
**Nothing happens when I turn on an effect**
: Look at the log for **compositing a ...** or an error from the list above. Check that dkde-xcomp is running (**pgrep dkde-xcomp**) and that the setting is in the file that is read (**DKDE_COMPOSITOR_CONFIG** overrides the default).

**Opacity settings from dkde-wm do nothing**
: They are applied only while dkde-xcomp (or picom) runs.

**Screen is black or flickers after starting**
: Stop dkde-xcomp (SIGTERM); try **LIBGL_ALWAYS_SOFTWARE=1** to separate a driver problem from a bug and report it with the log.

# SEE ALSO
dkde-wm(1), dkde-compositor(1), dkde-session(1), dkde-settings(1), compositor.toml(5)

# COPYRIGHT
SPDX-License-Identifier: GPL-2.0-or-later

# AVAILABILITY
Source code and issue tracker: https://github.com/BearzRobotics/dkde

# VERSION
This manual describes dkde-xcomp 0.3.9-rc32 and the unreleased work after it.
