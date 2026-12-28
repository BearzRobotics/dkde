% DKDE-GREETER-SESSION(8) Version 0.3.9-rc31 | DKDE Manual
% DKDE contributors
% 2026-12-13

# NAME
dkde-greeter-session - run the DKDE login screen for greetd

# SYNOPSIS
dkde-greeter-session [-h | --help] [-V | --version]

dkde-greeter-session

# DESCRIPTION
**dkde-greeter-session** is the command greetd runs as its **default_session**. It prepares a minimal environment for an unprivileged account that has no home folder to log in to, waits for the seat daemon when there is no logind, and starts a compositor that shows only **dkde-greeter-start** (which runs **dkde-greeter**(1), the login screen). When the login screen ends, the compositor ends and the script exits with the compositor's status; greetd then starts the signed-in user's session.

The compositor is **dkde-compositor --kiosk**: no shortcuts, no X11 programs, no window dragging, nothing that could open a terminal; only console switching still works. **labwc**, with dkde's own restricted configuration, is the backup (labwc's defaults would give anyone at the keyboard a terminal).

It is not meant to be run by a person. It takes no operands.

# CONVENTIONS
Bold represents literal commands, options, and keywords.
Italic or uppercase placeholders represent values supplied by the user.
[item] means optional; item... means repeatable; a | b means alternatives.

# OPTIONS
**-h**, **--help**
: Print help to standard output and exit 0. Only recognised as the first argument.

**-V**, **--version**
: Print "dkde-greeter-session VERSION" to standard output and exit 0.

Any other first argument that begins with a dash: "dkde-greeter-session: unknown option '*ARG*'" and "Try 'dkde-greeter-session --help'." on standard error, exit 2. Other arguments are ignored.

# THE ORDER OF EVENTS
1. **Environment.** **XDG_SESSION_TYPE=wayland**, **XDG_CURRENT_DESKTOP=dkde-greeter**, **NO_AT_BRIDGE=1** (no accessibility bus for the login screen).
2. **Log.** When **GREETD_SOCK** is set (greetd runs the greeter) or standard error is not a terminal, all output goes to */tmp/dkde-greeter-UID.log*; the previous start is kept as */tmp/dkde-greeter-UID.previous.log*. Both names are written only when they do not exist or are plain files owned by the current user; a symbolic link or another user's file is never written or moved. A header line records the date, user and groups. Where */tmp* is emptied at boot, the logs do not survive a restart.
3. **Seat.** With */run/systemd/seats* (logind or elogind) and no **LIBSEAT_BACKEND** set, the script sets **LIBSEAT_BACKEND=logind**, so a seatd left running does not win. Without */run/systemd/seats* (no logind or elogind) and without **LIBSEAT_BACKEND**, when a **seatd** program is installed (looked for in */usr/sbin*, */usr/bin*, */sbin*, */bin*, */usr/local/sbin*, */usr/local/bin*) or */run/seatd.sock* exists, the script waits up to 10 seconds for *$SEATD_SOCK* (default */run/seatd.sock*). It then only logs: "dkde-greeter-session: *SOCKET* does not exist: seatd is not running (greetd should depend on it)" or "dkde-greeter-session: *USER* cannot use *SOCKET*:" with an **ls -l** line and "add it to the socket's group: usermod -aG video *USER*". It does not stop; the compositor then fails.
4. **Runtime folder.** If **XDG_RUNTIME_DIR** is unset, a private (mode 0700) folder *$TMPDIR/dkde-greeter-UID* is made (*/tmp* when **TMPDIR** is unset; a **mktemp** folder beside it if the name is taken by someone else, is a link or has the wrong permissions) because the password is typed into a window reached through this folder. When none can be made: "dkde-greeter-session: cannot make a private runtime folder in *DIR*", exit 1.
5. **Compositor.** **DKDE_GREETER_COMPOSITOR** or **dkde-compositor**; when that program is not on **PATH**, **labwc**. For **dkde-compositor**, unless **DKDE_COMPOSITOR_CONFIG** is set or the account has its own **~/.config/dkde/compositor.toml**, the script points **DKDE_COMPOSITOR_CONFIG** at a fresh *$XDG_RUNTIME_DIR*/compositor.toml, where the login screen's keyboard chooser writes the layout.
6. **Run.** **dkde-compositor --kiosk dkde-greeter-start**. If it exits nonzero within 10 seconds of starting and **labwc** is installed: "dkde-greeter-session: dkde-compositor failed with status *N* as it started; using labwc", and labwc is used. Otherwise its status is the script's.
7. **labwc.** *DIR*/../share/dkde/labwc-greeter (relative to the script's own directory, normally */usr/share/dkde/labwc-greeter*) must hold *rc.xml*; if not: "dkde-greeter-session: *DIR*/rc.xml is missing; not starting labwc without it" and exit 1. Then **labwc -C DIR -s dkde-greeter-start**.
8. **Leaving.** "dkde-greeter-session: *COMPOSITOR* exited with status *N*" is logged and the script exits with *N*.

```text
greetd
 `- dkde-greeter-session            log: /tmp/dkde-greeter-UID.log
     `- dkde-compositor --kiosk dkde-greeter-start
         `- dkde-greeter-start      (sh)
             `- dkde-greeter        talks to greetd over $GREETD_SOCK
```

When **dkde-greeter** ends, **dkde-greeter-start** asks the compositor to exit (see **dkde-greeter-start**(8)), which ends this script.

# ENVIRONMENT
**DKDE_GREETER_COMPOSITOR**
: Name of the compositor to try. Default **dkde-compositor**. If the named program is not on **PATH**, **labwc** is used. Only the exact name **dkde-compositor** is started as the kiosk compositor; any other name that is found makes the script run **labwc** (with **-C** and the login-screen configuration), whatever the name was. So the useful values are **labwc** and **dkde-compositor**.

**GREETD_SOCK**
: Set by greetd. When present the script logs to a file.

**SEATD_SOCK**, **LIBSEAT_BACKEND**
: Seat socket and backend; see step 3. Setting **LIBSEAT_BACKEND** skips the seatd wait.

**XDG_RUNTIME_DIR**, **TMPDIR**
: See step 4.

**XKB_DEFAULT_LAYOUT**, **XKB_DEFAULT_VARIANT**, **XKB_DEFAULT_OPTIONS**
: The keyboard layout of the login screen, read by the compositor. When **XKB_DEFAULT_LAYOUT** is not set, the script takes **XKBLAYOUT**, **XKBVARIANT** and **XKBOPTIONS** from */etc/default/keyboard*, or else from */etc/vconsole.conf*, so a password that needs the machine's layout can be typed. Only plain values (letters, digits and **_ , : ( ) + -**) are used; anything else is ignored. With more than one layout and no **grp:** option among the options, **grp:alt_shift_toggle** is added, so Alt+Shift changes layout on the login screen; the password field shows the name of the layout in use while it is empty.

# FILES
*/tmp/dkde-greeter-UID.log*, */tmp/dkde-greeter-UID.previous.log*
: Log of this start and the one before. *UID* is the numeric user id of the greeter account (for example the **_greetd** or **greeter** user).

*/etc/default/keyboard*, */etc/vconsole.conf*
: Where the keyboard layout is read from (see ENVIRONMENT).

*/usr/share/dkde/labwc-greeter/rc.xml*, *menu.xml*
: labwc's restricted configuration for the backup login screen.

*/etc/greetd/config.toml*
: greetd's own configuration: **[default_session] command = "dkde-greeter-session"** and **user** (the shipped example is *data/greetd/config.toml*; **vt = 1** unless a getty already runs there).

# EXAMPLES
**The greetd configuration that runs it.** This is */etc/greetd/config.toml* as the project ships it (*data/greetd/config.toml*):

    [terminal]
    vt = 1

    [default_session]
    command = "dkde-greeter-session"
    user = "_greetd"

greetd runs the command as that unprivileged user on virtual terminal 1 (use another number when a getty already runs there) and starts the signed-in user's session when the login screen ends. Make greetd start after seatd on systems without logind or elogind: the shipped dinit service (*data/dinit.d/greetd*) has **depends-on = seatd**.

**Use the backup compositor for the login screen.** Name it in greetd's command; the variable is read by the script:

    [default_session]
    command = "env DKDE_GREETER_COMPOSITOR=labwc dkde-greeter-session"
    user = "_greetd"

labwc is then started with the restricted configuration in */usr/share/dkde/labwc-greeter*. Any value other than **dkde-compositor** that is found on **PATH** starts labwc; one that is not found also falls back to labwc.

**Read the log after a failure.** The login screen cannot be started by hand on a machine whose display is managed by greetd. From another console (Ctrl+Alt+F2) log in and read, as root, the log of the greeter account (the files are mode 0600; *UID* is its numeric id):

    id -u _greetd
    sudo cat /tmp/dkde-greeter-UID.log
    sudo cat /tmp/dkde-greeter-UID.previous.log

Typical last lines are "dkde-greeter-session: dkde-compositor exited with status 0" (normal: a sign-in happened) or one of the seat messages described in step 3 above.

**Check the options without starting anything.**

    dkde-greeter-session --version       # prints "dkde-greeter-session VERSION"
    dkde-greeter-session --bogus         # error on standard error, exit 2

Warning: **dkde-greeter-session** with no option starts a compositor on the console you are on. From a text console with a seat this takes over that console's display until the login screen ends; do not run it from inside your own desktop session as a test, and do not run it while greetd is already showing the login screen.

# EXIT STATUS
Status	Meaning
0	The compositor exited normally (the login screen closed after a sign-in).
N	The compositor's status (labwc's when it was used).
1	No private runtime folder could be made, or the labwc configuration is missing.
2	Unrecognised first argument beginning with a dash.

# DIAGNOSTICS
A black screen and a login manager that restarts: read */tmp/dkde-greeter-UID.log*. Typical lines are in step 3 (seat problems), "cannot make a private runtime folder" and the compositor's own errors.

# SECURITY CONSIDERATIONS
The login screen handles passwords, so its runtime folder is private to the account, its logs refuse to follow links, the kiosk compositor offers no way to start other programs, and the greeter does not read home folders (see **dkde-greeter**(1)). The logs are mode 0600 (in */tmp*), readable by the greeter's account and by root only, since they hold what the compositor and the greeter print; the script itself prints no passwords.

# COMPATIBILITY
POSIX **sh**. Under systemd or elogind there is no seatd wait. Service files for dinit, systemd and SysV start greetd (*data/dinit.d/greetd*, *data/systemd/greetd.service*, *data/sysvinit/greetd*).

# SEE ALSO
dkde-greeter(1), dkde-greeter-start(8), dkde-session(1), dkde-seatd(8), dkde-compositor(1), greeter.toml(5), greetd(1)

# VERSION
Describes dkde-greeter-session from DKDE 0.3.9-rc31 plus unreleased work. Licence GPL-2.0-or-later. Project: https://github.com/BearzRobotics/dkde
