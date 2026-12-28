% DKDE-POLKIT(1) Version 0.3.9-rc31 | DKDE Manual
% DKDE contributors
% 2026-12-13

# NAME
dkde-polkit - Polkit authentication agent: asks for the password when a program needs administrator rights

# SYNOPSIS
dkde-polkit [-h | --help] [-V | --version]

dkde-polkit [**--process-subject**]

# DESCRIPTION
**dkde-polkit** is a Polkit authentication agent. When a program that Polkit guards (GParted, udisks, NetworkManager, **pkexec**) needs the user to prove who they are, **polkitd** calls the agent registered for the login session. This program is that agent. It speaks only D-Bus, links GLib and GIO but not GTK, and so uses a few megabytes while idle. For each request it starts **dkde-polkit-ui**(1), which shows the dialog and talks to Polkit's authentication helper, waits for it, and answers **polkitd** with how that went. It does not check passwords itself and keeps none; the cookie that identifies the request is passed to the dialog on standard input, never on a command line.

DKDE's own tools do not use it: they run privileged commands through their own padlock dialog (sudo). A system without Polkit therefore needs no agent; the session starts it only when **pkexec** is installed (the autostart tests **command -v pkexec** and then runs **dkde-polkit** in a loop that starts it again after it ends, two seconds later, or thirty after five quick ends in a row), see **dkde-session**(1). It runs until the session ends.

Requests are handled one at a time, in the order they arrive; the others wait in a queue.

# CONVENTIONS
Bold represents literal commands, options, and keywords.
Italic or uppercase placeholders represent values supplied by the user.
[item] means optional; item... means repeatable; a | b means alternatives.

# OPTIONS
**--process-subject**
: Register for this process only, instead of for the login session. Polkit then sends the agent only requests that name this very process, so no real program reaches it; the option is for testing with **pkcheck --process** *PID*. A warning "registering for this process only (pid N)" is logged.

**-h**, **--help**
: Print help to standard output and exit 0.

**-V**, **--version**
: Print the version to standard output and exit 0.

Any other option: the line "usage: dkde-polkit [--process-subject]" with the option's description is written to standard error and the exit status is 2. (The shared option check also rejects unknown dash-prefixed words first, with "dkde-polkit: unknown option '*X*'", also status 2.) Operands are not accepted.

# HOW IT WORKS
```text
 pkexec / udisks / NetworkManager ...
        | asks polkitd (system bus)
        v
     polkitd  --BeginAuthentication(action, message, icon, details,
        |                           cookie, identities)-->  dkde-polkit
        |                                                   | one at a time
        |                                                   v
        |                                  dkde-polkit-ui --message ... --uid N
        |                                     cookie on stdin       (dialog)
        |                                                   |  password
        |                                                   v
        |                          polkit-agent-helper-1 (PAM) -- success -->
        |<-------------- ok / Cancelled / Failed ------ exit status 0/2/1
```

**Registration.** The agent exports **org.freedesktop.PolicyKit1.AuthenticationAgent** at */org/dkde/PolicyKit1/AuthenticationAgent* on the system bus and calls **RegisterAuthenticationAgent** on **org.freedesktop.PolicyKit1** for the login session. The session is found by asking logind (or elogind) for the session of this process (**GetSessionByPID**), else from **XDG_SESSION_ID**. The agent watches polkitd's bus name: when polkitd is not running it waits and registers again when it appears (D-Bus activation starts it on demand), and only the bus name that owns polkit's service may call the agent: any other caller gets **org.freedesktop.DBus.Error.AccessDenied** ("only polkitd may call this agent") and a warning is logged.

**A request.** **BeginAuthentication** carries a message, an icon name, details, a cookie and the identities that may authenticate. A cookie that is not 1 to 256 printable ASCII characters is refused ("invalid cookie"). The dialog is started as **dkde-polkit-ui --message** *TEXT* **--icon** *NAME* [**--program** *TEXT*] **--uid** *N*... where *TEXT* is polkit's message, *NAME* its icon, **--program** is the **command_line** detail when polkit gives one, else the **program** detail (pkexec supplies them), and each **--uid** is a user that may authenticate: a **unix-user** identity gives that uid, a **unix-group** identity gives every member of the group; duplicates are dropped. The dialog is taken from the directory of the running **dkde-polkit** if it is there (so an uninstalled build finds its own), else from **PATH**.

**The answer.** The dialog's exit status becomes the answer: 0 authenticated; 2 cancelled (also when polkit cancels the request: the dialog is sent SIGTERM and the answer is **org.freedesktop.PolicyKit1.Error.Cancelled**); anything else, or a dialog that cannot be started, is **org.freedesktop.PolicyKit1.Error.Failed** ("authentication failed" or "cannot start the dialog"). A request still waiting in the queue that polkit cancels is answered Cancelled at once. When polkitd goes away, every waiting request is answered Cancelled ("polkitd went away") and an open dialog is closed (SIGTERM) and answered Cancelled; the agent registers again when polkitd returns. The real verdict that authentication worked is told to polkitd by Polkit's own helper, not by this program.

# ENVIRONMENT
**XDG_SESSION_ID**
: Fallback session id when logind does not know the process.

**LANG**
: Sent to polkitd as the locale (default **en_US.UTF-8** when unset).

**DKDE_LOG**, **DKDE_LOG_FILE**
: Log level (debug, info, warn, error; default warn) and file. With **DKDE_LOG_FILE=auto** (as **dkde-session** sets) messages go to *~/.local/state/dkde/dkde-polkit.log*. At info level the agent logs "registering for login session *ID*", "registered as an authentication agent", "authentication requested for *ACTION*" and "authentication *ok|cancelled|failed*".

**PATH**
: Used to find **dkde-polkit-ui** when it is not next to the agent.

# FILES
*~/.local/state/dkde/dkde-polkit.log*
: Per-program log when **DKDE_LOG_FILE=auto**.

# EXIT STATUS
Status	Meaning
0	Not normally reached: the agent runs until it is killed.
1	No system bus ("no system bus: *reason*"), the interface or object could not be set up, or no login session was found ("no login session found: polkit would send this agent nothing. Is logind or elogind running, and was this started from the session? (--process-subject registers for testing)").
2	An unrecognised option or operand.

If polkit refuses the registration ("polkit refused the registration: *reason*") the error is logged. If polkitd is running the agent tries again every 3 seconds, at most 5 more times, and after that keeps running without being registered.

# EXAMPLES
**As the session starts it.** The built-in autostart of **dkde-session**(1) runs the agent only when **pkexec** is installed, and starts it again when it ends (the shipped autostart file has the whole loop):

    command -v pkexec >/dev/null 2>&1 && dkde-polkit &

The line above is the short form of that. It belongs in a personal *~/.config/dkde/autostart* script, because that file replaces the built-in one. Another desktop's session can start the agent the same way, or through an XDG autostart entry, for instance *~/.config/autostart/dkde-polkit.desktop*:

    [Desktop Entry]
    Type=Application
    Name=DKDE Polkit agent
    Exec=dkde-polkit

Run only one authentication agent per login session: polkit accepts one, and a second registration is refused (logged as "polkit refused the registration"). Stop another agent before starting this one.

**See that it works.** From a terminal in the desktop session, with the agent running:

    pkexec id

A dialog "Authentication required" opens; after the right password the command prints **uid=0(root)** and so on. Cancel, or a wrong password too many times, gives **Error executing command as another user: Not authorized** (**pkexec** exit status 127 or 126). This does ask polkit and runs **id** as root, so use it only on your own machine.

**Watch what the agent logs.** Start it with a log level and file of your own, in a session where no other agent is running (the agent runs until killed):

    DKDE_LOG=info DKDE_LOG_FILE=/tmp/polkit-agent.log dkde-polkit &
    pkexec true
    cat /tmp/polkit-agent.log

At info level the file shows "registering for login session *ID*", "registered as an authentication agent", "authentication requested for *ACTION*" and "authentication ok" or "cancelled" or "failed". Stop it with **kill %1**.

**Testing without a real request.** **--process-subject** registers for one process only, so the agent never sees a request from a real program:

    DKDE_LOG=info dkde-polkit --process-subject &
    pkcheck --action-id org.freedesktop.policykit.exec --process $! --allow-user-interaction

The warning "registering for this process only (pid N)" is logged. Whether **pkcheck** is routed to this agent in this form was not verified for this page; **pkcheck**'s result is its exit status (0 allowed, 1 not authorized, 2 challenge needed, 3 dismissed). A dialog opens on your display when it works. Stop the agent with **kill %1**.

**Usage errors.**

    dkde-polkit --version        # prints the version, exit 0
    dkde-polkit --bogus          # message on standard error, exit 2

# DIAGNOSTICS
"no login session found ..."
: The program was not started from a logind/elogind session (a plain **sudo** shell, a cron job) and **XDG_SESSION_ID** is empty. Start it from the desktop session.

"refused a call from *NAME*: not polkit's service"
: Something other than polkitd called the agent. Harmless; it was refused.

"cannot start the dialog (dkde-polkit-ui): *reason*"
: **dkde-polkit-ui** is not installed or not executable. The request fails with "cannot start the dialog".

"polkitd is not running; waiting for it"
: Informational.

# SECURITY CONSIDERATIONS
Trust boundary: only polkitd's bus name may call the agent, and the cookie is validated and passed on standard input, not in the argument list that **ps** shows. The agent holds no password. The dialog and the helper do the authenticating; see **dkde-polkit-ui**(1).

# SIGNALS
No handlers are installed; SIGTERM or SIGINT ends the agent. A dialog that is open is its child process and is not specially handled (not verified for every case).

# CONCURRENCY AND ATOMICITY
One dialog at a time; later requests wait in order. A cancelled request answers polkitd Cancelled and the next starts.

# COMPATIBILITY
Linux with polkit (checked against polkit 127's behaviour), D-Bus, and logind or elogind (or **XDG_SESSION_ID**). Under systemd or elogind the session is found automatically.

# SEE ALSO
dkde-polkit-ui(1), dkde-session(1), dkde-settings(1), pkexec(1), polkit(8), pkcheck(1)

# VERSION
Describes dkde-polkit from DKDE 0.3.9-rc31 plus unreleased work. Licence GPL-2.0-or-later. Project: https://github.com/BearzRobotics/dkde
