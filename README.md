# dkde

A small Wayland desktop shell with the layout of classic Windows: taskbar,
Windows 7 style start menu, and a matching set of apps. Written in Zig on
GTK4 (no libadwaita). It runs on DKDE's own Wayland compositor
(`dkde-compositor`), or on X11 with DKDE's own window manager (`dkde-wm`).
[labwc](https://labwc.github.io/) is the backup compositor and is being phased
out: support stays until the new compositor has had real use, and **new features
come to `dkde-compositor` and `dkde-wm` only**. See `ai/DKDE-SPEC.md` for the
design.

The compositor also offers optional, Compiz-style desktop effects (window rules and tab groups, Scale and Expo
overviews, an Alt+Tab switcher with previews, animations, and with the GLES renderer colour filters, a magnifier,
wobbly windows, blur, a desktop cube and more), all off until switched on in Settings > Effects; see
`src/compositor/README.md`. On X11, `dkde-wm` has everything that needs no compositing and `dkde-xcomp`, our own compositing manager
(`src/xcomp`), adds opacity, fades, blur, the cube, filters, zoom, lens and more (Scale, Expo and the switcher
are Wayland only).

| Binary | What it is |
|---|---|
| `dkde-remote` | The whole desktop from another machine, through SSH (optional, off until run) |
| `dkde-panel` | Taskbar, start menu, clock, wallpaper |
| `dkde-term` | Terminal with tabs and split panes (DKTermCore) |
| `dkde-files` | File manager: tabs, search by name with wildcards (here or in subfolders), archives, terminal panel |
| `dkde-settings` | Settings |
| `dkde-edit` | Text editor |
| `dkde-help` | Help viewer: DKDE's documents and the system's man pages, in tabs |
| `dkde-pdf` | PDF viewer: tabs, search, text selection, links, bookmarks, highlights, notes, form filling, stamps and watermarks, and organising pages |
| `dkde-charmap` | Character map: every assigned Unicode block with names, search, and private-use fonts such as Rosquin Glyphs and RE_iO Script |
| `dkde-clock` | Stopwatch, timer, alarm |
| `dkde-store` | Software: find, install and remove apps (apk, apt and Flatpak), and update firmware through fwupd |
| `dkde-calendar` | Calendar with events, notes and liturgical calendars |
| `dkde-color` | Colour mixer |
| `dkde-parted` | Partitions: tables, partitions, formatting, mounting |
| `dkde-hex` | Hex editor: files, disks and process memory, Kaitai Struct and ImHex formats |
| `dkde-calc` | Calculator |
| `dkde-view` | Image viewer |
| `dkde-tasks` | Task Manager |
| `dkde-snip` | Screenshots |
| `dkde-setup` | First-run check and fixes |

## Trying the hex editor's disk mode safely

`dkde-hex` opens disks read-only; writing and cloning are separate, confirmed steps that change the device. Try them on an image file first (`dkde-hex --device` takes a device, so use a loop device on a scratch image) and never on a disk you need.

## Trying the partition tool safely

`dkde-parted` changes disks, so test it first on a machine you do not care about.
Run `sudo dkde-parted --selftest /tmp/dkde-selftest.img`: it exercises every filesystem
whose tools are installed on a scratch image file (no disk is touched) and prints
pass or FAIL per step. It creates that file and removes it afterwards, and refuses a
path where anything already exists. Every apply is also written to `~/.local/state/dkde/parted.log`.

## Theming

One stylesheet and `dkde.toml` (dark mode, accent colour, font) style every program; you can override anything in `~/.config/dkde/style.css`. See [docs/theming.md](docs/theming.md).

## Screenshots

![The desktop: Files and the terminal, with the taskbar, desktop switcher and system area](docs/screenshots/desktop.png)

![The start menu](docs/screenshots/start-menu.png)

![Settings, in the style of Windows 11](docs/screenshots/settings.png)

Taken in a nested labwc session during development, so the icons and the
folders shown are whatever was on that machine.

## Dependencies

### Toolchain

| What | Version | How |
|---|---|---|
| Zig | **0.17.1** exactly (`.minimum_zig_version` is the floor; `packaging/build.sh` enforces exactly 0.17.1; upgrading is a deliberate, separate change) | `zvm`: `curl https://www.zvm.app/install.sh \| bash`, then `zvm i 0.17.1` |
| git, curl | any | apt |
| pkg-config | any | apt |

### System libraries (build and run)

Ubuntu 26.04 package names:

```
sudo apt install libgtk-4-dev libgtk4-layer-shell-dev libwayland-dev libxcb1-dev \
    libarchive-dev wayland-protocols pkg-config git curl \
    libwlroots-0.19-dev libwayland-bin libxkbcommon-dev libpixman-1-dev libinput-dev \
    libgles-dev libegl-dev libx11-dev libxtst-dev libssl-dev libxcb-composite0-dev libxcb-damage0-dev libxcb-randr0-dev libxcb-shape0-dev libxcb-xfixes0-dev libxcb-xinput-dev libpango1.0-dev
```

| Library | Used for |
|---|---|
| GTK 4 (and its chain: GLib, GIO, Pango, Cairo, HarfBuzz, gdk-pixbuf, Graphene) | Every app |
| gtk4-layer-shell | Panel, start menu, wallpaper surfaces |
| wayland-client, wayland-protocols | Taskbar, screenshots |
| wlroots 0.19 or 0.20, wayland-scanner, xkbcommon, pixman, libinput, GLESv2, EGL | dkde-compositor (leave it out with `-Dcompositor=false`) |
| libxcb (randr, shape, xfixes, xinput), xkbcommon, cairo, pango | dkde-wm, the X11 window manager (leave it out with `-Dwm=false`) |
| fontconfig, HarfBuzz | dkde-pdf: finding a font to embed, and shaping Hebrew, Arabic and the like in ebooks (GTK uses both too, and its development package brings these files) |
| libarchive (3.x) | Archives in the file manager: browsing, extracting and creating zip, tar, 7z, rar, iso and more. At run time it needs the library (`libarchive13`) and, for each format, its compression libraries, which a normal libarchive package already depends on |

### Run-time programs and data

```
sudo apt install shared-mime-info papirus-icon-theme labwc    # labwc: only for the backup
```

| Package | Why |
|---|---|
| labwc (0.9.3 or newer, optional) | The backup compositor, being phased out; the default, dkde-compositor, is built with dkde. If used, it must offer `wlr-layer-shell`, `wlr-foreign-toplevel-management` and `wlr-screencopy`; `ext-workspace-v1` (virtual desktops) and `wlr-virtual-pointer` (scrolling screenshots; on X11 the XTEST extension does it) are used when present |
| dksh (0.14.0 or newer) | Runs the scripts dkde installs: `dkde-session`, `dkde-run`, `dkde-reload`, `dkde-seatd` and the greeter scripts (`#!/usr/bin/dksh`). The login session reads `/etc/dksh/profile.dksh` for its `PATH` and locale, and falls back to `/etc/profile` where there is none |
| shared-mime-info | Content types for the file manager and Open With |
| papirus-icon-theme | Fallback icons (Fluent ships with dkde) |

### Optional

| Package | Why |
|---|---|
| `webp-pixbuf-loader` | WebP images in the viewer and wallpaper |
| `librsvg2-common` | SVG images in the viewer and wallpaper |
| `wireplumber` (provides the `wpctl` command) | Volume control on PipeWire systems |
| `pulseaudio-utils` (provides `pactl`) | Volume control on PulseAudio, and on WSL |
| `tmux`, `vim`, `htop` | Only to try the terminal with real programs |

Many more optional programs unlock features (network, Bluetooth, printers,
display settings, notifications, login screen); see "Recommended software"
below for the full list and one install command.

### Optional features at a glance

| Feature | What you need |
|---|---|
| Partition tool `dkde-parted` | `util-linux` (`lsblk`, `mount`), `parted` and `sudo`; for formatting, the tools of each filesystem you want: `e2fsprogs`, `xfsprogs`, `btrfs-progs`, `dosfstools` (+ `fatresize`), `exfatprogs`, `ntfs-3g`, `f2fs-tools`, `jfsutils`, `reiserfsprogs`, `nilfs-tools`, `udftools`, `hfsprogs`. A filesystem is offered only when its tools are installed |
| Run as administrator (file manager, Settings) | `sudo` |

### Fetched by `zig build` (pinned by hash in `build.zig.zon`)

| Package | Source |
|---|---|
| toml-zig, xml-zig, dkman (which brings md-zig, gtroff-zig and regex-zig), pdf-zig, yaml-zig, DKTermCore | GitHub releases of BearzRobotics' own libraries (TOML, XML, YAML, man pages, PDF, terminal core) |
| zig-gobject (GTK bindings) | Ghostty's build of zig-gobject (`deps.files.ghostty.org`, from ghostty-org/zig-gobject), the same bindings Ghostty uses |
| zig-wayland | `deps.files.ghostty.org`, from ifreund/zig-wayland |
| pdfrender-zig | `github.com/BearzRobotics/pdfrender-zig` releases: draws PDF pages |
| z2d (2D drawing, MPL-2.0) | `deps.files.ghostty.org`, from vancluever/z2d: draws the Windows PDF pages |
| ebook-zig 0.1.0-rc.9 | `github.com/BearzRobotics/ebook-zig` releases: ebooks and comics |
| libghostty-vt | Ghostty tag `v1.4.0` (needs Zig 0.17.1), through DKTermCore |

Vendored in the repo: `third_party/zigimg` (image decoding, MIT, 0.1.0) and `protocols/` holds the protocol XML files that
`wayland-protocols` does not ship or the build must not depend on:
`wlr-foreign-toplevel-management` (taskbar), `wlr-screencopy` (screenshots),
`wlr-virtual-pointer` (scrolling screenshots, `dkde-pointer`),
`ext-workspace-v1` (virtual desktops), `ext-idle-notify-v1` (idle timeouts) and
`virtual-keyboard-unstable-v1` (`dkde-pointer` key presses).

There is no init-system, systemd, logind or libadwaita dependency, and X11 is only
needed for the optional X11 session (`dkde-wm`, libxcb); there is no D-Bus
*library* dependency: notifications and the system tray use GIO's own GDBus
when the session has a D-Bus session bus, and are simply off without one.

## Recommended software (everything working)

dkde runs with only the packages in "Run-time programs and data" above, but
several features drive other programs and simply stay hidden or say what is
missing when those are absent. This one command installs everything dkde can
use, on Ubuntu 26.04 (every name below was checked against the Ubuntu package
index):

```
sudo apt install \
    labwc xwayland wl-clipboard seatd dbus greetd swaylock \
    shared-mime-info papirus-icon-theme webp-pixbuf-loader librsvg2-common \
    fonts-noto-core fonts-noto-color-emoji \
    pipewire pipewire-pulse pipewire-bin wireplumber pulseaudio-utils \
    wpasupplicant dhcpcd iproute2 bluez rfkill brightnessctl \
    cups cups-client cups-filters \
    gvfs gvfs-backends gvfs-fuse libmtp-common udisks2 libarchive13t64 chrony sudo passwd \
    ca-certificates openssh-client ocrmypdf util-linux qt6ct gnome-online-accounts-gtk \
    git curl tar parted e2fsprogs dosfstools exfatprogs xfsprogs btrfs-progs ntfs-3g \
    f2fs-tools jfsutils reiserfsprogs nilfs-tools udftools hfsprogs fatresize \
    tmux vim htop
```

| Feature | Packages | Without them |
|---|---|---|
| Desktop, session | `dkde-compositor` (or `dkde-wm` on X11; see below for building them), `xwayland` (X11 apps), `seatd` (device access without logind) | no desktop |
| Clipboard for terminal programs | `wl-clipboard` (`wl-paste`, `wl-copy`) | programs that fetch the clipboard themselves may use an X11 tool, which dkde-compositor refuses unless an X11 window has the keyboard; a right click in Claude Code then pastes something other than what you copied |
| Backup compositor (being phased out) | `labwc` | used if `dkde-compositor` is missing or fails to start |
| Login screen | `greetd` (then see `data/greetd/`, `data/pam/` and "Init systems" below) | log in on a tty and run `dkde-session` |
| One program without a desktop | `dkde-compositor`, then `dkde-run PROGRAM` on a console | not available |
| Remote desktop over SSH (`dkde-remote`) | `wayvnc` (Wayland), `x11vnc` (X11); **not** in the command above: add them only if you want remote access | `dkde-remote` says which is missing; nothing listens |
| Notifications, system tray | `dbus` (provides `dbus-run-session`, which `dkde-session` uses) | both are off; the panel logs it |
| Sound: volume, devices, test tone | `pipewire`, `pipewire-pulse`, `wireplumber` (`wpctl`), `pipewire-bin` (`pw-play`), or `pulseaudio-utils` (`pactl`, `paplay`) | the Sound page and quick-settings volume say what to install |
| Network | `network-manager` (`nmcli`): full page with Wi-Fi, saved connections and a connection editor. Otherwise `wpasupplicant` (`wpa_cli`), `dhcpcd`, `iproute2` (`ip`), `rfkill` (Wi-Fi, plus a fixed IPv4 address written to `/etc/dhcpcd.conf`) | Network page and Wi-Fi tile hidden. The wpa_cli path needs `data/wpa_supplicant.conf` (wheel group control socket) |
| Online accounts (optional) | `gnome-online-accounts` (the GOA service) and `gnome-online-accounts-gtk` or `gnome-control-center` to add accounts | Settings lists the accounts and offers Google calendars for dkde-calendar; without them only `.ics` links are available. Nothing runs until you add an account |
| Bluetooth | `bluez` (`bluetoothctl`) | Bluetooth page and tile hidden |
| Airplane mode | `rfkill` | tile hidden |
| Brightness | `brightnessctl` (otherwise dkde writes the backlight in sysfs, which needs permission) | slider hidden on machines with no backlight |
| Lock screen | `swaylock` (or `gtklock`, `waylock`) on Wayland, `xsecurelock` (or `i3lock`, `slock`, `xlock`) on X11; dkde runs one you install, it has no lock screen of its own | no Lock item and no idle lock |
| Idle screen off | a compositor with `wlr-output-power-management` (dkde-compositor, labwc), or else `wlr-output-management` | screen-off timeout does nothing |
| Display settings | a compositor with `wlr-output-management` (labwc, dkde-compositor) on Wayland, RandR on X11; no extra tool | Display page says what is missing |
| Printers | `cups`, `cups-client`, `cups-filters` | Printers page says what to install |
| Phones and cameras in Files (Android MTP, PTP, iOS) | `gvfs-backends`, `libmtp-common` (udev rules), `gvfs-fuse` for other programs | The Phones and cameras sidebar section is hidden. The phone must be unlocked and set to File transfer |
| Servers in Files (sftp, ftp, smb) | `gvfs`, `gvfs-backends` (sftp, ftp), `gvfs-smb` or `smbclient` as your distribution splits them | File > Connect to Server says what to install; the Network sidebar section is hidden |
| Mounting removable drives (Files) | `udisks2` (optional; some distributions name it `udisks`) | drives are still listed (with `lsblk`); mounting them asks for the administrator password |
| Taking ownership of a drive you cannot write to (Files) | `udisks2` 2.10 or newer, and a polkit agent | not offered |
| Date and time | `chrony` (clock sync; use `ntpd`, `chronyd` or `systemd-timesyncd`, whichever your system has) | the clock is only as right as you set it |
| Images, icons, fonts | `webp-pixbuf-loader`, `librsvg2-common`, `papirus-icon-theme`, `fonts-noto-*` | missing formats and glyphs |
| Typing Chinese, Japanese, Korean | `fcitx5` or `ibus`, with its engine for the language | only keyboard layouts |
| Elevated actions, user and group management | `sudo`, `passwd` (provides `useradd`, `usermod`, `userdel`, `chpasswd`, `groupadd`, `groupdel`, `gpasswd`; installed by default on Ubuntu) | the admin-password dialog and the User page cannot work |
| Online calendars (https), Google calendars | `ca-certificates` (the system root certificates; without them every https request fails) | the update fails with a certificate message |
| sftp:// in Files | `openssh-client` (with gvfs-backends) | Connect to Server says what to install |
| OCR in the PDF viewer | `ocrmypdf` (and the Tesseract language data it needs) | the OCR item says what to install |
| Suspend (Power page, Start menu) | `loginctl` (logind or elogind), else `systemctl`, else `zzz` | no sleep timeout or Sleep item |
| Task Manager: Services, Startup | systemd (`systemctl`, `journalctl`) or dinit (`dinitctl`) | those pages are empty or say what is missing |
| Process disk priority (Task Manager) | `util-linux` (`ionice`; also `lsblk`, `losetup`, `mount`, `umount`, `mkswap`) | the item fails with a message |
| Qt programs matching the theme | `qt6ct` (and `qt5ct`; `kvantum` adds a style); dkde writes their configuration whenever the appearance changes | Qt programs use their own look |
| Try the terminal | `tmux`, `vim`, `htop` | none |

## Init systems and other distributions

dkde does not depend on any init system, libc or distribution. It is a set of
ordinary programs plus the `dkde-session` script, and runs the same under
dinit, systemd, SysV init (Slackware, LFS) or no service manager at all
(log in on a tty and run `dkde-session`). The reference platform is musl with
dinit; glibc and systemd work too. Only the optional services below need
starting, and only for the features that use them.

| Init | Service files in this repo | Notes |
|---|---|---|
| dinit | `data/dinit.d/`: `greetd`, `seatd`, `dbus`, `wpa_supplicant`, `bluetooth`, `cupsd` | copy to `/lib/dinit.d/`, then `dinitctl enable <name>` |
| systemd | `data/systemd/greetd.service` | the other services (bluez, cups, dbus; wpa_supplicant and dhcpcd for Wi-Fi) come with their distribution packages; logind provides seats, so no seatd |
| SysV init | `data/sysvinit/greetd`, `data/sysvinit/seatd` | Slackware: install as `/etc/rc.d/rc.greetd` and `rc.seatd`; LFS/BLFS: `/etc/rc.d/init.d/` and link into your runlevel. Slackware and BLFS already have scripts for dbus, bluez and cups |
| any | `data/pam/greetd` | greetd needs a PAM service named `greetd`; the file shows the Debian and the `system-auth` (Slackware, LFS) forms |

Which services you need:

- **greetd** and **seatd** (or elogind/systemd-logind): only for a graphical
  login. Without them, run `dkde-session` from a tty. From a terminal that draws kitty graphics
  (kitty, dkconsole) and has no seat, `dkde-session --inline` draws the desktop inside the terminal.
- **dbus system bus**: BlueZ needs it. dkde's own session
  bus comes from `dbus-run-session`, which `dkde-session` uses when present.
- **NetworkManager (or wpa_supplicant and dhcpcd), bluetoothd, cupsd**: only for the Network, Bluetooth and
  Printers pages and quick settings.

`dkde-setup` recognises logind and elogind (it looks for `/run/systemd/seats`)
and skips the seat-group check when one is running.

**Packages on other distributions.** The apt command above is Ubuntu-specific
(and the only names I verified). Everywhere else, install the *programs* the
table lists by their command names: `labwc`, `wpa_cli`, `ip`,
`bluetoothctl`, `rfkill`, `brightnessctl`, `wpctl` or `pactl` (and `pw-play`
or `paplay`), `lpstat`/`lpadmin`/`lpoptions`/`lp`, `dbus-run-session`,
`sudo`, plus `greetd` and `seatd` for a graphical login. Build-time you need
GTK 4, gtk4-layer-shell, the Wayland client library and Zig 0.17.1.

**musl.** The libc calls dkde makes directly (`openpty`, `__errno_location`,
`program_invocation_short_name`) link and run against musl. A full build and
run on a musl system has not been done by me: check that your GTK 4 and
gtk4-layer-shell build there.

**Groups without logind or polkit.** Without logind (systemd-logind or elogind) or polkit, several
features need your user in a few groups (`audio`, `netdev`, `plugdev`,
`bluetooth`, `lpadmin`, plus `video` and `input` for the session) and the
services above running. `dkde-setup` checks the groups and offers the one
`usermod` command that adds the missing ones (log out and in afterwards).

## Build

```
zig build                 # all binaries into zig-out/bin, with dkde-compositor and dkde-wm
zig build test            # unit tests
zig build install --prefix /usr
```

(For everyday use, build with `-Doptimize=ReleaseSafe`, or `-Doptimize=ReleaseSmall` for the smallest binaries on very old machines; see "Install" below.)

`dkde-compositor` is built for wlroots 0.19; add `-Dwlroots=0.20` for 0.20. `-Dcompositor=false` and `-Dwm=false` leave out it or `dkde-wm`, with the libraries they need. `-Dapp=compositor` and `-Dapp=wm` build just them.

Release builds drop debug information from the programs (all of them together are about 13 MB with `-Doptimize=ReleaseFast`; they were 134 MB with it). `-Dstrip=false` keeps it, for `perf` or a debugger. Debug builds always keep it.

Debug builds still compile libghostty-vt with `ReleaseFast`; in Debug mode it
checks itself on every linefeed and is far too slow.

## Install

This puts dkde on your system for everyday use. (To just look at it without
installing, see "Try it without logging out" below.)

**1. Install the dependencies.** Build-time packages and Zig 0.17.1 from
"Dependencies", and whatever you want from "Recommended software".

**2. Build and install.** Use a release build: the default is a Debug build,
which is much larger and slower (the panel is 23 MB instead of 5 MB). The first
build downloads the Zig dependencies, so it needs a network connection, and
takes a couple of minutes.

```
git clone <this repository> dkde && cd dkde
zig build -Doptimize=ReleaseSafe install --prefix /usr/local     # or --prefix /usr
```

Run it as root, or with `sudo`, if the prefix is a system directory. What is
installed under the prefix:

| Path | What |
|---|---|
| `bin/dkde-*` | The programs: `dkde-panel`, `dkde-term`, `dkde-files`, `dkde-settings`, `dkde-edit`, `dkde-calc`, `dkde-parted`, `dkde-hex`, `dkde-view`, `dkde-tasks`, `dkde-snip`, `dkde-setup`, `dkde-greeter`, and the session scripts `dkde-session`, `dkde-greeter-session`, `dkde-greeter-start` (`dkde-pointer` is a test tool you can delete) |
| `share/applications/` | Start menu entries for the apps |
| `share/wayland-sessions/dkde.desktop` | The session entry for login managers (GDM, SDDM, greetd's own menu and so on) |
| `share/dkde/` | The stylesheet, default config, example labwc files and the service files for dinit, systemd, SysV init, PAM and greetd |

dkde finds `share/dkde` through `XDG_DATA_DIRS`, whose default includes
`/usr/local/share` and `/usr/share`. With any other prefix, add
`<prefix>/share` to `XDG_DATA_DIRS` (and `<prefix>/bin` to `PATH`).

For a package (Slackware `makepkg`, an LFS package user, or your own),
install into a staging directory instead and archive that:
`zig build -Doptimize=ReleaseSafe install --prefix "$PKG/usr"`.

That includes **dkde-compositor** and **dkde-wm** (see "Build" for their options). The X11
compositing manager, `dkde-xcomp`, is optional and built on its own:
`(cd src/xcomp && zig build -Doptimize=ReleaseSafe install --prefix /usr/local)`.
`packaging/build.sh` builds and installs everything in one go
(`packaging/PACKAGING.md`).

**3. First-run check.** `dkde-session` runs `dkde-setup --once` at your first login, so this step happens by itself. To run it by hand as your normal user (or again later):

```
dkde-setup
```

Run by hand it asks before changing anything; the automatic run happens only once (it leaves `~/.local/state/dkde/setup-done`), so it never puts back what you later change or remove. It sets up your labwc autostart and keybindings, creates your Desktop,
Documents and other home folders, and prints the one command (needing root)
that adds you to the groups some features need. Log out and in after any
group change.

**4. Start it.** Any one of these:

- *From a text console*, with no login manager: log in and run
  `dkde-session`. It makes `XDG_RUNTIME_DIR` if your system does not, starts a
  session D-Bus when it can, and runs dkde-compositor (labwc if that is not
  installed or fails to start).
- *With greetd and the dkde login screen:* install `greetd` and `seatd` (or
  use elogind/systemd), copy `share/dkde/greetd/config.toml` to
  `/etc/greetd/config.toml` and `share/dkde/pam/greetd` to
  `/etc/pam.d/greetd`, then enable the greetd service for your init system
  (files in `share/dkde/`; see "Init systems"). Reboot or start the service.
- *With a login manager you already use* (GDM, SDDM, LightDM and so on):
  choose the "dkde" session on its login screen. The entry is installed by
  step 2; some login managers need a restart to notice it.

**5. Settings.** Open Settings (start menu, or `dkde-settings`) for the
look, taskbar, terminal profiles, display, network and the rest.

**Updating** is the same as installing: pull, then run the `zig build ...
install` command again and log out and in. Your settings live in
`~/.config/dkde/` and are not touched.

**Uninstalling.** Zig has no uninstall command. Delete the files listed in the
table above from your prefix (or, if you installed from a staging directory,
the files that package contains), and optionally `~/.config/dkde/`,
`~/.local/state/dkde/` and `~/.cache/dkde/`.

**Status.** I have only tested the staging step (the file list above comes from
a real `zig build install`) and running programs from the build tree in a
nested labwc. Installing under `/usr`, the login screen, and every service file
are untested on a real system, so expect to adjust paths.

## Try it without logging out

```
scripts/dev-session.sh
```

This starts dkde-compositor (or, if it is not built, labwc) in a window of your
current Wayland session, running the
panel. Click inside it, then use the Start button (or the Super key).

### WSL2 (WSLg) note

This applies only to the labwc backup. labwc is built with Xwayland support and, at startup, insists that
`/tmp/.X11-unix` has the sticky bit. The Wayland session does not use X11, but on WSLg the
directory lacks the bit and labwc exits. The script works around this with a
private mount namespace, **which makes `sudo` fail inside the nested session**
(setuid programs cannot work in it).

To avoid the workaround, run this **once in a normal WSL terminal, not inside
the nested session**, and start the script again:

```
sudo chmod +t /tmp/.X11-unix
```

WSLg recreates the directory when WSL restarts, so repeat it after a restart.
On a regular Wayland-only system none of this applies.

## Handy options

- `dkde-settings --page <id>` opens Settings on a page: `appearance`,
  `taskbar`, `startmenu`, `terminal`, `keyboard`, `audio`, `mouse`,
  `defaults` or `users`.
- **Logs.** Every program logs warnings and errors to stderr. Set
  `DKDE_LOG=debug` (or `info`, `warn`, `error`) to choose how much, and
  `DKDE_LOG_FILE=auto` to also write `~/.local/state/dkde/<program>.log`
  (`dkde-session` does that by default; times are local). For GTK's own
  messages use `G_MESSAGES_DEBUG=all`. Example:
  `DKDE_LOG=debug dkde-panel 2>&1 | less`.
  Settings > System > For developers sets the same for programs started afterwards
  (`~/.config/dkde/developer.toml`, `[developer]` `log-level`, `log-files`, `glib-debug`);
  the environment variables win. With log files on, everything a program prints on
  stderr (crash traces, GTK warnings) goes to its log too, and dkde-compositor and
  dkde-wm follow the same settings. **Save report** there writes `report.txt` for bug reports.
- `dkde-pointer move 640 719 sleep 500 click` or `dkde-pointer tap super` drive the
  pointer and keyboard through the virtual-input protocols; it is a test aid for
  nested compositors (`chord ctrl+alt+t` presses a shortcut).
- Administrator actions (Settings > User, start menu > right-click an app >
  Run as administrator, Files > Open Folder as Administrator) ask for your
  password in a dkde dialog and run through `sudo`, so your account must be
  allowed to use sudo. These do not use polkit. For other programs that do,
  the session starts dkde's polkit agent (`dkde-polkit`) where `pkexec` is installed.

## First-run check: `dkde-setup`

```
dkde-setup --check     # only report (exit status 1 if something is missing)
dkde-setup             # report, then offer fixes
dkde-setup --yes       # apply the user-level fixes without asking
```

It checks the labwc `autostart`, keybindings and `environment`, that the
dkde programs and desktop entries are installed, the icon theme, and (when
relevant) the WSL `/tmp/.X11-unix` permission, seat groups on systems
without logind, the device and service groups (`audio`, `netdev`,
`plugdev`, `bluetooth`, `lpadmin`; only those that exist on your system), and
a login-manager session entry. It also creates the standard home folders
(Desktop, Documents, Downloads, Music, Pictures, Videos, Templates, Public)
and `user-dirs.dirs` when they are missing.

User-level fixes only touch files in your own config directory: existing
labwc files are added to, never replaced, and backed up once. Anything that
needs root is shown with the exact command and the reason, and runs only if
you answer `y`.

## Using it for real

**With the labwc backup:** example labwc files are in `data/labwc/`: an `autostart` that restarts the
panel and keybindings for Super (start menu), Print / Shift+Print
(screenshots), Ctrl+Shift+Esc (Task Manager) and virtual desktops
(Ctrl+Alt+Left/Right to switch, add Shift to carry the window along), Ctrl+Alt+T for a terminal and Ctrl+Alt+L to lock. Settings > Keyboard shortcuts changes them. dkde writes labwc's own window shortcuts (Alt+Tab, Alt+F4, Super+arrows and so on) into the same list and turns off labwc's built-in set, so every shortcut is changed in one place. The
number of desktops is under Settings > Taskbar.

For a graphical login, install `greetd` and copy `data/greetd/config.toml` to
`/etc/greetd/`; `dkde-greeter` is the login screen and `dkde-session` the
session it starts. Run the panel under a session D-Bus (`dkde-session` does
this when `dbus-run-session` is installed) to get notifications and the
system tray.

## Credits

The login screen's look (a flat dark box with the account's name and password field, a thin bar along the top) follows the greeter of Linux Mint, slick-greeter (https://github.com/linuxmint/slick-greeter; Copyright 2011-2013 Canonical Ltd, 2017 Clement Lefebvre; GPL-3.0), which itself came from Canonical's Unity Greeter. Only the idea of the layout and appearance was taken; dkde-greeter is new code, and none of slick-greeter's source or artwork is in it.

## Changes

See [CHANGELOG.md](CHANGELOG.md).

## License

Copyright (c) 2026 Dakota James Owen Keeler.

dkde is free software: you can redistribute it and/or modify it under the terms of the
GNU General Public License as published by the Free Software Foundation, either version 2
of the License, or (at your option) any later version (`GPL-2.0-or-later`). It is
distributed in the hope that it will be useful, but WITHOUT ANY WARRANTY; without even the
implied warranty of MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE. See
[LICENSE](LICENSE) for the version 2 text. Releases up to 0.3.6 were published under the
MIT License.

Libraries linked into dkde's programs include
DKTermCore (dkterm, LGPL-2.0-or-later; in dkde-term, dkde-files, dkde-edit and
dkde-settings); **pdf-zig** (in dkde-pdf and dkde-pdfcheck) and **pdfrender-zig** (in dkde-pdf), both
LGPL-2.1-or-later with the Simple Library Usage exception; their copyright notices, and a list of every compiled-in package with its version and licence, are in
[NOTICE](NOTICE), which is installed to `share/doc/dkde/`.

dkde-calendar has fonts built in that keep their own licenses
(`data/fonts/native/LICENSES.txt`). One of them, a Droid Sans Fallback subset, is under
Apache-2.0, which is compatible with version 3 of the GPL but not with version 2.

Things dkde builds on keep their own licenses: GTK 4 and gtk4-layer-shell are
dynamically linked system libraries (LGPL); libarchive (archives in the file
manager) is a dynamically linked system library (BSD-2-Clause); libghostty-vt (Ghostty) and
zig-wayland, fetched by `zig build`, are MIT, as I read their license files;
the zig-gobject package I fetched ships no license file, so check its
upstream before redistributing binaries; and the protocol XML files in
`protocols/` keep their own copyright and permission notices. The Fluent icon
theme in `icons/Fluent` is GPL-3.0 (see `icons/COPYING`); the Microsoft Fluent UI System Icons in `icons/dkde-ui` are MIT (`icons/dkde-ui/LICENSE`); the Papirus icon
theme is a separate package and is not bundled.

