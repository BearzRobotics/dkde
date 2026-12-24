% dkde-help(1) Version 0.3.9-rc13 | DKDE Manual
% DKDE contributors
% 2026-12-13

# NAME
dkde-help - view DKDE documentation and the system's manual pages (help browser, man page viewer)

# SYNOPSIS
dkde-help [-h | --help] [-V | --version]

dkde-help [[SECTION] NAME | FILE]

# DESCRIPTION
dkde-help is the DKDE help viewer. Use it to read the manual of a DKDE program, to look up a command, configuration file or library function without a terminal, or to open a manual page file you were given. It lists DKDE's own documents and every manual page it finds on the system in one searchable list, and shows the selected page in a tab. It works without a network connection and without dkde-panel running; nothing is sent anywhere.

Three kinds of source are read: Markdown files (`.md`, with GitHub-flavoured tables, task lists and footnotes), man(7) pages and mdoc(7) pages. Pages may be compressed with gzip, xz, zstd, bzip2 or lzma (read inside the program; a zstd stream whose window is over 128 MiB is refused as damaged). A page that only redirects with `.so` is followed (once). Anything else is shown as plain text. The format is decided from the file name and the first macro line, not from the directory. A file that is not valid UTF-8 is shown with the U+FFFD replacement character in place of the bad bytes.

Finding, reading and parsing pages is done by the dkman library; Markdown is parsed by md-zig and roff by gtroff-zig. The same page therefore reads the same in dkde-help and in the dkman command. The viewer is read-only: it never writes a page or a setting.

The window has a search box, a "how to arrange the list" drop-down and the page list on the left, and the pages on the right. The list is in groups that open and close (click a group), arranged in one of four ways:

- **By Topic** (the default): DKDE Applications, DKDE Desktop and System, DKDE Guides, then the system's pages by what their manual section holds (User Commands, System Calls, Library Functions, Devices and Special Files, File Formats and Configuration, Games, Overviews Conventions and Miscellany, System Administration, Kernel Routines, Tcl/Tk, Local, Other).
- **By Section**: every page, DKDE's included, under its manual section ("Documents" for a DKDE file that has no section).
- **By Folder**: under the folder the pages are installed in (the DKDE help folder is listed first as "DKDE help"; then /usr/share/man, /usr/local/share/man and so on).
- **A to Z**: by first letter of the name; names that do not start with a letter go under "#".

A DKDE document counts as a Guide if its section is 7, it has no section, or its name contains "guide"; it counts as Desktop and System if it is one of dkde-panel, dkde-notify, dkde-idle, dkde-polkit, dkde-polkit-ui, dkde-greeter, dkde-setup, dkde-pointer or dkde-pdfcheck; every other DKDE page is an Application.

Each group shows how many pages it holds. Typing in the search box lists the pages whose name contains the text (ignoring case), without groups; Enter opens the first match; clearing the box brings the groups back. Only the name is searched, not the page text. Pages are sorted with DKDE's own first, then by name (ignoring case), then by section.

Tables are laid out in columns in a fixed-width font, the header in bold; a table wider than the window scrolls sideways.

Several pages can be open at once in tabs. Clicking a page in the list shows it in the current tab. Double-clicking a page, or pressing Enter on it, opens it in a new tab, as does **Open in new tab** in the menu that right-clicking a page opens (the other entry is **Open**). The tab bar scrolls when there are many tabs; the **+** button beside the tabs opens a new tab. Closing the last tab leaves an empty one.

Pages are read and drawn in the background, so the window stays responsive. If the list or a page takes longer than 150 ms, the window says "Reading the list of pages..." or "Loading...". If a page cannot be read or shown, the tab says "Cannot show PATH: ERROR".

# CONVENTIONS
Bold represents literal commands, options, and keywords.
Uppercase placeholders represent values supplied by the user.
[item] means optional.
Section numbers are those of man(1): 1 commands, 3 library functions, 5 file formats, 8 administration; a suffix such as 3p is part of the section.

# OPTIONS
-h, --help
: Print help to standard output and exit with status 0. Nothing else is started.

-V, --version
: Print "dkde-help VERSION" to standard output and exit with status 0.

--
: Ends option processing: the words after it are operands even if they begin with a dash.

Any other word that begins with a dash is rejected: `dkde-help: unknown option '--x'` and `Try 'dkde-help --help'.` are written to standard error and the exit status is 2. GTK's own `--gapplication-*`, `--gtk-*`, `--gdk-*` and `--g-fatal-*` options are tolerated.

# OPERANDS
NAME
: Open the first page with this name, as man(1) would pick it. Matching is exact on the name (case sensitive), and the pages are searched in list order: DKDE's own pages first, then the others by section text (so `1` before `3`), which is not man(1)'s section order.

SECTION NAME
: Open the page NAME in SECTION. SECTION matches by prefix, so `3` also finds a page in section 3p.

FILE
: Open this file. An operand is taken as a file only if it contains a slash (as man(1) does), so a file in the current folder needs `./`: `dkde-help ./notes.1`. The tab and window are named after the file's base name.

With no operand the first page of the list is opened. Operands beyond the second are ignored. If nothing matches, the window opens with the message "No help found for that name." and the list stays usable.

# LAYOUT
Headings stay at the left margin and the text under them is set in, as on a manual page. Code blocks, quotes and definitions are set in further. A file that is neither Markdown nor a manual page is shown as it is.

# CODE BLOCKS
A fenced code block in a Markdown page that names a language (`zig`, `c`, `cpp`, `rust`, `go`, `dksh`, `python`, `js`, `sh`, `lua`, `toml`, `json` and a few aliases) is coloured: keywords, strings, numbers and comments. A block with no language is left plain, except one that starts with a `$ ` prompt, which is taken for shell. The colours are fixed mid-tones that read on a light or a dark theme. The **Colour code blocks** tick box turns them off (**highlight** in **help.toml**(5)). Indented code has no language and is not coloured.

# KEYBOARD
Ctrl+T
: Open a new, empty tab.

Ctrl+W
: Close the current tab.

Ctrl+F
: Find in the page shown. A bar opens over the page; every match is marked, the current one is selected, and the bar says which it is ("3 / 12"). Case is ignored. Enter or F3 goes to the next match, Shift+Enter or Shift+F3 to the previous one, wrapping round at the ends; Esc closes the bar and clears the marks. At most 5000 matches are marked on a page.

Enter (in the search box)
: Open the first page whose name matches the search text.

Enter or double-click (on a page in the list)
: Open the page in a new tab.

Right-click (on a page in the list)
: Menu: Open, Open in new tab.

# EXIT STATUS
0
: Normal exit, and after **--help** or **--version**.

2
: An unknown option (see OPTIONS).

1
: The window could not be created (for example there is no display).

Other non-zero
: The application framework failed to start the program (for example there is no display); GTK's message is on standard error.

Not finding a page is not an error: the window opens and shows a message, so the exit status is still 0 when it is closed.

# ENVIRONMENT
MANPATH
: Colon-separated manual directories to search. An empty entry stands for the defaults: /usr/local/man, /usr/local/share/man, /usr/share/man and /usr/man. Unset means the defaults. It is read once, when the list is read.

DKDE_HELP_DIR
: Directory holding DKDE's own documents. Used when running from the source tree; normally unset. It replaces the normal search for share/dkde/help.

XDG_DATA_DIRS
: Where share/dkde/help is looked for when DKDE_HELP_DIR is not set (the first directory that has it wins).

DKDE_LOG, DKDE_LOG_FILE
: Logging, shared by all DKDE programs: DKDE_LOG is debug, info, warn (the default) or error; DKDE_LOG_FILE is a file to append to, or "auto" for $XDG_STATE_HOME/dkde/dkde-help.log.

DKDE_EXIT_AFTER_MS
: A test aid: quit normally after this many milliseconds.

# FILES
share/dkde/help/*.md
: DKDE's own documents, found in the first of `$XDG_DATA_DIRS` that has them (or in DKDE_HELP_DIR). Files named like `dkde-calc.1.md` are shown as the page `dkde-calc` in section 1; a file such as `guide.md` is a document without a section. The authors' `template.md` is not listed. An unreadable or missing folder is not an error: the system's pages are still shown.

/usr/share/man, /usr/local/share/man, ...
: The manual trees scanned (see MANPATH).

~/.config/dkde/help.toml
: Your own folders to search, added and removed with the **Folders** button or written by hand:

        [search]
        folders = ["~/notes", "/opt/tool/man"]

    Each folder is searched with its subfolders (8 deep, at most 5000 files a folder) for manual pages (`name.1`, also compressed) and `.md`, `.markdown`, `.txt` and `.rst` files. Hidden files and linked folders are skipped. Paths must be absolute or start with `~`. Documents are listed by their path inside the folder; in the list each folder is its own group, after dkde's own documents. Changes made by hand are read at the next start.

No state is saved. Window size and place are not specified by dkde-help (it asks for 960 by 640).

# EXAMPLES
Open the viewer on its list:

    dkde-help

Read the page for a DKDE program, as in a terminal:

    dkde-help dkde-calc

Read section 5 rather than section 1 (for example a configuration file format):

    dkde-help 5 passwd

Open a manual page file (compressed is fine); the slash makes it a file:

    dkde-help ./mytool.1.gz

Read a different set of manual pages, for example a program installed under /opt:

    MANPATH=/opt/tool/share/man dkde-help tool

Read the documents of a source checkout instead of the installed ones:

    DKDE_HELP_DIR=docs/manpages dkde-help dkde-settings

# DIAGNOSTICS
dkde-help: unknown option 'OPT'
: Printed on standard error, status 2. Remove the option or check the spelling.

No help found for that name.
: Shown in the window. No page has exactly that name (or that name in that section). Search for part of the name in the box, or check MANPATH.

Cannot show PATH: ERROR
: Shown in the tab (and logged as a warning). The file could not be read: it is missing, unreadable, a file larger than 2 MB, a compressed page that expands to more than 8 MB, damaged compression, or not a regular file (a directory, a pipe, a link loop). The window says which in words ("it is too large", "the file is gone", and so on). Use `ls -l PATH` and `zcat PATH | head` to find out which.

Reading the list of pages...
: Shown while the list is being read; wait for it.

# SECURITY CONSIDERATIONS
Pages are only displayed as text, never run: no macros, links or embedded commands are executed, and links in Markdown cannot be followed. A page file is read as the user running dkde-help. The viewer does not modify pages or settings and uses no network. (Like every DKDE program it may, at start-up, compile GLib settings schemas into $XDG_CACHE_HOME/dkde/schemas if the system has none; this is unrelated to the pages.)

# CONCURRENCY AND ATOMICITY
Several dkde-help windows can run at once; each is independent and read-only. Reading happens on a background thread; switching to another page while one is loading abandons the first. The list is read once at start-up: pages installed afterwards appear only after the program is started again.

# COMPATIBILITY
Platforms: Linux with Wayland or X11 (it is a GTK 4 program). Markdown: GitHub-flavoured subset (tables, task lists, footnotes). Roff: man(7) and mdoc(7) as understood by gtroff-zig; very exotic roff may not render exactly as groff would.

# LIMITATIONS
- Links in Markdown documents are shown underlined but cannot be followed yet.
- Only the page name is searched, not the page text.
- A page file larger than 2 MB, or a compressed page that expands to more than 8 MB, is refused: laying out a page takes about fifty times its size in memory. At most four pages are read at once; choosing another while four are busy shows "Still loading other pages".
- Moving through the list with the arrow keys opens each page it passes and opens or closes each group heading it lands on; use the mouse or **Enter** for a deliberate choice.
- A page that is not valid UTF-8 is shown with a replacement mark for each bad byte, and the styling of the rest of such a page can be a few characters off.
- There is no history, back/forward or find-in-page.
- Pages are read and laid out by libraries inside the program: a defect in one that crashes on a hostile page would end the program (the PDF viewer, by contrast, uses a separate process).
- The list is not refreshed while the program runs.
- The window's size and layout are not saved.

# TROUBLESHOOTING
The list has only DKDE's pages or none
: Check MANPATH (`echo $MANPATH`; an empty entry means "add the defaults"). Check that /usr/share/man exists and contains manN folders.

DKDE's own pages are missing
: share/dkde/help is not in $XDG_DATA_DIRS, or the install did not include it. Set DKDE_HELP_DIR to the folder that holds the `.md` files.

A page looks like plain text
: The format is judged from the file name and first lines; a file without man or mdoc macros is shown as it is.

# SEE ALSO
man(1), man(7), mdoc(7), dkde-settings(1)

# AUTHOR
DKDE contributors.

# COPYRIGHT
Copyright DKDE contributors. SPDX-License-Identifier: GPL-2.0-or-later

# AVAILABILITY
Source code: https://github.com/BearzRobotics/dkde

Releases: https://github.com/BearzRobotics/dkde/releases

Issue tracker: https://github.com/BearzRobotics/dkde/issues

# VERSION
This manual describes dkde-help as of DKDE 0.3.9-rc13 (with later unreleased changes). It is installed with the program of the same version.
