% DKDE-RUN(1)
% dkde
% 2026

# NAME

dkde-run - run one graphical program on a console, without a desktop

# SYNOPSIS

**dkde-run** [**--**] *PROGRAM* [*ARGUMENT*...]

**dkde-run** **-p** *PROFILE* [*ARGUMENT*...]

**dkde-run** **--list-profiles**

**dkde-run** [**-h** | **--help**] [**-V** | **--version**]

# DESCRIPTION

**dkde-run** starts **dkde-compositor** on the console it is run from, with only *PROGRAM* in it. Its
windows are full screen; dialogs are ordinary windows. Wayland and X11 programs both work. When
*PROGRAM* exits, the console returns.

Alt+Tab changes window, Alt+F4 closes one, and Ctrl+Alt+F1 to F12 change console.

It needs a login session on the console (logind or seatd), so it does not work from a shell inside
another program that is drawing on that console.

A program that starts another process and exits at once ends the session with it.

# PROFILES

A profile says how to start a program, so a command line that needs a fixed environment, folder or
arguments can be given a name. **dkde-run -p obs** reads *obs.toml*. Words typed after the profile name
are added after the profile's own arguments. **--list-profiles** shows the ones there are, with their
descriptions.

A profile is looked for in these folders, and the first match wins: *~/.config/dkde/run*,
*/etc/dkde/run*, *$DKDE_DATA_DIR/run* (when set), */usr/local/share/dkde/run*, */usr/share/dkde/run*.
The name may use letters, digits, dots, dashes and underscores.

    description = "OBS Studio, ready to record"
    command = "obs"
    args = ["--minimize-to-tray"]
    cwd = "~/Videos"

    [env]
    QT_QPA_PLATFORM = "xcb"

*command* is required. *args* is a list of strings (it may span lines), *cwd* a folder (a leading
**~/** is your home), *description* is for **--list-profiles**. Each **[env]** entry sets a variable
for the program. Strings are "double quoted" (with **\"** and **\\** the only escapes) or
'single quoted' (as written). Comments start with **#**. A mistake in a profile, an unknown key or a
missing *command* ends **dkde-run** with status 2 and says which line.

# EXIT STATUS

That of *PROGRAM*. 2 for a usage error or a bad profile, 127 when *PROGRAM* or the compositor is not found.

# SEE ALSO

**dkde-compositor**(1)
