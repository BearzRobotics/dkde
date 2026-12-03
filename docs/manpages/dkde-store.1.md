# NAME
dkde-store - Software: find, install and remove apps

# SYNOPSIS
dkde-store [-h | --help] [-V | --version]

dkde-store

# DESCRIPTION
dkde-store, called Software in the menu, lists apps by category, searches them and shows their details. System packages (apk) are the default source and Flathub (Flatpak) the second; an app offered by both says so. It takes no operands. See docs/appstore.md for the design.

Each source is a provider; one whose tool is not installed is not used. apk is the only one so far. Install and Remove ask for the administrator password. Libraries and tools are hidden unless "Show everything" is ticked; a repository that publishes a catalog (dkde-catalog.json beside its Packages.adb) lists exactly its apps.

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
~/.config/dkde/store.toml
: Repositories to use instead of the system's, per source: `[apk]` `repositories = ["http://host:8080/x86_64/Packages.adb"]`.

$XDG_DATA_DIRS/dkde/style.css
: The stylesheet shared by every DKDE program. Anything in it can be overridden in ~/.config/dkde/style.css.

~/.config/dkde/dkde.toml
: Shared appearance (dark mode, accent colour, font).

# ENVIRONMENT
DKDE_STORE_SAMPLE
: When set, show a made-up list instead of reading any package manager (to look at the window).

# SEE ALSO
dkde-settings(1), dkde-tasks(1)
