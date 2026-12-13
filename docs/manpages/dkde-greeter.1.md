# NAME
dkde-greeter - graphical login screen

# SYNOPSIS
dkde-greeter [-h | --help] [-V | --version]

dkde-greeter

# DESCRIPTION
dkde-greeter is the login screen. greetd runs it as an unprivileged user under **dkde-compositor --kiosk** (or a kiosk labwc, the backup). It asks greetd to authenticate the chosen account and, on success, to start the DKDE session. The program does not check passwords itself; greetd and PAM do. It takes no operands and is not meant to be started by hand.

# CONVENTIONS
Bold represents literal commands, options, and keywords.
Italic or uppercase placeholders represent values supplied by the user.
[item] means optional; item... means repeatable; a | b means alternatives.
-- ends option processing: everything after it is an operand, never an option.
Operands are file names or URIs and are never interpreted as shell text.

# OPTIONS
-h, --help
: Print help to standard output and exit.

-V, --version
: Print the version to standard output and exit.

# THEME
The look comes from **/etc/dkde/greeter.toml**; anything it leaves out is taken from the shipped **greeter.toml**.

**[theme]**
: **background** (a picture file), **logo** (a picture in a bottom corner) and **user-wallpapers** (a folder; its **<user>.png** or **<user>.jpg** replaces the background for that account). Home folders are not read.

**[colors]**
: **background**, **panel**, **panel-text**, **card**, **card-border**, **text**, **accent** and **input**.

**[layout]**
: **position** (**center**, **bottom-left**, **bottom-right** or **top-left**), **width**, **show-hostname** and **show-avatar**.

**[indicators]**
: **items**, the top bar's right side in order (**session**, **power**, **clock**), and **clock-format**. The power menu shows only where logind runs.

# SESSIONS
The session drop-down offers the installed Wayland and X11 sessions. The greeter remembers the last choice of each account: after a login it writes the session to **/var/cache/dkde-greeter/last-session** (the last used by anyone) and to **/var/cache/dkde-greeter/users/USER.session**; choosing an account selects that account's session, else the last one used. The folder **/var/cache/dkde-greeter/users** must exist and be writable by the greeter's user (mode 1777 is fine). Without it the global choice is still kept.

# ENVIRONMENT
**DKDE_GREETER_THEME**
: A theme file to read in place of **/etc/dkde/greeter.toml**, for trying one out. dkde-settings(1), Login screen page, edits this file.

# EXIT STATUS
0 on a normal exit. 2 when an option is not recognised (the message goes to standard error). Other nonzero values mean the program could not start; the reason is written to standard error.

# FILES
/etc/dkde/greeter.toml
: The login screen's theme.

/var/cache/dkde-greeter/
: The remembered sessions (see SESSIONS).

$XDG_DATA_DIRS/dkde/style.css
: The stylesheet shared by every DKDE program. Anything in it can be overridden in ~/.config/dkde/style.css.

~/.config/dkde/dkde.toml
: Shared appearance (dark mode, accent colour, font).

# SEE ALSO
dkde-panel(1), dkde-help(1)
