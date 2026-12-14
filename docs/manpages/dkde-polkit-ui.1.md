% DKDE-POLKIT-UI(1) Version 0.3.9-rc13 | DKDE Manual
% DKDE contributors
% 2026-12-13

# NAME
dkde-polkit-ui - password dialog of the DKDE Polkit agent (started by dkde-polkit, not run by hand)

# SYNOPSIS
dkde-polkit-ui [-h | --help] [-V | --version]

dkde-polkit-ui **--message** *TEXT* [**--icon** *NAME*] [**--program** *TEXT*] **--uid** *N* [**--uid** *N*...] < *COOKIE-FILE*

# DESCRIPTION
**dkde-polkit-ui** is the dialog of the Polkit agent. **dkde-polkit**(1) starts one for each authentication request and waits for it. It shows "Authentication required" with the request's message and icon, the program that asked, a choice of who to authenticate as (when more than one user may), a password field, and **Cancel** and **Authenticate** buttons. It runs the password through Polkit's own authentication helper, **polkit-agent-helper-1**, which talks to PAM and tells **polkitd** that authentication worked. This program never decides success itself and never stores the password.

It is not run by hand. If you do (for testing), the cookie must be provided on standard input, and a cookie that polkitd does not know simply fails.

# CONVENTIONS
Bold represents literal commands, options, and keywords.
Italic or uppercase placeholders represent values supplied by the user.
[item] means optional; item... means repeatable; a | b means alternatives.

# OPTIONS
**--message** *TEXT*
: The explanation shown to the user. Cut at 512 bytes; control characters are removed.

**--icon** *NAME*
: Icon name for the request. Cut at 128 bytes.

**--program** *TEXT*
: The program or command line that asked. Cut at 400 bytes. Optional; dkde-polkit passes the **command_line** detail, else **program**.

**--uid** *N*
: A numeric user id that may authenticate. Repeat for each. Ids that do not exist in the user database, or whose name is not 1 to 64 printable ASCII characters, are dropped; at least one valid id is required. The user running the dialog is preselected when listed, else the first that is not root, else root. Each option's value must be a separate word (**--uid=N** is not understood).

**-h**, **--help**
: Print help to standard output and exit 0.

**-V**, **--version**
: Print the version to standard output and exit 0.

An option given as the last word with no value is ignored. The form **--opt=value** is refused ("unknown option", exit status 2); give the value as the next argument.

# INPUT
**Standard input**: the Polkit cookie, one line (up to 256 printable ASCII characters, no spaces), read before the dialog opens. Anything else: "no valid cookie on standard input" and exit 1. The cookie is never taken from the command line.

**The helper**: the dialog connects to *polkit-agent-helper-1* through the socket */run/polkit/agent-helper.socket* (writing the user name and the cookie, one per line); when that socket cannot be reached it starts the setuid helper from */usr/lib/polkit-1/*, */usr/libexec/*, */usr/lib/policykit-1/* or */usr/libexec/polkit-1/* with the user name as an argument and the cookie on its standard input. The helper answers with PAM prompts (**PAM_PROMPT_ECHO_OFF**, **PAM_PROMPT_ECHO_ON**), messages (**PAM_ERROR_MSG**, **PAM_TEXT_INFO**) and finally **SUCCESS** or **FAILURE**. A prompt is shown above the field; the password field is shown with hidden characters.

# OUTPUT
The dialog window (GTK). Messages: the helper's error and info text is shown under the field (errors in the error style); after a wrong password "Sorry, that didn't work. Please try again." and a new attempt starts. Nothing is written to standard output.

# EXIT STATUS
Status	Meaning
0	Authenticated: the helper said **SUCCESS**.
1	Authentication failed (the helper never produced a prompt three times in a row, for example no helper is installed), no valid **--uid**, or no valid cookie. A usage line "usage: dkde-polkit-ui --message TEXT [--icon NAME] [--program TEXT] --uid N [--uid N ...] (cookie on stdin)" is logged when no identity is valid.
2	Cancelled: **Cancel** was pressed, or the window closed. (Also an unknown option, from the shared option check.)

The agent maps 0 to success, 2 to "cancelled" and anything else to "authentication failed".

# DIAGNOSTICS
"cannot reach /run/polkit/agent-helper.socket: *reason*"
: The socket-activated helper is not available; the setuid helper is tried next.

"no polkit helper found: not at /run/polkit/agent-helper.socket and no polkit-agent-helper-1 in the usual places"
: Install polkit's agent helper. After three such failures the dialog exits 1.

"the helper closed without a verdict"
: The helper ended without **SUCCESS** or **FAILURE**; treated as a failure.

"no valid cookie on standard input"
: See INPUT.

Log lines go to the usual DKDE log (**DKDE_LOG**, **DKDE_LOG_FILE**; see **dkde-session**(1)).

# FILES
*/run/polkit/agent-helper.socket*
: The socket of polkit's socket-activated authentication helper, tried first.

*/usr/lib/polkit-1/polkit-agent-helper-1*, */usr/libexec/polkit-agent-helper-1*, */usr/lib/policykit-1/polkit-agent-helper-1*, */usr/libexec/polkit-1/polkit-agent-helper-1*
: The setuid helper, tried in this order when the socket cannot be reached (it is polkit's, not DKDE's).

*~/.local/state/dkde/dkde-polkit-ui.log*
: Warnings and errors, only when **DKDE_LOG_FILE=auto** (as **dkde-session**(1) sets it); otherwise they go to standard error. Rotation is as described in **dkde-session**(1).

The program reads and writes no other files; the cookie and the password are never written to disk.

# EXAMPLES
**How it is started.** By **dkde-polkit**(1) only, with the request's details as options and the cookie on standard input. The command it runs is of this shape (the cookie string here is made up and not a real one):

    printf '%s\n' "$COOKIE" | dkde-polkit-ui --message "Authentication is required to run id as the super user" --icon dialog-password --program "/usr/bin/id" --uid 0

**A visual test.** In a running desktop session, this opens the dialog for the made-up cookie, offering root (user id 0) as the account:

    printf '%s\n' 'test-cookie-0' | dkde-polkit-ui --message 'Test of the dialog' --uid 0 --uid "$(id -u)"
    echo $?

The window shows "Authentication required", your user id preselected, and the buttons **Cancel** and **Authenticate**. Press **Cancel**: the exit status is 2. Typing a password asks polkit's helper, which does not know the cookie; the attempt fails (the dialog says "Sorry, that didn't work. Please try again.", and exit status 1 follows after three attempts that never produce a prompt). Nothing is authorized, because the cookie is not one **polkitd** issued. Warning: the password field is real; the helper checks the typed password against PAM, so do not type a password you do not want checked (a wrong one may be counted by faillock or similar).

**Argument errors.**

    dkde-polkit-ui --message x </dev/null      # no valid --uid: usage line is logged, exit 1
    dkde-polkit-ui --version                   # prints the version, exit 0
    dkde-polkit-ui --bogus                     # message on standard error, exit 2

With an empty or missing cookie on standard input the program exits 1 with "no valid cookie on standard input" before any window opens.

# SECURITY CONSIDERATIONS
The cookie arrives on standard input so it never shows in the process list. User names and the cookie are validated before being written to the helper, so a newline cannot inject a second line. The password goes straight from the field to the helper's pipe or socket and is wiped afterwards; it is never logged or stored. Only the identities polkit allowed (passed as **--uid**) are offered. The helper is polkit's own and runs with the privileges it needs; this program has none.

# LIMITATIONS
No fingerprint or other graphical factors beyond what PAM prompts as text.

# SEE ALSO
dkde-polkit(1), dkde-session(1), pkexec(1), polkit(8)

# VERSION
Describes dkde-polkit-ui from DKDE 0.3.9-rc13 plus unreleased work. Licence GPL-2.0-or-later. Project: https://github.com/BearzRobotics/dkde
