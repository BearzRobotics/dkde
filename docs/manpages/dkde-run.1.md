% DKDE-RUN(1) Version 0.3.9-rc32 | DKDE Manual
% DKDE contributors
% 2026-12-13

# NAME
dkde-run - run one graphical program full screen on a console without a desktop, or inside a terminal window (kiosk, console app launcher)

# SYNOPSIS
dkde-run [-h | --help] [-V | --version]

dkde-run [**--**] *PROGRAM* [*ARGUMENT*...]

dkde-run **-p** *PROFILE* [*ARGUMENT*...]

dkde-run **--inline** (*PROGRAM* | **-p** *PROFILE*) [*ARGUMENT*...]

dkde-run **--list-profiles**

# DESCRIPTION
**dkde-run** starts **dkde-compositor**(1) on the console it is run from, with only *PROGRAM* in it. Its windows fill the screen (maximized, so a browser keeps its tab strip and address bar; a program that asks for fullscreen, such as a video, gets it); dialogs are ordinary windows. Wayland and X11 programs both work. When *PROGRAM* exits, the console returns, and **dkde-run** exits with the program's own exit status. Use it to run one application (a browser, a video player, a recorder, a game launcher) on a text console, a kiosk or a minimal install, with no panel, no desktop and no login session of the full DKDE desktop.

Alt+Tab changes window, Alt+F4 closes one, and Ctrl+Alt+F1 to F12 change console. No other shortcuts exist.

Without **--inline** it needs a login session on the console that has a seat (logind, elogind or seatd), so it does not work from a shell inside another program that is drawing on that console. Started inside a running desktop (**WAYLAND_DISPLAY** or **DISPLAY** set), the compositor opens as a window and no seat is needed. A program that starts another process and exits at once ends the session with it (**dkde-run** waits for *PROGRAM* itself, not for what it spawned).

What the script does, in order:

1. Reads the options (see OPTIONS) and resolves a profile.
2. Checks that *PROGRAM* is on **PATH** ("dkde-run: *PROGRAM*: not found", exit 127) and that **dkde-compositor** is installed (exit 127).
3. Checks the seat (see SEATS), then warns about devices the user cannot open (see DEVICES AND GROUPS).
4. Makes a runtime folder if **XDG_RUNTIME_DIR** is unset and creates a private status file in it.
5. Exports **XDG_SESSION_TYPE=wayland**, **XDG_CURRENT_DESKTOP=dkde**, **QT_QPA_PLATFORMTHEME** (default **qt6ct**) and **QT_QPA_PLATFORM** (default **wayland;xcb**).
6. Starts the sound server when nothing provides one (see SOUND).
7. Runs *PROGRAM* as the only command of **dkde-compositor --app**, under **dbus-run-session** (a private session bus, so a program already open on the user's desktop is not handed the request and ended at once) when that is installed. Before *PROGRAM*, **dbus-update-activation-environment** tells bus-activated services (the portals GTK programs wait for) where the display is.
8. When *PROGRAM* ends the compositor is stopped, the status file is read, temporary files are removed, and **dkde-run** exits with the program's status.

```text
dkde-run firefox
 `- dksh dkde-run
     `- dbus-run-session
         |- dbus-daemon --session
         `- dkde-compositor --app "...; 'firefox'; echo $? > STATUS; kill PID"
             `- firefox        its status is stored in STATUS and becomes ours
(pipewire, wireplumber, pipewire-pulse are started beside it when needed)
```

# CONVENTIONS
Bold represents literal commands, options, and keywords.
Italic or uppercase placeholders represent values supplied by the user.
[item] means optional; item... means repeatable; a | b means alternatives.
Options are read only from the first argument (or the first after **--inline**); everything after *PROGRAM* belongs to the program. **--** ends option processing.

# OPTIONS
**-p** *PROFILE*, **--profile** *PROFILE*, **--profile=***PROFILE*
: Start the program the profile describes (see PROFILES). Words after the profile's name are added after the profile's own arguments. Without a name: "dkde-run: -p needs a profile name" (or "--profile needs ...") and exit 2.

**--inline**
: Draw the program as a picture inside this terminal instead of taking over the display (see INLINE). It must be the first argument; the next argument is then *PROGRAM*, **-p**, **-h**, **-V**, **--list-profiles** or **--**.

**--list-profiles**
: Print the profiles found, one per line: the name (padded to 21 columns, at least one space) and its description when it has one. A name found in an earlier folder hides the same name in later folders. Exit 0.

**--**
: End of options: *PROGRAM* may begin with a dash.

**-h**, **--help**
: Print help to standard output and exit 0.

**-V**, **--version**
: Print "dkde-run VERSION" to standard output and exit 0.

Any other first argument beginning with a dash: "dkde-run: unknown option '*ARG*'" and "Try 'dkde-run --help'." on standard error, exit 2. No arguments at all: the help text is written to standard error and the exit status is 2.

# OPERANDS
*PROGRAM*
: The command to run, looked up in **PATH** (or given as a path). It is not interpreted by a shell by you, but every word is quoted for the shell that the compositor uses, so spaces and quotes in arguments reach the program unchanged.

*ARGUMENT*...
: Passed to *PROGRAM*. Anything that begins with a dash after *PROGRAM* is its argument, never an option of **dkde-run**.

# SEATS
Without **--inline**, when neither **WAYLAND_DISPLAY** nor **DISPLAY** is set, **LIBSEAT_BACKEND** is empty or **seatd**, and the login has no logind seat (**loginctl show-session $XDG_SESSION_ID -p Seat** is empty or unavailable), the script needs seatd's socket (*$SEATD_SOCK*, default */run/seatd.sock*):

: "dkde-run: this login has no seat, so there is no display to draw on." and "run it with --inline to draw inside this terminal, or log in on a text console (Ctrl+Alt+F1) and run it there." (logind or elogind is running and this login is not on a virtual terminal). Exit 1.

: "dkde-run: *SOCKET* does not exist, so seatd is not running." and "start and enable seatd (dinit: dinitctl start seatd; systemd: systemctl enable --now seatd; SysV: the seatd script), then run this again." Exit 1.

: "dkde-run: *SOCKET* exists but *USER* cannot use it." and "add the user to the socket's group (usually video): sudo usermod -aG video *USER*, then sign in again." Exit 1.

# DEVICES AND GROUPS
A program run here can use a webcam, sound and the GPU only if the user may open their device files. A desktop session on systemd gives that through logind; a console session without logind (dinit, SysV, or a service that is not a logind session) does not, so the user must be in the groups that own the devices:

**video**
:   Webcams (*/dev/video\**). Also the group of the seatd socket on FenrirOS (**seatd -g video**), which **dkde-run** needs on a console without a desktop.

**audio**
:   Sound cards (*/dev/snd*).

**render**
:   The GPU's render nodes (*/dev/dri/renderD\**).

**input**
:   Only for programs that read game controllers or keyboards directly.

Add them with **sudo usermod -aG video,audio,render** *USER* and sign in again. When a device file exists but cannot be opened, **dkde-run** says so on standard error before starting the program, and names the group that owns it: "dkde-run: *USER* cannot open */dev/video0* (the webcam); its group is video: sudo usermod -aG video *USER*, then sign in again." (also for */dev/snd/controlC\** as "sound" and */dev/dri/renderD\** as "the GPU"). The program starts anyway. FenrirOS's installer already puts the first user in all of these. On Ubuntu the sound server also keeps the old groups until the desktop login ends, so log out of the desktop (or reboot) after adding them; see *docs/dkde-run-ubuntu.md*.

# SOUND
When sound cards exist but none can be opened by the user, **dkde-run** does not start a sound server (WirePlumber would probe them again and again, using about a fifth of a core, and find nothing) and says "dkde-run: no sound for this program (no sound card can be opened, see above)." Otherwise, if **pipewire** is installed and no socket *$XDG_RUNTIME_DIR/pipewire-0* exists, it starts **pipewire**, waits up to 10 seconds for the socket, then **wireplumber** and **pipewire-pulse** when installed. These are stopped when the program ends. A sound server that already runs (systemd user services, a dinit user service) is left alone.

# INLINE
**--inline** draws the program as a picture inside the terminal it was started from, instead of taking over the display, so it works from any console window, including one on a screen that another program owns. **dkde-compositor** runs with no display of its own (**WLR_BACKENDS=headless**, no input devices), **dkde-stream**(1) copies each new frame into shared memory and tells the terminal to show it, and the terminal's keys and mouse are sent back to the program. The terminal must report its size in pixels and draw kitty graphics from shared memory (dkconsole 0.7.0-rc5 or later, kitty); otherwise **dkde-run** says so and stops. No seat (seatd or logind) is needed. The keyboard layout is US for now.

Before starting, **dkde-run** runs **dkde-stream --measure** to learn the picture area (exported as **DKDE_OUTPUT_SIZE**, *WIDTH*x*HEIGHT*), exports **DKDE_TTY** (the terminal's device), and prints "dkde-run: drawing in this terminal at *SIZE*; Ctrl+Q leaves; log: *PATH*" to standard error. Errors: "dkde-run: dkde-stream is not installed" (exit 127); "dkde-run: this terminal does not report its picture area" (exit 1).

**Ctrl+Q** leaves whatever the program is doing (the program never sees that key). **Shift+F8** opens a sound panel drawn over the picture, the way dkconsole draws its key help: the outputs and inputs the sound server (**wpctl**) knows, with their volume. **Up** and **Down** choose a device, **Left** and **Right** change its volume, **M** mutes it, **Return** makes it the default, **Tab** switches between outputs and inputs, and **Esc** or Shift+F8 closes it. **L**, with an input chosen, shows a live level bar for that input, to see that a microphone is picked up; it records from the input only while the bar is on (**LISTENING** is shown), keeps nothing, and stops when the panel closes or the choice changes. The panel also lists the cameras (*/dev/video\**) by name, and ends with a reminder that Ctrl+Q leaves the program; a camera is chosen inside the program, not in the panel. The program gets no keys while the panel is open. On a console without **--inline** the same key opens Settings on the Sound page. dkconsole keeps Shift+F1 to Shift+F5 (and Shift+F2 blanks its screen), so another key would collide. On a console (with **--app** in the compositor) a **[keys]** table in *~/.config/dkde/compositor.toml* (see **dkde-compositor**(1)) can move or remove the console key, for example **"S-F8" = "none"**. What the program and the compositor print goes to *~/.local/state/dkde-run-inline.log* (replaced at each start; **XDG_STATE_HOME** is honoured; */dev/null* if the folder cannot be made); what **dkde-stream** says goes to the same name with **.err** added and is shown on standard error when the terminal is whole again.

The picture is sent as a whole for every change, at most 30 times a second (**dkde-stream --fps**; set **DKDE_STREAM_FPS** to change it), and the terminal copies and draws it in software, so a large terminal is slow; the picture is the size of the terminal's text area and does not follow a resize. If **dkde-stream** stops (it could not draw here, or was told to leave) the session ends too. See **dkde-stream**(1) for the key protocol and the picture format.

# PROFILES
A profile says how to start a program, so a command line that needs a fixed environment, folder or arguments can be given a name. **dkde-run -p obs** reads *obs.toml*. Words typed after the profile name are added after the profile's own arguments (command, then the profile's *args*, then the typed words). **--list-profiles** shows the ones there are, with their descriptions.

A profile is looked for in these folders, and the first match wins:

```text
1. ~/.config/dkde/run  ($XDG_CONFIG_HOME/dkde/run)   the user's own
2. /etc/dkde/run                                  the administrator's
3. $DKDE_DATA_DIR/run          (only when DKDE_DATA_DIR is set)
4. /usr/local/share/dkde/run
5. /usr/share/dkde/run                            shipped
```

The name may use letters, digits, dots, dashes and underscores, and may not begin with a dot (anything else is "no profile called ..."). A profile file is a small subset of TOML, parsed by the script itself:

```text
description = "OBS Studio, ready to record"
command = "obs"
args = ["--minimize-to-tray"]
cwd = "~/Videos"

[env]
QT_QPA_PLATFORM = "xcb"
```

Key	Type	Meaning
command	string, required	The program to run (looked up in PATH).
args	array of strings	Arguments; the array may span several lines.
cwd	string	Folder to start in. A leading **~/** (or **~**) is the home folder. If it cannot be entered: "dkde-run: cannot enter *DIR*" and exit 1.
description	string	Shown by **--list-profiles**.
[env]	table of strings	Each *NAME* = "*value*" is exported for the program (and the compositor). *NAME* must be letters, digits and underscore, not starting with a digit.

Strings are "double quoted" (with **\"** and **\\** the only escapes) or 'single quoted' (as written). Comments start with **#**. Only an **[env]** table is known, values are strings only, and unknown keys are errors. A mistake in a profile ends **dkde-run** with status 2 and "dkde-run: *FILE*: line *N*: *problem*" where the problem is one of: "a string is not closed, or has an escape other than \" and \\", "unexpected text after the string", "unexpected text after the array", "arrays hold strings only", "an array is not closed", "expected , or ] in the array", "a value must be a "string" or an array of strings", "only an [env] table is known", "expected key = value", "not a variable name: *NAME*", "*KEY* must be a string", "args must be an array of strings", "unknown key: *KEY*". A profile with no *command*: "dkde-run: *FILE*: no command = "..." line". A missing profile: "dkde-run: no profile called '*NAME*'; looked for *NAME*.toml in:" followed by the folders above, exit 2.

# ENVIRONMENT
**XDG_RUNTIME_DIR**
: Where the display's socket and the status file go. If unset, */run/user/UID* is used when it exists, is owned by the user and is writable; otherwise a private folder *$TMPDIR/dkde-run-UID.XXXXXX* is made and removed at the end (retrying for up to 10 seconds, because portal and gvfs mounts inside it go away a moment after the bus ends).

**TMPDIR**, **HOME**, **XDG_CONFIG_HOME**, **XDG_STATE_HOME**
: Folder for the temporary runtime folder (default */tmp*); the home folder for profiles and the inline log; and the XDG bases, honoured as usual.

**DKDE_DATA_DIR**
: Adds *$DKDE_DATA_DIR/run* to the profile search path. Also moves where every DKDE program reads its shipped data; see **dkde.toml**(5).

**WAYLAND_DISPLAY**, **DISPLAY**
: When set, **dkde-run** assumes it runs inside a desktop and skips the seat check.

**LIBSEAT_BACKEND**, **SEATD_SOCK**, **XDG_SESSION_ID**
: See SEATS.

**QT_QPA_PLATFORMTHEME**, **QT_QPA_PLATFORM**
: Defaults **qt6ct** and **wayland;xcb**.

**DKDE_STREAM_FPS**, **DKDE_STREAM_STATS**, **DKDE_STREAM_KEYLOG**
: Inline mode only; passed through to **dkde-stream**(1).

Variables **dkde-run** sets for its children: **DKDE_RUN_STATUS** (the status file), **XDG_SESSION_TYPE**, **XDG_CURRENT_DESKTOP**; with **--inline** also **DKDE_TTY**, **DKDE_OUTPUT_SIZE**, **WLR_BACKENDS=headless**, **WLR_LIBINPUT_NO_DEVICES=1**, **DKDE_RUN_LOG**, **DKDE_RUN_ERRLOG** and, when a log file is used and **DKDE_LOG_FILE** is not already set, **DKDE_LOG_FILE** (the same log). The compositor sets **WAYLAND_DISPLAY**, **DKDE_SESSION_COMPOSITOR** and **DKDE_SESSION_PID** for the program.

# FILES
*~/.config/dkde/run/*, */etc/dkde/run/*, */usr/local/share/dkde/run/*, */usr/share/dkde/run/*
: Profile folders (see PROFILES).

*$XDG_RUNTIME_DIR/dkde-run-status.XXXXXX*
: Holds the program's exit status; removed on exit.

*~/.local/state/dkde-run-inline.log*, *~/.local/state/dkde-run-inline.log.err*
: The inline log (see INLINE).

# EXIT STATUS
Status	Meaning
0..255	The exit status of *PROGRAM* (read from the status file written when it ends).
1	No seat available or no permission for it; the profile's folder cannot be entered; no private runtime folder; **--inline** on a terminal that cannot report its picture area. Also used when the compositor fails and the program never reported a status.
2	Invalid usage, no arguments, an unknown option, a missing profile name, no such profile, or a bad profile.
127	*PROGRAM* not found, **dkde-compositor** not installed, or (with **--inline**) **dkde-stream** not installed.
130	**dkde-run** was interrupted (SIGINT).
143	**dkde-run** was terminated (SIGTERM or SIGHUP).

# EXAMPLES
Run a browser full screen on the console:

```text
dkde-run firefox
```

Run an editor inside the current terminal window (kitty or dkconsole), keys and mouse included:

```text
dkde-run --inline dkde-edit notes.txt
```

A program whose name starts with a dash, or whose arguments look like options of **dkde-run**:

```text
dkde-run -- ./-odd-name --help
```

Make a profile and use it, with an extra argument that follows the profile's own:

```text
mkdir -p ~/.config/dkde/run
cat > ~/.config/dkde/run/mpv-tv.toml <<'EOT'
description = "mpv on the living-room TV"
command = "mpv"
args = ["--fs", "--no-osc"]
[env]
LANG = "en_US.UTF-8"
EOT
dkde-run --list-profiles
dkde-run -p mpv-tv ~/Videos/film.mkv
```

Use the exit status:

```text
dkde-run -p obs; echo "obs exited with $?"
```

# SECURITY CONSIDERATIONS
Profiles run programs with the user's rights; a profile in */etc/dkde/run* or a shipped folder is trusted like any other system file, and a user's profile can only run what that user could run anyway. The profile parser never evaluates profile text as shell: values are taken verbatim and every word is quoted for the compositor's shell. The runtime folder must belong to the user; a temporary one is created private by **mktemp**. With **--inline**, everything typed in the terminal reaches the program.

# CONCURRENCY AND ATOMICITY
Each run has its own runtime folder or status file and its own private session bus. Two runs on different consoles at once need different seats or the headless mode (**--inline**). The inline log is replaced at each start, so two inline runs share (and overwrite) one log.

# SIGNALS
Signal	Behaviour
SIGINT	The script exits with 130 after removing its status file, stopping sound servers it started and removing a temporary runtime folder.
SIGTERM, SIGHUP	The same, with 143.

# COMPATIBILITY
Written in **dksh**(1) (*/usr/bin/dksh*). Needs **dkde-compositor**, which in its **--app** mode also supports X11 programs. **--inline** needs **dkde-stream**. Optional: **seatd** or logind, **dbus-run-session**, **dbus-update-activation-environment**, **pipewire**.

# LIMITATIONS
One program per run. Inline mode: US keyboard layout only, no resize, software drawing. A launcher that forks and exits ends the run at once. Profiles have no variable expansion, no conditionals, and arrays hold strings only.

# TROUBLESHOOTING
"cannot use */run/seatd.sock*" or "seatd is not running"
: See SEATS.

Black screen or the program does not start
: On a console, switch to another VT and look at the program's own output with **dkde-run PROGRAM 2>run.log**; with **--inline** read *~/.local/state/dkde-run-inline.log*.

No webcam, no sound, or a slow GPU in the program
: See DEVICES AND GROUPS: the user is probably not in **video**, **audio** or **render**.

Program exits at once and so does **dkde-run**
: The command is a launcher that starts the real program and exits. Run the real program (or its **--no-fork** / **--foreground** option) instead.

# SEE ALSO
dkde-stream(1), dkde-compositor(1), dkde-session(1), dkde-seatd(8), dkde.toml(5), seatd(1)

*docs/dkde-run-ubuntu.md* and *docs/dkde-run-resources.md* in the source tree describe group setup on Ubuntu and the resources a run uses.

# VERSION
Describes dkde-run from DKDE 0.3.9-rc32 plus unreleased work. Licence GPL-2.0-or-later. Project: https://github.com/BearzRobotics/dkde (releases and issues under it).
