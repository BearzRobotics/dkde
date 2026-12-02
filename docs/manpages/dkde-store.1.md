# NAME
dkde-store - Software: find, install and remove apps

# SYNOPSIS
dkde-store [-h | --help] [-V | --version]

dkde-store

# DESCRIPTION
dkde-store, called Software in the menu, lists apps by category, searches them and shows their details. System packages (apk) are the default source and Flathub (Flatpak) the second; an app offered by both says so. It takes no operands. See docs/appstore.md for the design.

This version shows a sample list: installing and removing arrive with the apk and Flatpak backends.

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

# EXIT STATUS
0 on a normal exit. 2 when an option is not recognised (the message goes to standard error). Other nonzero values mean the program could not start; the reason is written to standard error.

# FILES
$XDG_DATA_DIRS/dkde/style.css
: The stylesheet shared by every DKDE program. Anything in it can be overridden in ~/.config/dkde/style.css.

~/.config/dkde/dkde.toml
: Shared appearance (dark mode, accent colour, font).

# SEE ALSO
dkde-settings(1), dkde-tasks(1)
