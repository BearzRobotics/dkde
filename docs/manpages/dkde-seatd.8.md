% DKDE-SEATD(8) Version 0.3.9-rc13 | DKDE Manual
% DKDE contributors
% 2026-12-13

# NAME
dkde-seatd - start the seat daemon (seatd) from wherever this system installed it

# SYNOPSIS
dkde-seatd [--help | --version]

dkde-seatd [*SEATD-OPTION*...]

# DESCRIPTION
On a system without logind or elogind, a graphical session gets its display and input devices from **seatd**, a small daemon that hands them out over a Unix socket (*/run/seatd.sock*). Distributions put the program in different places (Debian and Ubuntu: */usr/sbin*; Arch, Void and Alpine: */usr/bin*). **dkde-seatd** looks in each and replaces itself with the first it finds (**exec**), passing every argument on, so that one service file works everywhere without a hard-coded path. The DKDE service files for dinit (*data/dinit.d/seatd*) and SysV (*data/sysvinit/seatd*) run it this way.

It does nothing else: no configuration, no logging of its own. Under systemd with logind, or under elogind, seatd is not needed.

# CONVENTIONS
Bold represents literal commands, options, and keywords.
Italic or uppercase placeholders represent values supplied by the user.

# OPTIONS
**--help**
: Print help to standard output and exit 0, when it is the first argument.

**--version**
: Print "dkde-seatd VERSION" to standard output and exit 0, when it is the first argument.

*SEATD-OPTION*...
: Passed unchanged to **seatd**. Only the long options **--help** and **--version** are intercepted; seatd's own **-h** and **-v** reach seatd. See **seatd**(1) for its options; the ones DKDE uses are **-g** *GROUP* (the group that owns the socket) and **-n** *FD* (write a byte to descriptor *FD* once the socket exists, so a service manager knows seatd is ready).

# FILES
The search order, first executable file wins: */usr/sbin/seatd*, */usr/bin/seatd*, */sbin/seatd*, */bin/seatd*, */usr/local/sbin/seatd*, */usr/local/bin/seatd*.

*/run/seatd.sock*
: The socket seatd creates (owned by the group given with **-g**). Users of a session, and the account that runs the login screen, must be in that group (normally **video**). **dkde-setup**(1) checks this.

# EXIT STATUS
Once found, **dkde-seatd** becomes seatd and the status is seatd's. 1 when none of the paths holds an executable: "dkde-seatd: seatd is not installed (looked in /usr/sbin, /usr/bin, /sbin, /bin and /usr/local)" on standard error.

# EXAMPLES
Start seatd for the **video** group in the foreground (as root; do this from a service, not a user session):

```text
dkde-seatd -g video
```

The dinit service line, with a readiness notification on descriptor 3:

```text
command            = /usr/bin/dkde-seatd -n 3 -g video
ready-notification = pipefd:3
```

# SECURITY CONSIDERATIONS
seatd gives device access to whoever can open its socket, so the group chosen with **-g** decides who may start a graphical session. The search paths are fixed system directories, not **PATH**.

# TROUBLESHOOTING
Session or login screen reports "no seat", "does not exist, so seatd is not running", or "cannot use */run/seatd.sock*"
: Start the service (**dinitctl start seatd**, the SysV **seatd** script) and make greetd depend on it; add the user and the greeter's account to the socket's group. See **dkde-session**(1) and **dkde-greeter-session**(8).

# SEE ALSO
dkde-session(1), dkde-greeter-session(8), dkde-setup(1), seatd(1)

# VERSION
Describes dkde-seatd from DKDE 0.3.9-rc13 plus unreleased work. Licence GPL-2.0-or-later. Project: https://github.com/BearzRobotics/dkde
