% DKDE-IDLE(1) Version 0.3.9-rc32 | DKDE Manual
% dkde
% 2026

# NAME
dkde-idle - idle daemon: dims, locks, blanks and suspends after the keyboard and pointer have been quiet

# SYNOPSIS
**dkde-idle**

**dkde-idle** [**-h** | **--help**] [**-V** | **--version**]

# DESCRIPTION
dkde-idle is the background program behind "lock the screen after N minutes", "turn the screen off after N minutes", "put the computer to sleep after N minutes" and "dim the screen when idle", on battery or mains power. It opens no window and takes no operands; the session starts it (the compositor's built-in autostart script keeps it running) and Settings > Power & lock sets its times. Search terms: screen saver, auto lock, screen timeout, blank screen, DPMS, suspend after inactivity, idle timer, dim backlight, lock before sleep, lid close lock.

On Wayland it asks the compositor for idle notifications (**ext-idle-notify-v1**), one per configured time, so it does not poll; the compositor must offer that protocol and, for switching screens off, **wlr-output-power-management** (dkde-compositor does), which blanks an output without reconfiguring it, or else **wlr-output-management**, which disables it. About 1.5 seconds after the screens are switched on it checks that they are on, and tries again (up to three times) if one is not. On X11 (no WAYLAND_DISPLAY and a DISPLAY) it polls the time since the last input once a second through the MIT-SCREEN-SAVER extension and switches the screen off with DPMS. Lock and sleep work the same on both.

```text
   keyboard / pointer activity
              |                     minutes of quiet
              v        dim-after  lock-after  screen-off-after  sleep-after
   ---- active ---------|-------------|-------------|----------------|----->
                        v             v             v                v
                      dim           lock         screens off        lock, then
                    backlight       screen       (wlr-output-       suspend
                   (brightnessctl               management / DPMS)
                    or light)
   any input  ----> backlight restored, screens switched on again
                    (a locked screen stays locked until you unlock it)
```
Each action fires once when its time passes and is undone by the next input (dim and screen-off are undone; lock and sleep are not). Only actions whose time is more than 0 minutes are armed. The times may be in any order.

**Lock.** Runs the lock command (**[menu] lock-command**, or the first installed of swaylock, gtklock, waylock, swaylock-effects on Wayland; xsecurelock, i3lock, slock, xlock on X11). Known lockers are started with the option that makes them return when the screen is covered (**swaylock -f**, **gtklock -d**, **waylock -fork-on-lock**). A locker that exits with status 0 counts as locked; one that is still running after three seconds is taken to be the lock screen itself; any other exit means the screen was not locked, and a persistent notification **Screen not locked** says why. If a locker is already running, nothing is started.

**Sleep.** Runs the sleep command (**[menu] sleep-command**, or **loginctl suspend** with logind, else **zzz**, **pm-suspend** or **systemctl suspend**), but only after locking the screen when **[power] lock-before-sleep** is true (the default). If the screen cannot be locked the computer is not put to sleep and a notification says so.

**Suspends that dkde does not start.** With logind or elogind running, dkde-idle holds a "delay" inhibitor on the system bus. When the lid is closed, the power key is pressed or another program suspends the machine, it locks the screen first (when **lock-before-sleep** is true), then lets the suspend go on, and takes the inhibitor again on waking. Without logind or a system bus there is nothing to listen to and only dkde's own sleeps lock first.

**Battery.** With **[power] battery-separate = true** it uses the **-battery** twin of each time (lock-after-battery and so on) while the computer runs on its battery, checking the power source every 15 seconds and setting the timers up again when it changes. With it off, a change of power source changes nothing. A computer without a battery always uses the ordinary times.

**Screens off.** The screens that were on when the time passed are switched off and, on input, on again; a screen you had switched off yourself is left alone. A refused change (because the screens changed meanwhile) is retried up to five times, half a second apart, because a screen left off cannot be recovered without it.

**Dim.** The backlight is lowered to **dim-level** percent with **brightnessctl** (or **light**) and put back on input; a screen already dimmer than that is not brightened. Without either tool the log says **cannot dim the screen: install brightnessctl (or light)**.

# OPTIONS
**-h**, **--help**
: Print help to standard output and exit with status 0.

**-V**, **--version**
: Print the version to standard output and exit with status 0.

Any other option is reported on standard error (**dkde-idle: unknown option 'X'**) and ends the program with status 2.

# CONFIGURATION
Settings are in **~/.config/dkde/panel.toml** (merged over the system defaults), tables **[power]** and **[menu]**. dkde-idle watches the file and sets its timers up again as soon as it is saved. Full reference: **panel.toml**(5). The keys it reads:

| Key | Type | Default | Meaning |
|---|---|---|---|
| [power] lock-after | integer | 0 | Minutes of quiet before locking; 0 never. |
| [power] screen-off-after | integer | 0 | Minutes before the screens are switched off. |
| [power] sleep-after | integer | 0 | Minutes before suspending (after locking). |
| [power] dim-after | integer | 0 | Minutes before dimming the backlight. |
| [power] dim-level | integer | 30 | Percent brightness when dimmed (1 to 100). |
| [power] battery-separate | boolean | false | Use the **-battery** times on battery power. |
| [power] lock-after-battery, screen-off-after-battery, sleep-after-battery, dim-after-battery | integer | 0 | The times used on battery. |
| [power] lock-before-sleep | boolean | true | Lock before suspending, including suspends started by the lid or power key (needs logind). |
| [menu] lock-command | string | "" | Lock command; empty detects one. |
| [menu] sleep-command | string | "" | Sleep command; empty detects one. |

Negative times count as 0. If the file has a syntax error, dkde-idle keeps the times already in force, logs **panel.toml cannot be read; keeping the idle times in use**, and shows the notification **Idle settings not changed**; the shipped defaults never lock, so replacing a working setup with them would be unsafe. Fix the file and save.

# ENVIRONMENT
**WAYLAND_DISPLAY**, **DISPLAY**
: Choose the backend: Wayland when WAYLAND_DISPLAY is set; X11 when only DISPLAY is set.

**DKDE_IDLE_SECONDS**
: Any value: minutes in the settings count as seconds, so a test does not wait for an hour.

**DKDE_DATA_DIR**, **XDG_CONFIG_HOME**, **XDG_DATA_DIRS**
: Locate the settings (see **panel.toml**(5)).

**DKDE_SYSFS_ROOT**
: Replaces **/sys** when it looks for a battery. For tests.

# FILES
**~/.config/dkde/panel.toml**
: The **[power]** and **[menu]** tables.

**$XDG_DATA_DIRS/dkde/panel.toml**
: System defaults (all times 0).

# EXIT STATUS
| Status | Meaning |
|---|---|
| 0 | **--help** or **--version** was printed. The daemon itself runs until it is killed and does not normally exit. |
| 1 | Cannot start or lost its display: **cannot connect to the compositor**, **the compositor does not offer ext-idle-notify-v1**, **lost the connection to the compositor**, or on X11 **cannot connect to the X server, or it has no MIT-SCREEN-SAVER extension**. The reason is on standard error. |
| 2 | An option is not recognised. |

If it exits with status 1 the autostart script starts it again after two seconds; after five exits in a row that each last less than ten seconds it gives up and shows a critical notification, **Screen lock**, "dkde-idle keeps ending: the screen will not lock by itself."

# SIGNALS
No signals are handled; SIGTERM and SIGINT end it at once. Brightness that it dimmed is not restored if it is killed while dimmed.

# DIAGNOSTICS
Messages go to standard error (the session's log; **~/.local/state/dkde/dkde-idle.log** when log files are on in Settings > For developers). Each time it arms it logs lines such as **lock after 10 minutes**.

**the compositor does not offer ext-idle-notify-v1**
: Use a compositor that does (dkde-compositor and labwc do). On a compositor without it, idle actions are impossible.

**no outputs to switch (the compositor lacks wlr-output-management)**
: The screens cannot be switched off; the lock and sleep times still work.

**no sleep command found: set [menu] sleep-command**
: Install a suspend tool or set the key.

**The screen could not be locked: REASON ...** (notification)
: The lock command failed. Check **[menu] lock-command** in Settings > Power & lock. The computer was not put to sleep.

**now on the battery** / **now on mains power**
: The power source changed; times were set up again.

# EXAMPLES
Lock after 5 minutes, switch off after 10 and sleep after 30: set them in Settings > Power & lock, or by hand:

```toml
[power]
lock-after = 5
screen-off-after = 10
sleep-after = 30
```
Test the whole chain quickly in a scratch session: run **DKDE_IDLE_SECONDS=1 dkde-idle** with **lock-after = 5** and the machine locks after 5 seconds of quiet. Do this only where you can unlock.

# SECURITY CONSIDERATIONS
The lock command is run through **/bin/sh -c** as you; keep **panel.toml** writable only by you. If the locker cannot be started or fails, the screen stays open and you are told by a notification that stays until dismissed. The shipped defaults never lock, so nothing locks by itself until you set **lock-after**.

# CONCURRENCY AND ATOMICITY
Single-threaded GLib main loop. One sleep at a time: a second request while the screen is locking is the same one.

# COMPATIBILITY
Wayland compositors with ext-idle-notify-v1 (and wlr-output-management for screens off); X11 servers with MIT-SCREEN-SAVER (and DPMS for screens off). Locking before suspends from the lid or power key needs logind or elogind.

# LIMITATIONS
On X11 the time is sampled once a second. dkde-idle has no option to inhibit itself (for example while a video plays) and no way to be queried; on Wayland, whether a playing video holds back the idle notifications is up to the compositor and is not verified here. Brightness changes need **brightnessctl** or **light**.

# TROUBLESHOOTING
**The screen never locks**
: Check that **lock-after** is above 0 in **panel.toml**, that a locker is installed (**command -v swaylock**), that **pgrep dkde-idle** shows it running, and the log for **lock after N minutes**.

**It locks but the computer does not sleep**
: The sleep command is missing, or the lock failed: see the notification text.

# SEE ALSO
dkde-settings(1), dkde-panel(1), dkde-compositor(1), dkde-help(1), panel.toml(5)

# COPYRIGHT
SPDX-License-Identifier: GPL-2.0-or-later

# AVAILABILITY
Source code and issue tracker: https://github.com/BearzRobotics/dkde

# VERSION
This manual describes dkde-idle 0.3.9-rc32 and the unreleased work after it.
