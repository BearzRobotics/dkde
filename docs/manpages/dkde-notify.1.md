% DKDE-NOTIFY(1) Version 0.3.9-rc32 | DKDE Manual
% dkde
% 2026

# NAME
dkde-notify - send a desktop notification from a script or a hook (like notify-send), or announce a drive that was mounted, unmounted or removed

# SYNOPSIS
**dkde-notify** [**-i** *ICON*] [**-t** *MILLISECONDS*] [**-u** *LEVEL*] [**-a** *APP*] [**--**] *SUMMARY* [*BODY*]

**dkde-notify** [**-t** *MILLISECONDS*] **--mounted** | **--unmounted** | **--removed** *DEVICE*

**dkde-notify** [**-h** | **--help**] [**-V** | **--version**]

# DESCRIPTION
dkde-notify sends one desktop notification (a pop-up message) and exits. It is meant for shell scripts, cron jobs, build hooks and automounter hooks, and is like **notify-send** but needs nothing extra installed. It talks to whichever notification daemon owns **org.freedesktop.Notifications** on the session D-Bus: the one built into **dkde-panel**(1), or another. Search terms: notify-send, popup, toast, alert from script, desktop notification, USB stick mounted, drive removed safely.

The text is shown as given; it is never read as markup or as a command. Text that is not valid UTF-8 is repaired (invalid bytes replaced) before it is sent.

**Text form.** *SUMMARY* is the title line and the optional *BODY* the longer text. Options must come before the text; **--** ends them, so a summary that starts with a dash can be sent.

**Drive forms.** For an automounter's hooks (udev, udisks, devmon and similar). They are given only the device node, such as **/dev/sdd1**, and look up everything else themselves, so no text chosen by whoever made the drive ever passes through a shell:

| Option | Summary shown | Body shown |
|---|---|---|
| **--mounted** *DEVICE* | Drive mounted | **LABEL is at MOUNTPOINT** (the label from **/dev/disk/by-label** and the mount point from **/proc/self/mounts**; just the label, or the device name, if one is not found) |
| **--unmounted** *DEVICE* | Drive unmounted | **LABEL can be removed safely** |
| **--removed** *DEVICE* | Drive removed | the device name |

The icon of a drive notification is **drive-removable-media**. Control characters in a label or mount point are shown as spaces and the length is limited. Only one drive form may be used per call, and a drive form takes no summary or body.

```text
   script, udev hook
         |  dkde-notify [options] SUMMARY BODY
         v
   dkde-notify --D-Bus Notify, session bus--> org.freedesktop.Notifications
   (waits up to 2 s for the reply)               (dkde-panel or another daemon)
         |                                              |
         |                                              v
         +-- drive forms: read /dev/disk/by-label,   toast on the screen
             /proc/self/mounts first
```

# OPTIONS
**-i** *ICON*
: Icon: a name from the icon theme (for example **drive-removable-media**, **dialog-warning**) or a file path. Default: **dialog-information**. Ignored by the drive forms.

**-t** *MILLISECONDS*
: How long the notification stays. **-1** (the default) lets the notification daemon decide (the panel's own shows it for about six seconds); **0** keeps it until it is dismissed; a positive number is a time in milliseconds. A daemon may ignore it. Must be an integer of at least -1; otherwise the error **-t takes a number of milliseconds: -1, 0 or more** is shown and the status is 2. Also applies to the drive forms (**-u** and **-a** are accepted with them but not used: the urgency is the daemon's default and the program name is **dkde-notify**).

**-u** *LEVEL*, **--urgency** *LEVEL*
: **low**, **normal** or **critical**. A critical notification stays until it is dismissed and, in the panel's daemon, pops up even in Do Not Disturb. Anything else is the error **-u takes low, normal or critical** with status 2.

**-a** *APP*, **--app-name** *APP*
: The program name sent with the notification (default **dkde-notify**). The panel shows it in its history and mutes by it (**[notifications] muted**). Must not be empty.

**--mounted** *DEVICE*, **--unmounted** *DEVICE*, **--removed** *DEVICE*
: The drive forms above. *DEVICE* must be a path under **/dev/** of at most 64 characters, with no space or control characters and no **..**; anything else is a usage error.

**-h**, **--help**
: Print help to standard output and exit with status 0 (also when it appears among other arguments before **--**).

**-V**, **--version**
: Print **dkde-notify VERSION** to standard output and exit with status 0.

**--**
: End of options: everything after it is the summary and body.

Option values must be given as a separate word (**-t 0**); the form **-t=0** is not accepted, and **--mounted=/dev/sdd1** is accepted by the help check but then rejected as a usage error.

# OPERANDS
*SUMMARY*
: Required in the text form, not empty. The notification's title.

*BODY*
: Optional. At most one; a third text operand is a usage error. Quote texts that contain spaces.

# EXIT STATUS
| Status | Meaning |
|---|---|
| 0 | The notification daemon accepted the notification, or **--help** or **--version** was printed. Accepted does not mean it was seen: a daemon may hold it back (do not disturb). |
| 1 | Nothing was delivered: there is no session bus, or no daemon owns the notification name, or it did not answer within two seconds. The reason is logged. |
| 2 | Wrong usage: unknown option, missing value, empty or missing summary, more than two texts, a drive form with text or with a bad device, or a bad **-t**. The usage text is written to standard error. |

# ENVIRONMENT
**DBUS_SESSION_BUS_ADDRESS**, **XDG_RUNTIME_DIR**
: Where the session bus is found (the usual GLib rules). Without a session bus nothing is shown.

# FILES
**/dev/disk/by-label/**
: Read by the drive forms (the label of the device).

**/proc/self/mounts**
: Read by **--mounted** (the mount point of the device).

# DIAGNOSTICS
**usage: dkde-notify [-i ICON] [-t MILLISECONDS] [-u URGENCY] [-a APP] SUMMARY [BODY]** (and the drive forms)
: Printed to standard error with status 2. Compare your command with the synopsis.

**-t takes a number of milliseconds: -1, 0 or more**
: The value of **-t** is not an integer or is below -1.

**dkde-notify: unknown option 'X'** / **Try 'dkde-notify --help'.**
: A dash-word that is not an option. Put **--** before a summary that starts with a dash.

**no session bus for a notification: ...**
: There is no session D-Bus (a cron job, or **sudo** without your environment). Exit status is 1. Run it inside your session, or export **DBUS_SESSION_BUS_ADDRESS**.

# EXAMPLES
A plain notification:

```text
dkde-notify "Backup finished" "12 files copied"
```

With an icon, kept until dismissed:

```text
dkde-notify -i dialog-warning -t 0 "Disk almost full" "Only 2 GB left on /home"
```

A summary that starts with a dash:

```text
dkde-notify -- "-5 degrees outside"
```

In a script that reports the result of a long command:

```text
if make; then
    dkde-notify "Build" "succeeded"
else
    dkde-notify -i dialog-error -t 0 "Build" "failed"
fi
```

Drive hooks (the device node is a placeholder for the one your automounter gives you):

```text
dkde-notify --mounted /dev/sdd1
dkde-notify --unmounted /dev/sdd1
dkde-notify --removed /dev/sdd1
```

# SECURITY CONSIDERATIONS
The drive forms are made for hooks that run with input chosen by whoever made the drive. Only a device node under **/dev/** is accepted; the label and mount point are read by the program itself, never passed to a shell or interpreted as markup. Notification text from the command line is shown as plain text by dkde-panel. Do not put secrets in a notification; other programs on the session bus can see the message.

# CONCURRENCY AND ATOMICITY
Each run sends one independent message; several may run at once. There is no queue or rate limit in dkde-notify itself; the daemon shows at most five toasts at a time in dkde-panel.

# COMPATIBILITY
Implements the sending side of the Desktop Notifications Specification (the **Notify** method with no actions and no hints other than the **urgency** one that **-u** sets). It does not read the daemon's capabilities, close notifications later, or wait for a click. Linux only.

# LIMITATIONS
No actions, no replacing an earlier notification (always a new one), no stdin input, no delivery confirmation.

# SEE ALSO
dkde-panel(1), dkde-help(1), notify-send(1)

# COPYRIGHT
SPDX-License-Identifier: GPL-2.0-or-later

# AVAILABILITY
Source code and issue tracker: https://github.com/BearzRobotics/dkde

# VERSION
This manual describes dkde-notify 0.3.9-rc32 and the unreleased work after it.
