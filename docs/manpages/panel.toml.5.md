% PANEL.TOML(5) Version 0.3.9-rc31 | DKDE Manual
% DKDE contributors
% 2026-12-13

# NAME
panel.toml - configuration of the DKDE panel (taskbar, Start menu, clock, wallpaper, desktop icons) and of the idle, lock, sleep and battery behaviour

# SYNOPSIS
~/.config/dkde/panel.toml

$XDG_CONFIG_HOME/dkde/panel.toml (when XDG_CONFIG_HOME is set)

$XDG_DATA_DIRS/dkde/panel.toml (system defaults, shipped as data/panel.toml)

# DESCRIPTION
panel.toml holds the settings of **dkde-panel**(1) and of **dkde-idle**(1), and the power commands used by the Log Off, Restart, Shut Down, Lock and Sleep buttons. It is TOML. The Taskbar, Personalization, Power and lock, and Session pages of **dkde-settings**(1) write it; it can also be edited by hand. Search terms: taskbar position, top or bottom or side panel, autohide, clock format, date and time on the panel, 12-hour or 24-hour clock, other calendars on the clock, taskbar buttons, group windows, show labels, pinned apps, Start menu pinned apps, quick settings, wallpaper, background picture, slideshow, desktop icons, lock screen timeout, screen off, sleep after, dim screen, battery warnings, low battery, shutdown command, startup apps, input method, Chinese Japanese Korean typing.

The file is organised in tables: **[panel]**, **[notifications]**, **[desktop]**, **[wallpaper]**, **[menu]**, **[session]** and **[power]**, and optional **["applet:NAME"]** tables. Every key is optional; the value written next to it below is the one the shipped defaults file sets (and the programs use when the file is missing altogether).

# FILE LOCATION AND PRECEDENCE
```text
  value asked for by the program, with the program's own fallback  (lowest)
        |
  system defaults: first of
     $DKDE_DATA_DIR/panel.toml                  (developer override)
     <program directory>/../share/dkde/panel.toml
     the first $XDG_DATA_DIRS/dkde/panel.toml that exists
        |   merged key by key: a key in your file replaces only that key
        v
  ~/.config/dkde/panel.toml                                        (highest)
  ($XDG_CONFIG_HOME/dkde/panel.toml when XDG_CONFIG_HOME is set)
```
Your file needs to hold only what you changed. Keys in neither file take the fallback the program uses (the same as the shipped value in every case below, except where stated).

Reading rules:

- The panel and **dkde-idle** watch your file and re-read it as soon as it is saved. Most keys apply at once; keys marked "at start" or "next sign-in" below do not.
- A wrong type for a key (text where a number is expected, a number where a list is expected, and so on) is logged as **panel.toml: [group] key: expected an integer, found string; using default** and the default is used for that key. A number given as text is **not** converted, except that a number or boolean given where text is expected is read as its text. A number that does not fit in 32 bits is reported as out of range.
- A **syntax error** in your file is logged with file, line and column; then the system defaults are used, the file is never overwritten while it is broken (changes made in Settings are refused with an error), and **dkde-idle** keeps the times already in force and shows a notification "Idle settings not changed". Fix the file and save.
- Unknown tables and keys are kept and ignored; saving from Settings keeps them, and keeps comments and the order of keys.
- Lists are TOML arrays of strings: **["a.desktop", "b.desktop"]**. A list with any item that is not a string is reported and treated as if the key were missing.
- The file contains no secrets. It is not made private by the programs.

# [panel]
| Key | Type | Default | Meaning |
|---|---|---|---|
| height | integer | 40 | Thickness of the bar in pixels (its height at the top or bottom, its width at the left or right). A value of 0 or less means 40. |
| position | string | "bottom" | The screen edge: **bottom**, **top**, **left** or **right** (case does not matter). Any other word means bottom. Changing it rebuilds the bars. |
| autohide | boolean | false | The bar slides out of the way; move the pointer to the edge to show it. |
| start-icon | string | "" | The picture on the Start button, for a distribution's logo: the name of an icon of the theme (**start-here**), or the full path of a picture (PNG, SVG, JPEG; an ordinary file of at most 8 MiB and 16 million pixels, shown 24 pixels high, or larger when **start-label** is false). Empty, or a file that cannot be used (it is logged), gives the grid icon. Changing it rebuilds the bars. |
| start-label | boolean | true | Show the word "Start" beside the picture, on a coloured button. False shows the picture alone, sized to the bar, in place of the button. A side panel never has the word. |
| other-monitors | boolean | true | A taskbar on the second and later screens too. The first (main) screen, chosen in Settings > Display (**[display] primary** in **dkde.toml**), carries the Start menu, power window and desktop icons. |
| screen | string | all | Which screen carries the taskbar: **all**, or a connector name such as **HDMI-A-1** (Settings > Taskbar > Show taskbar on). A connector that is not plugged in counts as **all**. The Start menu and power window open on that screen. |
| clock-format | string | "%-I:%M %p\n%-m/%-d/%Y" | The clock text. **strftime** codes (as GLib's DateTime format: **%H** hour 00-23, **%I** 01-12, **%M** minute, **%p** AM/PM, **%d**, **%m**, **%Y**, **%a**, **%b**, and the glibc flag **%-** to leave off leading zeros), **\n** starts a new line. The default is 12-hour time over the date. For 24-hour time use **"%H:%M\n%Y-%m-%d"**; with seconds, **"%H:%M:%S\n%Y-%m-%d"** (Settings > Date & time has presets for both). The % codes always give the Gregorian calendar; see the @ codes below. |
| clock-calendar | string | "gregorian" | Calendar that the @ codes count in: **gregorian, julian, fixed** (13 months), **rosquin_weeks** (28 weeks, no months), **rosquin_months** (7 months of 4 weeks), **rosquin_quarters** (4 quarters of 7 weeks), **chinese, hebrew, coptic, ethiopian**. |
| clock-rosquin-layout | string | "months" | Older setting: a format that uses **@D** with **clock-calendar = "gregorian"** counts in this Rosquin layout: **weeks**, **months** or **quarters**. |
| clock-font | string | "" | A font for the clock, as **"Family Size"** (for example **"Sans 14"**; the size is optional). Empty uses the theme font. Text with a quote, brace, semicolon or backslash is ignored. Chosen in Settings > Date & time. |
| calendar-app | string | "" | The program the clock calendar's **Open in Calendar** button starts, as a command line (quoted as in a shell, so **thunderbird -calendar** works). Empty uses the program chosen for calendar files (**text/calendar**) if it lists that type itself (a text editor does not count), else **dkde-calendar**. **dkde-calendar** and **gnome-calendar** are given the selected day (**--date YYYY-MM-DD**); any other program is just started (the chosen program by its desktop entry). |
| group-windows | boolean | true | One taskbar button per application (with a count) instead of one per window. |
| show-labels | boolean | false | Show window titles on the buttons; false shows icons only. Ignored on a side panel (left or right), which is too narrow for titles. |
| taskbar-pinned | list of strings | [] | Apps pinned to the taskbar, as desktop file IDs (for example **"dkde-files.desktop"**). Right-click a taskbar button or a Start menu app to pin or unpin. |
| quick-settings | list of strings | all six | Which quick settings the flyout shows, from **network, bluetooth, airplane, sound, brightness, battery**. If the key is present, only the names listed are shown (an empty list shows none); names that do not exist are ignored; if the key is missing, all are shown. |
| battery-percent | boolean | false | Write the battery charge as a number beside the battery icon (laptops). |
| network-notifications | boolean | true | A notification when the computer connects to a network or loses its connection. A loss is announced only after 20 seconds, so a Wi-Fi drop that comes back at once says nothing. |

**Clock date codes (@ codes).** Inside **clock-format** these stand for dates in the calendar named by **clock-calendar**: **@Y** year, **@n** month name, **@m** month number, **@d** day of the month, **@N** weekday name, **@e** weekday number, **@@** a literal @. Rosquin codes always give Rosquin values whatever the calendar: **@g** the day's glyph (drawn in the Rosquin Glyphs font, which the panel installs for its own use under **~/.cache/dkde/**), **@D** day code, **@y** day of the year (starts at 1 on September 21) and **@w** week of the year. Example: **"%-I:%M %p\n@N, @n @d, @Y"**. The clock redraws once a minute, or every second when the format prints seconds (**%S**, **%T**, **%s**, **%X**, **%r** or **%c**), and also when the time is set, when the machine wakes, and when the time zone (**/etc/localtime**) changes.

# [notifications]
| Key | Type | Default | Meaning |
|---|---|---|---|
| dnd | boolean | false | Do Not Disturb: no popups. Every notification is still kept in the history (**dkde-panel msg notifications**, or Notifications in the quick settings). Also **dkde-panel msg dnd-on**, **dnd-off**, **dnd-toggle**. |
| critical-through-dnd | boolean | true | A notification sent with critical urgency still pops up while Do Not Disturb is on. |
| position | string | "top-right" | Where popups stack: **top-right, top-left, bottom-right, bottom-left**. A change applies once the popups on the screen are gone. |
| timeout | integer | 6 | Seconds a popup stays when the program does not ask for a time; 0 keeps it until it is dismissed. 0 to 3600. |
| muted | list of strings | [] | Programs whose popups never show, by the name they send (case is ignored). Their notices are still in the history. |

# [desktop]
| Key | Type | Default | Meaning |
|---|---|---|---|
| icons | boolean | true | Show the files of your Desktop folder (the XDG desktop directory, usually **~/Desktop**) as icons on the wallpaper of the main screen. Read when the panel starts. Nothing is shown when the folder does not exist. |
| snap-to-grid | boolean | true | Snap desktop icons to a grid when you move them. Icon positions are saved in **~/.config/dkde/desktop.toml**. |

# [wallpaper]
| Key | Type | Default | Meaning |
|---|---|---|---|
| image | string | "" | Path to a picture; empty shows the solid colour. Also copied (scaled) for the login screen unless **[greeter] share-background** is false in dkde.toml. |
| color | string | "#3a6ea5" | Solid background colour: **#rrggbb**, or any colour GTK can read (a name such as **steelblue**, **rgb(58,110,165)**); anything else logs a warning and the default is used; shown behind or instead of the picture. |
| fit | string | "cover" | How the picture fills the screen: **cover** (fill and crop), **contain** (fit inside), **fill** (stretch) or **center** (natural size, shrunk only if it is bigger). Any other word means cover. |
| slideshow-dir | string | "" | A folder of pictures to cycle through; replaces **image** when it holds pictures. Not searched recursively; files ending .jpg, .jpeg, .png, .webp, .bmp, .gif or .svg (any case) are used, in case-insensitive name order. |
| slideshow-minutes | integer | 10 | Minutes between pictures. 0 keeps the first one; with one picture it never changes; the longest interval is one week. |

# [menu]
| Key | Type | Default | Meaning |
|---|---|---|---|
| pinned | list of strings | ["dkde-files.desktop", "dkde-term.desktop", "dkde-settings.desktop", "dkde-store.desktop"] | Apps pinned at the top of the Start menu, in order, as desktop file IDs. If your list is not an array of strings the shipped one is used. |
| recent-count | integer | 5 | How many recently used apps the Start menu lists. 0 hides them. |
| shutdown-command | string | "" | Command for Shut Down. Empty: **loginctl poweroff** when logind (or elogind) runs and **loginctl** exists, otherwise **poweroff**. |
| restart-command | string | "" | Command for Restart. Empty: **loginctl reboot** with logind, otherwise **reboot**. |
| logoff-command | string | "" | Command for Log Off. Empty: ends the session of the compositor or window manager in use (for dkde-compositor and dkde-wm that is **sh -c 'kill "$DKDE_SESSION_PID"'**; for labwc **labwc --exit**). |
| lock-command | string | "" | Command that locks the screen. Empty: the first of **swaylock, gtklock, waylock, swaylock-effects** on Wayland, or **xsecurelock, i3lock, slock, xlock** on X11, that is installed. |
| sleep-command | string | "" | Command that suspends the computer. Empty: **loginctl suspend** with logind, else the first of **zzz, pm-suspend, systemctl suspend** that is installed. |

The shutdown, restart and logoff commands are split into words as a shell would (quotes work) and run directly, not through a shell (the one exception: the shutdown command when the battery reaches its critical level (**[power] critical-battery-action**) is started through **sh -c**, so a command with shell syntax such as **a && b** works only there); if one cannot be parsed the log says **panel.toml: cannot parse KEY='COMMAND'**. The lock and sleep commands are started by the screen-lock helper, which runs them as shell command lines. Old files that still hold the values that once shipped (**poweroff**, **reboot**, **labwc --exit**) are treated as empty. If no command can be found, the button logs **no sleep command found; set [menu] sleep-command** (or the matching message) and nothing happens.

# [session]
| Key | Type | Default | Meaning |
|---|---|---|---|
| startup-apps | boolean | true | Start the freedesktop autostart entries (in **~/.config/autostart** and **/etc/xdg/autostart**) when you sign in. The Startup apps page of dkde-tasks(1) turns each one on or off. They are started once per session even if the panel restarts. |
| input-method | string | "auto" | For typing Chinese, Japanese, Korean and the like: **"auto"** starts fcitx5 (or else IBus) only when the system language is one of those, **"fcitx5"** or **"ibus"** always starts that one if installed, **"off"** never (any other word behaves as off). Takes effect at the next sign-in. |

# [power]
Read by **dkde-idle** (idle actions), by the panel (battery warnings) and by the lock and sleep helpers used by the buttons. Times are in **minutes**; 0 never. With **DKDE_IDLE_SECONDS** set in the environment of dkde-idle, minutes count as seconds (for testing).

| Key | Type | Default | Meaning |
|---|---|---|---|
| lock-after | integer | 0 | Minutes without keyboard or pointer use before the screen is locked. |
| screen-off-after | integer | 0 | Minutes before the screens are switched off (wlr-output-power-management on Wayland, falling back to wlr-output-management; DPMS on X11); they come back on input, and are switched on again if one stays dark. |
| sleep-after | integer | 0 | Minutes before the computer is suspended (after locking, see **lock-before-sleep**). |
| lock-before-sleep | boolean | true | Lock before sleeping, so the machine wakes locked. A sleep started by dkde is not carried out when the screen cannot be locked (except for a critically low battery). With logind, a lid or power-key suspend is delayed until the lock is in place. |
| dim-after | integer | 0 | Minutes before the backlight is dimmed (needs **brightnessctl** or **light**); restored on input. Commented out in the shipped file. |
| dim-level | integer | 30 | Brightness in percent when dimmed, clamped to 1 to 100. A screen already dimmer than this is not brightened. |
| battery-separate | boolean | false | Use the "-battery" twin of each time below while the computer runs on its battery (checked every 15 seconds). |
| lock-after-battery, screen-off-after-battery, sleep-after-battery, dim-after-battery | integer | 0 | The times used on battery when **battery-separate** is true. |
| low-battery | integer | 15 | Percent at which a notification warns while discharging; 0 turns the warnings off. 0 to 100. |
| critical-battery | integer | 5 | Percent for a second notification that stays until dismissed and, 30 seconds later and if the charger is still out, the action below. A halfway reminder is shown between the low and critical levels. 0 to 100. |
| critical-battery-action | string | "poweroff" | **poweroff**, **sleep** (uses **[menu] sleep-command**) or **none** (warn only). Case does not matter; any other word means poweroff. |

A computer without a battery is never checked. The changes apply the moment the file is saved.

# ["applet:NAME"]
Programs of your own shown on the bar, beside the tray (so a clock, a weather figure, a mail count). Each program has its own table; NAME is letters, digits, **-** and **_**, up to 32, and the applets are shown in the order they are written in the file. At most 12 are run. Nothing is installed or loaded into the panel: it starts the program as any other, with no shell, and reads what it prints. Dkde-settings does not edit these tables; edit the file, and the change applies when it is saved.

| Key | Type | Default | Meaning |
|---|---|---|---|
| command | string | none | The program and its arguments, split as a shell would split them (quotes and backslashes) but **with no shell**: no variables, **~**, pipes or globs. For those, write **sh -c '...'**. Required; a table without it is reported and left out. |
| interval | integer | 60 | Seconds from the end of one run to the start of the next, 1 to 86400. A run that takes more than 10 seconds is stopped. A wrong value is reported and 60 is used. |
| stream | boolean | false | Keep the program running instead: every line it prints replaces what is shown. When it stops it is started again after 5 seconds, then 10, doubling to 2 minutes, and back to 5 after a run of 30 seconds. **interval** is not used. The program is ended when the panel ends. |
| on-click | string | "" | A command (split as above) run when the applet is left-clicked. An interval applet is run again a second later, to show what the click changed. |
| on-right-click | string | "" | The same for a right click. |
| max-chars | integer | 24 | The longest text shown, in characters, 1 to 80; more is cut with an ellipsis. |
| enabled | boolean | true | **false** leaves the applet out without removing its table. |

What a program prints: one line of **TEXT**, a TAB, **TOOLTIP**, a TAB and **ICON**; only the text is needed. An interval program's first line is used (the rest is ignored); a stream's every line. In the tooltip a **\n** is a new line. The icon is the name of a theme icon (**weather-clear-symbolic**) or the full path of a picture. Control characters are replaced by spaces, a line that is not valid UTF-8 or longer than 4096 bytes is dropped, and the program's error output is thrown away. An applet with neither text nor icon is not shown, so a program hides its applet by printing an empty line. The program runs with your rights and has no input.

# EXAMPLES
A battery-style figure from a script, and a stream that follows the keyboard layout, with a click to switch it:

```toml
["applet:weather"]
command = "/home/me/bin/weather"
interval = 600
on-click = "xdg-open https://example.org/forecast"

["applet:layout"]
command = "/home/me/bin/watch-layout"
stream = true
max-chars = 4
```

where **weather** prints, for example, `printf '%s\t%s\t%s\n' "22°C" "Sunny\nWind 5 km/h" weather-clear-symbolic`.

A 24-hour clock with the date, the bar at the top, and window titles on the buttons:

```toml
[panel]
position = "top"
clock-format = "%H:%M\n%Y-%m-%d"
show-labels = true
```

Lock after 10 minutes, switch the screen off after 15, sleep after 30, with shorter times on battery:

```toml
[power]
lock-after = 10
screen-off-after = 15
sleep-after = 30
battery-separate = true
lock-after-battery = 3
screen-off-after-battery = 5
sleep-after-battery = 10
```

A rotating wallpaper from a folder (the path is a placeholder for your own):

```toml
[wallpaper]
slideshow-dir = "/home/you/Pictures/wallpapers"
slideshow-minutes = 30
fit = "cover"
```

Apply a hand edit at once without waiting for the file watch (the panel must be running):

```text
dkde-panel msg reload
```

# FILES
**~/.config/dkde/panel.toml**
: This file.

**$XDG_DATA_DIRS/dkde/panel.toml**
: The system defaults; deliberately lists every key with its default.

**~/.config/dkde/dkde.toml**
: Shared appearance and **[display] primary** (main screen), **[location]** (used by the glyph clock), **[greeter]** sharing flags. Not part of this file.

**~/.config/dkde/desktop.toml**
: Where the desktop icons were put.

**~/.config/dkde/calendar.toml**
: The calendar events whose reminders the panel notifies.

# DIAGNOSTICS
Messages go to the panel's log (standard error; **~/.local/state/dkde/dkde-panel.log** when Settings > For developers has log files on).

**panel.toml: [panel] height: expected an integer, found string; using default**
: A value of the wrong type. Write numbers without quotes and booleans as bare true or false.

**panel.toml: [group] key: N is out of range; using default**
: An integer that does not fit in 32 bits.

**FILE: using the defaults until the file is fixed; settings will not be saved**
: Syntax error in your file. Settings refuses to save until fixed.

**cannot watch FILE: REASON**
: The folder could not be watched; changes need a panel restart or **dkde-panel msg reload**.

# COMPATIBILITY
The table names and keys are stable; keys are only added. A file written for an earlier version keeps working: the old **clock-rosquin-layout** is still honoured, and an old **.conf** file is not converted automatically (the log suggests **dkde-setup --migrate-config**).

# SEE ALSO
dkde-panel(1), dkde-idle(1), dkde-settings(1), dkde-notify(1), compositor.toml(5)

# VERSION
This manual describes dkde 0.3.9-rc31 and the work after it. The file format has no version number of its own.
