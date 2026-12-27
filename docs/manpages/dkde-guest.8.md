% DKDE-GUEST(8) Version 0.3.9-rc13 | DKDE Manual
% DKDE contributors
% 2026-12-14

# NAME
dkde-guest - the login screen's guest session

# SYNOPSIS
dkde-guest [-h | --help] [-V | --version]

dkde-guest setup | status

# DESCRIPTION
The guest session lets someone use the computer from the login screen without an account of their own. The guest signs in with no password, on an account that is in no group but its own (no sudo), and works in a home folder that lives in memory and is gone at logout. Nothing a guest does is kept.

It is off until */etc/dkde/greeter.toml* says **[guest] enabled = true** (see **greeter.toml**(5)). Then **dkde-greeter**(1) lists a "Guest session" row after the real accounts.

**setup** makes the account (as root): **useradd** with no home folder of its own and no password, plus the groups the file lists. It changes no settings file; it prints the lines to add.

**status** says whether the guest session is on and the account is as it should be.

The login service runs **auth** and **session** itself, through **pam_exec**(8) lines that the package puts at the top of */etc/pam.d/greetd*. They are not meant to be typed. **auth** accepts the guest without a password only when all of these hold: the service is **greetd**, the account is the one named in the file, the file turns the guest session on, the account's user id is 1000 or more, its home is */home/NAME*, its comment field is **Guest** and (as root) its password is locked (as **setup** makes it, so a person's own account named by mistake is never signed in without a password), and it belongs to no group but its own and the ones the file lists. Anything else falls through to the normal password check. **session** mounts a fresh memory-backed (tmpfs) home folder, with a copy of */etc/skel*, as the session opens and lets go of it as the session closes. A folder left behind by a login that ended badly is replaced at the next one. Every process of the guest account is ended (SIGKILL) before the folder is made and again when the session closes, so nothing a guest left running can watch or tamper with the next guest. The skeleton is copied without following links that are already in the folder. The **session** line in */etc/pam.d/greetd* should be **required**, not **optional**: if the memory home cannot be made the login is then refused, instead of the guest landing in a folder on disk that the next guest would share.

The account has no password at all, so nothing but that PAM rule can sign it in. Other services (ssh, su, a text login) use other PAM files and do not accept it.

# CONVENTIONS
Bold represents literal commands, options, and keywords.

# OPTIONS
**-h**, **--help**
: Print help to standard output and exit 0 (first argument only).

**-V**, **--version**
: Print "dkde-guest VERSION" and exit 0.

Any other first argument beginning with a dash: "dkde-guest: unknown option '*ARG*'" and "Try 'dkde-guest --help'." on standard error, exit 2.

# ENVIRONMENT
**PAM_SERVICE**, **PAM_USER**, **PAM_TYPE**
: Set by **pam_exec**(8) for **auth** and **session**.

**DKDE_GUEST_CONFIG**
: A settings file to read instead of */etc/dkde/greeter.toml*. Honoured only when not running as root (for tests).

# EXIT STATUS
**auth**: 0 to let the guest in, 1 to pass the decision on. **session**: 0, or 1 if the memory home cannot be made. **status**: 0 when on and ready, 1 otherwise. **setup**: 0 or 1. 2 for an unknown option or command.

# FILES
*/etc/dkde/greeter.toml*
: The **[guest]** table: enabled, name, home-size and groups.

*/etc/pam.d/greetd*
: The two **pam_exec** lines.

*/home/guest*
: The mount point of the guest's memory home (name from the file).

# EXAMPLES
Turn it on, once, as root:

    dkde-guest setup
    # then add to /etc/dkde/greeter.toml:
    #   [guest]
    #   enabled = true
    dkde-guest status

# SEE ALSO
dkde-greeter(1), greeter.toml(5), dkde-greeter-session(8), pam_exec(8)

# VERSION
Describes dkde-guest from DKDE 0.3.9-rc13 plus unreleased work. Licence GPL-2.0-or-later. Project: https://github.com/BearzRobotics/dkde
