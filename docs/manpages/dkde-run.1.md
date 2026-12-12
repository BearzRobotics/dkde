% DKDE-RUN(1)
% dkde
% 2026

# NAME

dkde-run - run one graphical program on a console, without a desktop

# SYNOPSIS

**dkde-run** [**--**] *PROGRAM* [*ARGUMENT*...]

**dkde-run** **-p** *PROFILE* [*ARGUMENT*...]

**dkde-run** **--inline** (*PROGRAM* | **-p** *PROFILE*) [*ARGUMENT*...]

**dkde-run** **--list-profiles**

**dkde-run** [**-h** | **--help**] [**-V** | **--version**]

# DESCRIPTION

**dkde-run** starts **dkde-compositor** on the console it is run from, with only *PROGRAM* in it. Its
windows fill the screen (maximized, so a browser keeps its tab strip and address bar; a program that asks for fullscreen, such as a video, gets it); dialogs are ordinary windows. Wayland and X11 programs both work. When
*PROGRAM* exits, the console returns.

Alt+Tab changes window, Alt+F4 closes one, and Ctrl+Alt+F1 to F12 change console.

It needs a login session on the console (logind or seatd), so it does not work from a shell inside
another program that is drawing on that console.

A program that starts another process and exits at once ends the session with it.

# INLINE

**--inline** draws the program as a picture inside the terminal it was started from, instead of taking
over the display, so it works from any console window, including one on a screen that another program
owns. **dkde-compositor** runs with no display of its own, **dkde-stream** copies each new frame into
shared memory and tells the terminal to show it, and the terminal's keys and mouse are sent back to the
program. The terminal must report its size in pixels and draw kitty graphics from shared memory
(dkconsole 0.7.0-rc5 or later, kitty); otherwise **dkde-run** says so and stops. No seat (seatd or logind) is
needed. The keyboard layout is US for now. **Ctrl+Q** leaves whatever the program is doing (the program never sees that key). **Shift+F8** (with **--inline**) opens a sound panel drawn over the picture, the way dkconsole draws its key help: the outputs and inputs the sound server (**wpctl**) knows, with their volume. **Up** and **Down** choose a device, **Left** and **Right** change its volume, **M** mutes it, **Return** makes it the default, **Tab** switches between outputs and inputs, and **Esc** or Shift+F8 closes it. **L**, with an input chosen, shows a live level bar for that input, to see that a microphone is picked up; it records from the input only while the bar is on (**LISTENING** is shown), keeps nothing, and stops when the panel closes or the choice changes. The panel also lists the cameras (*/dev/video*) by name, and ends with a reminder that Ctrl+Q leaves the program; a camera is chosen inside the program, not in the panel. The program gets no keys while the panel is open. On a console without **--inline** the same key opens Settings on the Sound page. dkconsole keeps Shift+F1 to Shift+F5 (and Shift+F2 blanks its screen), so another key would collide. With **--app**, a **[keys]** table in *~/.config/dkde/compositor.toml* (see **dkde-compositor**(1)) can move or remove the console key, for example **"S-F8" = "none"**. What
the program and the compositor print goes to *~/.local/state/dkde-run-inline.log*.

The picture is sent as a whole for every change, at most 30 times a second (**dkde-stream --fps**), and
the terminal copies and draws it in software, so a large terminal is slow; the picture is the size of the
terminal's text area and does not follow a resize.

# DEVICES AND GROUPS

A program run here can use a webcam, sound and the GPU only if the user may open their device files. A
desktop session on systemd gives that through logind; a console session without logind (dinit, SysV, or a
service that is not a logind session) does not, so the user must be in the groups that own the devices:

**video**
:   Webcams (*/dev/video\**). Also the group of the seatd socket on FenrirOS (**seatd -g video**), which
    **dkde-run** needs on a console without a desktop.

**audio**
:   Sound cards (*/dev/snd*).

**render**
:   The GPU's render nodes (*/dev/dri/renderD\**).

**input**
:   Only for programs that read game controllers or keyboards directly.

Add them with **sudo usermod -aG video,audio,render** *USER* and sign in again. When a device file exists
but cannot be opened, **dkde-run** says so before starting the program, and names the group that owns it.
FenrirOS's installer already puts the first user in all of these. On Ubuntu the sound server also keeps the old groups until the desktop login ends, so log out of the desktop (or reboot) after adding them; see *docs/dkde-run-ubuntu.md*.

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
