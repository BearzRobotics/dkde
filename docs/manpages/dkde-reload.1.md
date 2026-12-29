% DKDE-RELOAD(1) Version 0.3.9-rc33 | DKDE Manual
% DKDE contributors
% 2026-12-13

# NAME
dkde-reload - make running DKDE programs read their settings and stylesheets again

# SYNOPSIS
dkde-reload [-h | --help] [-V | --version]

dkde-reload [-n | --dry-run] [PROGRAM...]

# DESCRIPTION
After a settings file is edited by hand, most DKDE programs notice by themselves: they watch the file and read it again when it changes (see **dkde.toml**(5), section Reload). dkde-reload asks them directly instead. That helps when the change is not noticed: a file that is a symbolic link into a dotfile repository, a home folder on a network share, or a program whose watcher could not be set up.

Four things can be asked:

```
  dkde-reload
      |
      +--> panel       "dkde-panel msg reload"   reads panel.toml (and style.css) again
      +--> compositor  SIGHUP to dkde-compositor reads compositor.toml again
      +--> wm          SIGHUP to dkde-wm         reads compositor.toml again
      +--> styles      D-Bus signal              every program with a window reads style.css and the theme's stylesheet again
```

Only processes that belong to the user who runs the command are touched. Without PROGRAM, all four are done, and the ones that are not running are skipped quietly.

**styles** sends the signal **org.dkde.Reload.Styles** (object **/org/dkde/Reload**) on the session bus. Each DKDE program with a window listens for it; nothing is watched or polled, so a program that is idle costs nothing. A program of an older version does not listen and ignores the signal. **dkde-theme install** runs `dkde-reload styles` after a theme is installed, so a new or replaced theme's stylesheet shows in the running programs at once.

The other programs (**dkde-term**, **dkde-files**, **dkde-edit** and the rest) read their own settings files by themselves when the file changes; they have no other way to be asked.

# OPTIONS
-h, --help
: Print help to standard output and exit with status 0.

-V, --version
: Print the program name and version to standard output and exit with status 0.

-n, --dry-run
: Say what would be done for each program and do nothing.

PROGRAM
: One of **panel**, **compositor**, **wm** or **styles**. Several may be given. Naming a program that is not running is an error (exit status 1); leaving PROGRAM out never is.

# EXIT STATUS
0
: Every program that was asked took the request, or nothing was running.

1
: A PROGRAM named on the command line is not running, a request could not be delivered, or **pgrep** (needed to find the programs) is not installed.

2
: An unknown option or an unknown PROGRAM; a message on standard error says which.

# ENVIRONMENT
None is read by dkde-reload itself. **dkde-panel msg** finds the panel through the runtime folder of the session (see **dkde-panel**(1)).

# FILES
~/.config/dkde/panel.toml
: Read again by the panel (see **panel.toml**(5)).

~/.config/dkde/style.css
: Read again by every running program with a window, on **styles**, and by the panel on **panel**.

~/.config/dkde/compositor.toml
: Read again by **dkde-compositor** and **dkde-wm** (see **compositor.toml**(5)). Settings that are read only at start, such as the keyboard layout variables in the compositor's environment file, stay as they were.

# EXAMPLES
Ask the programs that are running to read their files again:

```
dkde-reload
```

See what would happen without doing it:

```
dkde-reload --dry-run
```

Ask only the compositor, for example after changing a shortcut or **snap-layout-choices**:

```
dkde-reload compositor
```

Read ~/.config/dkde/style.css again in every running program, after editing it:

```
dkde-reload styles
```

# DIAGNOSTICS
**PROGRAM: not running**
: A program named on the command line has no process of yours. Exit status 1.

**PROGRAM: could not ask it: TEXT (run it from the desktop session ...)**
: **dkde-panel msg reload** failed; TEXT is its reply, when it gave one. The usual cause is a shell that is not part of the desktop session (an ssh login, for instance): the panel is found through the session's XDG_RUNTIME_DIR, so set it to the session's value or run the command from a terminal in the session.

**PROGRAM: could not ask it: no answer within 10 seconds**
: The panel did not answer **dkde-panel msg reload** in 10 seconds (when **timeout**(1) is installed; otherwise dkde-reload waits for it). Exit status 1.

**styles: could not send the signal**
: Neither **gdbus** nor **dbus-send** is installed, or there is no session bus (an ssh login, for instance). Exit status 1.

**PROGRAM (process N): could not signal it**
: The signal was refused, which means the process went away or belongs to someone else.

# SECURITY CONSIDERATIONS
dkde-reload only signals and messages processes of the user who runs it. It reads no settings file and writes nothing.

# CONCURRENCY AND ATOMICITY
A program that is writing its file at the moment of the request may read a half-written file; it reads it again when the write finishes. Asking twice is harmless.

# COMPATIBILITY
SIGHUP is understood by dkde-compositor and dkde-wm only; sending it to other programs would end them, which is why dkde-reload does not. dkde-wm learned SIGHUP together with this command. A dkde-wm started before then ends on SIGHUP: use PROGRAM **panel** or **compositor** only, or restart it.

# LIMITATIONS
Which programs can be asked is a fixed list. A program that is asked has no way to say what it found wrong in the file: look in its log (see **dkde-help**(1)) or run it from a terminal.

# SEE ALSO
dkde-panel(1), dkde-compositor(1), dkde-wm(1), dkde.toml(5), panel.toml(5), compositor.toml(5)

# AUTHOR
DKDE project contributors.

# COPYRIGHT
Copyright the DKDE contributors. SPDX-License-Identifier: GPL-2.0-or-later.

# AVAILABILITY
Source code and releases: https://github.com/BearzRobotics/dkde

Issue tracker: https://github.com/BearzRobotics/dkde/issues

# VERSION
This manual describes dkde-reload 0.3.9-rc33.
