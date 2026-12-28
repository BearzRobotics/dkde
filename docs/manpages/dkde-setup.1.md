% dkde-setup(1) Version 0.3.9-rc31 | DKDE Manual
% DKDE contributors
% 2026-12-13

# NAME
dkde-setup - check and fix the desktop setup (first-run check, labwc files, home folders, groups, default config files, INI to TOML migration)

# SYNOPSIS
dkde-setup [-h | --help] [-V | --version]

dkde-setup [--check] [-y | --yes] [--once]

dkde-setup --write-config

dkde-setup --migrate-config

# DESCRIPTION
dkde-setup finds what is missing for a working DKDE session and fixes what it can. Run it after installing DKDE, when something basic seems missing (no panel after login, no Documents folder, no sound or network control), or to produce complete, editable configuration files. It is a text-mode program: it prints a checklist on standard output and asks questions on standard input. It opens no window.

It has three jobs, chosen by the options:

1. **Check and fix** (no option, **--check**, **--yes**, **--once**): run the checks listed under CHECKS and report them as `ok`, `FIX` (something can be changed) or `note` (something to install by hand).
2. **--write-config**: write complete configuration files.
3. **--migrate-config**: convert old INI `.conf` files to TOML.

Two kinds of fix exist:

- User-level fixes change files under the user's own home (the labwc `autostart`, `rc.xml` and `environment` files, `user-dirs.dirs`, and the standard home folders). They are applied after one confirmation (**Apply them? [Y/n]**), or without asking with **--yes** or **--once**. An existing file is only added to, and a copy is kept once as `FILE.dkde-backup` before the first edit. A file that cannot be read, or whose copy cannot be written, is left as it is.
- System-level fixes need root (adding the user to groups, creating a session entry, a WSL permission). They are never run silently: for each one the title, the reason and the exact command are shown, and the command is run only if you answer **y** or **yes** (the default is no). **--yes** does not answer these questions. The command is run through the shell, so `sudo` asks for your password as usual.

The labwc files are edited whatever compositor you run: they matter when the session runs on labwc (the backup compositor); the default session uses dkde-compositor (see dkde-compositor(1)) and does not read them (not verified).

# CONVENTIONS
Bold represents literal commands, options, and keywords.
Uppercase placeholders represent values supplied by the user.
[item] means optional; a | b means alternatives.
Paths such as ~/.config follow XDG: $XDG_CONFIG_HOME defaults to ~/.config and $XDG_STATE_HOME to ~/.local/state.

# OPTIONS
--check
: Only report; change nothing, ask nothing, write no marker file. Exit status 1 if any item is marked FIX (notes do not count). It takes precedence over **--yes**.

-y, --yes
: Apply the user-level fixes without asking "Apply them?". The system-level questions are still asked (the default answer there is no).

--once
: The first-login run: apply the user-level fixes without questions and without the checklist (only the `wrote PATH` and `created PATH` lines are printed), skip every system-level fix, then record that setup has run for this user. If the record exists already, do nothing at all. dkde-session(1) runs `dkde-setup --once` at the start of a session with its output discarded. **--once** is evaluated before **--check**, so `--once --check` still applies fixes.

--write-config
: Write each of dkde.toml, panel.toml, term.toml, files.toml, edit.toml and calendar.toml in ~/.config/dkde/ with every default in it, so you can edit by hand. A missing file becomes a copy of the system defaults, with their comments; an existing file only gains the keys it lacks (your values and comments stay). The term.toml file also gets a complete example terminal profile. It prints one line per file (**NAME.toml: written with every default**, **missing defaults added**, **already complete**, or the error name), then a closing line saying where the files are. Runs nothing else; wins over **--migrate-config** and the check options.

--migrate-config
: Convert old `*.conf` (INI) files in ~/.config/dkde/ to TOML. The files looked at are dkde, panel, term, files, edit, calendar and desktop. For each existing `NAME.conf` it writes `NAME.toml`, then renames the original to `NAME.conf.migrated` (or `.migrated.2` and so on if that exists). A `NAME.toml` that already exists is never overwritten: that file is "left alone". Comments in the old file are not carried over (they stay in the `.migrated` copy). No program converts files by itself. Exit status 1 if any file could not be converted.

-h, --help
: Print help to standard output and exit 0.

-V, --version
: Print "dkde-setup VERSION" to standard output and exit 0.

Options may be combined (`--check --yes`), but where they conflict the order of precedence is: **--write-config**, **--migrate-config**, **--once**, **--check**, **--yes**. Unknown options are rejected (status 2). Values are never taken from the environment. There are no operands.

# CHECKS
The report lists these checks in this order. "User" means a fix that can be applied by dkde-setup; "root" means a command you are asked to confirm; "note" means advice only.

| Check | Kind | What it looks at and does |
|---|---|---|
| standard home folders exist | user | Desktop, Documents, Downloads, Music, Pictures, Videos, Templates, Public under $HOME; creates missing ones (mode 0755) and, if ~/.config/user-dirs.dirs is absent, writes it naming them (XDG_*_DIR). When user-dirs.dirs exists, the folders it names are the ones checked and created instead (localized or moved ones; an entry set to $HOME, or not there, is left alone), and the file is never changed. |
| labwc autostart starts the panel | user | ~/.config/labwc/autostart must start dkde-panel (in a restart loop), the saved display layout script (~/.config/dkde/display.sh, if present) and dkde-idle; adds the lines that are missing. |
| labwc keybindings | user | ~/.config/labwc/rc.xml: adds DKDE's shortcuts that are missing, removes labwc's `<default />` keyboard block so every shortcut lives in one place (Settings, Keyboard shortcuts), adds the snap regions, and, if rc.xml has no `pointerSpeed`, sets libinput pointerSpeed to 0.4. Your own bindings are kept. |
| no accessibility-bus warnings | user | ~/.config/labwc/environment: adds `NO_AT_BRIDGE=1` unless a line for it exists. |
| dkde programs are on PATH | note | dkde-panel, dkde-term, dkde-files and dkde-settings must be found in PATH. |
| dkde desktop entries are installed | note | dkde-term.desktop must be known to the start menu. |
| Papirus icon theme | note | /usr/share/icons/Papirus or ~/.local/share/icons/Papirus. |
| WSL: /tmp/.X11-unix has the sticky bit | root | Only on WSL (kernel release names Microsoft or WSL). Command: `sudo chmod +t /tmp/.X11-unix`. |
| seat access (groups video and input) | root | Only when /run/systemd/seats is absent (no logind). Command: `sudo usermod -aG video,input USER`. Log out and in afterwards; a seat daemon such as seatd is also needed. |
| login screen seat access | root | Without logind, if a `_greetd` user exists: it must be in group video. Command: `sudo usermod -aG video _greetd`. |
| device and service groups | root | Groups audio (only without logind), netdev, plugdev, bluetooth, lpadmin: only those that exist on this system and that you are not in. Command: `sudo usermod -aG GROUP,GROUP USER`. |
| login-manager session entry (optional) | root | /usr/share/wayland-sessions/dkde.desktop; the command writes it with `sudo tee`. Needed only to pick DKDE from a graphical login screen. |

After a fix is applied, running dkde-setup again finds the item `ok`.

# OUTPUT
Standard output only, as plain text. A normal run prints:

```text
dkde setup

  [ok   ] standard home folders exist
  [FIX  ] labwc keybindings (dkde's shortcuts, in place of labwc's ...)
          add the missing ones to /home/USER/.config/labwc/rc.xml ...
  [note ] Papirus icon theme
          install it for the default icons (...)

1 change(s) to your own config files (nothing outside your home directory).
Apply them? [Y/n]
  wrote /home/USER/.config/labwc/rc.xml

Done. Run `dkde-setup --check` any time to re-check.
```

If nothing is to fix, the line "Everything is in place." is printed. Each applied file prints `wrote PATH` or `could not write PATH`; each folder `created PATH` or `could not create PATH`. A system-level item prints its title, `why:` and `command:` lines, then "Run it now? [y/N]"; the result is "done", "the command failed", or "skipped; you can run it yourself later." With **--once** only the `wrote` and `created` lines are printed.

# EXIT STATUS
0
: Success: nothing missing, all offered fixes processed (including ones you declined), **--once** finished or had nothing to do, **--write-config** finished (per-file errors are only printed), help and version.

1
: With **--check**, at least one item is FIX. With **--migrate-config**, a file could not be converted or the folder could not be read.

2
: Unknown option.

A failed fix (`could not write PATH`, "the command failed") does not change the exit status.

# ENVIRONMENT
XDG_CONFIG_HOME
: Where ~/.config is. Used for labwc files, user-dirs.dirs and the dkde folder.

XDG_STATE_HOME
: Where the "has run" marker is kept (default ~/.local/state).

XDG_DATA_DIRS, DKDE_DATA_DIR
: Where the system default configuration files for **--write-config** are found (DKDE_DATA_DIR replaces the search; used from a source tree).

HOME, PATH
: Home folders; the programs-on-PATH check.

DKDE_LOG, DKDE_LOG_FILE
: Logging, as for every DKDE program (see dkde-help(1)).

# FILES
~/.config/labwc/autostart, ~/.config/labwc/rc.xml, ~/.config/labwc/environment
: labwc files edited by the user-level fixes. Each gets a one-time backup `FILE.dkde-backup` before its first edit (an existing backup is never overwritten, so it holds the oldest version). Files are replaced by writing a new file and renaming it.

~/.config/user-dirs.dirs
: Written only if absent.

~/.config/dkde/*.toml
: Written by **--write-config** and **--migrate-config**; `*.conf` and `*.conf.migrated` for the migration.

$XDG_RUNTIME_DIR/dkde-NAME.toml-HASH.lock
: Lock file used while **--write-config** merges (so a running program saving the same file cannot interleave). See dkde.toml(5) for where it goes without XDG_RUNTIME_DIR.

~/.local/state/dkde/setup-done
: The marker. Written by **--once** and by any interactive run that is not **--check** (including a run that finds everything in place, or in which you decline). While it exists, `dkde-setup --once` does nothing, so the first-login run never puts back what you later changed or removed. Delete it to let the first-login run repeat.

# EXAMPLES
See what would need doing, changing nothing (use in a script; status 1 means something to fix):

    dkde-setup --check

Fix everything user-level without questions, then be asked about the system-level commands:

    dkde-setup --yes

Create complete, commented configuration files to edit by hand:

    dkde-setup --write-config

Convert old INI files after an upgrade:

    dkde-setup --migrate-config

Let the first-login run happen again:

    rm ~/.local/state/dkde/setup-done

Decline a system change: at "Run it now? [y/N]" press Enter. WARNING: answering y runs the printed command with sudo and changes system accounts (group membership) or /usr/share; read the command first.

# DIAGNOSTICS
could not write PATH / could not create PATH
: The user-level fix failed (read-only home, no space, a directory where a file should be). The other fixes still run. Fix the cause and rerun.

the command failed
: A confirmed system command returned non-zero (wrong password, no sudo). Run the printed command by hand to see its message.

cannot migrate: ERROR
: The old-config folder could not be read; status 1.

NAME.conf: not converted (ERROR); the file is untouched
: One legacy file could not be parsed or written; the others are still converted; status 1.

NAME.conf: left alone: a .toml file exists already
: Merge by hand, then remove or rename the .toml if you want the old values.

NAME.toml: NoSystemDefaults (or another error name)
: **--write-config** could not find or read the shipped default file. Check that the data folder is installed (XDG_DATA_DIRS) or set DKDE_DATA_DIR.

dkde-setup: unknown option 'X'
: Standard error, status 2.

# SECURITY CONSIDERATIONS
Never run as root for the user-level fixes: files would be created in root's home (or, via sudo, in the user's home owned by root). System fixes run through `sh -c` with the exact text shown to you; the username in them comes from the account database and is not quoted, so check the command before you answer y. Only home-directory files are touched without a prompt. No network is used.

# CONCURRENCY AND ATOMICITY
Files are replaced atomically (new file, then rename), without a disk flush first, so a power cut can lose the last change but never leaves half a file. **--write-config** takes a lock file while merging. Two runs at once are not coordinated otherwise.

# COMPATIBILITY
Linux. The checks for groups read /etc/passwd, /etc/group and /proc/self/status; groups provided by other directories (LDAP, NIS) are not seen. "No logind" is decided by the absence of /run/systemd/seats, which is also the case on non-systemd systems such as those using dinit or OpenRC with seatd.

# LIMITATIONS
- It edits labwc files even when the session does not use labwc.
- Added shortcuts and the pointer speed are set once; changing or deleting them later in Settings is not undone by a later run, but a later run will add missing DKDE shortcuts again.
- The first-login (**--once**) run never offers system-level fixes; run `dkde-setup` by hand for those.
- The check for the Papirus theme looks only at two fixed folders.
- Whether every program re-reads its TOML file while running: not verified here; see dkde.toml, panel.toml and the other file pages' notes when they exist.

# TROUBLESHOOTING
No panel after login
: Run `dkde-setup --check`. If the autostart item is FIX, run `dkde-setup --yes`. Look in ~/.config/labwc/autostart.

Black screen or no seat on a system without systemd
: Check the seat access items; after adding groups, log out and in. Make sure seatd is running.

dkde-setup --once does nothing
: The marker exists. Remove ~/.local/state/dkde/setup-done or run dkde-setup by hand.

To undo a labwc edit
: Copy `FILE.dkde-backup` back over `FILE`.

# SEE ALSO
dkde-settings(1), dkde-help(1), dkde-compositor(1), dkde-panel(1)

# AUTHOR
DKDE contributors.

# COPYRIGHT
Copyright DKDE contributors. SPDX-License-Identifier: GPL-2.0-or-later

# AVAILABILITY
Source code: https://github.com/BearzRobotics/dkde

Releases: https://github.com/BearzRobotics/dkde/releases

Issue tracker: https://github.com/BearzRobotics/dkde/issues

# VERSION
This manual describes dkde-setup as of DKDE 0.3.9-rc31 (with later unreleased changes).
