% DKDE-PANEL(1)
% dkde
% 2026

# NAME
dkde-panel - the DKDE panel: taskbar, Start menu, clock, system tray, notifications, wallpaper and desktop icons

# SYNOPSIS
**dkde-panel**

**dkde-panel** **msg** *COMMAND*

**dkde-panel** [**-h** | **--help**] [**-V** | **--version**]

# DESCRIPTION
dkde-panel is the DKDE shell: the bar with the Start button, the running windows, the system tray, the quick settings and the clock; the Start menu; the wallpaper and the desktop icons; the desktop-notification daemon; the power window; the on-screen display for volume and brightness; calendar reminders; battery warnings. Search terms: applets, custom bar widgets, taskbar, start menu, system tray, notification area, status icons, panel, dock, clock, wallpaper, desktop background, volume key, brightness key, power menu, shutdown, log off, Ctrl+Alt+Delete.

With the Flatpak Steam, the shortcuts Steam makes for its games stay inside its sandbox. dkde-panel writes a matching one for each to the user's applications folder (**dkde-steam-**ID**.desktop**) that runs the game through Flatpak, and removes it when Steam's is gone.

With no arguments it starts the panel and runs until it is stopped. With the operand **msg** it does not start a panel: it sends *COMMAND* to the running panel over the session bus (**org.dkde.Panel**), or over its control socket when there is no bus, prints nothing on success and exits (see COMMANDS).

```text
   +-------------------------------------------------------------+
   | [Start] [pinned/open app buttons ...]      [tray] [net vol] 12:30 |
   +-------------------------------------------------------------+
       |           |                                  |
       |           |                                  +-- StatusNotifier tray,
       |           |                                      quick settings flyout
       |           +-- wlr-foreign-toplevel (Wayland) or EWMH (X11)
       +-- Start menu: pinned, recent, all apps, search, power

   also: wallpaper + desktop icons (own surfaces), notification toasts
         (top right), volume/brightness popup, power window
   control:  session bus org.dkde.Panel, or $XDG_RUNTIME_DIR/dkde/panel.sock  <--  dkde-panel msg COMMAND
```

Applets: programs of your own named in panel.toml (**["applet:NAME"]** tables, see **panel.toml**(5)) can show a line of text, a tooltip and an icon on the bar; the panel runs them every so many seconds, or keeps one running and shows each line it prints. The panel has no plugin interface for them.

On Wayland it needs a compositor that offers **wlr-layer-shell** and **wlr-foreign-toplevel-management** (dkde-compositor and labwc do). Features that depend on an optional protocol or on a session D-Bus are switched off when it is missing; the panel itself still starts. It owns the D-Bus names **org.freedesktop.Notifications** (notification daemon: summary, body as plain text, icon, replacing, expiry, closing by click, action buttons (**ActionInvoked**; the **default** action is a click on the notice), Do Not Disturb, muted programs and a history) and **org.kde.StatusNotifierWatcher** (the system tray) on the session bus; if another program already owns them, that part is not available. Without a session bus there are no notifications or tray icons.

No other DKDE program needs the panel to run (DKDE-020). Stopping or restarting it does not close open applications. In a **dkde-compositor** session the built-in autostart script restarts the panel one second after it exits, for as long as the session lives, so killing it is a restart.

The panel also runs on X11 under an EWMH window manager (**dkde-wm**(1) is the one DKDE ships). The bars are dock windows with struts, the wallpaper is a desktop window and the Start menu opens beside the bar. Start that session with **dkde-session --x11**.

# COMMANDS
**msg** *COMMAND*
: Send *COMMAND* to the running panel and wait for its one-line reply. Exactly one command word must follow **msg**.

| Command | Effect |
|---|---|
| **toggle-menu** | Open or close the Start menu (bound to tapping the Super key). |
| **power** | Open or close the window with Lock, Sleep, Log Off, Restart and Shut Down (bound to Ctrl+Alt+Delete). Closes the Start menu first. |
| **lock** | Lock the screen now with the lock command (bound to Ctrl+Alt+L). Reply **error: no lock command** if none is found. |
| **sleep** | Lock the screen (unless **[power] lock-before-sleep** is false), then suspend. The computer is not suspended if the screen cannot be locked. Reply **error: no sleep command** if none is found. |
| **volume-up**, **volume-down** | Change the output volume by 5 points and show the on-screen display. |
| **volume-mute** | Mute or unmute the output. |
| **brightness-up**, **brightness-down** | Change the backlight by 10 points. |
| **notifications** | Open or close the notification history (the same list as the quick-settings **Notifications** button). |
| **dnd-on**, **dnd-off**, **dnd-toggle** | Turn Do Not Disturb on, off or the other way; saved as **notifications.dnd** in panel.toml. Reply **error: notifications are off (no session bus)** when there is no daemon. |
| **reload** | Read **panel.toml** again and apply it. Reply **error: reload failed** if the file could not be read. |

The volume and brightness commands exist only when the quick-settings part started; otherwise they reply **error: unknown command**. They reply **ok** even when the sound server or backlight tool could not carry them out (the reason is in the panel's log).

# OPTIONS
**-h**, **--help**
: Print help to standard output and exit with status 0.

**-V**, **--version**
: Print **dkde-panel VERSION** to standard output and exit with status 0.

Any other option is reported on standard error (**dkde-panel: unknown option 'X'**) and ends the program with status 2. Options are checked before **msg** is looked at, so **dkde-panel msg --foo** is also an unknown-option error. GTK and GLib toolkit options starting with **--gapplication-**, **--gtk-**, **--gdk-** and **--g-fatal-** are passed through. **--page** is not an option of dkde-panel; the panel itself starts **dkde-settings --page NAME** (and the Start menu entries start settings pages the same way).

# CONFIGURATION
**~/.config/dkde/panel.toml** (merged over the system defaults) is read at start and watched: a saved change applies at once. It sets the position, height, autohide and clock of the bar, the pinned apps, quick settings, Start menu contents, wallpaper and slideshow, desktop icons, power commands, startup apps and input method, and the battery thresholds. Every key, type, default and range is in **panel.toml**(5). Settings (**dkde-settings**(1)) edits it; the appearance (dark mode, accent colour, font) comes from **~/.config/dkde/dkde.toml**, and an extra stylesheet can be put in **~/.config/dkde/style.css**.

# BATTERY
On a laptop the quick-settings area shows the battery icon (red at or below the warning level while not charging); **[panel] battery-percent = true** writes the charge beside it. The panel also watches the charge: a notification at **[power] low-battery** (15 %), a reminder halfway to **critical-battery** (5 %), and at the critical level a warning followed, 30 seconds later and if the charger is still out, by **critical-battery-action** (**poweroff**, **sleep** or **none**). A computer without a battery is never checked; with several, their charge is taken together (weighted by what each holds), and it counts as running on battery while one is discharging and none is charging. These are set in Settings, Power & lock; see **dkde-settings**(1).

# CONTROL SOCKET
The panel answers on the session bus and on a Unix stream socket. On the bus it owns the name **org.dkde.Panel** with the method **Command**(s) returning s, at the object path **/org/dkde/Panel**; the argument and the reply are the words below. **dkde-panel msg** asks there first and uses the socket when there is no bus, so the Start-menu and volume keys work without one. The socket is at **$XDG_RUNTIME_DIR/dkde/panel.sock** (the folder is created with mode 0700, so only your account can connect). The protocol is one line of text in, one line out, then the connection closes. A request is the command word(s) terminated by a newline (longer than 4096 bytes: ignored); the reply is **ok** or **error: TEXT**. This is the same interface **dkde-panel msg** uses; scripts should simply call **dkde-panel msg**. A netcat that supports Unix sockets (**nc -U**) can also talk to it: **printf 'toggle-menu\n' | nc -U "$XDG_RUNTIME_DIR/dkde/panel.sock"**. On the bus: **gdbus call --session --dest org.dkde.Panel --object-path /org/dkde/Panel --method org.dkde.Panel.Command toggle-menu**.
If a socket is left behind by a crashed panel it is removed at the next start; a socket that still answers belongs to a running panel and is left alone (the second panel logs **IPC unavailable: AlreadyRunning** and runs without a control socket).

# ENVIRONMENT
**XDG_RUNTIME_DIR**
: Location of the control socket. Without it the socket cannot be made and the commands are unavailable.

**XDG_CONFIG_HOME**, **XDG_DATA_DIRS**, **XDG_CACHE_HOME**
: Locations of **panel.toml**, the system defaults, the stylesheet, the desktop files of the Start menu, and the panel's cache.

**DKDE_SESSION_COMPOSITOR**
: Set by dkde-compositor and dkde-wm; the panel uses it to choose the default Log Off command.

**DKDE_SESSION_PID**
: Used by the default Log Off command (**kill "$DKDE_SESSION_PID"**).

**DKDE_NO_AUTOSTART**
: Any value: do not start the freedesktop startup apps or the input method. For tests.

**DKDE_EXIT_AFTER_MS**
: A number of milliseconds after which the panel quits normally. For tests.

**DKDE_DATA_DIR**
: Read the system defaults from this folder instead of the installed ones. For development.

**DKDE_SYSFS_ROOT**
: Replaces **/sys** when reading the battery. For tests.

**DKDE_DEBUG_QUICK**, **DKDE_DEBUG_DESKTOP**
: Development aids: open the quick-settings flyout after a few seconds; switch to the third desktop once. Not for normal use.

**WAYLAND_DISPLAY**, **DISPLAY**
: Decide whether the Wayland or the X11 backend is used.

# FILES
**~/.config/dkde/panel.toml**
: Panel, Start menu, session and power settings. Settings (dkde-settings) edits it, and the panel reads it again when it changes.

**$XDG_DATA_DIRS/dkde/panel.toml**
: System defaults.

**~/.config/dkde/calendar.toml**
: The calendar's events. The panel sends desktop notifications for their reminders, whether or not dkde-calendar is running. If online calendars were added in Settings (Online accounts), their last downloaded copies in **~/.cache/dkde/feeds/** are included. The panel never downloads them; dkde-calendar does, and tells the panel by writing **~/.local/state/dkde/feeds-updated**.

**~/.config/dkde/desktop.toml**
: Positions of the desktop icons.

**~/Desktop** (the XDG desktop folder)
: The files shown as desktop icons.

**$XDG_DATA_DIRS/dkde/style.css**
: The stylesheet shared by every DKDE program. Anything in it can be overridden in **~/.config/dkde/style.css**.

**~/.config/dkde/dkde.toml**
: Shared appearance (dark mode, accent colour, font), the main screen (**[display] primary**), and whether the wallpaper and your picture are shared with the login screen.

**/var/cache/dkde-greeter/users/**
: Scaled copies of your wallpaper and profile picture for the login screen, made by the panel when it can write there; turn off with **[greeter] share-background** and **share-picture** in dkde.toml.

**$XDG_RUNTIME_DIR/dkde/panel.sock**
: The control socket.

**~/.cache/dkde/RosquinGlyphs.ttf**
: A font the panel installs for its own use, for the **@g** clock code.

**~/.config/autostart**, **/etc/xdg/autostart**
: Freedesktop startup entries started once per session (**[session] startup-apps**).

# EXIT STATUS
| Status | Meaning |
|---|---|
| 0 | The panel ended normally, **--help** or **--version** was printed, or (for **msg**) the panel replied **ok**. |
| 1 | **msg**: the panel could not be reached (**cannot reach the panel: PanelNotRunning**, **WriteFailed** or **NoReply**), or it replied with an error (the reply text is written to standard error). Panel: a startup failure reported by GTK or the program. |
| 2 | An option is not recognised, or **msg** was given none or more than one command (the usage line lists every command: **toggle-menu power lock sleep volume-up volume-down volume-mute brightness-up brightness-down notifications dnd-on dnd-off dnd-toggle reload**). |

# SIGNALS
No signals are handled specially: SIGTERM and SIGINT end the panel with GTK's default action. In a dkde-compositor session the autostart script starts it again after a second.

# DIAGNOSTICS
**cannot reach the panel: PanelNotRunning**
: There is no panel (or it has no socket). Start it with **dkde-panel &**, check **echo $XDG_RUNTIME_DIR** and that **$XDG_RUNTIME_DIR/dkde/panel.sock** exists.

**error: unknown command**
: Not one of the commands above (or volume and brightness without quick settings). Check the spelling.

**error: no lock command**, **error: no sleep command**
: No locker or suspend tool was found. Install one (for example **swaylock**), or set **[menu] lock-command** or **sleep-command** in **panel.toml**(5).

**IPC unavailable: ...**, **cannot open start menu: ...**, **no display**
: Logged by the panel itself. **no display** means it was started without a graphical session.

**stylesheet not loaded: ...**, **config not watched: ...**
: Non-fatal; the stylesheet or the file watch is missing, so changes need **dkde-panel msg reload** or a restart.

# EXAMPLES
Open the Start menu from a script or a key binding:

```text
dkde-panel msg toggle-menu
```

Lock the screen, then tell a script whether it worked:

```text
if dkde-panel msg lock; then
    echo "locking"
else
    echo "no lock command, or no panel" >&2
fi
```

Apply a hand edit of **panel.toml** at once:

```text
dkde-panel msg reload
```

# SECURITY CONSIDERATIONS
The control socket is in your private runtime folder (mode 0700); anything that runs as you can use it to open menus, lock or suspend the machine, or change the volume. Notification text is shown as plain text, never as markup or as a command. Commands in **panel.toml** run as you, so keep the file writable only by you.

# CONCURRENCY AND ATOMICITY
Single process; GTK main loop. The panel does not enforce a single instance (it runs with GTK's non-unique setting): a second panel started by hand finds the socket answered and runs without a control socket (the rest of its behaviour in that case is not verified). Use the autostart script's restart behaviour instead of starting a second one.

# COMPATIBILITY
Wayland with wlr-layer-shell and wlr-foreign-toplevel-management (and ext-workspace for desktops), or X11 with an EWMH window manager. Needs GTK 4 and gtk4-layer-shell. The tray implements StatusNotifierItem; the notification daemon follows the Desktop Notifications Specification 1.2 for the parts listed above.

# SEE ALSO
dkde-settings(1), dkde-idle(1), dkde-notify(1), dkde-compositor(1), dkde-wm(1), dkde-help(1), panel.toml(5)

# COPYRIGHT
SPDX-License-Identifier: GPL-2.0-or-later

# AVAILABILITY
Source code and issue tracker: https://github.com/BearzRobotics/dkde

# VERSION
This manual describes dkde-panel 0.3.9-rc13 and the unreleased work after it.
