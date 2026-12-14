# NAME
dkde-greeter-start - run the login screen inside its kiosk compositor, then end the compositor

# SYNOPSIS
dkde-greeter-start [-h | --help] [-V | --version]

dkde-greeter-start

# DESCRIPTION
**dkde-greeter-start** is the one command that **dkde-compositor --kiosk** (or **labwc -s**) starts for the login screen. It runs **dkde-greeter**(1) and waits for it. When the greeter exits, whether a sign-in succeeded or the screen crashed, it asks the compositor to exit so that **dkde-greeter-session**(8) returns and greetd can start the user's session or show the screen again.

It exists as a separate program because a compositor started with a command ends only when told to. It takes no operands and is not meant to be run by hand: outside such a compositor there is nothing for the last step to end.

# CONVENTIONS
Bold represents literal commands, options, and keywords.

# OPTIONS
**-h**, **--help**
: Print help to standard output and exit 0 (first argument only).

**-V**, **--version**
: Print "dkde-greeter-start VERSION" and exit 0.

Any other first argument beginning with a dash: "dkde-greeter-start: unknown option '*ARG*'" and "Try 'dkde-greeter-start --help'." on standard error, exit 2.

# ENVIRONMENT
**DKDE_SESSION_COMPOSITOR**, **DKDE_SESSION_PID**
: Set by **dkde-compositor** for the command it starts. When **DKDE_SESSION_COMPOSITOR** is **dkde-compositor**, the script ends the compositor with **kill "$DKDE_SESSION_PID"** (SIGTERM). In any other case it runs **labwc --exit**.

Everything else the greeter reads is described in **dkde-greeter**(1).

# EXIT STATUS
The status of the last command run: **kill** or **labwc --exit** (so normally 0). The greeter's own status is not passed on; it is only logged by **dkde-greeter** itself. 2 for an unrecognised option.

# SEE ALSO
dkde-greeter(1), dkde-greeter-session(8), dkde-compositor(1)

# VERSION
Describes dkde-greeter-start from DKDE 0.3.9-rc13 plus unreleased work. Licence GPL-2.0-or-later. Project: https://github.com/BearzRobotics/dkde
