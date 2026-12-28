# Packaging dkde (and building the dkrescue image)

dkde is a set of ordinary programs plus a few session files. This page is what
a package or an image build needs: where the source comes from, what to build
it with, what has to be installed alongside it, and a first-boot checklist.

Status: built and tested on glibc (Ubuntu 26.04). **Not yet built or booted
on dkrescue (musl, dinit).** Items marked *unverified* below are exactly that.

## 1. The source

Each GitHub release carries:

| File | What |
|---|---|
| `dkde-vX.Y.Z.tar.gz` | the source **and the Zig dependencies** (`zig-pkg/`, about 150 MB unpacked), so it builds with no network |
| `dkde-vX.Y.Z.tar.gz.sha256` | checksum |

The tarball unpacks to `dkde-vX.Y.Z/`. (GitHub's automatic `vX.Y.Z.tar.gz`
archive has the source only; it needs the network at build time.)

Make one yourself from a clean checkout with `scripts/make-source-tarball.sh`.

## 2. Build-time requirements

| What | Version | pkg-config module / command | Ubuntu package |
|---|---|---|---|
| Zig | **0.17.1 exactly** | `zig version` | (not in apt; from ziglang.org or `zvm`) |
| GTK 4 and its chain (GLib, GIO, Pango, Cairo, HarfBuzz, gdk-pixbuf, Graphene) | 4.12 or newer *(unverified lower bound)* | `gtk4` | `libgtk-4-dev` |
| gtk4-layer-shell | any | `gtk4-layer-shell-0` | `libgtk4-layer-shell-dev` |
| fontconfig (dkde-pdf finds fonts to embed; GTK needs it too) | any | `fontconfig` | `libfontconfig-dev` |
| libarchive (archives in the file manager) | 3.x | `libarchive` | `libarchive-dev` (run time: `libarchive13t64`) |
| libX11 and libXtst (**dkde-osk** types through XTEST) | any | `x11`, `xtst` | `libx11-dev`, `libxtst-dev` |
| xkbcommon (**dkde-osk**, the compositor, dkde-wm) | any | `xkbcommon` | `libxkbcommon-dev` |
| OpenSSL (**dkde-pdf** signatures; headers and `libcrypto`) | 3.5 or newer | `openssl` | `libssl-dev` (run time: `libssl3t64`) |
| Wayland client library | any | `wayland-client` | `libwayland-dev` |
| wayland-protocols | any | | `wayland-protocols` |
| pkg-config | any | | `pkg-config` |
| wlroots, wayland-server, xkbcommon, pixman, libinput, GLESv2, EGL, pango and cairo, `wayland-scanner` (for **dkde-compositor**; skip with `COMPOSITOR=no`) | wlroots 0.19 or 0.20 | `wlroots-0.19` or `wlroots-0.20`, `glesv2`, `egl`, `pangocairo` | `libwlroots-0.19-dev` (or the distro's), `libxkbcommon-dev`, `libpixman-1-dev`, `libinput-dev`, `libgles-dev`, `libegl-dev`, `libpango1.0-dev`, `libwayland-bin` |
| libxcb, libxcb-randr (the panel and other programs on X11, and **dkde-wm**, which also needs libxcb-shape, libxcb-xfixes and libxcb-xinput) | any | `xcb`, `xcb-randr`, `xcb-shape`, `xcb-xfixes`, `xcb-xinput` | `libxcb1-dev`, `libxcb-randr0-dev`, `libxcb-shape0-dev`, `libxcb-xfixes0-dev`, `libxcb-xinput-dev` |
| libxkbcommon, cairo, pango (for **dkde-wm**; skip with `WM=no`) | any | `xkbcommon`, `pangocairo` | `libxkbcommon-dev`, `libpango1.0-dev` |
| libxcb-composite, libxcb-damage, libxcb-xfixes, EGL and GLESv2 (for **dkde-xcomp**, the X11 compositing manager; skip with `XCOMP=no`) | any | `xcb-composite`, `xcb-damage`, `xcb-xfixes`, `egl`, `glesv2` | `libxcb-composite0-dev`, `libxcb-damage0-dev`, `libxcb-xfixes0-dev`, `libegl-dev`, `libgles-dev` |
| C compiler / libc headers | for linking only | | `build-essential` (dkrescue: LLVM/Clang) |

The compositor's optional desktop effects (colour filters, zoom, wobbly windows, blur, cube, snow) draw with GLES shaders, so it links GLESv2 and EGL; at run time they need wlroots' GLES2 renderer (Mesa; the default on real hardware) and switch themselves off with the pixman renderer.

The main `zig build` includes `dkde-compositor` (`src/compositor`) and `dkde-wm` (`src/xwm`);
`dkde-xcomp` (`src/xcomp`) is built separately. `packaging/build.sh` builds and installs all
three by default, from the same vendored `zig-pkg/`; `COMPOSITOR=no`, `WM=no` or `XCOMP=no`
leaves one out (with plain `zig build`: `-Dcompositor=false`, `-Dwm=false`). A split package can
take just those files from the stage. `WLROOTS=0.20`
picks the wlroots version, `XCB_RANDR_PREFIX=DIR` a libxcb-randr that is not
system-wide (`XCB_PREFIX=DIR` likewise for libxcb-composite, -damage and -xfixes).

The Zig dependencies are pinned by hash in `build.zig.zon` and vendored in the
tarball (the list and the versions are in `build.zig.zon`): zig-gobject (GTK
bindings), zig-wayland, toml-zig, xml-zig, yaml-zig, dkman (with md-zig,
gtroff-zig and regex-zig), pdf-zig, pdfrender-zig, ebook-zig, DKTermCore with
libghostty-vt (the terminal core, needs no C libraries), and zigimg (in
`third_party/`).

## 3. Building

```
tar xf dkde-vX.Y.Z.tar.gz && cd dkde-vX.Y.Z
packaging/build.sh check                         # tool and library check
DESTDIR=/path/to/stage packaging/build.sh install
```

Without `install`, the script only builds: the result goes to `zig-out/stage/`
inside the source tree and nothing else is written.

`packaging/build.sh` runs `zig build --release=safe -Dcpu=baseline --system zig-pkg`.
Things worth knowing:

- **`-Dcpu=baseline`** (the default of the script) produces code that runs on
  any x86-64 machine. A plain `zig build` tunes for the build machine's CPU and
  may not start on an older one. Use baseline for an image.
- **`--system zig-pkg`** disables all downloads; dependencies come from the
  vendored directory.
- **`MODE=small`** gives the smallest binaries; `safe` (default) keeps runtime
  safety checks. Both are far smaller than a plain Debug `zig build`.
- A cross build for musl: `TARGET=x86_64-linux-musl packaging/build.sh`, but
  GTK still has to be available for that target (pkg-config and a sysroot), so
  building natively inside dkrescue is simpler.
- Variables: `PREFIX` (`/usr`), `DESTDIR`, `ZIG`, `MODE`, `CPU`, `TARGET`,
  `FLAGS`, `PAM_FORM` (`system`, `debian`, or the default `auto`, which looks
  for `system-auth` or `common-auth`), `INIT` (`dinit`, `systemd`,
  `sysvinit`, `none`), `GREETD_USER`. See the top of the script.

### A .deb for Debian and Ubuntu

`packaging/build-deb.sh` builds `dist/dkde_VERSION_ARCH.deb` on the system it runs on; install it
with `sudo apt install ./dist/dkde_*.deb`. It holds the programs, data and session entries, and
nothing under `/etc`, so the current login manager stays. It needs `dpkg-dev`, the development
packages above, and dksh in `/usr/bin` on the target (dksh has no Debian package; the package
refuses to install without it).

## 4. What gets installed

| Where | What |
|---|---|
| `$PREFIX/bin/` | `dkde-panel`, `dkde-session`, `dkde-greeter`, `dkde-greeter-session`, `dkde-greeter-start`, `dkde-setup`, `dkde-idle`, `dkde-pointer`, the apps (`dkde-term`, `-files`, `-settings`, `-edit`, `-calc`, `-calendar`, `-clock`, `-color`, `-charmap`, `-parted`, `-hex`, `-snip`, `-tasks`, `-view`, `-pdf`, `-help`, `-osk`, `-store`), `dkde-wm`, `dkde-xcomp`, `dkde-compositor` |
| `$PREFIX/share/applications/` | the apps' `.desktop` files |
| `$PREFIX/share/wayland-sessions/dkde.desktop`, `dkde-labwc.desktop` | the login-manager session entries (dkde on dkde-compositor; the labwc backup) |
| `$PREFIX/share/xsessions/dkde-x11.desktop` | the X11 session entry (dkde-wm) |
| `$PREFIX/share/man/man1`, `man5`, `man7`, `man8` | the manual pages (`man dkde-term`), made from `docs/manpages/*.md` by `tools/md2roff.zig` during the build |
| `$PREFIX/share/dkde/` | defaults (`*.toml`, `style.css`), labwc config and keybindings, the service-file templates |
| `/etc/greetd/config.toml`, `/etc/pam.d/greetd` | login screen (from `packaging/build.sh install`) |
| `/lib/dinit.d/` | `greetd`, `seatd`, `dbus`, `wpa_supplicant`, `bluetooth`, `cupsd` (with `INIT=dinit`) |

Files under `/etc` that already exist and differ are never overwritten:
`packaging/build.sh install` puts its version beside them as `NAME.dkde-new`
and says so. Compare the two and merge by hand.

The per-user config (`~/.config/dkde/`, including `calendar.toml`) is created
on first use; `dkde-setup --once` runs from `dkde-session` on first login.

## 5. Run-time requirements

**Required for a desktop**

| What | Why | Command / library |
|---|---|---|
| GTK 4 runtime libraries, gtk4-layer-shell, libwayland-client | every program | |
| `labwc` 0.9.3 or newer (optional: the backup compositor, being phased out) | if used, must offer `wlr-layer-shell`, `wlr-foreign-toplevel-management`, `wlr-screencopy` (`ext-workspace-v1` and `wlr-virtual-pointer` are optional features) | `labwc` |
| `dksh` 0.14.0 or newer | the interpreter of the installed scripts (`dkde-session`, `dkde-run`, `dkde-reload`, `dkde-seatd`, `dkde-greeter-session`, `dkde-greeter-start`: `#!/usr/bin/dksh`). `dkde-session` reads `/etc/dksh/profile.dksh` (then the user's) for the login environment and falls back to `/etc/profile` and `~/.profile` where neither loads | `/usr/bin/dksh` |
| `shared-mime-info` | file types | |
| `swaylock` | locking the screen on Wayland | `swaylock` |
| an icon theme (Papirus is the default) and fonts (Noto) | icons and glyphs | |
| `dbus` | the session bus for notifications, **calendar reminders** and the tray (`dkde-session` starts one with `dbus-run-session`) | `dbus-run-session` |
| `seatd` (or elogind) | device access without logind | `seatd` |
| `greetd` | graphical login (otherwise log in on a tty and run `dkde-session`) | |
| `sudo`, `shadow`/`passwd` | run-as-administrator, user management | `useradd`, `usermod`, ... |

**GSettings schemas must be compiled.** GTK's file dialogs read GSettings, and GLib aborts the
whole program ("No GSettings schemas are installed on the system") when
`/usr/share/glib-2.0/schemas/gschemas.compiled` is missing. The image build must run
`glib-compile-schemas /usr/share/glib-2.0/schemas` after installing GTK (and again when schema
packages are added). As a safety net, every dkde program compiles the system's schemas into
`~/.cache/dkde/schemas` at start-up when none are compiled, but an image should not rely on it.

**The login screen** lists every session entry it finds in `share/wayland-sessions` and
`share/xsessions` whose program is installed (dkde, the labwc backup, dkde on X11), and
remembers the last choice in `/var/cache/dkde-greeter/last-session` (the install step creates the
folder, owned by the greeter account).

**udisks** (`udisks2` on some distributions; optional): Files mounts removable drives with
`udisksctl`. Without it, mounting asks for the administrator password. Drives are listed either way.

**Optional** (each feature hides itself or says what is missing): see
`README.md`, "Recommended software". The commands it looks for are `wpa_cli`
(wpa_supplicant), `ip`, `bluetoothctl`, `rfkill`, `brightnessctl`, `wpctl` or `pactl`,
`wlr-randr`, `lpadmin`/`lpstat` (CUPS),
`parted` and the filesystem tools, `git`/`curl`, and `wayvnc`/`x11vnc`/`ssh` for `dkde-remote`
(leave these out of default installs).

**The partition tool (`dkde-parted`)** drives command-line programs and links no
partitioning library (deliberately: libparted would mean vendoring it and its
dependencies). It needs `parted`, and util-linux's `lsblk` (with `-J`) and
`losetup` (with `-P`, for disk image files), plus `sudo` to apply changes. A
filesystem is offered only when its tools are installed (`e2fsprogs`,
`dosfstools`, `xfsprogs`, `btrfs-progs`, `exfatprogs`, `ntfs-3g`, ...).

dkde-compositor is the default Wayland compositor and dkde-wm the X11 window manager. labwc is
optional: `dkde-session` and the login screen use it only when dkde-compositor is not installed or
fails in its first ten seconds, or when it is chosen (`DKDE_COMPOSITOR`, or `compositor=labwc` in
`~/.config/dkde/session.conf`; `DKDE_GREETER_COMPOSITOR=labwc` for the login screen). Its support is
being phased out. dkde-compositor also runs Xwayland
(optional) for X11 programs. dkde-wm needs an X server (Xorg or Xvfb).

**Drives in Files:** unmounted partitions (all of them on removable drives; on internal disks, data
filesystems, without the EFI and recovery partitions unless
`[files] show-system-partitions` is set) are listed with `lsblk` and mounted on
click with `udisksctl` when it is installed, otherwise with `mount` through the administrator
password (into `/run/media/$USER/LABEL`, with `nosuid,nodev`; FAT, exFAT and NTFS are mounted owned
by the user). Unmounting also uses `udisksctl` when it is installed, and asks for the password only
when that does not manage it. NTFS needs a kernel driver (`ntfs3`) or ntfs-3g.

**With logind or elogind** running (it creates `/run/systemd/seats`; the session must be registered,
e.g. `pam_elogind`), Shut Down and Restart run `loginctl poweroff` / `loginctl reboot`: no password.

**Without logind** (dinit, SysV): the panel's Shut down and Restart run `poweroff` / `reboot` through
the administrator password dialog, since only root may. `/proc` may be mounted `hidepid`; Task Manager
then recognises dinit by `/run/dinitctl`.

**Not needed:** systemd, logind, polkit, libadwaita, X11,
a D-Bus library, cron or any init-system timers. Calendar reminders run inside
`dkde-panel`, so dinit needs no timer support.

## 6. System setup

- Create the greeter account `_greetd` (or set `GREETD_USER`), in group `video`.
- Users need these groups for full function: `audio`, `video`, `input`,
  `netdev`, `plugdev`, `bluetooth`, `lpadmin`. `dkde-setup` checks and prints
  the single `usermod` command that adds the missing ones.
- Enable services: `dinitctl enable seatd dbus greetd` (and `wpa_supplicant`,
  `bluetooth`, `cupsd` if installed). With elogind (`SEAT=logind`, chosen automatically where
  elogind is installed) there is no seatd service and greetd does not depend on it: do not run
  seatd beside elogind. greetd takes over the VT in
  `/etc/greetd/config.toml` (`vt = 1`): do not also run a getty there.
- Set `XDG_RUNTIME_DIR` (`dkde-session` creates `/run/user/$UID` or a private
  directory if nothing else does).

## 7. Low-resource notes for the image

dkde defaults to GTK's CPU renderer (`GSK_RENDERER=cairo`, set through
`[performance] renderer` in `dkde.toml`): an idle panel was about 53 MB
instead of 228 MB in testing, and it needs no GL/EGL stack on the image. Leave
Mesa out unless a GPU needs it, and set `renderer=auto` for machines that have
one. Apps allocate with plain `malloc` and nothing polls while idle.

## 8. First-boot checklist (dkrescue QEMU)

1. `packaging/build.sh check` passes inside dkrescue (Zig 0.17.1, the three
   pkg-config modules). *Unverified: GTK 4 and gtk4-layer-shell on musl.*
2. `packaging/build.sh install` finishes; `ldd $(command -v dkde-panel)` shows
   no missing libraries.
3. `dkde-session` from a tty starts dkde-compositor and the panel (taskbar, start menu).
4. `dinitctl enable seatd dbus greetd`, reboot: the greeter appears and logs in.
5. Open `dkde-term`, `dkde-files`, `dkde-settings`, `dkde-calendar`.
6. Create a calendar event with a reminder two minutes ahead; the notification
   arrives (this also tests the session bus and the panel's notification server).
7. Check `~/.local/state/dkde/*.log` for warnings (the session sets `DKDE_LOG_FILE=auto`).

Known musl questions: `openpty`, `__errno_location` and
`program_invocation_short_name` are used directly and should link; libghostty-vt
has no C dependencies; musl's locale support is minimal, so translations
and localised dates may not appear (the calendar uses its own English names).
