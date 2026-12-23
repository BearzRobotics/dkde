% CALENDAR.TOML(5) Version 0.3.9-rc13 | DKDE Manual
% DKDE contributors
% 2026-12-13

# NAME
calendar.toml - settings, events and day notes of dkde-calendar (and of the panel's reminders)

# DESCRIPTION
**calendar.toml** is the file in which dkde-calendar(1) keeps its settings, the events you add and the note for each day. The panel reads the same file to send reminders; dkde-settings(1) edits some of its keys. The Windows program rosquin-calendar(1) uses a file of the same format and keys. The format is TOML. Every key has a default, listed here and written out in the shipped file, so an empty or missing file is valid.

Most of the file is written by the calendar itself (the settings changed in the window, every event and every note). Settings you change by hand while the calendar is closed are used the next time; while it is open the file is watched and re-read when it changes.

# FILES AND PRECEDENCE
```text
  shipped defaults                   your file
  $DKDE_DATA_DIR/calendar.toml       ~/.config/dkde/calendar.toml
  or <program>/../share/dkde/        ($XDG_CONFIG_HOME/dkde/calendar.toml)
  or $XDG_DATA_DIRS/dkde/
          |                                   |
          +-----------> merged key by key <---+      (your key wins)
                              |
                              v
        value used  (missing or wrong type: the default, with a warning)
```
The shipped file is read first and your file is laid over it key by key. A key you do not set keeps the shipped value; a value of the wrong type is ignored with a warning and the default is used. Changes made in the window are written to your file only (never to the shipped one), by writing a temporary file and renaming it, under a lock file in **$XDG_RUNTIME_DIR** (see FILES in dkde.toml(5)). If your file is not valid TOML a warning is logged, the defaults are used and nothing is written until the file is fixed, so a typo can never wipe it out. The file is made readable by its owner only (it holds your appointments): the program applies that when it loads the file, if the file was readable by others before. On Windows the file is **%APPDATA%\dkde\calendar.toml**, there is no lock and no watcher.

Unknown keys and groups are kept and ignored.

# [view]
**system**
: Type text, default **"gregorian"**. The calendar the grid opens with: **julian**, **gregorian**, **fixed** (the International Fixed Calendar, 13 months of 28 days), **rosquin_weeks**, **rosquin_months**, **rosquin_quarters**, **chinese**, **hebrew**, **coptic** or **ethiopian**. The older value **rosquin** is read as **rosquin_months**; anything else reads as **gregorian**. Choosing another calendar on screen does not change this; the **Save as default** button does.

**novus-ordo**, **tlm-1962**, **orthodox-ru**
: Type true/false, default **false**. Lay the Novus Ordo (current Roman calendar), the 1962 Roman (Traditional Latin Mass) or the Russian Orthodox observances over the grid. Saved by **Save as default**.

**named-days-only**
: Type true/false, default **true**. Show only days that have a named observance in the list. Saved by **Save as default**.

**hidden**
: Type list of text, default empty. Ids of local calendars and online calendar accounts whose events are not shown. Set by the **Calendars** menu.

**mode**
: Type text, default **month**. What the window shows: **month**, **week**, **day** or **agenda**. Saved as soon as the button is pressed.

**twelve-hour**
: Type true/false, default **true**. A 12-hour clock in the calendar and in reminders; false gives 24-hour. Saved as soon as it is changed (the panel's reminders share it).

**native-script**
: Type true/false, default **false**. In the Chinese, Hebrew, Coptic and Ethiopian calendars also write the month, day and year in their own script. Needs a font with that script: the program carries open-source ones, or name your own with **native-font**.

**native-font**
: Type text, default empty. The family name of a font of your own for the native names (for example **"Noto Sans CJK SC"**). Empty uses the carried fonts.

# [location]
Where the moon phases are seen from. A phase is one instant for the whole Earth; the place decides which local day it falls on. Read by dkde-calendar and by the panel's clock. Not used by the Windows program.

**latitude**
: Type number (degrees north), default **42.7889** (Lake Odessa, Michigan). No range check was found in the source.

**longitude**
: Type number (degrees east; west is negative), default **-85.1417**.

**timezone**
: Type text, default **"America/Detroit"**. The IANA name of the clock that place keeps, summer time included. Empty: local mean solar time from the longitude, rounded to a whole hour, with no summer time. A name that GLib does not know is treated like an unknown zone (not verified which zone results).

# [sync]
**ics-file**
: Type text (a path), default empty. An iCalendar file that the events are kept in step with; see SYNC FILE in dkde-calendar(1). Set by **Options ▸ Choose sync file…**. Empty: no sync.

# [todo.ID]
One group per task, written by the **Tasks** view. ID is letters, digits, **-** and **_**.

| Key | Type | Default | Meaning |
|---|---|---|---|
| title | text | empty | what needs doing |
| notes | text | empty | longer text |
| due | text | none | the due day, **YYYY-MM-DD**; without it the task has no date |
| due-time | text | none | the due time, **HH:MM**; only with **due** |
| priority | text | none | none, high, medium or low |
| done | bool | false | ticked off |
| completed | text | none | the day it was ticked off, **YYYY-MM-DD** |
| calendar | text | empty | the id of a local calendar, as for an event |
| categories | text | empty | labels separated by commas |
| uid | text | empty | the iCalendar UID of an imported task |

Tasks are written to **.ics** files as **VTODO** (Export, Import).

# [cal.ID]
One group per local calendar, written by the calendar's **Calendars > Manage calendars** window. ID is letters, digits, **-** and **_** only (up to 40); a group with another name is ignored.

| Key | Type | Default | Meaning |
|---|---|---|---|
| name | text | the id | what the menus show |
| color | text | default | default, red, orange, yellow, green, teal, blue, purple, pink or gray: the colour of the calendar's events that have none of their own |

# [event.ID]
One group per event, written by the calendar; ID is a hexadecimal number made from the time of creation. Do not edit these by hand while the calendar is open. A group whose **date** is missing or not a valid date is ignored.

| Key | Type | Default | Meaning |
|---|---|---|---|
| title | text | empty | the event's title |
| location | text | empty | the place |
| notes | text | empty | free text |
| uid | text | empty | the iCalendar UID (kept for import, export and sync) |
| date | text | (required) | first day, **YYYY-MM-DD**, Gregorian |
| end-date | text | the date | last day; before the first day counts as the first day |
| all-day | true/false | false | no times |
| start | text | 09:00 | **HH:MM**, 24-hour, local wall-clock time |
| end | text | 10:00 | **HH:MM** |
| repeat | text | none | none, daily, weekly, monthly or yearly |
| color | text | default | default, red, orange, yellow, green, teal, blue, purple, pink or gray |
| remind | number | -1 | minutes before the start: -1 none, 0 at the start, 5, 10, 15, 30, 60, 120, 1440, 2880 or 10080 |
| tz | text | empty | the time zone (IANA name, e.g. Europe/Paris) the start and end are written in; empty is this computer's own time. Shown and reminded at local time; exported as **TZID**. Ignored for all-day events |
| calendar | text | empty | the id of the local calendar the event is on (see **[cal.ID]**); exported as **X-DKDE-CALENDAR** |
| categories | text | empty | labels separated by commas ("Client,Urgent"); exported as **CATEGORIES**; found by the search |
| remind-more | text | empty | more reminders, minutes before the start separated by commas ("60,1440"): up to five besides **remind**; each once, none longer than a week; each becomes its own alarm in an exported .ics |
| rrule, except, recurrence | text | empty | the repeat rule, skipped days and changed-occurrence marker of an imported series; written only for those |

Times carry no zone: they are wall-clock times. An event in an example file:

```toml
[event.18e1c2a4d5f00]
title = "Dentist"
location = "Main Street"
date = "2026-12-15"
end-date = "2026-12-15"
all-day = false
start = "09:00"
end = "10:00"
repeat = "none"
color = "blue"
remind = 30
```

# [notes]
One key for each civil day with a note: the key is the date **"YYYY-MM-DD"** and the value the text. Setting an empty note removes the key.

```toml
[notes]
2026-12-25 = "Dinner at 4"
```

# OTHER FILES
**calendar.toml.sync-state** and **calendar-removed-by-sync-TIME.ics** are kept beside the file; see dkde-calendar(1) (CONCURRENCY AND ATOMICITY, SYNC FILE).

# EXAMPLES
Open on the Hebrew calendar with the Russian Orthodox days:

```toml
[view]
system = "hebrew"
orthodox-ru = true
```

Moon phases for London, with a 24-hour clock:

```toml
[view]
twelve-hour = false

[location]
latitude = 51.5074
longitude = -0.1278
timezone = "Europe/London"
```

# TROUBLESHOOTING
Nothing I change in the window is remembered
: The file has a syntax error; the log says **using the defaults until the file is fixed; settings will not be saved**. Fix or remove the file (keep a copy first: it holds your events).

An event does not show
: Check that its group is named **[event.SOMETHING]** and that **date** is a real date in **YYYY-MM-DD**.

# SEE ALSO
dkde-calendar(1), rosquin-calendar(1), dkde-settings(1), dkde-panel(1)

# VERSION
This manual describes the file as written by DKDE 0.3.9-rc13.
