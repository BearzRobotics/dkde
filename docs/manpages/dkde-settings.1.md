# NAME
dkde-settings - desktop settings

# SYNOPSIS
dkde-settings [-h | --help] [-V | --version]

dkde-settings [--page PAGE]

# DESCRIPTION
dkde-settings is the DKDE settings program. It edits the configuration files of the other DKDE programs and, through documented system tools, some system settings such as the network, Bluetooth, printers, users and the date and time. It works without the panel running. A configuration file with a syntax error is reported and left alone, not overwritten.

# CONVENTIONS
Bold represents literal commands, options, and keywords.
Italic or uppercase placeholders represent values supplied by the user.
[item] means optional; item... means repeatable; a | b means alternatives.
-- ends option processing: everything after it is an operand, never an option.
Operands are file names or URIs and are never interpreted as shell text.

# OPTIONS
--page PAGE
: Open this page first. PAGE is one of: appearance, taskbar, windows, effects, startmenu, display, audio, power, network, bluetooth, printers, mouse, keyboard, shortcuts, defaults, terminal, datetime, region, about, developer, online, loginscreen, sources, users.

-h, --help
: Print help to standard output and exit.

-V, --version
: Print the version to standard output and exit.

# EXIT STATUS
0 on a normal exit. 2 when an option is not recognised (the message goes to standard error). Other nonzero values mean the program could not start; the reason is written to standard error.

# THE PADLOCK
Settings that change the system (users and groups, the time zone and clock, a fixed network address, software sources, printer sharing and drivers, the login screen, lid and power-key behaviour) need the administrator. Their controls are greyed out until the padlock in the title bar is unlocked with your password; the password is kept in memory only, shared by every DKDE program, and forgotten when you lock again or close the program. Each such change then runs through **sudo** (or polkit), without asking again while the padlock is open. Forms for adding a user, a group and the like open inside the page, not in a pop-up window.

# WINDOWS
The Windows page (--page windows) sets how windows are tiled, snapped and focused, and where new windows open (cascade, centre, smart, at the pointer). Under **Where each program opens** it keeps per-program rules, shown only in DKDE's own window manager and compositor: a program's application id (dkde-calc, dkde-term, firefox; * matches anything), a width and height in pixels, a place (centre or an edge or corner), a desktop (from 1) and whether it opens maximized. Add rule appends a **[[rules]]** block to ~/.config/dkde/compositor.toml and Remove deletes that block; nothing else in the file is touched, and the compositor or window manager applies the change at once to windows opened after it. Rules can also be written by hand with a title match, opacity, sticky, above and below; see dkde-compositor(1).

# DISPLAY
The Display page (--page display) lists the screens. The arrangement is a picture: drag a screen onto another's edge and it snaps beside it, so the direction (left, right, above, below) is simply where you drop it. Click a screen to select it; **Make this the main display** marks it (the taskbar, start menu and desktop icons follow it; the choice is display.primary in dkde.toml, by connector name), **Mirror all** gives every screen the same position, and **Apply arrangement** sends the layout to the compositor (the wlr-output-management protocol on Wayland, **xrandr** on X11, where the main display is also set with --primary). Resolution, refresh rate, scale and the night light are on the same page.

# POWER AND BATTERY
The Power & lock page (--page power) sets the minutes of no use before dimming, locking, turning the screen off and sleeping, with separate times on battery, and what the lid and power key do (these two are written for the login manager and need the padlock). On a laptop it also sets the battery warnings in panel.toml: **low-battery** (default 15, a notification; 0 turns the warnings off), **critical-battery** (default 5) and **critical-battery-action** (**poweroff** by default, **sleep** or **none**). A second reminder to plug in comes halfway between the two (10 % by default). At the critical level a warning stays on screen, and 30 seconds later, if the charger is still not connected, the action runs, so the computer shuts down cleanly before the battery dies. The battery icon in the bar turns red at or below the low level while the battery is not charging. **Show battery percentage in the bar** (Taskbar page, panel.battery-percent, off by default) writes the charge beside the icon. A computer without a battery is never checked.

# PRINTERS
The Printers page (--page printers) talks to CUPS. It lists the printers (found on the network or over USB, or added by address), makes one the default, pauses and resumes it, renames it and removes it, and shows its jobs. For each printer it shows the status and ink or toner levels when the printer reports them, lets you choose the driver, set paper size and trays, share it, and run maintenance (cleaning, alignment, a test page) where the printer offers it. Sharing, drivers, adding and removing need the padlock. What the page cannot do is said on the page itself (for example when cups is not running).

# LOGIN SCREEN
The Login screen page (--page loginscreen, under Accounts) edits how dkde-greeter(1) looks: list or centred layout and its position and width, hostname and avatar, the background picture and logo, the colours, the indicators (session, power, clock) and the clock format. Changes are made to a working copy; **Apply to the login screen** writes /etc/dkde/greeter.toml (needs the padlock) and **Restore the defaults** removes it. Each account can also allow the login screen to show its own background and picture (greeter.share-background and greeter.share-picture in that account's dkde.toml). A note appears if greetd's configuration does not start dkde-greeter.

# SOFTWARE SOURCES
The Software sources page (--page sources) edits the apk repositories and Flatpak remotes (including Flathub) used by dkde-store(1); adding one needs the padlock.

# USERS
The Users page (--page users) adds and deletes accounts, changes passwords and full names, gives or takes away administrator rights, and manages groups. It uses the system's own tools (**useradd**, **usermod**, **userdel**, **chpasswd**, **groupadd**, **groupdel** and **gpasswd**), each change run through **sudo** after asking for your password. It reads **/etc/passwd** and **/etc/group** directly, so accounts that come from the network (such as LDAP) are not listed. A password is used exactly as typed, including spaces at its start or end. If a new account's password cannot be set, the account is removed again (a home folder that was there before is kept), and you are told if removing it failed. You cannot delete root or the account you are signed in with, or remove your own administrator rights. Deleting an account asks whether to keep its files. A new account is offered the groups a desktop user needs for devices: video, render, audio, input, cdrom, plugdev, dialout, lp, lpadmin, kvm, network (or netdev) and bluetooth, but only those that exist on the computer; the administrator group (wheel or sudo) is added only when the account is made an administrator.

# ONLINE ACCOUNTS
The Online accounts page (--page online, under Accounts) is where optional online calendars are set up for dkde-calendar and the panel's reminders. It is the only place they are managed. An account is the private https link of an iCalendar (.ics) feed, with a name, an on/off switch and a choice of when to update: only when asked, or on start of dkde-calendar if the last update is older than an hour, 6 hours or a day. Add calendar saves the account and downloads it once; Update now downloads every account that is on; Remove (after a question) deletes the account and its cached copy. Each button acts at once, and is not held back until Apply like the other pages.

Nothing is contacted until an account is added, and the page never asks for a password: it only reads, and cannot send anything to the server. Plain http links are refused, and the link is shown only as its host name. See dkde-calendar(1), ONLINE CALENDARS, for what is read, how repeats are handled, and the limits. The accounts are the [account.ID] groups of dkde.toml (keys name, url, enabled, refresh-minutes and color; a GOA calendar has goa and calendar instead of url); the link is a secret, so keep that file private on a shared computer.

# DATE AND TIME
The Date & time page (--page datetime) sets the taskbar clock: a Clock style (or a custom strftime format), the **Calendar** its date codes count in, the time zone and the system time. The Calendar can be any system dkde-calendar has: Gregorian, Julian, Fixed (13 months), the three Rosquin layouts, Chinese, Hebrew, Coptic and Ethiopian. The codes @Y (year), @n (month name), @m (month number), @d (day), @N (weekday name) and @e (weekday number) count in it; the % codes are always Gregorian. See dkde-calendar(1), PANEL CLOCK, for all the codes. The choice is panel.clock-calendar in panel.toml.

# NETWORK
The Network page (--page network) uses NetworkManager when it is running (it asks **nmcli general**). It lists the devices, the Wi-Fi radio switch and the Wi-Fi networks in range (Connect asks for a password when one is needed; Disconnect), and the saved connections: Connect, Disconnect, Forget (after a question) and Edit. Edit shows the automatic-connect switch and, for IPv4 and for IPv6, a choice of Automatic, Fixed or Off; Fixed takes an address with its prefix length (192.168.1.20/24), a gateway and DNS servers. Each button acts at once through **nmcli** and is not held back until Apply. A Wi-Fi password is sent to nmcli on its standard input (not on the command line, where other users could read it) and is kept by NetworkManager, not by dkde-settings. VPN profiles, hidden Wi-Fi networks and creating wired profiles are not offered (NetworkManager makes "Wired connection 1" itself).

Without NetworkManager the page uses wpa_cli for Wi-Fi, and has a Fixed address (IPv4) section: an address, prefix, gateway and DNS servers that Apply writes between marked lines in /etc/dhcpcd.conf, through the same password dialog as other system changes (dkde-polkit-ui(1)). Clearing the fields and applying removes the block; nothing outside the marked lines is touched. There is no IPv6 on this path.

# ONLINE ACCOUNTS: GNOME ONLINE ACCOUNTS
The Accounts section at the top of the Online accounts page lists the accounts of GNOME Online Accounts (GOA), asked over D-Bus. The list is only read; the GOA service is never started just to show it, and with none running the page says so. Add or manage accounts… opens GOA's own window (gnome-online-accounts-gtk, or gnome-control-center online-accounts). For a Google account that signs in with OAuth2, the page asks Google which calendars the account has and the person ticks the ones to show; each is a read-only calendar like a link. dkde stores no password or token: at an update GOA hands out a short-lived access token and dkde-calendar reads the events with GET requests only. Sync all updates every chosen calendar. Contacts, mail and files from GOA, and calendars of other providers, are not offered.

# DEFAULT APPS
The Default apps page (--page defaults) chooses the web browser, file manager, text editor, image viewer, PDF viewer and terminal. A choice is written to ~/.config/mimeapps.list (the terminal to [default-apps] in dkde.toml). Until something is chosen, the DKDE session uses the programs of DKDE (dkde-files, dkde-edit, dkde-view, dkde-pdf, dkde-term) through the file dkde-mimeapps.list in the applications directory of the data directories, which GLib reads for XDG_CURRENT_DESKTOP=dkde. There is no DKDE web browser, so none is preset.

# FILES
~/.cache/dkde/feeds/ID.ics
: The last downloaded copy of each online calendar; private to the user and safe to delete.

~/.config/dkde/*.toml
: The files this program edits. Writes replace the file in one step.

$XDG_DATA_DIRS/dkde/style.css
: The stylesheet shared by every DKDE program. Anything in it can be overridden in ~/.config/dkde/style.css.

~/.config/dkde/dkde.toml
: Shared appearance (dark mode, accent colour, font).

# SEE ALSO
dkde-panel(1), dkde-term(1), dkde-setup(1), dkde-help(1)
