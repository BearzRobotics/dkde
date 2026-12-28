% ROSQUIN-CALENDAR(1) Version 0.3.9-rc31 | DKDE Manual
% DKDE contributors
% 2026-12-13

# NAME
rosquin-calendar - the DKDE calendar as one standalone Windows program: month grid in ten calendar systems, Rosquin calendar with glyphs, moon phases, events, notes and reminders

# SYNOPSIS
rosquin-calendar.exe

# DESCRIPTION
rosquin-calendar.exe is the whole of dkde-calendar(1) built for 64-bit Windows as a single executable. It needs no installer, no runtime and no data files: the glyph font, the branding picture, the open-source fonts for the Chinese, Hebrew, Coptic and Ethiopian names, the liturgical tables and the default settings are inside it. It draws with the Win32 and GDI interfaces and shares the calendar rules with dkde-calendar (the calendar systems, the Rosquin calendar, the moon, the glyph, the liturgical tables, events and iCalendar code). Use it to look up a day in another calendar (Julian, Gregorian, Fixed, Rosquin, Chinese, Hebrew, Coptic, Ethiopian), find the Rosquin day code, keep appointments and a note for each day, and import or export .ics files.

It is built on request with `zig build wincal` (the step is not part of the normal build or of the tests) and written to **zig-out/bin/rosquin-calendar.exe**, from any host that can run Zig. It has been checked under Wine; it has not been run on a Windows machine, so everything below describes the source, not a Windows test.

It takes no command-line arguments: any argument is ignored (there is no **--help** and no **--version**). It has no console window.

The Linux program dkde-calendar(1) is the reference for the calendar systems, the Rosquin calendar, the glyph, the liturgical calendars and the sync file; this page describes what differs and what is specific to Windows.

# CONVENTIONS
Bold represents literal menu items, keys and keywords.
Dates are written year-month-day (**2026-11-06**), Gregorian, unless a calendar system is named. Times are 24-hour **09:00** in the event window.
Paths use Windows syntax; **%APPDATA%** is the usual per-user application-data folder.

# OPTIONS
None. The program has no command line: every argument is ignored, **--help** and **--version** included (they do not print anything and the window opens as usual), and **--** has no meaning. Everything is set in the window (Calendar and Options menus) or in **%APPDATA%\dkde\calendar.toml**, whose keys are in calendar.toml(5).

# THE WINDOW
```text
 +----------------------------------------------------------------------+
 | File  Edit  Calendar  Go  Options                           (menu)   |
 +----------------------------------------------------------------------+
 | title, calendar selector, liturgical and other check boxes, buttons  |
 +----------------------------------------+-----------------------------+
 |                                        | selected day: names, other  |
 |  month grid (13 or 7 columns)          | calendars, observances,     |
 |  scrolls when it does not fit          | events, Edit / Del          |
 |                                        +-----------------------------+
 |                                        | note for the day (text box) |
 +----------------------------------------+-----------------------------+
```
The layout above is a sketch of the arrangement, not exact proportions. The window opens no bigger than 1500 by 860 pixels and no bigger than the usable part of the screen (less 20 pixels), centred. A grid that does not fit scrolls, with scroll bars, the mouse wheel and the keys.

File
: **New event** (Ctrl+N), **Import calendar file…**, **Export calendar…**, **Choose sync file…**, **Sync now**, **Save this view as the default**, **Save the Rosquin font…**, **Exit**.

Edit
: The copy forms: **Copy date as text** (Ctrl+C), **Copy day code**, **Copy glyph (needs the Rosquin font)**, **Copy glyph and text**, **Copy date as 2026-11-06**. The same list appears on a right-click on a day. The glyph forms are offered only in the Rosquin systems.

Calendar
: One radio item for each of the ten systems (Julian, Gregorian, Fixed, the three Rosquin layouts, Chinese, Hebrew, Coptic, Ethiopian). The same choice is a button under the title.

Go
: **Today** (Home), **Go to date…** (Ctrl+G), **Previous Leap Day**, **Next Leap Day**, **Previous Year-End Day**, **Next Year-End Day** (the Rosquin special days). Go to date accepts a civil date, and in the Rosquin systems a day code and a year with a day of the year, as in dkde-calendar(1).

Options
: **12-hour clock**, **Named days only**, **Show native script**, **Native font…** (choose a font of your own for the native names), **Use the built-in native fonts**, **Native font check…** (shows which font each script is drawn in on this PC), **Where are my settings?** (shows the path of the settings file). The liturgical calendars (Novus Ordo, Traditional 1962, Russian Orthodox), Named days only and Native script are also in one **Show** drop-down.

Keys
: **Left**, **Right**: previous, next day. **Up**, **Down**: one week (13 days in the Rosquin systems). **Page Up**, **Page Down**: previous, next page (month, quarter or year, as the system defines it). **Home**: today. **Ctrl+G**: Go to. **Ctrl+N**: new event. **Ctrl+C**: copy the date as text. Clicking a day selects it; right-clicking opens the copy menu. The mouse wheel scrolls a grid that does not fit, otherwise it changes page; with Ctrl held it changes page.

Events
: **New event** opens a window with title, place, first and last date (**2026-11-06**), **All day**, start and end time (**09:00**), **Repeat** (does not repeat, every day, week, month, year), **Reminder** (none, at the start, 5, 10, 15, 30 minutes, 1, 2 hours, 1, 2 days or 1 week before), **Colour** and **Notes**. **Edit** and **Del** are beside each event in the side panel; deleting asks first.

# ENVIRONMENT
APPDATA
: Where the settings folder is: **%APPDATA%\dkde\calendar.toml**. Without it the settings file cannot be located and the program runs on the built-in defaults, saving nothing (not verified).

ROSQUIN_SHOT, ROSQUIN_SYS, ROSQUIN_DATE, ROSQUIN_NATIVE, ROSQUIN_SHOW
: Test hooks, not for normal use. **ROSQUIN_SHOT=FILE.bmp** writes the first painted frame to FILE.bmp (it is overwritten) and then the program exits at once with status 0. **ROSQUIN_SYS=0..9** chooses the calendar system by number (in the order of the Calendar menu). **ROSQUIN_DATE=YYYY-MM-DD** selects a day. **ROSQUIN_NATIVE=1** turns the native script on. **ROSQUIN_SHOW=1..7** turns on liturgical calendars by bits (1 Novus Ordo, 2 Traditional 1962, 4 Russian Orthodox).

# FILES
%APPDATA%\dkde\calendar.toml
: Settings, events and notes, in the same format and with the same keys as dkde-calendar(1)'s calendar.toml; see calendar.toml(5). It is created from the built-in defaults on the first run. A file can be copied between the Windows and Linux programs. Changes are written as they are made (calendar system, liturgical calendars, named days only, 12-hour clock, native script and font, sync file, each event and note) by writing a temporary file and renaming it over the old one, so a crash cannot leave half a file. Options, **Where are my settings?** shows the exact path.

The file chosen with **Choose sync file…**
: An iCalendar file kept in step with the events (see SYNC below).

FILE.before-dkde
: A copy of a sync file written by another program, made before the first time it is replaced.

A file you choose for **Save the Rosquin font…**
: The glyph font RosquinGlyphs.ttf, which you can then install (right-click, **Install**) to show copied glyphs in other programs. The program itself loads the font from memory for its own window and installs nothing.

# CONFIGURATION
The keys read are **view.system**, **view.novus-ordo**, **view.tlm-1962**, **view.orthodox-ru**, **view.named-days-only**, **view.twelve-hour**, **view.native-script**, **view.native-font**, **sync.ics-file**, and the **[event.ID]** and **[notes]** groups; calendar.toml(5) describes them. The **[location]** group is not used: moon phases are always worked out for the built-in place, Lake Odessa, Michigan (latitude 42.7889, longitude -85.1417), and a phase falls on the day it has in this PC's own time zone, summer time included. Online calendars (the **[account]** groups of dkde.toml) are not read on Windows. The system and liturgical choices on screen are temporary: **Save this view as the default** writes them (it is greyed while the view is the saved one).

There is no file lock and no change watcher on Windows. Edit the settings file only while the program is closed; a change made while it runs is not seen and may be overwritten by the next change made in the window.

# REMINDERS
There is no panel on Windows, so the program shows its own reminders: every 15 seconds it checks which reminders have come due since the last look and shows them in one message box on top of the other windows. Reminders appear only while the program is running; one that falls due while the program is closed is not shown later.

# SYNC
**Choose sync file…** picks an iCalendar file that the program reads and rewrites; **Sync now** repeats it. The merge rules, the refusals and the **.before-dkde** copy are those of dkde-calendar(1) (SYNC FILE). A sync happens when the file is chosen and on **Sync now**; the Windows build does not sync after each event change (the Linux build does). The result of a sync is reported in a message box.

# EXIT STATUS
The program has no command line and sets no exit status of its own; it ends, with the status of a normal end of the program (0), when the window is closed (**File ▸ Exit**, the close button). Not verified on Windows.

# EXAMPLES
Start it: double-click **rosquin-calendar.exe**, or from a Command Prompt in its folder:

```text
rosquin-calendar.exe
```

The window opens on today's date in the calendar system last used. Closing the window ends the program.

Pick the calendar from the Calendar menu (the same ten systems as dkde-calendar(1)). To start on a given system and day, the test hooks of ENVIRONMENT can be set for one run (they are for testing, and **ROSQUIN_SHOT** overwrites its file):

```text
set ROSQUIN_SYS=3
set ROSQUIN_DATE=2026-09-21
rosquin-calendar.exe
```

The day is written YYYY-MM-DD and the system is a number from 0 to 9. Building the program on Linux or macOS for Windows: **zig build wincal**, then copy **zig-out/bin/rosquin-calendar.exe**.

# DIAGNOSTICS
Messages are shown in message boxes.

Please give the event a title. / The date must look like 2026-11-06. / The end date must look like 2026-11-06. / The event cannot end before it starts. / The start time must look like 09:00. / The end time must look like 10:00.
: The event window was filled in wrongly; the event is not saved until corrected.

The event could not be saved.
: The settings file could not be written (folder read-only, disk full, file open elsewhere).

Choose a file to keep in sync first (File, Choose sync file).
: **Sync now** was used before a sync file was chosen.

That file could not be read as a calendar. / The file could not be written.
: Import or Export failed.

The font could not be written.
: **Save the Rosquin font…** could not write to the chosen place.

# LIMITATIONS
The liturgical tables cannot be replaced by files on Windows (the built-in tables are used). There is no [location] setting, no online calendars, no file lock, and no command line. Settings cannot be changed in another program while it is open. Under Wine the emoji and the ankh sign in the heading draw as boxes because Wine lacks those fonts. The Windows program has not been tested on a real Windows machine.

# SEE ALSO
dkde-calendar(1), calendar.toml(5)

# AUTHOR
DKDE contributors.

# LICENSE
GPL-2.0-or-later. The version 2 text is in the LICENSE file of the source code. The carried fonts have their own licenses (SIL Open Font License 1.1 for the Noto fonts, Apache License 2.0 for the Droid Sans Fallback subset); see data/fonts/native/LICENSES.txt in the source.

# AVAILABILITY
Source code: https://github.com/BearzRobotics/dkde. Build: `zig build wincal`.

# VERSION
This manual describes rosquin-calendar 0.3.9-rc31 (the version of the source tree it is built from).
