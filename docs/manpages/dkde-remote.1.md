% DKDE-REMOTE(1) Version 0.3.9-rc32 | DKDE Manual
% DKDE contributors
% 2026-12-24

# NAME
dkde-remote - reach the dkde desktop from another machine, through SSH

# SYNOPSIS
dkde-remote share

dkde-remote new [--size WIDTHxHEIGHT]

dkde-remote -h | --help | -V | --version

# DESCRIPTION
Run it on the machine to be reached, in an SSH login or in a terminal there. It starts a VNC server on a socket in your runtime folder, prints the **ssh** command to type on the other machine, and serves until Ctrl+C. Nothing is installed or started for remote use until you run it.

```
  other machine                          this machine
  VNC viewer -> localhost:5900 ==ssh==> $XDG_RUNTIME_DIR/dkde-remote*.sock <- wayvnc or x11vnc
```

**share**
: The session on the screen: see and control what is there. The session is found through your running **dkde-panel**. Wayland needs **wayvnc**, X11 needs **x11vnc**.

**new**
: A session of its own with no screen (**dkde-compositor** with a headless output), for a machine where nobody is signed in. It starts the panel and no other background programs: there is no idle lock or suspend, no password prompts from polkit and no sound. Wayland only; needs **wayvnc**. The session ends with the command.

# OPTIONS
--size WIDTHxHEIGHT
: The size of the screen of a **new** session. The default is 1280x720. Each side has 3 to 5 digits and does not start with 0; anything else is refused (exit status 2). With **share** the option is accepted and has no effect.

-h, --help
: Print help and exit with status 0.

-V, --version
: Print the name and version and exit with status 0.

# EXIT STATUS
0
: The server ended.

1
: A needed program is missing, no session was found, the socket is already served, or a program did not start. A message says which.

2
: An unknown command or option.

# EXAMPLES
On the machine to reach:

```
dkde-remote share
```

On the other machine, the command that was printed, for example:

```
ssh -L 5900:/run/user/1000/dkde-remote.sock sam@desk
```

then a VNC viewer at **localhost:5900**.

# ENVIRONMENT
XDG_RUNTIME_DIR
: Where the socket is made. It must be a folder that only you can enter, or the command stops. **share** takes it, **WAYLAND_DISPLAY**, **DISPLAY** and **XAUTHORITY** from the environment of your running **dkde-panel** when it finds one (a **new** session's panel is skipped), not from the SSH login.

WAYLAND_DISPLAY, DISPLAY
: Decide whether **share** uses **wayvnc** (Wayland) or **x11vnc** (X11).

# FILES
$XDG_RUNTIME_DIR/dkde-remote.sock, dkde-remote-new.sock
: The sockets of **share** and **new**; removed when the command ends.

$XDG_RUNTIME_DIR/dkde-remote-log.XXXXXX
: The output of the compositor of a **new** session; removed when the command ends.

/tmp/dkde-remote-UID.XXXXXX
: Made by **new** (mode 0700) only when **XDG_RUNTIME_DIR** is not set and **/run/user/UID** is not usable; removed when the session ends.

# SECURITY CONSIDERATIONS
No network port is opened. The VNC server has no password: the socket is in a folder that only you (and root) can enter, and SSH authenticates whoever forwards it. Whoever reaches the socket controls the session.

# LIMITATIONS
Sound and the clipboard between machines have not been tried. **new** does not offer Xwayland programs a display from the panel. RDP is not provided.

# SEE ALSO
ssh(1), wayvnc(1), x11vnc(1), dkde-compositor(1), dkde-session(1)

# AUTHOR
DKDE project contributors.

# COPYRIGHT
Copyright the DKDE contributors. SPDX-License-Identifier: GPL-2.0-or-later.

# AVAILABILITY
Source code and releases: https://github.com/BearzRobotics/dkde
