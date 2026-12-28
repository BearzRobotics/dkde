% dkde-settings(1) Version 0.3.9-rc31 | DKDE Manual
% DKDE contributors
% 2026-12-13

# NAME
dkde-settings - desktop settings: appearance, taskbar, windows, display, sound, power, network, Bluetooth, printers, keyboard, mouse, default apps, date and time, language, users and login screen

# SYNOPSIS
dkde-settings [-h | --help] [-V | --version]

dkde-settings [--page PAGE]

# DESCRIPTION
dkde-settings is the DKDE settings program, the equivalent of the Control Panel or GNOME Settings. Use it to change how the desktop looks and behaves (dark mode, accent colour, wallpaper, taskbar, windows, shortcuts), to configure hardware (screens, sound, keyboard, mouse, Bluetooth, printers, network), and to manage the computer (time zone and clock, language, software sources, user accounts, the login screen). It edits the configuration files of the other DKDE programs and, through documented system tools and the administrator padlock, some system settings. It works without the panel running. A configuration file with a syntax error is reported and left alone, not overwritten.

The window has a left column with your account card (picture, name, "Administrator" or "Local account"), a **Find a setting** search box (it matches category and page titles and lists matching pages from every category) and the six categories. Choosing a category shows its pages as a list with a line of explanation each; choosing a page opens it, with a back arrow and a breadcrumb above. The padlock at the right of the title bar unlocks the administrator controls (see THE PADLOCK).

## When changes take effect
There are two kinds of page, and the difference matters:

- **Staged (Apply bar).** Pages that edit **dkde.toml**, **panel.toml** or **term.toml** (Appearance, Taskbar, Start menu, Terminal, Power and lock timings, Date and time clock format, Default apps terminal, the padlock time, parts of the Login screen page) hold your changes until you press **Apply** in the bar that appears at the bottom ("N changes not applied yet"). **Revert** discards them and rebuilds the pages with the saved values. Closing the window with pending changes asks "Apply your changes?" with Cancel, Discard and Apply. Nothing is written before Apply, and Apply replaces each file in one step (a new file is written and renamed, comments and unknown keys kept). If a file cannot be written, "Cannot save the settings" is shown and the changes stay pending.
- **Immediate.** Everything else acts when you touch the control: the Windows and Effects pages and the keyboard and mouse settings (compositor.toml or labwc files), the window system choice (session.conf), Language and region (locale.conf), For developers (developer.toml), Keyboard shortcuts, the Display page (display.sh), and every page that runs a tool: Network, Bluetooth, Sound, Printers, Users, Software sources, Online accounts, the lid and power-key choices, the time zone and the system clock. Those are not held back by Apply.
- **Kept current.** Pages whose state changes outside the window look again while they are on screen and stop when they are not: Network and Bluetooth and Sound every 4 to 5 seconds, Printers every few seconds, Display as soon as the compositor reports a change. A device or connection that another program adds, removes or connects appears without reopening the page. Rows are left alone when nothing changed, and a Sound list that is open is not changed under the pointer.

Running DKDE programs watch their files and pick changes up while running (not verified for every key; a few say "at next sign-in" or "restart the panel" on the page itself).

# CONVENTIONS
Bold represents literal commands, options, and keywords.
Uppercase placeholders represent values supplied by the user.
[item] means optional; a | b means alternatives.
Paths such as ~/.config follow XDG: $XDG_CONFIG_HOME defaults to ~/.config.

# OPTIONS
-h, --help
: Print help to standard output and exit 0.

-V, --version
: Print "dkde-settings VERSION" to standard output and exit 0.

--page PAGE
: Open this page first (see PAGES for the identifiers), or a category: **personalization**, **system**, **devices**, **apps**, **time** or **accounts**. Give the value as a separate argument: `--page network`. An identifier that matches nothing is ignored and the window opens normally. The form `--page=network` is refused ("unknown option '--page=network'", exit status 2).

Any other option is rejected: `dkde-settings: unknown option 'X'` and `Try 'dkde-settings --help'.` on standard error, status 2. There are no operands.

# PAGES
Identifiers for **--page**, in the order of the sidebar. "Staged" means held until Apply (see above); "padlock" means the controls are greyed until the padlock is unlocked.

| Category | --page | Title | What it changes | Written to | Padlock |
|---|---|---|---|---|---|
| Personalization | appearance | Appearance | Dark mode, accent colour, icon theme, interface icons, interface font, wallpaper image, colour, fit, slideshow folder and interval | dkde.toml [appearance]; panel.toml [wallpaper]; staged | no |
| Personalization | taskbar | Taskbar | Taskbar edge, auto-hide, other screens, height, virtual-desktop count, desktop icons, grouping, titles, battery percentage, network notifications, quick-settings icons | panel.toml [panel], [desktop]; compositor.toml [workspaces] (count, immediate); staged except the count | no |
| Personalization | windows | Windows | Window system at next sign-in; layout, gap, snapping, placement, remembered sizes, focus; per-program rules | session.conf; compositor.toml [windows], [[rules]]; immediate | no |
| Personalization | effects | Effects | Optional compositor effects (animations, Scale, Expo, Alt+Tab, filters, magnifier, wobbly windows, blur, cube, ...) | compositor.toml [effects], [windows]; immediate | no |
| Personalization | startmenu | Start menu | Pinned apps, number of recent apps, shut down, restart and log off commands | panel.toml [menu]; staged | no |
| System | display | Display | Screen arrangement, main display, resolution, refresh rate, scale | The running compositor (wlr-output-management) or xrandr; display.primary in dkde.toml; ~/.config/dkde/display.sh | no |
| System | audio | Sound | Volume, mute, default output and input device | wpctl or pactl, at once | no |
| System | power | Power & lock | Dim, lock, screen-off and sleep times (mains and battery), lock before sleep, battery warnings, lock and sleep commands, lid and power button | panel.toml [power], [menu]; logind drop-in 50-dkde.conf | lid and power key only |
| System | about | About | Read-only: computer name, model, system and version, processor, memory, swap, graphics, displays, storage, firmware, DKDE version; a Copy button | nothing | no |
| System | developer | For developers | Log level, log files, GLib debug messages, the GTK inspector shortcut | developer.toml [developer]; GTK setting enable-inspector-keybinding | no |
| System | freeze | Reset on reboot | dkfreeze: freeze the system at every boot, kept folders, maintenance boots; a message when dkfreeze is not installed | /etc/dkfreeze.toml (through dkfreeze) | yes |
| Network & devices | network | Network | Wi-Fi, saved connections, fixed addresses | nmcli, wpa_cli; /etc/dhcpcd.conf (no NetworkManager) | fixed address without NetworkManager |
| Network & devices | bluetooth | Bluetooth | Power, scan, pair, connect, disconnect, remove | bluetoothctl | no |
| Network & devices | printers | Printers | CUPS printers and jobs | lpadmin, lpoptions, lpstat, cupsctl, lp, cancel | sharing, drivers, add and remove |
| Network & devices | access | Accessibility | Text size, pointer size, high contrast, reduced motion, focus ring | dkde.toml [accessibility] | no |
| Network & devices | mouse | Mouse & touchpad | Pointer speed, natural scrolling, tap to click, shake to find | compositor.toml [input]; or labwc rc.xml (libinput) | no |
| Network & devices | keyboard | Keyboard | Layouts, input method | compositor.toml [input]; labwc environment XKB_DEFAULT_LAYOUT; panel.toml [session] input-method | no |
| Network & devices | shortcuts | Keyboard shortcuts | Re-bind DKDE's shortcuts | compositor.toml [keys]; or labwc rc.xml | no |
| Apps | defaults | Default apps | Web browser, email, file manager, text editor, image viewer, PDF viewer, terminal | ~/.config/mimeapps.list; dkde.toml [default-apps] | no |
| Apps | termkeys | Terminal shortcuts | Every dkde-term shortcut: change, switch off or reset; a key another action has is refused | term.toml [shortcuts]; held until Apply | no |
| Apps | files | Files | Hidden files, view, sort, EFI and recovery partitions, sidebar folders, right-click menu and own commands | files.toml; written at once | no |
| Apps | editor | Text editor | Language servers for dkde-edit: the command per language, whether it is found, fill in the ones installed, other languages | edit.toml [edit] lsp-LANGUAGE; written at once | no |
| Apps | terminal | Terminal | dkde-term default profile, scrollback, profiles (command, size, font, colours, cursor, opacity, clipboard); Save as scheme under Custom colours | term.toml; staged. A saved scheme file (~/.config/dkterm/schemes/NAME.toml) is written at once | no |
| Apps | sources | Software sources | apk repositories, Flatpak remotes | /etc/apk/repositories; flatpak remote-add and remote-delete | yes |
| Time & language | datetime | Date & time | Taskbar clock style and calendar, time zone, network time on or off, system date and time (setting it switches network time off) | panel.toml [panel] (staged); /etc/localtime and /etc/timezone, the chronyd service (dinit, OpenRC) or timedatectl, date -s and hwclock -w (immediate) | time zone and clock |
| Time & language | region | Language & region | Language and format locales | ~/.config/locale.conf | no |
| Accounts | online | Online accounts | Online calendars (.ics feeds) and GNOME Online Accounts calendars | dkde.toml [account.ID]; ~/.cache/dkde/feeds/ | no |
| Accounts | loginscreen | Login screen | Look of dkde-greeter | ~/.config/dkde/greeter.toml (working copy); /etc/dkde/greeter.toml | apply and restore |
| Accounts | users | User | Your picture, the padlock time, and all accounts and groups | dkde.toml [user], [security]; useradd, usermod, userdel, chpasswd, groupadd, groupdel, gpasswd | account changes |

The Display, Windows and Effects pages change what they show to the running session: the Effects page says that effects are not available under labwc, and several rows appear only for the Wayland compositor (Scale, Expo, Alt+Tab previews, wobbly windows, fire, drawing, shelf); on X11 the effects are drawn by dkde-xcomp (see dkde-xcomp(1)).

# THE PADLOCK
Settings that change the system (users and groups, the time zone and clock, a fixed network address, software sources, printer sharing and drivers, the login screen, lid and power-key behaviour) need the administrator. Their controls are greyed out until the padlock in the title bar is unlocked with your password. The password is kept in **this program's** memory only (every DKDE program has its own lock), is never written anywhere or put on a command line, and is forgotten when you lock again, after the idle time below, or when the program closes. The idle time is **security.unlock-minutes** in dkde.toml (default 5, range 0 to 240 in the page, 0 means until the program closes), set on the User page; it is read each time the padlock is unlocked. Each such change then runs through **sudo** (or polkit for Flatpak), without asking again while the padlock is open. The account must be allowed to use sudo. Forms for adding a user, a group and the like open inside the page, not in a pop-up window.

# PAGE DETAILS
## Display (--page display)
The Display page (--page display) lists the screens. The arrangement is a picture: drag a screen onto another's edge and it snaps beside it, so the direction (left, right, above, below) is simply where you drop it. Click a screen to select it; **Make this the main display** marks it (the taskbar, start menu and desktop icons follow it; the choice is display.primary in dkde.toml, by connector name), **Mirror all** gives every screen the same position, and **Apply arrangement** sends the layout to the compositor (the wlr-output-management protocol on Wayland, **xrandr** on X11, where the main display is also set with --primary). Resolution, refresh rate and scale are on the same page; a mode change reverts by itself after 15 seconds unless you press **Keep changes** (**Revert** goes back at once). There is no night-light control on the page.


## Windows (--page windows)
The Windows page (--page windows) sets how windows are tiled, snapped and focused, and where new windows open (cascade, centre, smart, at the pointer). Under **Where each program opens** it keeps per-program rules, shown only in DKDE's own window manager and compositor: a program's application id (dkde-calc, dkde-term, firefox; * matches anything), a width and height in pixels, a place (centre or an edge or corner), a desktop (from 1) and whether it opens maximized. Add rule appends a **[[rules]]** block to ~/.config/dkde/compositor.toml and Remove deletes that block; nothing else in the file is touched, and the compositor or window manager applies the change at once to windows opened after it. Rules can also be written by hand with a title match, opacity, sticky, above and below; see dkde-compositor(1).


## Effects (--page effects)
The page is split into five tabs: **Animations** (open, close, minimize, speed, wobbly windows with their stiffness and friction, motion blur and how much), **Windows** (blur, opacify, trailing focus, opacity of windows without focus, blur strength, shadow size and darkness, rounded corners, focus glow, dimming behind dialogs), **Switching** (Scale, Expo, Alt+Tab previews, the change between desktops (cube, slide, zoom, cover, fade, flip), hot corners (an action for each screen corner), the desktop change speed, tab groups, shelf, mouse gestures), **Screen** (colour filters, night light with its warmth and times, magnifier and its step, lens) and **Fun** (snow, water, fire, drawing on the screen, pointer trail, click effect).
The Effects page has these switches, all off by default and written to the **[effects]** table of compositor.toml: animations (with **Animation length**, animation-ms, default 200 ms), scale, expo, zoom (screen magnifier), wobbly, blur, cube, snow, trailfocus, lens, water, fire, paint, opacify, motion-blur, gestures, shelf and groups, plus **Window switcher (Alt+Tab)** (switcher: off, strip, ring), **Screen colour filter** (filter: none, negative, grayscale, sepia, high-contrast, protanopia, deuteranopia, tritanopia) and **Opacity of windows without focus** (windows.inactive-opacity, 10 to 100 percent, 100 = off). Many need the GLES renderer. 
**Remember window sizes** (dkde.toml [window-memory] enabled, on), with one switch each for the picture viewer, terminal, text editor, Task Manager and hex editor, is shown in every session; see dkde.toml(5). Under it is also **Remember each program's size and place** (compositor.toml [windows] remember-geometry, written at once); the main switch overrules it.

## Windows keys
The Windows page writes **[windows]**: layout (floating or tiling), gap (0 to 100 px), master_ratio (10 to 90 percent), edge-snap, snap-layouts, placement (cascade, center, smart, pointer), remember-geometry (shown under **Remember window sizes**; remembered places are kept in ~/.local/state/dkde/window-geometry) and snap-windows; **focus-follows-mouse** appears only for the X11 window manager. The window system choice edits only the `compositor=` and `type=` lines of ~/.config/dkde/session.conf: DKDE compositor (Wayland, the default: no line), DKDE window manager (X11: `type=x11`) or labwc (backup, being phased out: `compositor=labwc`). On a labwc session the page says that the options belong to labwc's own files. See compositor.toml(5).

## Power and lock (--page power)
The Power & lock page (--page power) sets the minutes of no use before dimming, locking, turning the screen off and sleeping, with separate times on battery, and what the lid and power key do (these two are written for the login manager and need the padlock). On a laptop it also sets the battery warnings in panel.toml: **low-battery** (default 15, a notification; 0 turns the warnings off), **critical-battery** (default 5) and **critical-battery-action** (**poweroff** by default, **sleep** or **none**). A second reminder to plug in comes halfway between the two (10 % by default). At the critical level a warning stays on screen, and 30 seconds later, if the charger is still not connected, the action runs, so the computer shuts down cleanly before the battery dies. The battery icon in the bar turns red at or below the low level while the battery is not charging. **Show battery percentage in the bar** (Taskbar page, panel.battery-percent, off by default) writes the charge beside the icon. A computer without a battery is never checked.

## Date and time (--page datetime)
The Date & time page (--page datetime) sets the taskbar clock: a Clock style (or a custom strftime format; the three **Rosquin glyph** styles show the day's glyph, drawn from the Rosquin Glyphs font, beside the time, with **@g** in the format), the **Calendar** its date codes count in, the time zone and the system time. The Calendar can be any system dkde-calendar has: Gregorian, Julian, Fixed (13 months), the three Rosquin layouts, Chinese, Hebrew, Coptic and Ethiopian. The codes @Y (year), @n (month name), @m (month number), @d (day), @N (weekday name) and @e (weekday number) count in it; the % codes are always Gregorian. See dkde-calendar(1), PANEL CLOCK, for all the codes. The choice is panel.clock-calendar in panel.toml.

## Network (--page network)
The Network page (--page network) uses NetworkManager when it is running (it asks **nmcli general**). While the page is on screen it looks at the devices and the saved connections every 5 seconds, so a profile that another program adds, removes or connects shows up without reopening the page (the Wi-Fi list changes only with Refresh networks). It lists the devices, the Wi-Fi radio switch and the Wi-Fi networks in range (Connect asks for a password when one is needed; Disconnect), and the saved connections: Connect, Disconnect, Forget (after a question) and Edit. Edit shows the automatic-connect switch and, for IPv4 and for IPv6, a choice of Automatic, Fixed or Off; Fixed takes an address with its prefix length (192.168.1.20/24), a gateway and DNS servers. Each button acts at once through **nmcli** and is not held back until Apply. A Wi-Fi password is sent to nmcli on its standard input (not on the command line, where other users could read it) and is kept by NetworkManager, not by dkde-settings. A **VPN** section below the saved connections lists the VPN profiles (WireGuard, and those of NetworkManager's VPN plug-ins such as OpenVPN) with Connect, Disconnect and Forget (after a question). **Import from file...** takes a WireGuard file (*.conf* with an [Interface] section) or an OpenVPN file (*.ovpn*, or a *.conf* that has client, dev or remote lines) of at most 1 MiB and runs **nmcli connection import**; any other file is refused with a message, and a missing plug-in is reported as **nmcli** says it. Connecting tries the saved secrets first; when NetworkManager says a password is missing, one is asked for and sent to **nmcli --ask** on its standard input, like the Wi-Fi password. **Edit** on a VPN profile opens the same form as for other connections (automatic connection, IPv4 and IPv6 addresses, gateway and DNS) with one more switch, **Send all traffic through this VPN**: off means only the traffic for the VPN's own network uses it (**ipv4.never-default** and **ipv6.never-default** are set to yes). It is changed only when the switch is moved. A WireGuard profile's keys and peers are not edited here (change the file and import it again). For an OpenVPN profile the form also has a **User name** (the profile's **username** key, set with **nmcli connection modify +vpn.data**; a comma, an equals sign or a control character is refused, because nmcli would take it as another key); the password is not kept here, it is asked for when connecting. A VPN that needs more than a password (a user name, a one-time code) is connected from **nmcli** or its own tool. Hidden Wi-Fi networks and creating wired profiles are not offered (NetworkManager makes "Wired connection 1" itself). **Connect to a hidden network...** asks for the name (1 to 32 characters, not starting with a dash) and a password (empty for an open network) and runs nmcli with **hidden yes**; the password goes to nmcli on standard input. **Add wired profile...** (under Saved connections) creates an Ethernet profile with the given name for the first wired adapter, so that it can then be edited for a fixed address; without a wired adapter it says so.

Without NetworkManager the page uses wpa_cli for Wi-Fi, and has a Fixed address (IPv4) and a Fixed address (IPv6) section. IPv4: an address, prefix, gateway and DNS servers. IPv6: an address with its prefix length (1 to 128) and IPv6 DNS servers; the gateway is not set, because dhcpcd.conf(5) has no static IPv6 router option (the router still comes from router advertisements), and zone ids, IPv4-mapped, loopback, unspecified and multicast addresses are refused. Apply writes one block between marked lines in /etc/dhcpcd.conf (`static ip_address=`, `static routers=`, `static ip6_address=ADDRESS/PREFIX`, and one `static domain_name_servers=` line holding the servers of both families), through the same password dialog as other system changes (dkde-polkit-ui(1)). A family left on Automatic writes nothing for itself. Setting both to Automatic removes the block; nothing outside the marked lines is touched, and a block written by an older version is read back as IPv4 only.

## Printers (--page printers)
The Printers page (--page printers) talks to CUPS. The one page lists your printers, then searches the network and USB by itself and adds what it finds with one click (or a typed IP address or printer address); when nothing is found it says whether a USB printer is detected at all and what to check. It makes a printer the default, prints a test page, pauses and resumes it, renames it and removes it, and shows its jobs. For each printer it shows the status and ink or toner levels when the printer reports them, lets you choose the driver, set paper size and trays, share it, and run maintenance (cleaning, alignment, a test page) where the printer offers it. Sharing, drivers and removing need the padlock; adding asks for your password when the padlock is closed. A printer that is added gets a queue name of its own (a number is added when the name is taken), so an existing printer is never overwritten. What the page cannot do is said on the page itself (for example when cups is not running).

## Software sources (--page sources)
The Software sources page (--page sources) edits the apk repositories and Flatpak remotes (including Flathub) used by dkde-store(1); adding one needs the padlock.

## Users (--page users)
The Users page (--page users) adds and deletes accounts, changes passwords and full names, gives or takes away administrator rights, and manages groups. It uses the system's own tools (**useradd**, **usermod**, **userdel**, **chpasswd**, **groupadd**, **groupdel** and **gpasswd**), each change run through **sudo** after asking for your password. It reads **/etc/passwd** and **/etc/group** directly, so accounts that come from the network (such as LDAP) are not listed. A password is used exactly as typed, including spaces at its start or end. If a new account's password cannot be set, the account is removed again (a home folder that was there before is kept), and you are told if removing it failed. You cannot delete root or the account you are signed in with, or remove your own administrator rights. Deleting an account asks whether to keep its files. A new account is offered the groups a desktop user needs for devices: video, render, audio, input, cdrom, plugdev, dialout, lp, lpadmin, kvm, network (or netdev) and bluetooth, but only those that exist on the computer; the administrator group (wheel or sudo) is added only when the account is made an administrator.

## Reset on reboot (--page freeze)
The Reset on reboot page (--page freeze, under System) is a front end for **dkfreeze**, which puts a temporary layer over a read-only root so that every reboot brings the computer back as it was (for library and lab computers). It is optional: where **dkfreeze** is not installed the page says "dkfreeze cannot be found on this computer" and shows nothing else. It shows whether this boot is frozen and what the next boot will do (read with **dkfreeze status --json**, no rights needed), and offers a profile and **Freeze from the next boot** or **Stop freezing**, the folders kept across reboots (**Keep folder**, **Freeze it again**), a maintenance boot (**Unfreeze for the next boot**, **Update on the next boot**) a daily maintenance time, a switch for freezing the other file systems in /etc/fstab (**dkfreeze mounts**), the command that the update runs (a package manager by name, or **custom** with one command; **dkfreeze update**), and, in a frozen boot, a list of what has been written since boot (**dkfreeze changes**). Each button runs one **dkfreeze** command as the administrator and is greyed out until the padlock is unlocked. Changes apply from the next boot. dkfreeze is not a security boundary: the administrator can undo it.

## Login screen (--page loginscreen)
The Login screen page (--page loginscreen, under Accounts) edits how dkde-greeter(1) looks: list or centred layout and its position and width, hostname and avatar, the background picture and logo, the colours, the indicators (session, power, clock) and the clock format. Changes are made to a working copy; **Apply to the login screen** writes /etc/dkde/greeter.toml (needs the padlock) and **Restore the defaults** removes it. Each account can also allow the login screen to show its own background and picture (greeter.share-background and greeter.share-picture in that account's dkde.toml). A note appears if greetd's configuration does not start dkde-greeter.

## Online accounts (--page online)
The Online accounts page (--page online, under Accounts) is where optional online calendars are set up for dkde-calendar and the panel's reminders. It is the only place they are managed. An account is the private https link of an iCalendar (.ics) feed, with a name, an on/off switch and a choice of when to update: only when asked, or on start of dkde-calendar if the last update is older than an hour, 6 hours or a day. Add calendar saves the account and downloads it once; Update now downloads every account that is on; Remove (after a question) deletes the account and its cached copy. Each button acts at once, and is not held back until Apply like the other pages.

**Calendar servers (CalDAV)**, below, take a server calendar's address, user name and password (kept in the keyring) and sync it both ways from dkde-calendar's Sync now; see dkde-calendar(1), CALENDAR SERVERS. **Find my calendars** asks the server, once and only when pressed, which calendars the user has (the address may be the server, the user's principal, their calendar folder or one calendar; PROPFIND for current-user-principal and calendar-home-set, then a listing); choosing one fills in its name and address. The accounts are the [caldav.ID] groups of dkde.toml. The rest of this paragraph is about the read-only links above. Nothing is contacted until an account is added, and the page never asks for a password: it only reads, and cannot send anything to the server. Plain http links are refused, and the link is shown only as its host name. See dkde-calendar(1), ONLINE CALENDARS, for what is read, how repeats are handled, and the limits. The accounts are the [account.ID] groups of dkde.toml (keys name, url, enabled, refresh-minutes and color; a GOA calendar has goa and calendar instead of url); the link is a secret, so keep that file private on a shared computer.

### GNOME Online Accounts on the Online accounts page
The Accounts section at the top of the Online accounts page lists the accounts of GNOME Online Accounts (GOA), asked over D-Bus. The list is only read; the GOA service is never started just to show it, and with none running the page says so. Add or manage accounts… opens GOA's own window (gnome-online-accounts-gtk, or gnome-control-center online-accounts). For a Google account that signs in with OAuth2, the page asks Google which calendars the account has and the person ticks the ones to show; each is a read-only calendar like a link. dkde stores no password or token: at an update GOA hands out a short-lived access token and dkde-calendar reads the events with GET requests only. Sync all updates every chosen calendar. Contacts, mail and files from GOA, and calendars of other providers, are not offered. An account that offers mail or contacts has **Open in your mail program**, which starts the program chosen under Default apps > Email (Thunderbird, for example), which reads the mail, contacts and its own calendar from the same account; dkde has no mail or contacts program of its own.



## Appearance, Taskbar, Start menu and Terminal (staged pages)
Appearance: **Dark mode** (appearance.dark, default off); **Accent colour** (appearance.accent); **Icon theme** (appearance.icon-theme) and **Interface icons** (appearance.ui-icon-theme; Default is Fluent; "Same as the icon theme" is also offered for interface icons); **Interface font** (appearance.font, a Pango description such as "Sans 11"); **Wallpaper image** (wallpaper.image, with Browse), **Wallpaper colour** (wallpaper.color, default #3a6ea5, shown behind the picture or alone), **Wallpaper fit** (wallpaper.fit: cover, contain, fill or center; default cover), **Slideshow folder** (wallpaper.slideshow-dir) and **Change picture every (minutes)** (wallpaper.slideshow-minutes, 0 to 1440, default 10; 0 keeps the first picture; a slideshow folder replaces the single image). See dkde.toml(5) and panel.toml(5) for the key reference.

Taskbar: **Position on screen** (panel.position: bottom, top, left, right; default bottom), **Automatically hide** (panel.autohide, off), **Show taskbar on** (panel.screen: all, or one screen by connector; default all), **Show on other screens** (panel.other-monitors, on), **Size (pixels)** (panel.height, 24 to 120, default 40), **Virtual desktops** (compositor.toml [workspaces] count, shown only in a DKDE session; written at once; 1 to 9), **Show desktop icons** (desktop.icons, on; needs the panel to be restarted), **Align desktop icons to grid** (desktop.snap-to-grid, on), **Combine windows of the same app** (panel.group-windows, on), **Show window titles** (panel.show-labels, off: icons only), **Show battery percentage in the bar** (panel.battery-percent, off), **Notify when the network connects or disconnects** (panel.network-notifications, on), **Do Not Disturb** (notifications.dnd, off), **Urgent notifications break through** (notifications.critical-through-dnd, on), **Popup position** (notifications.position, top-right), **Seconds a popup stays** (notifications.timeout, 6; 0 until dismissed), **Muted programs** (notifications.muted; names separated by commas, saved on Enter), and one switch each for the quick-settings items Network (Wi-Fi), Bluetooth, Airplane mode, Sound, Brightness and Battery (panel.quick-settings; unset means all).

Start menu: the pinned apps list (add with **Pin** from the installed apps; panel.toml [menu] pinned), **Recent apps shown** (menu.recent-count, 0 to 15, default 5) and the **Shut Down command**, **Restart command** and **Log Off command** (menu.shutdown-command, restart-command, logoff-command; empty uses the detected command, shown beside the entry).

Terminal: **Default profile** (terminal.default-profile, default dksh), **Scrollback (lines)** (terminal.scrollback-lines, 0 to 1000000, default 10000), **Reopen last tabs** (terminal.restore-session, default off), **Alt menu shortcuts** (terminal.menu-mnemonics, default off) and one card per profile (groups [profile:NAME] in term.toml, with live preview): command, starting directory, environment (NAME=value;NAME=value), when the program ends (close-on-exit: always, success, never), columns and rows (0 = default), open as (startup: windowed, maximized, fullscreen), title, icon, tab colour, font (default Monospace 11), colour scheme, cursor (block, bar, underline), background opacity (20 to 100, default 100), background picture (background-image, a path), picture fit (cover, contain, stretch, center, tile) and picture strength (0 to 100, default 40), padding (0 to 40, default 4), copy on select (default off) and allow programs to set the clipboard (osc52, default on) and tell me when they do (osc52-notice, default on) and show pictures (images, default on). See term.toml(5) and dkde-term(1).


## Keyboard, Mouse, Sound, Bluetooth and Language
Keyboard: **Common layouts** and **Layout (press Enter to apply)** (several layouts separated by commas, for example `us,de` or `us(dvorak)`; a bad name is refused with "That is not a keyboard layout"), written to compositor.toml [input] layout in a DKDE session, or to labwc's `environment` file (XKB_DEFAULT_LAYOUT) under labwc; **Input method** (panel.toml [session] input-method: auto, fcitx5, ibus, off; applies from the next sign-in).

Mouse & touchpad: **Pointer size** (the same setting as under Accessibility) and **Pointer theme** (any installed one, or added from a folder into ~/.icons; dkde.toml [appearance] cursor-theme) are here with the speed and scrolling settings, and so are **Shake to find the pointer** and **Largest size when shaken** (compositor.toml [input] shake_to_find and shake_size).

Appearance: beside **Theme**, **Add folder…** installs a theme folder (such as one made with **dkde-theme new**) and **Add file…** a packed one, as **dkde-theme install** does, and chooses it.

Accessibility: **Text size** (75 to 250 percent), **Pointer size** (0 to 96 pixels; 0 keeps the system's), **High contrast**, **Reduce motion**, **Always show the focus ring** and a button for the on-screen keyboard (dkde-osk(1)): dkde.toml [accessibility]; DKDE programs follow at once. The keyboard page also has the on-screen keyboard's layouts, key height and a button that opens the folder for custom layouts.

Mouse & touchpad: **Pointer speed** (-1 to 1; default 0.4), **Natural scrolling** (default off), **Tap to click** (default on), **Shake to find the pointer** (default on; compositor.toml only): compositor.toml [input] pointer_speed, natural_scrolling, tap_to_click; under labwc, the libinput entries of ~/.config/labwc/rc.xml (a one-time backup is kept and labwc is asked to reload). Under dkde-wm (X11) the page offers only **Shake to find the pointer** and says the other pointer settings belong to the X server.

Terminal shortcuts (Apps; also the button under Terminal): one row per dkde-term action with its key. **Change...** then press the new keys (a key that types a character needs Ctrl, Alt or Super as well; function keys can stand alone; a key another terminal action has is refused), **Switch off** frees the key for the program in the terminal (writes `""`), **Reset** restores the default, **Reset all** restores every one. Changes are written to term.toml [shortcuts] by Apply and are read by terminal windows opened afterwards. See term.toml(5).

Keyboard shortcuts: lists DKDE's shortcuts; **Change...** then press the new keys (a key already used by another entry is refused), **Reset** restores the default. In a DKDE session the changes go to compositor.toml [keys] and apply at once; under labwc to rc.xml, and a button takes over labwc's own shortcuts so they can be changed here.

Sound: **Volume** and **Mute** of the default output, and pickers for the default output and input device with a speaker test, through `wpctl` (PipeWire) or `pactl` (PulseAudio); the page says "No working sound control found" with the package to install when neither answers.

Bluetooth: needs BlueZ (`bluetoothctl`) and bluetoothd. The adapter switch, **Scan for devices** (10 seconds), Pair, Connect, Disconnect and Remove per device; a device that needs a PIN is not supported.

Language & region: **Language** (LANG) and the formats for dates (LC_TIME), numbers (LC_NUMERIC), currency (LC_MONETARY), paper (LC_PAPER) and measurements (LC_MEASUREMENT), each chosen from the UTF-8 locales that `locale -a` lists. The first entry removes the key ("System default", "Same as the language"). Written to ~/.config/locale.conf, which dkde-session reads at sign-in, so it needs no password and applies from the next sign-in; the system default is untouched. Changing LANG also sets LANGUAGE.

For developers: **Log level** (developer.toml [developer] log-level: default, error, warn, info, debug), **Keep log files** (log-files: write each program's log to the state folder, see DKDE_LOG_FILE), **GLib debug messages** (glib-debug) and the **GTK inspector shortcut** (Ctrl+Shift+I or Ctrl+Shift+D in any GTK program: GTK's own setting). **Detailed logging for one part** has a switch each for the pointer, keyboard layouts, windows, compositing, the Start menu and the login screen (debug-areas): running programs follow within a few seconds; turn on **Keep log files** to have the lines saved. Environment variables still win over the file. Programs started afterwards read the choices.

About: shows the computer name and model, the system and its version (from os-release), processor, memory, swap, graphics adapters, displays, storage, firmware, session type and the DKDE version, with a **Copy** button for a report. It reads only.


## Files (--page files)
The Files page (--page files) holds what files.toml holds: **Show hidden files** (also Ctrl+H in Files), **View**, **Sort by**, **Show EFI and recovery partitions** (off; dkde-files then lists those unmounted partitions of internal disks in its sidebar), the **Sidebar folders** (add or remove), the three **Right-click menu** lists and **Your own menu commands** (adding one puts it at the end of the file menu). Changes are written at once and an open Files window follows them. See files.toml(5).

## Default apps (--page defaults)
The Default apps page (--page defaults) chooses the web browser, email program (the handler of mailto: links; DKDE has none of its own, so it is empty until one is chosen or found), file manager, text editor, image viewer, PDF viewer and terminal. A choice is written to ~/.config/mimeapps.list (the terminal to [default-apps] in dkde.toml). Until something is chosen, the DKDE session uses the programs of DKDE (dkde-files, dkde-edit, dkde-view, dkde-pdf, dkde-term) through the file dkde-mimeapps.list in the applications directory of the data directories, which GLib reads for XDG_CURRENT_DESKTOP=dkde. There is no DKDE web browser, so none is preset.


# EXIT STATUS
0
: Normal exit, and after **--help** or **--version**.

2
: Unknown option.

Other non-zero
: The application framework could not start (for example no display); GTK's message is on standard error. A failed change is shown in the window and is not an exit status.

# ENVIRONMENT
DKDE_COMPOSITOR_CONFIG
: Path of the compositor.toml to edit instead of ~/.config/dkde/compositor.toml (used when testing).

XDG_CONFIG_HOME, HOME
: Where ~/.config is.

XDG_DATA_DIRS, DKDE_DATA_DIR
: Where the shipped default configuration files are found (DKDE_DATA_DIR replaces the search).

DKDE_LOG, DKDE_LOG_FILE
: Logging, as for every DKDE program (see dkde-help(1)); the For developers page sets the same choices in a file.

DKDE_SESSION_COMPOSITOR
: Set by dkde-session to say which window system runs (DKDE compositor, dkde-wm or labwc); it decides which pages show the DKDE-compositor options. Unset counts as labwc.

PATH
: The helper programs named under each page are looked up here.

# FILES
~/.config/dkde/dkde.toml, panel.toml, term.toml
: The files edited by the staged pages. Missing keys use the shipped defaults; a malformed file is reported and left alone. See dkde.toml(5), panel.toml(5), term.toml(5).

~/.config/dkde/compositor.toml
: Edited at once by Windows, Effects, Keyboard, Mouse, Shortcuts and the Taskbar desktop count; only the lines of the changed keys and the `[[rules]]` blocks are touched. See compositor.toml(5).

~/.config/dkde/session.conf
: `compositor=` and `type=` lines for the window system; other lines are kept.

~/.config/dkde/display.sh
: Written by the Display page; run at login by the session's autostart to restore the arrangement (wlr-randr on Wayland, xrandr on X11).

~/.config/dkde/greeter.toml, /etc/dkde/greeter.toml
: Working copy and applied login-screen settings. See greeter.toml(5).

~/.config/dkde/developer.toml, ~/.config/dkde/store.toml
: Developer choices; (store.toml is read by dkde-store(1)).

~/.config/locale.conf
: Language and region (read by dkde-session).

~/.config/mimeapps.list
: Default apps.

~/.config/labwc/rc.xml, ~/.config/labwc/environment
: labwc files, only in a labwc session; a one-time backup is kept before the first edit.

~/.local/state/dkde/window-geometry
: Remembered window sizes and places (delete it to forget them).

~/.cache/dkde/feeds/ID.ics
: The last downloaded copy of each online calendar; private to the user and safe to delete.

/etc/systemd/logind.conf.d/50-dkde.conf (or /etc/elogind/logind.conf.d/50-dkde.conf)
: Lid and power-button actions (HandleLidSwitch, HandleLidSwitchExternalPower, HandlePowerKey); removed when every choice is the system default; logind is told to reload (SIGHUP).

/etc/apk/repositories, /etc/dhcpcd.conf, /etc/localtime, /etc/timezone
: System files changed by Software sources, the no-NetworkManager fixed address and Date & time, always through the padlock.

$XDG_DATA_DIRS/dkde/style.css
: The stylesheet shared by every DKDE program. Anything in it can be overridden in ~/.config/dkde/style.css.

# EXAMPLES
Open the settings:

    dkde-settings

Open straight on the network page:

    dkde-settings --page network

Open a category (its list of pages):

    dkde-settings --page devices

Hand-edit instead: every page writes plain TOML you can change in an editor (see the *.toml(5) pages); `dkde-setup --write-config` writes complete files with every default (dkde-setup(1)).

# DIAGNOSTICS
Cannot save the settings
: "A settings file could not be written. Your changes are still pending." Check that ~/.config/dkde exists, is writable and has free space; press Apply again.

The settings file could not be read, so nothing was changed
: A file of the page (compositor.toml, session.conf, a labwc file) exists but could not be read; the page names the file and error. Nothing was written. Fix permissions and try again.

Cannot edit the compositor settings / Cannot write the session choice
: The write failed; the path or error is shown.

Malformed TOML in dkde.toml, panel.toml or term.toml
: The file is left untouched and every change fails until it is repaired; the program logs the file, line and column (see DKDE_LOG=warn).

The change could not be made
: A privileged command failed (wrong password, sudo not permitted, a tool missing). The tool's message follows.

dkde-settings: unknown option 'X'
: Standard error, status 2.

# SECURITY CONSIDERATIONS
The padlock password is held in memory only, in a page of its own that is locked into RAM (never written to swap) and left out of dumps, passed to sudo on standard input and wiped afterwards (if the system will not give such a page, the padlock stays shut instead); there are three attempts per password dialog. The two quick questions put to sudo ("does this need a password", "is this password right") are ended after 30 seconds if sudo does not answer; the command itself may run as long as it takes. A process that holds a typed password is made non-dumpable and writes no core file, and anything a command prints that holds the password is blanked (**\*\*\***) before it is shown or logged. Administrator changes run fixed commands whose arguments are passed as separate words (not through a shell), with the exception of a few small scripts for the time zone, the clock and account creation that receive their values as positional arguments. Configuration is read and written with the permissions of the logged-in user; the online-calendar link is a secret kept in dkde.toml, so keep the file private on a shared computer. A Wi-Fi password is sent to nmcli on its standard input and kept by NetworkManager, not by dkde-settings.

# CONCURRENCY AND ATOMICITY
Writes to the TOML files are read-modify-write under an advisory lock and are completed by an atomic rename, so two DKDE programs saving different keys do not lose each other's change and a power cut cannot leave half a file.

# COMPATIBILITY
Linux with GTK 4, on Wayland or X11. Many pages need an external tool, and say which package to install when it is missing: NetworkManager (nmcli) or wpa_cli, bluetoothctl (BlueZ), wpctl or pactl, CUPS (lpadmin and friends), wlr-randr or xrandr, a lock program (swaylock, gtklock or waylock), brightnessctl for dimming, systemd-logind or elogind for lid and power button, sudo for the padlock. Users and groups come from /etc/passwd and /etc/group (not LDAP).

# LIMITATIONS
- `--page=ID` is refused with exit status 2 (use `--page ID`).
- The Display page's description in the list mentions the night light, but the page has no night-light control.
- Accounts from the network (LDAP) are not listed; hidden Wi-Fi and creating wired profiles are not offered.
- Settings under labwc are limited to labwc's own files; Effects are unavailable there.
- A running program that does not watch its file must be restarted (the page says so where known).

# TROUBLESHOOTING
A control is greyed out
: It needs the administrator: click the padlock and give your password (the account must be allowed to use sudo).

A change did not take effect
: Staged pages need **Apply**. Under a labwc session, DKDE-compositor options do nothing. Some settings say "next sign-in".

A page says a tool is missing
: Install the package it names, then open the page again.

The window opens on the wrong page
: Use `--page ID` with a space, and an identifier from PAGES.

# SEE ALSO
dkde-panel(1), dkde-term(1), dkde-setup(1), dkde-store(1), dkde-help(1), dkde-compositor(1), dkde-greeter(1), dkde-calendar(1), dkde-polkit-ui(1)

# AUTHOR
DKDE contributors.

# COPYRIGHT
Copyright DKDE contributors. SPDX-License-Identifier: GPL-2.0-or-later

# AVAILABILITY
Source code: https://github.com/BearzRobotics/dkde

Releases: https://github.com/BearzRobotics/dkde/releases

Issue tracker: https://github.com/BearzRobotics/dkde/issues

# VERSION
This manual describes dkde-settings as of DKDE 0.3.9-rc31 (with later unreleased changes).
