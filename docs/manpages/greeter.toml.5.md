% GREETER.TOML(5) Version 0.3.9-rc32 | DKDE Manual
% DKDE contributors
% 2026-12-13

# NAME
greeter.toml - theme and layout of the DKDE login screen (dkde-greeter): background, logo, colours, position, indicators

# SYNOPSIS
*/etc/dkde/greeter.toml*

*/usr/share/dkde/greeter.toml*

# DESCRIPTION
**greeter.toml** says how **dkde-greeter**(1), the graphical login screen greetd shows, looks and where its parts are placed. The shipped file lists every key with its default and must not be edited; put the lines you want to change in */etc/dkde/greeter.toml*, which is the administrator's file. **dkde-settings**(1), Login screen page, edits it for you (it works on a copy and writes it over */etc/dkde/greeter.toml* as the administrator when you press Apply).

The login screen runs as an unprivileged account that must never read anyone's home folder, so this file, not a user's own configuration, decides the look. The format is TOML 1.0 and the general rules (types, unknown keys, warnings, merge by key) are those described in **dkde.toml**(5).

# CONVENTIONS
Bold represents literal keys and values. A key is written **[group] key**. Colours are CSS colours GTK parses: **#rrggbb**, **rgb(r, g, b)**, **rgba(r, g, b, alpha)** and colour names.

# CONFIGURATION
## Search paths and precedence
Unlike other DKDE files the user layer is not *~/.config/dkde/greeter.toml*. The greeter reads:

```text
   highest precedence
   +--------------------------------------------------------------+
   | 1. $DKDE_GREETER_THEME    if set: this file INSTEAD of        |
   |    /etc/dkde/greeter.toml (a missing file is not an error:    |
   |    the values below stay)                                     |
   |    otherwise  /etc/dkde/greeter.toml       key-by-key override|
   +------------------------------+-------------------------------+
                                  | merged over
   +------------------------------v-------------------------------+
   | 2. the chosen DKDE theme's [greeter] background and logo and  |
   |    [greeter-colors] (see theme.toml(5)), if a theme is chosen |
   +------------------------------+-------------------------------+
                                  | merged over
   +------------------------------v-------------------------------+
   | 3. shipped greeter.toml: first of $DKDE_DATA_DIR/,           |
   |    <program dir>/../share/dkde/, $XDG_DATA_DIRS entries /dkde/|
   +------------------------------+-------------------------------+
                                  | merged over
   +------------------------------v-------------------------------+
   | built-in default of dkde-greeter (key missing everywhere)     |
   +--------------------------------------------------------------+
   lowest precedence
```

The theme in step 2 is the one named by **$DKDE_THEME** or by **[appearance] theme** in the **dkde.toml** of the account the greeter runs as, else in the system **dkde.toml** (normally the only one, since no one is signed in).

The file is read once, when the login screen starts; there is no live reload. Restart the login screen (log out, or restart greetd) to see changes. To try a theme without touching */etc*, set **DKDE_GREETER_THEME** to a file in the environment of the greeter (for example in a test run of **dkde-greeter-session**(8)). The file should be readable by the greeter's account; if it cannot be opened the shipped theme is used and a warning is logged.

## Keys
### [theme]
Key	Type	Default	Meaning
background	string (path)	""	A picture behind everything. Empty shows the **[colors] background** colour. A file the greeter's account cannot read is ignored.
logo	string (path)	""	A small picture (shown 64 pixels high) in the bottom-left corner; it moves to the bottom-right when **[layout] position** is **bottom-left** so it stays clear of the login box. Empty: no logo.
user-wallpapers	string (folder)	"/etc/dkde/greeter-wallpapers"	A folder in which **USER.png**, **USER.jpg** or **USER.jpeg** replaces the background while that account is chosen (account names containing **/** are never looked up). Empty turns this off. Home folders are never read.
user-background	boolean	true	Show the chosen account's own desktop background, which the panel leaves as **USER.jpg** in **user-cache**. The account turns that off with **share-background = false** in its **dkde.toml** (see **dkde.toml**(5)). The order for the picture is: user-wallpapers, then that copy, then **background**.
user-cache	string (folder)	"/var/cache/dkde-greeter/users"	Where each account's panel leaves its scaled wallpaper (**USER.jpg**) and profile picture (**USER.face.png**), and the place beside which the greeter keeps each account's last session and layout (**USER.session**, **USER.layout**): in a folder named *state* next to this one (*/var/cache/dkde-greeter/state* by default) when that can be made and is the greeter's own, else in this folder. Only plain files are used. Empty disables copies, pictures and per-account session memory.

### [colors]
Every colour is checked with GTK's parser; an invalid one logs "greeter.toml: [colors] *KEY*: '*VALUE*' is not a colour" and the default is used.

Key	Type	Default	Meaning
background	colour	"#1d2638"	Screen colour when no picture is shown.
panel	colour	"rgba(0, 0, 0, 0.35)"	The top bar.
panel-text	colour	"#f3f3f5"	Text in the top bar.
card	colour	"rgba(0, 0, 0, 0.62)"	The login box and account list.
card-border	colour	"rgba(255, 255, 255, 0.22)"	The box's outline.
text	colour	"#f3f3f5"	Text on the box.
accent	colour	"#3584e4"	Buttons and highlights.
input	colour	"rgba(255, 255, 255, 0.12)"	The password field's background.

### [layout]
Key	Type	Default	Meaning
style	string	"list"	**list**: every account in a column, the chosen one open for its password, and a button on its right to choose the desktop (session) when more than one is installed. **card**: one login box with arrows between the accounts (the older look); the session drop-down is then placed in the top bar by the **session** indicator. Any other value: **list**.
position	string	"left"	Where the box sits: **left** (left edge, vertically centred), **center**, **bottom-left**, **bottom-right** or **top-left**. Any other value falls back to **center**.
width	integer	320	Width of the box in pixels, limited to 240 through 600 (values outside are moved to the nearest limit).
show-hostname	boolean	true	The computer's name at the left of the top bar.
corner-radius	integer	10	How round the corners of the account list, the box and the password field are, in pixels, limited to 0 through 24; 0 is square.
show-avatar	boolean	false	The account picture (the account's **USER.face.png** copy, else the initial letter).

### [indicators]
Key	Type	Default	Meaning
items	array of strings	["session", "keyboard", "power", "clock"]	What the right side of the top bar shows, left to right, in the order written: **session** (the desktop drop-down; used only with **style = "card"**, in list style the session button sits beside the chosen account), **keyboard** (a drop-down to choose the keyboard layout, offered under **dkde-compositor** when the list of layouts can be read, and a button that shows or hides the on-screen keyboard, **dkde-osk**(1), omitted when that program is not installed), **power** (shutdown and restart menu; shown only where logind runs, otherwise omitted), **clock**. Unknown names are skipped; **session** is placed once; repeating the other names is not supported. An empty list shows nothing. If the key is missing the default is used; a value that is not an array of strings is ignored with a warning.
clock-format	string	"%H:%M"	The clock, as **strftime**/GLib date format: for example **%H:%M** or **%I:%M %p**. The clock updates every 5 seconds.

### [guest]
A "Guest session" row at the end of the account list: no password, an account in no group but its own, and a home folder kept in memory that is gone at logout. Off until **enabled = true**; the account is made once with **dkde-guest setup** (see **dkde-guest**(8)).

Key	Type	Default	Meaning
enabled	boolean	false	Offer the guest session. Without it the guest account, if it exists, is listed like any other and cannot sign in without a password.
name	string	"guest"	The account's name. Letters, digits, **_** and **-** only. Its home must be */home/NAME*.
home-size	string	"512M"	The most memory the guest's home folder may use: a number with **k**, **M** or **G**, or a percentage of memory.
groups	array of strings	[]	The groups the account may be in besides its own. The guest session refuses to start if the account is in any other (so a guest that was given sudo by mistake is turned away). On a computer that gives seats through seatd rather than logind, add **"video"**.

# FILES
*/etc/dkde/greeter.toml*
: The administrator's theme. Written by Settings, Login screen, with mode 0644.

*/usr/share/dkde/greeter.toml*
: Shipped defaults and key reference.

*/etc/dkde/greeter-wallpapers/*
: Default folder for per-account wallpapers (**user-wallpapers**).

*/var/cache/dkde-greeter/users/*
: Copies left by each account (mode 1777 folder made by the package; see **dkde-greeter**(1)).

# ENVIRONMENT
**DKDE_GREETER_THEME**
: Path of a theme file to use instead of */etc/dkde/greeter.toml*.

**DKDE_DATA_DIR**, **XDG_DATA_DIRS**
: Where the shipped *greeter.toml* is found (see **dkde.toml**(5)).

# EXAMPLES
A picture and a logo, a centred box and a 12-hour clock, as the whole of */etc/dkde/greeter.toml* (these two pictures are placeholders; use files the greeter's account can read):

```text
[theme]
background = "/usr/share/backgrounds/login.jpg"
logo = "/usr/share/pixmaps/logo.png"

[layout]
position = "center"
width = 360

[indicators]
clock-format = "%I:%M %p"
```

Give two accounts their own wallpaper (the folder is the default of **user-wallpapers**):

```text
sudo mkdir -p /etc/dkde/greeter-wallpapers
sudo cp alice.jpg bob.png /etc/dkde/greeter-wallpapers/
```

Try a theme without changing */etc* (the greeter's account must be able to read the file):

```text
DKDE_GREETER_THEME=/tmp/theme.toml dkde-greeter
```

# DIAGNOSTICS
"greeter.toml: [colors] *KEY*: '*VALUE*' is not a colour"
: Fix the colour; the default is used. Messages are in the greeter's log, */tmp/dkde-greeter-UID.log* (see **dkde-greeter-session**(8)).

"*PATH*: *error*" while reading
: The theme file could not be read or parsed; the shipped theme is used.

# SECURITY CONSIDERATIONS
The login screen handles passwords. Only colour values are passed to the stylesheet (never other text from the file); wallpapers are read only from the administrator's folder and from the plain-file copies in **user-cache**, never from home folders; account names containing **/** are not looked up. Keep */etc/dkde/greeter.toml* and **user-wallpapers** writable by the administrator only, since they decide what appears on the screen where credentials are typed.

# SEE ALSO
dkde-greeter(1), dkde-greeter-session(8), dkde-settings(1), dkde.toml(5), theme.toml(5)

# VERSION
Describes the greeter theme of DKDE 0.3.9-rc32 plus unreleased work. Licence GPL-2.0-or-later. Project: https://github.com/BearzRobotics/dkde
