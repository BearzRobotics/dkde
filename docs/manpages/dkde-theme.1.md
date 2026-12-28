% DKDE-THEME(1) Version 0.3.9-rc32 | DKDE Manual
% DKDE contributors
% 2026-12-13

# NAME
dkde-theme - make, check, pack, install, list and try DKDE themes

# SYNOPSIS
dkde-theme [-h | --help] [-V | --version]

dkde-theme new NAME [DIR]

dkde-theme palette [FILE]

dkde-theme check THEME-DIR

dkde-theme pack THEME-DIR [FILE]

dkde-theme install [--system] [--force] ARCHIVE-OR-DIR

dkde-theme list

dkde-theme try THEME-DIR [COMMAND [ARGUMENT...]]

# DESCRIPTION
A DKDE theme is a folder that holds a **theme.toml**(5) and, if it needs them, a style.css, wallpapers and other pictures. It sets the colours, fonts and icon theme of the programs, the desktop wallpaper, the terminal colours and the look of the login screen, all at once. dkde-theme makes the empty folder to start from, checks a theme for mistakes, lists the installed ones and runs a program with a theme chosen without installing it. A person chooses a theme in Settings, under Appearance.

# COMMANDS
new NAME [DIR]
: Makes the folder DIR/NAME (DIR is the current folder when left out) holding a commented **theme.toml** with every key, a style.css with the colour variables listed, folders for wallpapers, icons and fonts with a README in each, a README.md and a Makefile whose **install** target puts the theme where DKDE looks for it (**make install PREFIX=/usr DESTDIR=pkg**). It refuses to write into a folder that exists. NAME is letters, digits, dot, dash and underscore, and does not start with a dot: it is the name the theme is chosen by.

palette [FILE]
: Writes a colour worksheet, one picture to work out a palette on with an artist before any theme file is written. It lists every colour a theme can set (the interface for light and for dark, the desktop, the login screen, the terminal) with its normal value, a box to fill and a box for the hex value, and then the parts of a theme that are not colours. FILE is **dkde-palette.svg** by default. A name ending in **.svg** gives an SVG, to edit in a drawing program such as Inkscape; one ending in **.png** gives a picture for a paint program and needs ImageMagick. An existing file is not overwritten. The values are not read back: copy them into theme.toml.

check THEME-DIR
: Reads THEME-DIR/theme.toml and reports each unknown group or key, each colour that is not a colour, each file it names that is missing a folder name that is not a theme name, and a style.css that begins with an **@import**. Exit status 0 means no problems.

pack THEME-DIR [FILE]
: Checks the theme (as **check**) and puts it in one archive to share: **NAME.tar.gz** in the current folder by default, or FILE, whose name ends in .tar.gz, .tgz or .zip (a .zip needs **zip**). The archive holds one folder, NAME. An existing file is not overwritten.

install [--system] [--force] ARCHIVE-OR-DIR
: Installs a theme from an archive made by **pack** (.tar.gz, .tgz or .zip; a .zip needs **unzip**) or from a theme folder. For the user it goes in **~/.local/share/dkde/themes/NAME**; with **--system** for everyone, in **/usr/local/share/dkde/themes/NAME**, which needs permission there. The theme is checked first. An archive with a name that starts at the root or climbs out with "..", with a link or device file in it, or over 256 MB is refused, and nothing is installed. A theme of the same name is kept unless **--force**. After it is installed the running programs read the theme's stylesheet again (**dkde-reload styles**). Choose the theme afterwards in Settings, under Appearance, whose **Add folder…** and **Add file…** buttons also install one.

list
: Prints one line for each installed theme: its name (the folder), its display name, its folder and its description, separated by tabs. A theme found in an earlier folder hides one of the same name in a later folder.

try THEME-DIR [COMMAND [ARGUMENT...]]
: Runs COMMAND with THEME-DIR chosen as the theme, by setting **DKDE_THEME_PATH** and **DKDE_THEME** for it. COMMAND is **dkde-settings** when left out. Nothing is written to any settings file, and programs started from COMMAND inherit the choice.

# OPTIONS
-h, --help
: Print help to standard output and exit with status 0.

-V, --version
: Print the program name and version to standard output and exit with status 0.

# EXIT STATUS
0
: Done, or the theme has no problems.

1
: **check** found problems, **new** found the folder already there or could not write it, **palette** found the file already there or could not write it, **pack** found no theme.toml, problems in the theme, or an existing archive, **install** refused or could not install the theme (a missing source, an unsafe or oversized archive, problems in the theme, a theme of that name already there without **--force**, an unwritable folder), or **try** found no theme.toml.

2
: An unknown option or command, a missing argument, a name that is not a theme name, a **palette** file name not ending in .svg or .png, a **pack** archive name not ending in .tar.gz, .tgz or .zip, or an **install** source that is neither a theme folder nor such an archive.

# ENVIRONMENT
DKDE_THEME_PATH
: Colon-separated folders that hold themes, searched first. Set by **try**.

DKDE_THEME
: The name of the theme to use, over the one in dkde.toml. Set by **try**; empty means none.

XDG_DATA_HOME, XDG_DATA_DIRS, DKDE_DATA_DIR
: The other places **list** looks in; see FILES.

# FILES
~/.local/share/dkde/themes/NAME/
: A theme installed for one user.

PREFIX/share/dkde/themes/NAME/
: A theme installed for everyone (also in each folder of **XDG_DATA_DIRS**, and in **DKDE_DATA_DIR**/themes).

# EXAMPLES
Start a theme, look at it, check it and package it:

```
dkde-theme new fenrir ~/themes
cd ~/themes/fenrir
$EDITOR theme.toml
dkde-theme check .
dkde-theme try .
make install PREFIX=/usr DESTDIR=/tmp/pkg
```

# SEE ALSO
**theme.toml**(5), **dkde.toml**(5), **dkde-settings**(1)
