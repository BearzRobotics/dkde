% DKDE-CLOCK(1) Version 0.3.9-rc13 | DKDE Manual
% DKDE contributors
% 2026-12-13

# NAME
dkde-clock - stopwatch, countdown timer and alarm (time a task, count down, wake-up call, egg timer)

# SYNOPSIS
dkde-clock [-h | --help] [-V | --version]

dkde-clock

# DESCRIPTION
dkde-clock is a small window with three tabs: **Stopwatch**, **Timer** and **Alarm**. Use the stopwatch to time something with laps, the timer for a countdown of minutes and seconds (an egg timer, a break reminder), and the alarm to be told at a time of day.

The timer and the alarm run only while the window is open. There is no background service and nothing is saved between runs: closing the window cancels a running timer and a set alarm, and the stopwatch starts again from zero. When the timer ends or the alarm rings, the program sends a desktop notification, beeps and brings its window to the front. The program takes no operands.

# CONVENTIONS
Bold represents literal commands, options, buttons and keywords.
Italic or uppercase placeholders represent values supplied by the user.
[item] means optional; item... means repeatable; a | b means alternatives.
-- ends option processing: everything after it is an operand, never an option.
Times of day are local wall-clock time, 24-hour.

# THE WINDOW
Stopwatch
: A large display of elapsed time as **mm:ss.cc** (minutes, seconds, hundredths), or **h:mm:ss.cc** once an hour has passed. **Start** starts it and becomes **Stop**, which pauses it (the time is kept; **Start** goes on from it). **Lap** adds a line, newest first, **Lap N  lap time  (total time)**; it does nothing while the stopwatch is stopped. **Reset** stops the stopwatch, sets it to zero and clears the laps. The display is refreshed every 50 ms while it runs and not at all while it is stopped.

Timer
: **min** (0 to 999) and **sec** (0 to 59) set the length; the display shows it as **mm:ss** (or **h:mm:ss**) and follows the numbers while the timer is not running. The default is 5 minutes. **Start** begins the countdown and becomes **Cancel**, which abandons it and restores the display to the length chosen. **Start** with a length of 0 does nothing. While counting, the display rounds up, so it reads **00:01** until the end. At zero the timer stops, the button returns to **Start**, a notification **Timer finished** (The countdown has ended.) is sent, the display beeps and the window is presented. Changing the numbers while the timer runs does not change the running timer.

Alarm
: **Alarm at** takes an hour (0 to 23) and a minute (0 to 59); **Label (optional)** is text shown in the notification. **Set alarm** arms the alarm for the next time the wall clock shows that time (a time that has already passed today, or is the current minute, means tomorrow) and says **Alarm set for HH:MM, in H h M min.** Setting again replaces the earlier alarm: there is one alarm at a time, and no button to cancel it other than closing the window. When it is due the notification **Alarm** appears with the label (or **Time is up.**), the display beeps, the window is presented and the status line says **The alarm rang.** The label is read at the moment the alarm rings, so editing it after **Set alarm** changes the text. The alarm is checked every 2 seconds, so it can ring up to about 2 seconds after the minute starts.

# OPTIONS
-h, --help
: Print help to standard output and exit 0.

-V, --version
: Print **dkde-clock VERSION** to standard output and exit 0.

--
: End option processing.

Toolkit options (**--gtk-…**, **--gdk-…**, **--gapplication-…**) are passed to the toolkit. Any other option is reported on standard error as **dkde-clock: unknown option 'OPTION'** followed by **Try 'dkde-clock --help'.**, and the exit status is 2.

# OPERANDS
dkde-clock takes no operands.

# OUTPUT
Standard output has only the help or version text. Notifications go to the desktop. Messages from the program (for example that there is no notification service) go to standard error through the DKDE log.

# EXIT STATUS
0 on a normal exit, and for **--help** and **--version**. 2 when an option is not recognised. Other nonzero values mean the program could not start (for example no display); the reason is written to standard error.

# ENVIRONMENT
DISPLAY, WAYLAND_DISPLAY
: Which display the window opens on (used by the toolkit).

DBUS_SESSION_BUS_ADDRESS, XDG_RUNTIME_DIR
: How the session bus is found for notifications.

XDG_CONFIG_HOME, XDG_DATA_DIRS
: Where the shared appearance and style sheet are found (see FILES).

# FILES
$XDG_DATA_DIRS/dkde/style.css
: The stylesheet shared by every DKDE program. Anything in it can be overridden in ~/.config/dkde/style.css.

~/.config/dkde/dkde.toml
: Shared appearance (dark mode, accent colour, font).

dkde-clock has no settings of its own and writes no files.

# TIME KEEPING
```text
  Stopwatch, Timer          Alarm
  ---------------           -----
  boot-time clock           wall clock (local time)
  (keeps counting           checked every 2 s against
   while asleep)            the stored date + hh:mm
```

The stopwatch and the timer measure elapsed time with the boot-time clock, which goes on while the computer sleeps and does not move when the system clock is set. A timer that ran out during suspend therefore ends when the computer wakes, and a stopwatch includes the sleep. The alarm uses the wall clock instead: the date and the time of day are stored when it is set and compared with the local time every 2 seconds, so it follows a change of time zone, summer time or a corrected clock. An alarm set for 07:00 rings at 07:00 on the wall, even if the computer slept through it, as soon as the program next checks after waking.

# EXAMPLES
Open the clock window (it takes no operands and has no settings file):

```sh
dkde-clock
```

Egg timer: open the **Timer** tab, enter **min** 4 and **sec** 30, and press **Start**. The display counts down from 04:30; when it reaches zero the program sends the notification **Timer finished**, beeps and brings the window to the front. **Cancel** abandons the countdown and restores the chosen length. The window must stay open: closing it cancels the timer.

Wake-up call: open the **Alarm** tab, set **Alarm at** to 07:15 (24-hour), type a label such as *Take the bread out* and press **Set alarm**. The status line says **Alarm set for 07:15, in H h M min.** If 07:15 has already passed today, or is the current minute, the alarm is set for tomorrow. At 07:15 the notification **Alarm** shows the label. There is one alarm; pressing **Set alarm** again replaces it.

Timing a task with laps: open the **Stopwatch** tab, press **Start**, press **Lap** at each stage (newest first, as **Lap N  lap time  (total time)**), then **Stop**. **Start** goes on from the paused time; **Reset** sets zero and clears the laps.

Start the clock in the background from a shell or a script so the shell is free, and keep a running timer by leaving the window open:

```sh
dkde-clock &
```

Check the version, and use the exit status in a script. An unknown option prints **dkde-clock: unknown option '--no-such-option'** on standard error and returns 2; a normal close returns 0:

```sh
dkde-clock --version
dkde-clock --no-such-option; echo "status $?"
```

Show the program's own log messages, for example when no notification appears because there is no session bus (see DIAGNOSTICS):

```sh
DKDE_LOG=debug dkde-clock
```

**Warning:** nothing is saved. Closing the window, even by accident, cancels a running timer and the alarm and clears the stopwatch and its laps.

# DIAGNOSTICS
no session bus for a notification: MESSAGE
: Logged when the notification could not be sent because there is no D-Bus session bus. The beep and the window still happen; only the notification is missing. Start the program inside a desktop session.

Nothing happens when **Start** is pressed on the timer
: The length is 0 minutes and 0 seconds. Set a length.

# LIMITATIONS
One alarm, no repeat and no snooze; no alarms on other days than today or tomorrow. The alarm and the timer end when the window closes. Time of day is 24-hour only. Laps are not saved. The beep is the display's bell, which may be silent on some desktops.

# SECURITY
The program reads no input other than what is typed in the window, runs no other program, and sends nothing over the network. The only outside effect is a notification on the session bus.

# SEE ALSO
dkde-calendar(1), dkde-help(1)

# AUTHOR
DKDE contributors.

# LICENSE
GPL-2.0-or-later. The version 2 text is in the LICENSE file of the source code.

# AVAILABILITY
Source code: https://github.com/BearzRobotics/dkde

# VERSION
This manual describes dkde-clock 0.3.9-rc13.
