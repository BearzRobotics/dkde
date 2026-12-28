% DKDE-SESSION(1) Version 0.3.9-rc32 | DKDE Manual
% DKDE contributors
% 2026-12-13

# NAME
dkde-session - start the DKDE desktop session (Wayland or X11): environment, session D-Bus, compositor, panel

# SYNOPSIS
dkde-session [-h | --help] [-V | --version]

dkde-session [**--x11** | **--inline**] [*COMPOSITOR-ARGUMENT*...]

DKDE_COMPOSITOR=*NAME* dkde-session

# DESCRIPTION
**dkde-session** is the program that turns a login into a running DKDE desktop. A login manager (greetd, started through **dkde-greeter**(1); or any other that reads *wayland-sessions* and *xsessions* entries) or a person at a text console runs it. It is a **dksh**(1) script (*#!/usr/bin/dksh*) installed as **dkde-session**; it never draws anything itself.

What it does, in order: reads which kind of session was asked for; opens a log file; sets the environment that a system without systemd does not provide (runtime folder, **PATH** and **XDG_DATA_DIRS** additions, locale, desktop name, Qt theme); makes the first-run setup happen once; checks that a seat is available; probes whether the session bus can start gvfs; then starts the compositor (**dkde-compositor**(1), or labwc as the backup) or, for X11, the window manager **dkde-wm**(1), inside a private session D-Bus. When that program ends the session is over: whatever the session left running is stopped and the script exits with the compositor's status, which tells the login manager to show the login screen again.

The compositor starts the rest of the desktop (the panel, the idle watcher, the polkit agent and the sound server) through its autostart, described under THE SESSION'S PROGRAMS.

Use it directly only from a text console (for example **dkde-session** after logging in on a tty), or to test. Do not run it inside a desktop that is already running.

# CONVENTIONS
Bold represents literal commands, options, and keywords.
Italic or uppercase placeholders represent values supplied by the user.
[item] means optional; item... means repeatable; a | b means alternatives.
Only the first command-line argument is examined as an option; see OPTIONS.

# OPTIONS
**-h**, **--help**
: Print help to standard output and exit 0.

**-V**, **--version**
: Print "dkde-session VERSION" to standard output and exit 0.

**--x11**
: Start an X11 session instead of a Wayland one: **dkde-wm**, **dkde-xcomp** (when installed), the panel and the other session programs. Same as **DKDE_SESSION_TYPE=x11** or a line **type=x11** in *session.conf*. When no X server is running yet (**DISPLAY** unset) the script runs **startx** and starts itself again inside the X server. It is only recognised as the first argument.

**--inline**
: Draw the whole desktop inside this terminal, as a picture, instead of on a screen of its own. The compositor runs on the headless backend (**WLR_BACKENDS=headless**, no input devices, an output as large as the terminal's picture area, **DKDE_OUTPUT_SIZE**), the panel, **dkde-idle** and **dkde-polkit** start as usual, and **dkde-stream**(1) copies each frame to the terminal with the kitty graphics protocol and sends the terminal's keys and mouse back. It needs no seat, no display and no input device, so it works from a terminal window, ssh or **dkconsole**, where a login has no seat. The terminal must draw kitty graphics from shared memory (kitty, or dkconsole 0.7.0-rc5 or later) and **dkde-stream** must be installed. **Ctrl+Q** leaves: the session ends and the terminal is restored. The session's messages go to *session.log* (as if **DKDE_SESSION_LOG=1**), and what **dkde-stream** says to *session-stream.err* beside it. The seat check is skipped, and the labwc fallback is not used. Only the first argument is read; it is refused when the session type is X11, whether set by **DKDE_SESSION_TYPE=x11** in the environment or by **type=x11** in *session.conf* ("dkde-session: --inline is for the Wayland session, not X11", exit 2). Without **dkde-stream** the exit status is 127 ("dkde-session: dkde-stream is not installed"); a terminal that does not report its picture area ends with status 1. See **dkde-run**(1) **--inline** for one program instead of the desktop.

Any other first argument that begins with a dash (including a compositor flag such as **--kiosk**) is an error: "dkde-session: unknown option '*ARG*'" and "Try 'dkde-session --help'." are written to standard error and the exit status is 2. Words after **--x11**, or all words when there is no option, are passed unchanged to the Wayland compositor (**dkde-session --x11** therefore forwards nothing on X11, where they are not used). A dash-prefixed argument in the second position is not checked by **dkde-session**; the compositor decides.

# THE ORDER OF EVENTS
The script runs these steps top to bottom. A step that fails stops the session only where stated.

1. **Option and type.** The first argument is read (see OPTIONS). When **DKDE_SESSION_TYPE** is unset, *session.conf* is read for a line **type=VALUE**. The session is X11 when the value is **x11**, Wayland for anything else; the choice is exported as **XDG_SESSION_TYPE**.
2. **Log.** If **DKDE_SESSION_LOG** is **1** or standard error is not a terminal, the previous *session.log* is renamed to *session.previous.log* (only when it is not empty), a new *session.log* is started, and everything the script and its children print goes there. Run from a terminal without **DKDE_SESSION_LOG**, messages stay on the terminal. A header line records the date, user, user id and groups.
3. **Environment.** **DKDE_LOG_FILE** defaults to **auto** (each program keeps its warnings and errors in *~/.local/state/dkde/PROGRAM.log*); **XDG_CURRENT_DESKTOP** and **XDG_SESSION_DESKTOP** are set to **dkde**; **QT_QPA_PLATFORMTHEME** defaults to **qt6ct** and **QT_QPA_PLATFORM** to **wayland;xcb**.
4. **Runtime folder.** If **XDG_RUNTIME_DIR** is unset: use */run/user/UID* when it exists, is writable and is owned by the user; otherwise make a private (mode 0700) folder *$TMPDIR/dkde-runtime-UID* (*/tmp* when **TMPDIR** is unset), or a **mktemp** folder beside it when that name is not safe (taken by someone else, a symbolic link, wrong permissions). If no private folder can be made: "dkde-session: cannot make a private runtime folder in *DIR*" and exit 1.
5. **Profile.** greetd does not run a login shell, so the login environment is read here: */etc/dksh/profile.dksh* and then *~/.config/dksh/profile.dksh* are sourced (dksh code that sets **env**). Only when neither loads, */etc/profile* and *~/.profile* are run in a one-off **sh** (stopped after 20 seconds where **timeout** exists, so a profile that waits for input cannot hold the login at a black screen) and every variable they export is taken over.
6. **Search paths.** The Flatpak export folders (*~/.local/share/flatpak/exports/share* and */var/lib/flatpak/exports/share*) and */var/lib/snapd/desktop* are added to **XDG_DATA_DIRS** when they exist and are missing; */snap/bin* is added to the end of **PATH** when it exists.
7. **Locale.** Lines **KEY=value** of *~/.config/locale.conf* (the language and formats chosen in Settings) are exported, for **LANG**, **LANGUAGE**, **LC_TIME**, **LC_NUMERIC**, **LC_MONETARY**, **LC_PAPER** and **LC_MEASUREMENT** only. The file is read line by line, never sourced, so it cannot run anything.
8. **First run.** **dkde-setup --once** is run (output discarded; stopped after 60 seconds where **timeout** exists) when installed: it puts the default configuration in place on the first login only. Run **dkde-setup** by hand to check again; see **dkde-setup**(1).
9. **X server (X11 only).** With no **DISPLAY**: if **startx** exists, its likely problems are reported first (missing **xauth**, */tmp/.X11-unix* not owned by root, a console device the user cannot open), then **exec startx dkde-session --x11** replaces the script; the new run continues from step 1 with the log appended. Without **startx**: "dkde-session: no X server (DISPLAY is not set) and startx is not installed" and exit 1.
10. **Seat check (Wayland; not with --inline).** See SEATS. On X11 the same check runs, before **startx**, when the X server is linked with libseat.
11. **Compositor choice.** **DKDE_COMPOSITOR** if set, else a line **compositor=NAME** in *session.conf*, else **dkde-compositor**. On X11 it is always **dkde-wm** (exit 1 with "dkde-session: dkde-wm not found (it is built from src/xwm)" if missing) and **WAYLAND_DISPLAY** is unset. If the chosen program is not on **PATH**: "dkde-session: *NAME* not found; using labwc".
12. **Run.** See THE SESSION'S PROGRAMS.
13. **Fallback (Wayland).** When **dkde-compositor** exits with a nonzero status other than 129, 130 or 143 (HUP, INT, TERM: the session is being closed) within 10 seconds of starting and **labwc** is installed, the script says "dkde-session: dkde-compositor failed with status *N* as it started; using labwc", stops what was left, and starts labwc. A compositor that ran longer and then failed is not replaced. Choosing any other compositor with **DKDE_COMPOSITOR** disables the fallback.
14. **Leaving.** Remaining session processes are sent SIGTERM (see CONCURRENCY AND ATOMICITY), "dkde-session: *COMPOSITOR* exited with status *N* after *S* s" is logged and the script exits with that status.

# SEATS
Without logind or elogind (detected by */run/systemd/seats*), a Wayland session gets its display and input devices from **seatd** through *$SEATD_SOCK* (default */run/seatd.sock*). The script checks this before starting the compositor, because a compositor only reports "no seat". When logind or elogind runs (*/run/systemd/seats* exists) the seatd socket is not checked: **LIBSEAT_BACKEND** is set to **logind** unless it already has a value, and when **XDG_SESSION_ID** is set and **loginctl** is installed the script asks whether that login has a seat. A login without one (a terminal window, ssh or su) is refused with "dkde-session: this login (session N) has no seat, so it cannot take the display." and advice to run it from a text console (Ctrl+Alt+F1). The seatd check is skipped when **LIBSEAT_BACKEND** names something other than **seatd**, and it does nothing when **seatd** is not installed and no socket exists (libseat then uses its own backend; the message "dkde-session: seatd is not installed; libseat will use its own backend" is logged). Otherwise it waits up to 10 seconds for the socket, then logs one of the messages below. A failed check ends the session at once: "dkde-session: no usable seat: the session cannot start" is logged and the status is 1, which brings the login screen back with the reason in *session.log* (the compositor would only have said "no seat", and labwc, the fallback, needs the same seat).

: "dkde-session: *SOCKET* does not exist, so seatd is not running." followed by advice to start it (dinit, SysV) and make greetd depend on it.

: "dkde-session: *SOCKET* exists but *USER* cannot use it:" with an **ls -l** line, then advice to add the user to the socket's group (usually **video**).

: "dkde-session: seatd is at *SOCKET*" on success.

See **dkde-seatd**(8).

# THE SESSION'S PROGRAMS
## Wayland
With no session bus already present (**DBUS_SESSION_BUS_ADDRESS** unset) and **dbus-run-session** installed, the compositor runs under **dbus-run-session**, which starts a private session bus for the session and ends it afterwards. Without **dbus-run-session** (or when a bus exists) the compositor is started directly and there is no private bus. Notifications and the system tray use the bus; a session without one still works. Inside **dbus-run-session** the gvfs probe (see GVFS) runs first.

**dkde-compositor** then runs the session's autostart. If *~/.config/dkde/autostart* is readable the compositor runs that script with **sh** and starts nothing else; otherwise it runs this default set (the same set labwc's own autostart file starts):

: **dbus-update-activation-environment** (when installed) first, giving **WAYLAND_DISPLAY**, **XDG_CURRENT_DESKTOP**, **XDG_SESSION_TYPE** and **DKDE_SESSION_PID** to the session bus, so portals and gvfs helpers that the bus starts later know which display this is (also done before a user's own autostart script);

: **dkde-panel**, restarted after one second whenever it exits while the compositor lives; five exits within ten seconds each in a row slow that to one try every 30 seconds, and each end is written ("dkde-panel ended") to the session log;

: *~/.config/dkde/display.sh* when it exists (the display layout Settings saved);

: **dkde-idle**, restarted two seconds after it ends; five exits in a row that each lasted under ten seconds make it give up and, when **notify-send** is installed, raise a critical notification that the screen will not lock by itself;

: **dkde-polkit** when **pkexec** is installed;

: **pipewire**, then **wireplumber** and **pipewire-pulse** once its socket appears (waiting up to ten seconds), only when no PipeWire socket exists already (a systemd user service or a dinit user service may own it).

**DKDE_NO_AUTOSTART** set to any value starts none of this (used by tests). The panel itself reads *panel.toml* and starts the startup apps and an input method (**panel.toml**(5)).

## X11
The script sets **XDG_SESSION_TYPE** to **x11**, unsets **WAYLAND_DISPLAY**, and runs this under **dbus-run-session** when there is no bus: the gvfs probe, **dkde-wm**, then **dkde-xcomp** (when installed; it composes only while a setting asks for it), then *~/.config/dkde/autostart* (run with **sh**) if it is readable, else the same default set as above (panel loop, *display.sh*, **dkde-idle** loop, **dkde-polkit**, PipeWire). The session lasts as long as **dkde-wm**. **DKDE_SESSION_COMPOSITOR** (**dkde-wm**) and **DKDE_SESSION_PID** are exported for the programs started.

## Process tree
Wayland, with the default autostart:

```text
greetd (or a text console)
 `- dkde-session                 dksh script; session leader; log: session.log
     |  (seat check, environment, dkde-setup --once)
     `- dbus-run-session -- sh -c '<gvfs probe>; exec dkde-compositor'
         |- dbus-daemon --session
         `- dkde-compositor       DKDE_SESSION_PID points here
             `- sh dkde-autostart.XXXXXX  (or ~/.config/dkde/autostart)
                 |- loop: dkde-panel           restarted after 1 s
                 |- sh ~/.config/dkde/display.sh        if the file exists
                 |- loop: dkde-idle            gives up after 5 quick exits
                 |- dkde-polkit                if pkexec is installed
                 `- pipewire, wireplumber, pipewire-pulse   if none runs yet
```

X11 (greeter or console entry **dkde-session --x11**):

```text
dkde-session --x11                no DISPLAY yet
 `- startx dkde-session --x11     exec: replaces the first script
     |- Xorg
     `- dkde-session --x11        DISPLAY set; appends to the same log
         `- dbus-run-session -- sh -c '<gvfs probe> <x11 session>'
             |- dbus-daemon --session
             `- sh: dkde-wm &  <-- the session ends when this ends
                    dkde-xcomp &            if installed
                    loop: dkde-panel; sh display.sh; loop: dkde-idle
                    dkde-polkit &           if pkexec is installed
                    pipewire, wireplumber, pipewire-pulse   if none runs yet
```

The boot sequence of the whole login, from power on, is:

```text
init (dinit, systemd, SysV)
  |  seatd  (no logind)    -> /run/seatd.sock   see dkde-seatd(8)
  v
greetd --> dkde-greeter-session --> dkde-compositor --kiosk
                                      `- dkde-greeter-start --> dkde-greeter
                                              | user signs in (PAM via greetd)
                                              v
greetd starts, as the user:  /bin/sh -c "<the chosen session's Exec line>"
   DKDE_SESSION_TYPE=wayland|x11  DKDE_SESSION_LOG=1
                                              v
                                       dkde-session   (this page)
```

# GVFS
A program that looks at drives, such as **dkde-files**(1), can hang for a minute or more when the session bus cannot start gvfs (a security policy such as SELinux may deny the bus the home folder). To avoid that, the script asks the session bus to start **org.gtk.vfs.Daemon** (**dbus-send --session ... StartServiceByName**, limited to 15 seconds by **timeout**). If that fails, "dkde-session: gvfs did not start within 15 s; this session uses plain file access" is written to the log and **GIO_USE_VFS=local** and **GIO_USE_VOLUME_MONITOR=unix** are exported so GIO uses its plain, kernel-based volume monitors instead. The probe needs **dbus-send** and **timeout**; without either it does nothing. It runs on X11 always, and on Wayland only when the script itself starts the private session bus; when a session bus already exists the probe is not run.

# ENVIRONMENT
**DKDE_SESSION_TYPE**
: **wayland** or **x11**. Read first; **--x11** sets it to **x11**. Set by **dkde-greeter**(1) for the chosen session. Any other value means Wayland.

**DKDE_COMPOSITOR**
: Name of the Wayland compositor program, looked up in **PATH**. Overrides *session.conf*. Ignored on X11. Default **dkde-compositor**; **labwc** is the backup that is selected by the *dkde (labwc, backup)* session entry. New features target **dkde-compositor** and **dkde-wm** only.

**DKDE_SESSION_LOG**
: **1** writes the log file even when standard error is a terminal. Set by **dkde-greeter**(1) for every session it starts. Removed from the environment of the programs the session starts.

**DKDE_LOG_BEGUN**
: Internal. Set by the first run before **startx** so the second run adds to the log instead of replacing it. Removed before programs start.

**DKDE_LOG_FILE**, **DKDE_LOG**
: Per-program log file and level. The script sets **DKDE_LOG_FILE=auto** unless it already has a value; **DKDE_LOG** (debug, info, warn, error; default warn) is read by each program. Set **DKDE_LOG=debug** before starting the session for more detail.

**DKDE_NO_AUTOSTART**
: Any value: the compositor starts none of the session's programs.

**DKDE_SESSION_COMPOSITOR**, **DKDE_SESSION_PID**
: Set by the compositor (or, on X11, by the script) for the programs it starts: the compositor's name and process id. Used by programs that end the session or find its settings.

**XDG_RUNTIME_DIR**, **XDG_CONFIG_HOME**, **XDG_STATE_HOME**, **XDG_DATA_DIRS**, **HOME**, **TMPDIR**, **PATH**
: Honoured as described in THE ORDER OF EVENTS. **XDG_CONFIG_HOME** defaults to *$HOME/.config* and **XDG_STATE_HOME** to *$HOME/.local/state*.

**LIBSEAT_BACKEND**, **SEATD_SOCK**
: Which seat backend and socket to check. See SEATS.

**DBUS_SESSION_BUS_ADDRESS**, **DISPLAY**, **WAYLAND_DISPLAY**
: A session bus or X server that already exists is used, not replaced.

**GIO_USE_VFS**, **GIO_USE_VOLUME_MONITOR**
: Set by the script when the gvfs probe fails; respected if you set them yourself.

**QT_QPA_PLATFORMTHEME**, **QT_QPA_PLATFORM**
: Defaults **qt6ct** and **wayland;xcb** unless set.

# FILES
*~/.config/dkde/session.conf*
: Optional. Lines **KEY=VALUE**, read by the shell without trimming or comment support (a line whose key is not exactly **type** or **compositor** is ignored). **type=x11** (or **wayland**) and **compositor=NAME**. The environment variables win. Not created by DKDE.

*~/.local/state/dkde/session.env* (or under **XDG_STATE_HOME**)
: Written by the gvfs probe when the session starts under a session bus (so not when a bus already existed on Wayland) (mode 0600) and removed when it ends: **export** lines for **DBUS_SESSION_BUS_ADDRESS** and **XDG_RUNTIME_DIR** of the running session. Without logind there is no /run/user to share, so a text console or ssh login has no bus, and programs that keep secrets in the session's keyring (**gh**, git credential helpers) find none. In that shell run `. ~/.local/state/dkde/session.env`. To have every login shell do it, put this in its profile (~/.profile, ~/.bash_profile or the dksh profile): `[ -r "${XDG_STATE_HOME:-$HOME/.local/state}/dkde/session.env" ] && . "${XDG_STATE_HOME:-$HOME/.local/state}/dkde/session.env"`. It works for the console mode (**--inline**) as well. Without a session there is no bus and no keyring, and **gh** cannot read its token: use `gh auth login --insecure-storage` or **GH_TOKEN** there. The file names the newest session; if two run at once, the later one wins.

*~/.config/dkde/autostart*
: Optional shell script that replaces the default set of session programs (both sessions). It must start the panel itself.

*~/.config/dkde/display.sh*
: Written by Settings, Display; run once by the default autostart.

*~/.config/locale.conf*
: Language and format variables from Settings, Language and region.

*~/.local/state/dkde/session.log*, *session.previous.log*
: This session's messages and the one before it. The state folder is created when missing. Only two generations are kept. The log is replaced at the start of a session, never added to (except by the second run of an X11 session).

*~/.local/state/dkde/PROGRAM.log*
: Per-program warnings and errors (**DKDE_LOG_FILE=auto**); a file over 4 MiB is renamed to *PROGRAM.log.1*, when the program starts and while it runs.

*/etc/dksh/profile.dksh*, *~/.config/dksh/profile.dksh*
: Sourced for **PATH**, **LANG** and other variables. A file that fails to load is reported in the log and skipped.

*/etc/profile*, *~/.profile*
: Used instead, in a one-off **sh**, only when no dksh profile loaded; the variables they export are taken over.

*/run/seatd.sock*
: seatd's socket (see SEATS).

*/usr/share/wayland-sessions/dkde.desktop*, */usr/share/xsessions/dkde-x11.desktop*, */usr/share/wayland-sessions/dkde-labwc.desktop*
: The session entries login managers list. Their **Exec** lines are **env DKDE_SESSION_TYPE=wayland dkde-session**, **dkde-session --x11** and **env DKDE_SESSION_TYPE=wayland DKDE_COMPOSITOR=labwc dkde-session**.

# EXIT STATUS
Status	Meaning
0	The compositor (or window manager) exited normally.
N	Any other status of the compositor or window manager (for labwc after the fallback, labwc's). Shown in the log as "exited with status N after S s".
1	The session could not start: no private runtime folder, no usable seat (Wayland, or X11 with a libseat X server), **dkde-wm** missing (X11), no X server and no **startx**, or with **--inline** a terminal that reports no picture area.
127	**--inline** without **dkde-stream** installed.
2	An unrecognised first argument beginning with a dash.

A missing compositor program that is also not **labwc** ends in the shell's own "not found" failure (normally 127; not verified).

# EXAMPLES
**Inside a terminal, with no seat.** From a login without a seat (a terminal window, ssh, dkconsole):

    dkde-session --inline

**From a login manager.** The session entries the package installs say how a manager runs it (in */usr/share/wayland-sessions/dkde.desktop*):

    [Desktop Entry]
    Name=dkde
    Comment=The dkde desktop on Wayland
    Exec=env DKDE_SESSION_TYPE=wayland dkde-session
    Type=Application
    DesktopNames=dkde

The X11 entry (*/usr/share/xsessions/dkde-x11.desktop*) has **Exec=dkde-session --x11**, and the backup entry has **Exec=env DKDE_SESSION_TYPE=wayland DKDE_COMPOSITOR=labwc dkde-session**. A manager that has no list of sessions, such as **greetd** run with a fixed command, can start the desktop directly in */etc/greetd/config.toml*:

    [default_session]
    command = "env DKDE_SESSION_TYPE=wayland DKDE_SESSION_LOG=1 dkde-session"
    user = "_greetd"

(on DKDE's own installs greetd runs **dkde-greeter-session**(8), which starts the login screen, and the screen starts **dkde-session**). Setting **DKDE_SESSION_LOG=1** keeps the log even if the manager leaves standard error on a terminal.

**From a text console.** Log in on a tty (not inside another desktop) and run:

    dkde-session

The desktop takes over the console. The log is *~/.local/state/dkde/session.log* once standard error is not a terminal; to keep it from a terminal run **DKDE_SESSION_LOG=1 dkde-session**. When the compositor ends (Log Off in the Start menu) the script exits with its status and the console shows the shell prompt again.

**Choose the session type or compositor permanently** with *~/.config/dkde/session.conf* (the environment variables win over it; each line is **KEY=VALUE** with no spaces and no comments):

    type=x11

or

    compositor=labwc

The first makes every start of **dkde-session** (for instance a manager entry without **--x11**) start the X11 session; the second makes it use the backup compositor. Delete the line to return to the default.

**X11 from a console.**

    dkde-session --x11

With no X server running (**DISPLAY** unset) the script runs **startx** and starts itself again inside it; **xauth** and the other requirements are checked first and reported in the log (see DIAGNOSTICS).

**Forwarding an option to the compositor.** Words after the program name are passed on unchanged to the Wayland compositor:

    dkde-session --help
    dkde-session --version

are handled by the script itself and print only help or "dkde-session VERSION". A first argument that begins with a dash and is not one of the options above is refused with status 2, so a compositor flag cannot be given first; words after the first argument reach **dkde-compositor**(1). **--kiosk** and **--app** are for **dkde-run**(1) and the login screen, which start **dkde-compositor** themselves.

**More logging for a problem report.** Set the level before the session starts, for example in *~/.config/dksh/profile.dksh* (or *~/.profile* where no dksh profile loads) or in the manager entry:

    DKDE_LOG=debug DKDE_SESSION_LOG=1 dkde-session

Then read *~/.local/state/dkde/session.log* and the per-program logs in the same folder. *session.previous.log* is the session before.

**Test it without a desktop.** The compositor's headless backend lets you start the whole script with no screen and no seat, in a private folder (the test environment of the project does the same for the compositor alone). Nothing real is touched, but the script runs the setup and starts the panel inside the headless compositor, so give it a throwaway home:

    t=$(mktemp -d); mkdir -m 700 "$t/run"
    env HOME="$t" XDG_RUNTIME_DIR="$t/run" WLR_BACKENDS=headless \
        WLR_LIBINPUT_NO_DEVICES=1 WLR_RENDERER=pixman LIBSEAT_BACKEND=noop \
        DKDE_SESSION_LOG=1 DKDE_NO_AUTOSTART=1 DKDE_NO_XWAYLAND=1 \
        timeout 10 dkde-session; echo "status $?"
    cat "$t/.local/state/dkde/session.log"; rm -r "$t"

**timeout** ends it with SIGTERM after 10 seconds (status 124 or the compositor's status). Not run for this page; the log shows each step described under THE ORDER OF EVENTS.

# DIAGNOSTICS
All messages begin with "dkde-session:" and go to the log (or the terminal).

"dkde-session: *SOCKET* does not exist, so seatd is not running."
: Start seatd (for dinit **dinitctl start seatd**; SysV the **seatd** script) and make greetd depend on it. The session ends with status 1 ("dkde-session: no usable seat: the session cannot start").

"dkde-session: *SOCKET* exists but *USER* cannot use it:"
: **sudo usermod -aG video *USER*** and sign in again. The session ends with status 1, as above.

"dkde-session: xauth is not installed; startx needs it (package xauth)"
: Install **xauth**. A warning only.

"dkde-session: /tmp/.X11-unix is not owned by root ..."
: The X server refuses the folder. Boot should create it with a tmpfiles.d line **d /tmp/.X11-unix 1777 root root**. A warning.

"dkde-session: /dev/ttyN cannot be opened by USER ..."
: A rootless X server fails with "Cannot open virtual console". Set **needs_root_rights = yes** and **allowed_users = anybody** in */etc/X11/Xwrapper.config*. A warning.

"dkde-session: *NAME* not found; using labwc"
: The compositor in **DKDE_COMPOSITOR** (or **dkde-compositor**) is not installed.

"dkde-session: dkde-compositor failed with status *N* as it started; using labwc"
: The compositor died within 10 seconds. Read *session.log* and *~/.local/state/dkde/dkde-compositor.log* for the cause.

**Black screen then the login screen again.** Open *session.log* and *session.previous.log* (from a text console, or by switching to another VT): the last lines say how the session ended. *session.log* is replaced at the next login, so read it before signing in again; the one before it stays in *session.previous.log*.

# SECURITY CONSIDERATIONS
The runtime folder holds the display socket, so a folder in */tmp* is used only when it is a real directory (not a link), owned by the user and mode 0700; otherwise a fresh **mktemp** folder is made. *locale.conf* is parsed, not executed, and only locale variables are taken from it. The dksh profiles (or */etc/profile* and *~/.profile*), *session.conf*'s compositor name and the autostart script are executed or looked up as the user and are the user's responsibility; **DKDE_COMPOSITOR** and **compositor=** pick which program in **PATH** runs as the session leader. The cleanup at the end sends SIGTERM to every process of the session; it does not affect other users.

# CONCURRENCY AND ATOMICITY
Starting a second session for the same user while one runs is not prevented; both write *session.log* (the second replaces the first's). Leftover handling: the script treats every process whose session id equals its own process id as part of the session. Under greetd the script is the session leader, so that set is exactly the session's processes. Run from a shell instead, the script is not a session leader, and that part of the cleanup finds nothing; programs the compositor started in sessions of their own are found by the **DKDE_SESSION_MARK** (this run's process id and **dkde**) in their environment. Without logind nothing else ends the panel and the idle watcher, and the next login would show two panels; that is why the script does it.

# PRIVACY
The state folder *~/.local/state/dkde* is made readable by the user only (mode 0700), and *session.log* is mode 0600, because they record what the session ran and with what.

# SIGNALS
The script installs no handlers (a SIGTERM or SIGHUP to it skips the cleanup of leftover session programs; a panel left running is not found by the next login's cleanup, because the session mark names the process id of the run that started it). SIGTERM or SIGHUP to the script (for example from the login manager) ends it; the compositor is a child and is stopped by the session ending in the usual way, while children may stay unless the login manager kills the session. Not verified for every login manager.

# COMPATIBILITY
Wayland sessions need **dkde-compositor** (or **labwc**, deprecated and kept as backup). X11 sessions need **dkde-wm**, an X server and **startx** (**xinit**) when no X server runs. A session bus (**dbus-run-session**), **seatd** or logind/elogind, **pipewire**, **pkexec**, **dbus-send** and **timeout** are optional or situational and are detected at run time. The script is written in **dksh**(1) (*/usr/bin/dksh*) and runs a few lines of POSIX **sh** (the profile, the autostart, the gvfs probe); it also uses **/proc** (cleanup) and **date**, **id**, **mkdir**, **mktemp**, **ls**, **tty**, **sleep**, **chmod**, **timeout** and **pgrep** where present.

# LIMITATIONS
**--inline**: the keyboard is the US layout only; the pointer is the terminal cell's position and is coarse; every changed frame goes through the terminal (30 a second at most), so turn effects off if it is slow. Shortcuts the terminal keeps for itself never reach the desktop (dkconsole keeps Shift+F1 to Shift+F5; **Shift+F8** opens the sound panel of **dkde-stream**). The picture is as large as the terminal was when the session started.

Only the first argument is an option. *session.conf* is not parsed as TOML and has no comments, sections or spaces around **=**. The fallback to labwc applies only to the default compositor, and only for an early failure. On X11, idle locking by **dkde-idle** is started but depends on what the X server provides; X11 lock and idle behaviour are not verified here. Startx from a text console and a login manager's xsession were reported as not verified in the project's survey.

# TROUBLESHOOTING
Session does not start / returns to the login screen
: Read *~/.local/state/dkde/session.log* and *session.previous.log*; they begin with the user and groups. Check SEATS first on systems without logind.

Wrong session type starts
: **DKDE_SESSION_TYPE** (set by the greeter for the entry chosen) wins over *session.conf*. Remove **type=** or pick another entry at the login screen.

Two panels after a crash
: The previous session's processes were not ended. Log out through the panel's power menu or end **dkde-panel** and **dkde-idle** with **pkill**.

Programs that look at drives hang for a minute
: The gvfs probe should have set **GIO_USE_VFS=local**; check the environment of the program and whether **dbus-send** and **timeout** are installed.

# SEE ALSO
dkde-greeter(1), dkde-greeter-session(8), dkde-greeter-start(8), dkde-seatd(8), dkde-compositor(1), dkde-wm(1), dkde-xcomp(1), dkde-panel(1), dkde-idle(1), dkde-polkit(1), dkde-setup(1), dkde.toml(5), greeter.toml(5), panel.toml(5), compositor.toml(5)

# VERSION
Describes dkde-session from DKDE 0.3.9-rc32 plus unreleased work. Licence GPL-2.0-or-later. Project: https://github.com/BearzRobotics/dkde (releases and issues under it).
