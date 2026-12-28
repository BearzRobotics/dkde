% DKDE-GREETER(1) Version 0.3.9-rc32 | DKDE Manual
% DKDE contributors
% 2026-12-13

# NAME
dkde-greeter - graphical login screen (greetd greeter): choose an account and desktop session, sign in

# SYNOPSIS
dkde-greeter [-h | --help] [-V | --version]

dkde-greeter

# DESCRIPTION
**dkde-greeter** is the login screen. greetd runs it as an unprivileged user under **dkde-compositor --kiosk** (or a kiosk **labwc**, the backup), through **dkde-greeter-session**(8) and **dkde-greeter-start**(8). It shows the local accounts, a password field a choice of desktop session and of keyboard layout, and asks greetd to authenticate the chosen account and, on success, to start the chosen session (normally **dkde-session**(1)). The program does not check passwords itself; greetd and PAM do, and the password is sent to greetd over its private Unix socket (**GREETD_SOCK**) and wiped from the field after use. It takes no operands and is not meant to be started by hand: without greetd's socket it can only report "Could not talk to the login service (greetd)."

It has no option for X11. X11 sessions are chosen in the session list like any other (see SESSIONS); the greeter itself is always a Wayland program.

# CONVENTIONS
Bold represents literal commands, options, and keywords.
Italic or uppercase placeholders represent values supplied by the user.
[item] means optional; item... means repeatable; a | b means alternatives.
-- ends option processing: everything after it is an operand, never an option.

# OPTIONS
**-h**, **--help**
: Print help to standard output and exit 0.

**-V**, **--version**
: Print the version to standard output and exit 0.

The options of GTK and GLib applications (**--gtk-...**, **--gdk-...**, **--gapplication-...**, **--g-fatal-...**) are passed through. Any other option: "dkde-greeter: unknown option '*X*'" and "Try 'dkde-greeter --help'." on standard error, exit 2.

# THE SIGN-IN
```text
 user picks account, session; types password
   |
   v
 dkde-greeter --create_session(user)--> greetd --PAM--> prompts, messages
   ^                                       |
   |<--- prompt / info / error ------------+   password sent when asked;
   |     (shown under the field)               further questions (a code, a
   |                                           fingerprint) are shown, answered
   v
 PAM says yes --> start_session: /bin/sh -c "<Exec of the chosen entry>"
                   env DKDE_SESSION_TYPE=wayland|x11, DKDE_SESSION_LOG=1
   |
   v
 greetd: "success" --> greeter remembers the session, closes its window,
                       the kiosk compositor ends, greetd starts the session
```

The sign-in works without blocking the window (PAM may wait for a fingerprint reader). A further question the sign-in system marks secret is answered in the hidden field; one it marks visible (a code it shows, a user name) is shown as typed, without the peek icon. With more than one keyboard layout the empty field shows the name of the layout in use and follows each switch (see **dkde-greeter-session**(8) for the keys). What the sign-in system says (for example that an account is locked) is shown with the failure. A wrong password: "Incorrect user name or password." Other refusals: "Sign-in failed: *reason*". If greetd cannot start the session: "The session could not be started." and the conversation is released so another attempt can be made. If greetd cannot be reached or the account list is empty: "Could not talk to the login service (greetd)." or "No accounts to sign in to." The same facts are logged (see DIAGNOSTICS).

# ACCOUNTS
The accounts shown are the local ones in */etc/passwd* with a user id from 1000 up to (not including) 60000 whose shell does not end in **nologin** or **false**. Accounts that come from LDAP or other sources are not listed. In **list** style (see **greeter.toml**(5)) every account is in a column and clicking one opens it for its password; in **card** style arrows move between accounts.

# SESSIONS
The session drop-down (the button beside the chosen account in list style) offers the installed sessions, from the **.desktop** entries in */usr/share/wayland-sessions*, */usr/local/share/wayland-sessions*, */usr/share/xsessions* and */usr/local/share/xsessions*. An entry is listed when it has **Name** and **Exec**, is not **Hidden** or **NoDisplay**, its **TryExec** (when present) and the first word of its **Exec** (after any leading **env** and **NAME=value** words) are installed, and the same file name was not listed already. An X11 entry is listed only when its command starts its own X server: **dkde-session**, **startx** or **xinit** (the greeter starts none); otherwise the log says "*PATH* is not listed: it expects the login screen to start an X server". DKDE's own entries (file names beginning with **dkde**) come first, then the rest by name. When none is installed, the plain **dkde-session** is offered.

The entries DKDE installs are *dkde.desktop* (**env DKDE_SESSION_TYPE=wayland dkde-session**), *dkde-x11.desktop* (**dkde-session --x11**) and *dkde-labwc.desktop* (the backup compositor). The **Exec** line is handed to greetd as one shell word to *sh -c*, together with **DKDE_SESSION_TYPE** (**x11** for an xsessions entry, else **wayland**) and **DKDE_SESSION_LOG=1**, so **dkde-session** keeps a log.

The greeter remembers each account's last choice: after a successful login it writes the session's file name to */var/cache/dkde-greeter/last-session* (the last used by anyone) and to **USER.session** (with **USER.layout**, the keyboard layout) in a folder of its own named *state*, beside the one named by **[theme] user-cache** (default */var/cache/dkde-greeter/state*, made with mode 0700 when the parent is writable by the greeter's user; it is used only if it is a real folder of the greeter's account that nobody else can write, and otherwise the files go into **user-cache** itself). Choosing an account selects that account's session, else the last one used, else the first. The folder must exist and be writable by the greeter's user (the package makes *users* mode 1777 and gives */var/cache/dkde-greeter* to the greeter's account); without it the global choice is still kept. A failure to write is logged ("cannot remember the session: *error*") and ignored. An account file is read only when it is a plain file the greeter wrote itself: a link, a pipe or a file another user made is ignored.

# THEME
The look comes from */etc/dkde/greeter.toml* over the shipped *greeter.toml*; the keys, defaults and precedence are in **greeter.toml**(5). In short: **[theme]** (background picture, logo, per-account wallpapers, sharing of the account's own background), **[colors]**, **[layout]** (list or card style, position, width, hostname, avatar) and **[indicators]** (session, power, clock; the power menu is shown only where logind runs). The account's own desktop background and profile picture appear only when that account has not turned off **[greeter] share-background** or **share-picture** in its **dkde.toml** (see **dkde.toml**(5)); home folders are never read.

# ENVIRONMENT
**GREETD_SOCK**
: greetd's socket; set by greetd. Missing: sign-in cannot start.

**DKDE_GREETER_THEME**
: A theme file to read in place of */etc/dkde/greeter.toml*, for trying one out. **dkde-settings**(1), Login screen page, edits the real file.

**DKDE_LOG**, **DKDE_LOG_FILE**
: Log level and file for this program; see **dkde-session**(1). The greeter's messages normally land in */tmp/dkde-greeter-UID.log* (see **dkde-greeter-session**(8)).

**PATH**
: Used to check that a session's command exists.

# EXIT STATUS
Status	Meaning
0	Normal exit: the window closed after greetd started the session, or was closed.
2	An unrecognised option.
other	The status of the GTK application when it cannot start (for example no display); the reason is on standard error and in the log.

# FILES
*/etc/dkde/greeter.toml*
: The login screen's theme (see **greeter.toml**(5)).

*/var/cache/dkde-greeter/last-session*, */var/cache/dkde-greeter/state/USER.session*, *USER.layout*, */var/cache/dkde-greeter/users/USER.jpg*, *USER.face.png*
: The remembered sessions and the copies of each account's wallpaper and picture.

*/usr/share/wayland-sessions/\*.desktop*, */usr/share/xsessions/\*.desktop* (and under */usr/local/share*)
: The sessions offered.

*/usr/share/dkde/style.css* (through **XDG_DATA_DIRS**)
: The stylesheet shared by every DKDE program. Anything in it can be overridden in *~/.config/dkde/style.css* of the user the greeter runs as.

# EXAMPLES
**Run by greetd.** The login screen is never started by hand on a real machine; greetd's configuration names the helper, and the helper starts the kiosk compositor and the greeter. This is the shipped */etc/greetd/config.toml* (*data/greetd/config.toml* in the source):

    [terminal]
    vt = 1

    [default_session]
    command = "dkde-greeter-session"
    user = "_greetd"

Use another free terminal (for example **vt = 7**) when a getty already runs on tty1. The account (**_greetd** on Debian and Ubuntu, often **greeter** elsewhere) is created by the package and must be able to use the seat socket. Enable greetd with the init system's own tool, for example **dinitctl enable greetd**, or **systemctl enable greetd** after disabling the display manager used so far. Do not do this on a machine you are logged in to remotely without a way back.

**Try a theme without changing the real one.** Copy the shipped theme, edit the copy, and point the greeter at it (see **greeter.toml**(5) for the keys):

    cp /usr/share/dkde/greeter.toml /tmp/theme.toml
    DKDE_GREETER_THEME=/tmp/theme.toml dkde-greeter

Run from a terminal inside a running Wayland desktop this opens the login screen as a window. It shows the accounts, but without **GREETD_SOCK** signing in cannot work: the screen reports "Could not talk to the login service (greetd)." and nothing is started or changed. The path */usr/share/dkde/greeter.toml* is where the package puts the shipped theme; if your build installs it elsewhere, take the file from the source tree (*data/greeter.toml*).

**What the greeter remembers.** After a successful sign-in the chosen session's file name is stored; to see it (read only):

    cat /var/cache/dkde-greeter/last-session
    ls /var/cache/dkde-greeter/users/

The first line is something like **dkde.desktop**. Deleting these files only resets the preselected session.

**Adding a session to the list.** Put a **.desktop** file in */usr/share/wayland-sessions/* (or */usr/local/share/wayland-sessions/*), for example */usr/local/share/wayland-sessions/mysession.desktop*:

    [Desktop Entry]
    Name=My session
    Exec=env DKDE_SESSION_TYPE=wayland dkde-session
    TryExec=dkde-session
    Type=Application

It appears the next time the greeter starts (the list is read at start). An X11 entry in */usr/share/xsessions/* is listed only when its **Exec** starts its own server, for example **Exec=dkde-session --x11** or **Exec=startx /usr/bin/MYWM**.

**Finding out why the login screen does not come up.** Switch to another console (Ctrl+Alt+F2), log in, and read, as root (the log is mode 0600), the greeter's log (*UID* is the numeric user id of the greeter account; **id -u _greetd** shows it):

    id -u _greetd
    sudo less /tmp/dkde-greeter-UID.log

# DIAGNOSTICS
"login failed: *error*"
: Could not talk to greetd (for example **NoSocket**: **GREETD_SOCK** is not set, so the program was not started by greetd).

"sign-in refused: *reason*"
: PAM rejected the account or password.

"greetd did not start the session: *description*"
: greetd accepted the login but could not run the session command. Check that **dkde-session** is on greetd's **PATH**.

"the sign-in system asks a further question"
: Informational: a second prompt (code, token) is shown.

"cannot create the login screen: *error*"
: Starting the window failed; usually the compositor is not running.

"*PATH* is not listed: it expects the login screen to start an X server"
: An X11 session entry that the greeter cannot start; use **dkde-session --x11** or **startx** as its **Exec**.

# SECURITY CONSIDERATIONS
The greeter runs as an unprivileged account (for example **_greetd** or **greeter**) in a compositor that offers no shortcuts or other programs. It never reads home folders: backgrounds come from the administrator's folder and from files in the shared cache, and a cached picture is used only if it is a plain file (not a link) owned by the account it is for, with one name and at most 16 MB, because every account can write to that folder. Account names containing **/** are never used as file names, and names that are not valid UTF-8 are not listed. Only colours from the theme reach the stylesheet. Passwords are held only for the time of the exchange with greetd, in a buffer wiped afterwards, and are never logged. The password field is emptied when another account is chosen, so what was typed for one account is never sent to another. **Escape** ends a sign-in that is waiting for the sign-in system (a fingerprint reader, a slow module) and makes the window ready again (there is no time limit, since a finger may be on its way; after 20 seconds without an answer the line under the password says "Still waiting for the login service. Press Escape to cancel."); the connection to greetd is not inherited by the power commands. The power menu closes when Restart or Shut Down is pressed, and the line under the password says "Restarting..." or "Shutting down...", or that **loginctl** could not be started. A picture shared for an account is shown only when its header says it is at most 40 million pixels. With many accounts the list scrolls. A logo that cannot be read is left out. Slowing down repeated wrong passwords is up to PAM: add **pam_faillock** or **pam_faildelay** to */etc/pam.d/greetd* if the distribution does not already do so in its system files. The session list is read from system folders only.

# LIMITATIONS
Local accounts only (user ids 1000 to 59999). No "other user" entry for typing an arbitrary name. No keyboard of its own: the **keyboard** indicator starts **dkde-osk**(1) when that is installed. The theme is read at start; there is no reload.

# TROUBLESHOOTING
Black screen, then the greeter restarts
: Read */tmp/dkde-greeter-UID.log* (see **dkde-greeter-session**(8)). Common causes: the greeter's account is not in the group of seatd's socket, or the compositor failed to start.

The account does not appear
: Its user id is outside 1000 to 59999, its shell ends in **nologin** or **false**, or it is not in */etc/passwd*.

A session is missing from the list
: The **.desktop** file is not in the four folders, is hidden, or its command is not installed; X11 entries must start their own server.

# ACKNOWLEDGEMENTS
The login screen's look (a flat dark box with the account's name and password field, a thin bar along the top) follows the greeter of Linux Mint, slick-greeter (https://github.com/linuxmint/slick-greeter; Copyright 2011-2013 Canonical Ltd, 2017 Clement Lefebvre; GPL-3.0), which itself came from Canonical's Unity Greeter. Only the idea of the layout and appearance was taken; dkde-greeter is new code, and none of slick-greeter's source or artwork is in it.

# SEE ALSO
dkde-greeter-session(8), dkde-greeter-start(8), dkde-guest(8), dkde-session(1), dkde-settings(1), greeter.toml(5), dkde.toml(5), greetd(1), greetd-ipc(7)

# VERSION
Describes dkde-greeter from DKDE 0.3.9-rc32 plus unreleased work. Licence GPL-2.0-or-later. Project: https://github.com/BearzRobotics/dkde
