% DKDE.TOML(5) Version 0.3.9-rc32 | DKDE Manual
% DKDE contributors
% 2026-12-13

# NAME
dkde.toml - shared settings for every DKDE program (appearance, default apps, renderer, user picture, login-screen sharing, accounts) and how all DKDE configuration files are found and merged

# SYNOPSIS
*~/.config/dkde/dkde.toml*

*/usr/share/dkde/dkde.toml*

# DESCRIPTION
**dkde.toml** holds the settings that more than one DKDE program reads: the look (dark mode, accent colour, font, icon themes), the default terminal, the GTK renderer, the account picture, what the login screen may show of the account, the primary display, the administrator-padlock timeout, and the optional online calendar feeds. Each program also has its own file (**panel.toml**(5), **term.toml**(5), **compositor.toml**(5) and so on).

This page is also the reference for how every DKDE TOML file is located, merged and validated, because they all use the same code (*src/common/config.zig*, *src/common/paths.zig*). The per-program pages only list their keys.

You normally change these settings in **dkde-settings**(1) (Appearance, Default apps, Accounts, User and so on). Editing the file by hand is supported: programs watch it and apply most changes at once. The format is TOML 1.0.

# CONVENTIONS
Bold represents literal file names, keys and keywords. A key is written *group.key*; a "group" is a top-level TOML table such as **[appearance]**. Colours are any CSS colour GTK understands (**#rrggbb**, **rgb(...)**, **rgba(...)**, named colours). Booleans are **true** or **false**.

# CONFIGURATION
## Search paths and precedence
A program that loads *NAME* (for example **dkde.toml**) builds its settings in two layers. The user's file is laid over the system file one key at a time: a key present in the user file replaces the same key in the system file, a key absent from it keeps the system value, and a group the user file does not mention is untouched. Only the user layer is ever written.

```text
   highest precedence
   +---------------------------------------------------------------+
   | 1. user file   $XDG_CONFIG_HOME/dkde/NAME   (default            |
   |                ~/.config/dkde/NAME)         per-key override    |
   +-------------------------------+-------------------------------+
                                   | merged over
   +-------------------------------v-------------------------------+
   | 2. system file, the FIRST that exists, whole file (no merge     |
   |    between these candidates):                                   |
   |      a. $DKDE_DATA_DIR/NAME      (when DKDE_DATA_DIR is set:    |
   |                                   the only candidate, even if   |
   |                                   the file is missing)          |
   |      b. <program's directory>/../share/dkde/NAME                |
   |      c. each directory of $XDG_DATA_DIRS in order, as           |
   |         DIR/dkde/NAME   (default /usr/local/share:/usr/share)   |
   +-------------------------------+-------------------------------+
                                   | used when the key is missing,
                                   | has the wrong type or is out of range
   +-------------------------------v-------------------------------+
   | built-in default of the program (when a key is in no file)     |
   +---------------------------------------------------------------+
   lowest precedence
```

Details:

- **DKDE_DATA_DIR** is meant for development: **zig build run-*component*** sets it so a dev build reads *data/* from the source tree. When set, no other system location is consulted.
- Candidate b lets an installed tree, a staging directory or *zig-out* work without **XDG_DATA_DIRS**: *PREFIX/bin/dkde-x* finds *PREFIX/share/dkde/*. It applies on Linux only.
- The system copy that ships with DKDE is *data/NAME* in the source tree, installed as */usr/share/dkde/NAME* (or under the chosen prefix). It lists every key with its default. Do not edit it; a package update replaces it.
- **/etc/dkde is not part of this search.** Only two things read */etc/dkde*: the login screen's theme (*/etc/dkde/greeter.toml*, see **greeter.toml**(5)) and **dkde-run**(1) profiles (*/etc/dkde/run/*). Other files cannot be overridden system-wide from */etc*; put such defaults in a file under **XDG_DATA_DIRS** or set them per user.
- On Windows (the standalone calendar) there is no system layer; the files are under *%APPDATA%\dkde* (settings) and *%LOCALAPPDATA%\dkde* (state).
- A missing user file is normal. A user file that cannot be opened (for example no permission) is treated like a broken one.
- Programs also read **style.css** from the same two places (system data directory, then *~/.config/dkde/style.css* on top) to adjust the shared stylesheet.

## Format, validation and unknown keys
- Keys must be inside a group. A key at the top of the file is ignored with the warning "ignoring top-level key 'KEY': settings belong in a [group]". A group name may be any string (for example **["profile:Default"]** in *term.toml*).
- A key of the wrong type, or an integer too large for a 32-bit integer, is ignored with a warning in the program's log ("*FILE*: [*group*] *key*: expected *type*, found *type*; using default") and the program's default is used. A string key accepts an integer or boolean written without quotes (it is read as text); a boolean or integer written inside quotes is not accepted by every key.
- Unknown keys and groups are kept in the file and ignored. Saving edits the file as text, so comments, blank lines and the order of keys survive; a layout the text editor cannot follow causes the file to be rewritten from the parsed document (comments inside arrays and inline tables may be lost).
- A file that does not parse is reported once with file, line and column ("*PATH*:*LINE*:*COL*: *error*"). Until it is fixed the program uses the defaults and **will not save** settings ("using the defaults until the file is fixed; settings will not be saved"); the file is never overwritten. Fix it with an editor, or move it aside.
- File size is limited to 4 MiB (*calendar.toml*: 64 MiB).

## Reload
Programs that show settings (the panel, the Qt/GTK appearance, the window managers, the idle watcher and others) watch the user file with GIO's file monitor and reload it when it changes, so a hand edit takes effect without restarting. A few keys are read only at start-up; they are marked below. Changing the *system* file has no immediate effect on a running program. To ask the programs that can be asked to read their files again, run **dkde-reload**(1).

## Writing, atomicity and permissions
Programs that save (**dkde-settings** and others) read the file again, change only their keys and write it back under an advisory lock (see FILES), landing with an atomic rename, so two programs saving different keys do not lose each other's change. *dkde.toml* and *calendar.toml* are written with mode 0600 (and an older readable file is tightened when loaded), because they hold secret calendar links and appointments. A symbolic link in place of the file is followed, not replaced. **dkde-setup --write-config** (see **dkde-setup**(1)) creates the user files with every default, or adds the keys that are missing to an existing one with their explanatory comments, without touching values you set.

## Migration
Before 0.3 the settings were in **.conf** files. When an old *~/.config/dkde/NAME.conf* exists and the **.toml** does not, programs warn "found an old *NAME*.conf and no *NAME*.toml; convert it with `dkde-setup --migrate-config`". The migration is explicit and does not delete the old file silently.

## Keys of dkde.toml
### [appearance]
The look of every GTK program, and of **dkde-wm**'s title bars (accent, dark and font). Read by every program through the shared style code; changes apply live.

Key	Type	Default	Meaning
accent	string (CSS colour)	"#3584e4"	Accent: Start button, selections, highlights, focused title bars. Invalid value: warning "invalid accent 'X'; using default". **dkde-wm** accepts **#rrggbb** only.
dark	boolean	false	Dark colour scheme (also sets GTK's prefer-dark).
font	string	""	Interface font as a Pango description, for example "Sans 11". Empty uses the system font.
monospace-font	string	""	Fixed-width font as a Pango description, for example "Fira Code 11". With **export-toolkits** it is written as a fontconfig alias for "monospace" (*~/.config/fontconfig/conf.d/60-dkde-monospace.conf*, emptied again when this key is empty) and as the fixed font of qt5ct and qt6ct, so the terminal, the editor and other programs that ask for Monospace follow it. Programs read it when they start. Set it in Settings, Personalization, Appearance.
icon-theme	string	""	Theme for apps, folders and file types: the name of an installed theme (a folder in */usr/share/icons*, *~/.local/share/icons*, or one DKDE ships such as **Fluent** or **Papirus**). Empty or not installed: **Fluent**, else **Papirus**, else the system's theme.
ui-icon-theme	string	""	Theme for small interface glyphs (window buttons, arrows, toolbar and menu actions), looked up first, then **icon-theme**. Empty uses **dkde-ui** (Microsoft's Fluent UI System Icons); **same** uses only **icon-theme**; or any installed theme name.
cursor-theme	string	""	The mouse pointer theme: a folder name holding **cursors/** under *~/.icons* or a system icons folder. A DKDE theme may set it. Empty keeps the system's. Applies to the whole session.
export-toolkits	boolean	true	Also write this look (dark mode, accent, font, icons) into the GTK 3, GTK 4 and Qt (qt5ct, qt6ct, Kvantum) settings files in *~/.config*, so programs of those toolkits match. Only DKDE's own keys are written in settings files, and *gtk.css* only imports *dkde.css*. A file you had is first copied to *FILE.dkde-orig*; a symbolic link is left alone. **false** to manage those files yourself.
theme	string	""	The name of an installed theme (a folder under *share/dkde/themes* or *~/.local/share/dkde/themes*, see **theme.toml**(5) and **dkde-theme**(1)). The theme sets the keys above, the wallpaper, the terminal colours and the login screen for whatever you have not set in your own file. Empty is the built-in look; a theme that is not installed is ignored with a warning. **DKDE_THEME** in the environment overrides it.

### [window-memory]
Whether the picture viewer, terminal, text editor, Task Manager and hex editor open at the size they were last closed at. The sizes are kept in **~/.local/state/dkde/window-APP**, never in a config. A **width**, **height** or **maximized** set in an app's own file (view.toml, term.toml, edit.toml, tasks.toml, hex.toml) always wins. Older versions wrote those keys there themselves: delete them to have the size remembered again.

**enabled**
: Type boolean, default true. False: no app remembers, and what was remembered is removed as each one closes.

**view**, **term**, **edit**, **tasks**, **hex**
: Type boolean, default true. The same for one app.

False also turns off the compositor's and dkde-wm's **remember-geometry** (compositor.toml(5)), whatever it says, and their remembered places are removed.

### [default-apps]
Key	Type	Default	Meaning
terminal	string (desktop file ID)	""	The terminal that DKDE programs open, for example **dkde-term.desktop**. Empty uses the first terminal found.

### [performance]
Key	Type	Default	Meaning
renderer	string	"cairo"	How GTK draws windows. **cairo** uses the CPU only (far less memory and no graphics-driver start-up; best on old or low-memory machines). **auto** (or empty) leaves the choice to GTK (OpenGL or Vulkan, smoother on a real GPU). Also **gl**, **ngl**, **vulkan**. Other values are ignored. An explicit **GSK_RENDERER** in the environment overrides this. Read once when a program starts; also limits glibc to 2 malloc arenas. Restart the program to apply.

### [user]
Key	Type	Default	Meaning
picture	string (path)	""	Picture for your account card in Settings, the Start menu and (when shared) the login screen. Empty, or a file that does not exist, falls back to *~/.face*; then to a default icon.

### [accessibility]
| Key | Type | Default | Meaning |
|---|---|---|---|
| text-scale | integer | 100 | Text size of every DKDE program in percent, 75 to 250 (GTK's font DPI). |
| cursor-size | integer | 0 | Pointer size in pixels, 0 to 96. 0 keeps the system's. |
| high-contrast | boolean | false | Black and white colours, strong outlines and a yellow or blue focus ring, over any theme. |
| reduce-motion | boolean | false | Turns animations off: GTK's in DKDE programs, and the window animations, wobble, workspace changes, motion blur, weather, ripples, pointer trail and click effect of **dkde-compositor** and **dkde-xcomp**, whatever **[effects]** says. |
| focus-ring | boolean | false | Always draw a clear ring on the control the keyboard is on. |

Set on **Settings > Accessibility**. Changes apply to running programs at once.

### [osk]
| Key | Type | Default | Meaning |
|---|---|---|---|
| layouts | list of strings | [] | The layouts the on-screen keyboard (**dkde-osk**(1)) lists first, by xkb name (**us**, **de(nodeadkeys)**) or **custom:NAME** for **~/.config/dkde/osk/NAME.layout**. Empty uses the layouts the real keyboard is set to. |
| layout | string | "" | The layout on screen; set by the keyboard when you choose one. Empty uses the first of **layouts**. |
| key-height | integer | 48 | Height of a key in pixels, 24 to 120. |
| reserve-space | boolean | true | Other windows stay clear of the keyboard while it shows. |

### [greeter]
Controls what the panel copies for the login screen, which runs as another account and never reads home folders (see **dkde-greeter**(1)).

Key	Type	Default	Meaning
share-background	boolean	true	Leave a scaled (1920 x 1080 at most) JPEG copy of your desktop background in */var/cache/dkde-greeter/users/USER.jpg*, readable by every account, for the login screen to show when you are the chosen account. **false** removes the copy.
share-picture	boolean	true	Leave a 96 x 96 PNG copy of your profile picture as *USER.face.png* there. **false** removes it.

The copies are made by the panel while it runs; a missing or unwritable folder is not an error (the login screen simply has no copy).

### [display]
Key	Type	Default	Meaning
primary	string	""	Name of the output (monitor) the panel uses as primary, as listed in Settings, Display (for example **DP-1**). Empty lets the panel choose. Not listed in the shipped *dkde.toml*; written by Settings.

### [security]
Key	Type	Default	Meaning
unlock-minutes	integer, 0 to 1440	5	How long the unlocked administrator padlock stays open after the last action. 0 keeps it open until the program closes. The password is kept only in that program's memory. Read each time the padlock opens. Set in Settings, Accounts, User. Not listed in the shipped *dkde.toml*.

### [reminders]
Key	Type	Default	Meaning
command	list of strings	[]	A program to run in addition to the desktop notification whenever a **dkde-calendar** reminder falls due (an event's, or a to-do with a due time). The first item is the program, the rest are its own arguments; it is started directly, not through a shell. Four arguments are added: the kind (**event** or **task**), the title, when it is ("2026-12-24 at 10:00 AM", or "2026-12-24, all day") and the place (empty for a task). dkde sends no email or text message itself: this is where you connect your own tool (msmtp, ntfy, signal-cli, a script). It runs as you, only while the panel is running, with output discarded. Empty or missing: nothing extra is run.

### [account.ID] (optional online calendars)
Optional read-only calendar feeds, managed only in **dkde-settings**(1), Accounts, Online accounts; nothing is contacted unless you add one. *ID* is a name of letters, digits, **-** and **_**. Each group:

Key	Type	Default	Meaning
name	string	""	Display name.
url	string	""	The private https link of an iCalendar (.ics) feed. It is a secret: anyone who has it can read that calendar. Programs show only its host. Required unless **goa** and **calendar** are both set.
enabled	boolean	true	Show this calendar.
refresh-minutes	integer >= 0	0	**dkde-calendar** updates on start when its copy is older than this many minutes; 0 only when you press Sync now.
color	string	"default"	Colour name for its events.
goa	string	""	For a calendar of a GNOME Online Accounts account: that account's id. Then **url** is empty and nothing secret is stored.
calendar	string	""	For such an account: the provider's id of the calendar.

### [caldav.ID] (optional CalDAV calendars)
Optional calendars on a server that stay in step in both directions, managed only in **dkde-settings**(1), Accounts, Online accounts, Calendar servers; nothing is contacted unless you add one and choose Sync now in **dkde-calendar**(1). *ID* is a name of letters, digits, **-** and **_**. Each group:

Key	Type	Default	Meaning
name	string	""	Display name; also the name of the local calendar the events are kept in.
url	string	""	The address of one calendar (https, or http on this computer's loopback only), ending in /. No *user:password@* part.
user	string	""	The user name. **The password is not in this file**: it is in the desktop keyring (Secret Service), under the attributes application=dkde-calendar and account=ID.
enabled	boolean	true	Sync this calendar.
color	string	"default"	Colour name for its events.

The synced events are the local calendar *cal.ID* of *calendar.toml*. The sync state is *$XDG_CACHE_HOME/dkde/caldav/ID.state*.

Copies of feeds live in *$XDG_CACHE_HOME/dkde/feeds/ID.ics* (private folder). Feeds larger than 8 MiB are not read. Keep *dkde.toml* private (it is created and kept mode 0600).

## Keys that live in other files
Several settings sometimes assumed to be shared live in the file of the program that owns them:

Setting group	File	Page
[session] startup-apps, input-method; [power] timeouts, battery thresholds, lock-before-sleep; [panel]; [menu]	panel.toml	panel.toml(5)
[windows], [effects], [keys], [input], [workspaces]	compositor.toml	compositor.toml(5)
[developer] log-level, log-files, glib-debug, debug-areas (Settings, For developers)	developer.toml	not documented separately
Calendar view, location, events	calendar.toml	calendar.toml(5)
The login screen's theme	/etc/dkde/greeter.toml	greeter.toml(5)

# ENVIRONMENT
**DKDE_DATA_DIR**
: Directory used as the only system data location instead of *$XDG_DATA_DIRS/dkde* (for example the source tree's *data/*). See the precedence diagram.

**XDG_CONFIG_HOME**
: Base of the user layer; default *$HOME/.config*. The files are in *$XDG_CONFIG_HOME/dkde/*.

**XDG_DATA_DIRS**
: Directories searched for the system layer; default */usr/local/share:/usr/share*.

**XDG_STATE_HOME**, **XDG_CACHE_HOME**
: Base of per-user state (logs) and cache (feed copies).

**GSK_RENDERER**
: Overrides **[performance] renderer**.

**DKDE_LOG**, **DKDE_LOG_FILE**
: Where the warnings named above are written; see **dkde-session**(1).

**DKDE_DEBUG_AREAS**
: Detailed logging for parts of the desktop, separated by commas: **pointer**, **keyboard**, **windows**, **compositing**, **startmenu**, **login**. It wins over **[developer] debug-areas** in developer.toml (Settings, For developers), which running programs read again within a few seconds.

# FILES
*~/.config/dkde/dkde.toml*
: Your settings; only the keys you changed need to be present. Mode 0600.

*$XDG_RUNTIME_DIR/dkde-NAME.toml-HASH.lock*
: Lock file held while a config file is saved; nothing is kept beside the configs. HASH tells apart files of the same name. Without **XDG_RUNTIME_DIR** it is in **/run/user/UID/** when that is your own private folder, and otherwise in **/tmp/dkde-UID/**, a folder that must be your own (if it is not, the save goes ahead without a lock and a warning is logged). Safe to delete when no program is saving. The calculator and the editor lock their saved state the same way.

*/usr/share/dkde/dkde.toml*
: Shipped defaults with every key explained.

*~/.config/dkde/style.css*
: Optional CSS that overrides the shared stylesheet.

# EXAMPLES
A dark desktop with a different accent and the lighter-weight renderer, as the whole of *~/.config/dkde/dkde.toml*:

```text
[appearance]
dark = true
accent = "#e66100"
font = "Inter 11"

[performance]
renderer = "cairo"
```

Stop the login screen showing your wallpaper and picture:

```text
[greeter]
share-background = false
share-picture = false
```

Check which system copy a development build uses and then run one program against the source tree's defaults (from the source tree):

```text
DKDE_DATA_DIR=$PWD/data zig-out/bin/dkde-calendar
```

# DIAGNOSTICS
"*PATH*:*LINE*:*COL*: *error*" then "*PATH*: using the defaults until the file is fixed; settings will not be saved"
: The user file is not valid TOML. Open it at that line, fix it, and save; the program picks it up (or restart it).

"*FILE*: [*group*] *key*: expected *type*, found *type*; using default"
: A value has the wrong type. Correct it (for example write **true**, not "yes").

"*FILE*: [*group*] *key*: *N* is out of range; using default"
: An integer does not fit in 32 bits.

"dkde.toml: invalid accent '*X*'; using default"
: The colour does not parse.

"cannot read *PATH*: *reason*"
: The file exists but cannot be opened (permissions); treated as broken.

"cannot save *PATH*: *reason*"
: The atomic write failed (disk full, read-only folder). The change is lost; the file is unchanged.

"style.css not found in the dkde data directories"
: The data directory is incomplete; reinstall or set **DKDE_DATA_DIR**.

# SECURITY CONSIDERATIONS
*dkde.toml* may contain secret feed links; it is created with mode 0600 and tightened if it was more open. The system layer is read-only data. **DKDE_DATA_DIR** points DKDE at any directory: do not set it in a privileged environment you do not control. Settings that gate privileged actions (the padlock timeout) are per user and cannot grant rights.

# SEE ALSO
dkde-settings(1), dkde-panel(1), dkde-session(1), dkde-greeter(1), dkde-run(1), dkde-setup(1), greeter.toml(5), panel.toml(5), compositor.toml(5), calendar.toml(5), term.toml(5)

# VERSION
Describes the configuration of DKDE 0.3.9-rc32 plus unreleased work. Licence GPL-2.0-or-later. Project: https://github.com/BearzRobotics/dkde
