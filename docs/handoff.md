# Handoff, 2026-12-11

Where dkde stands, what to do next, and the rules that govern the work. Written for
whoever (person or AI) picks this up. The top section is current; the dated sections below
it are history, newest first, and what they list as waiting may since have been done.
The older `ai/HANDOFF.md` is superseded by this file.

Read `ai/AGENTS.md` (engineering standards), `docs/rules.md` (rules learned the hard way,
gathered from code comments) and `CONTRIBUTING.md` first.

## dkde-run on dkconsole VTs (2026-12-12, newest; the section below it is still the release state)

**Where it stands.** `dkde-run PROGRAM` works on a dkconsole VT of the dinit test machine
(192.168.1.157, root and test users; the owner has the password and says breaking it is fine).
Commit e4a99cb9 on master, pushed, not released. Tested with `dkde-run obs`.

**What changed (`scripts/dkde-run`).**
- Before starting the compositor it checks for a seat backend. Not nested (no `WAYLAND_DISPLAY` or
  `DISPLAY`), `LIBSEAT_BACKEND` unset or `seatd`, and no logind/elogind seat: if `/run/seatd.sock`
  (or `$SEATD_SOCK`) is missing it says to start and enable seatd and exits 1; if the socket is
  unusable it says to join the socket's group. Before this, libseat fell back to its embedded
  backend, got "Permission denied" on the tty and the compositor waited for ever.
- logind counts only when `loginctl show-session $XDG_SESSION_ID -p Seat` names a seat. A login on
  a dkconsole VT has an elogind session with an empty seat, and libseat's logind backend fails for it,
  so `/run/systemd/seats` existing proves nothing.
- Removing the private runtime folder (`/tmp/dkde-run-UID.*`) now retries for up to 10 s: the portal
  and gvfs FUSE mounts inside it go away a moment after the message bus ends, and an early `rm -rf`
  left the folder behind.

**Open.**
- Not seen on screen: both HDMI connectors read "disconnected" during the test and OBS logged
  "no outputs - creating placeholder screen". The owner should look at the monitor.
- `scripts/dkde-session` `seat_check` trusts `/run/systemd/seats` and likely has the same elogind
  no-seat gap; not touched.
- `org.a11y.Bus` fails with "Permission denied" when the portal starts it; probably the test image,
  not looked into.
- After SIGTERM, the inner shell prints "cannot create .../dkde-run-status...: Directory
  nonexistent" because the trap removes the folder first. Harmless, not fixed.
- The man page `docs/manpages/dkde-run.1.md` does not mention the seatd message.

**Testing on the machine.** It has no keyboard path from ssh to a VT. Inject a command into the
shell on a dkconsole VT with TIOCSTI (enabled there): `/root/inject.py /dev/pts/N 'cmd\n'`
(python, `fcntl.ioctl(fd, termios.TIOCSTI, ch)` per character), after `chvt N`; find the pts with
`ps -t pts/N`. Stop and start seatd with `dinitctl stop|start seatd`, and leave it started. Install a
script with `sed 's/@VERSION@/<ver>/'` then scp to `/usr/bin`. The remote login shell is not POSIX:
send commands through `sh -s`.

**Uncommitted in the tree, not from this work:** NOTICE, build.zig, src/common/appinfo.zig,
src/pdf/book.zig, src/pdf/testdata/README.md, src/pdf/testdata/comic.cbr (the PDF-viewer comic work).

## Start here (2026-12-11, after v0.3.9-rc10)

**Where it stands.** v0.3.9-rc10 is released as a pre-release (tag `v0.3.9-rc10`, source tarball
sha256 `3d360064cf8844dbbda85759ef12760cbb615b62f0ac119103ac7a03fb2d76e2`). master is the release
plus handoff commits, and is pushed. Before the tag: build, `zig build test` and
`tests/cli-contract.sh` on wlroots 0.19 and 0.20, `tests/protocols.py`, and an offline build from
the tarball. The dkbuild session was sent the link and packaging notes; no reply seen yet.

**What rc10 changed.** The restyle (below) and: taskbar drag to reorder, Super+E (Files) and
Super+I (Settings), Expo moved to Super+Shift+E, editor "Open Files in This Window", Qt window
buttons, Kvantum widgets drawn black, debug lines listed as apps and remotes, other programs'
output in dkde's logs, a compositor crash when the seat is lost, dkconsole 0.7.0-rc3, pdf-zig
0.14.0, pdfrender 0.3.0-rc.7.

**The restyle.**
- It follows the owner's Google Stitch design. Prompt: `~/dkde/design-prompt.txt`. Export (tokens,
  screen notes, HTML mockups): `/home/dakota/Downloads/dkde/`; renderings in `~/dkde/design/`.
- Tokens are in `data/style.css` and `src/common/style.zig` (light and dark). Rules for
  `window.dkde button` outrank single-class widget rules: a widget that needs its own border or
  background wants a `window.dkde button.<class>` rule (calendar cells lost their grid this way).
- Login screen themeable: `data/greeter.toml`, `/etc/dkde/greeter.toml`, `src/greeter/theme.zig`,
  per-user wallpapers in `/etc/dkde/greeter-wallpapers/` (home folders are not read, on purpose).
- Screenshots: `~/dkde/screenshots/new-look/` (dark in `dark/`).
- Task Manager keeps its icons-only side panel (`[tasks] rail-collapsed`).

**Not verified.**
- The new login screen under a real greetd (seen headless only). Keep a text console to hand.
- The restyle on real hardware and the owner's own wallpaper.
- The Qt window-button and Kvantum fixes with real Qt programs (ask the owner or dkbuild).
- Pressing Super+E and Super+I on a real session.
- The seat-loss crash fix (seen on the owner's laptop only).

**Left out of the mockups** (not asked for again; build only if the owner wants them): keyboard
layout and accessibility indicators on the login screen; install percentage, size and Cancel in
Software; category chips; a CPU/memory/disk strip in Task Manager; a sidebar toggle button in the
PDF viewer's toolbar; the saturation square in the colour picker.

**Waiting on the owner.** A verdict on the new look and login screen. Old
`~/.local/state/dkde/*.log` files on the laptop may hold web addresses a browser wrote into them;
deleting them is the owner's choice.

**Still open from earlier.** Colour management is deliberately not offered; no translations ship
(the owner wants no machine translations); tablet support is untried with a tablet; `dkde-run`
is untried on a real console; dkconsole mode in dkde-term awaits the owner's testing. Against
pdfrender, last seen open: 1x2-sampled JPEG corruption, interlaced PNG, CMYK JPEG.

## 2026-12-11: v0.3.9-rc9 (dkde-run, Ctrl+Alt+Delete, rc8's exit crashes)

- rc8's compositor aborted at every exit: global listeners (tablet tool, shortcut inhibitor) were
  not removed. After any headless run, search the compositor's log for `Assertion`.
- `scripts/dkde-run` runs `dkde-compositor --app`. The dkconsole session is building the other half:
  it starts `dkde-run` on a free console. Not yet tried on a real console. A program that forks and
  exits ends the session with it.
- A later idea, not decided: dkconsole lends one monitor (DRM lease) to the compositor, which would
  need to start on a handed-over descriptor and take input from dkconsole.
- Compositor shortcuts do not work under `--kiosk`: test them in an ordinary headless session.

## 2026-12-10: v0.3.9-rc8 (events, input methods, translations, protocols, tablets, right-to-left books)

- Panel indicators follow events (`src/panel/linewatch.zig`, `sysevents.zig`).
- **Colour management is deliberately not offered.** `wp-color-management` and output ICC
  profiles need a renderer that converts colours; wlroots' OpenGL ES one does not (asked on the
  test machine: `input_color_transform` and `output_color_transform` both 0), and the effects are
  written for it. Calibration curves already work through `wlr-gamma-control`.
- The page helper may not start threads (`RLIMIT_NPROC` 0), which rules out Pango there:
  `src/pdf/shaper.zig` uses HarfBuzz and Fontconfig.
- The test machine was reinstalled: it needs `-devel` packages and `-Dwlroots=0.20`. The package
  repository is dkbuild's `tests/serve-repo.sh`; when it is not running, packages can be copied
  over from `/stuff/git/dkbuild/repo`.

## 2026-12-08: v0.3.9-rc6, pdf-zig 0.12.0 and pdfrender 0.3.0-rc.4

pdfrender-zig 0.3.0-rc.4 is published (rc.3 on, it comes with the Simple Library Usage exception like pdf-zig). Both require a prominent notice: `NOTICE` at the root, installed to `share/doc/dkde/`. rc.4 fixes the dropped "fi" ligature. Still reported against pdfrender and open: 1x2-sampled JPEG corruption, interlaced PNG, CMYK JPEG.

## 2026-12-08: v0.3.9-rc5

Released as a pre-release to test dkconsole mode in dkde-term (opt-in per profile). Before the
tag: `zig build`, `zig build test`, `tests/cli-contract.sh` and an offline build from the source
tarball. No Windows programs attached. Waiting: it has not been run on a real desktop.

## Session handoff, 2026-12-06 (rc4; the desktop is being moved)

**Where it stands.** v0.3.9-rc4 is released (pre-release) with the source tarball and, new,
`rosquin-calendar.exe` for the calendar's author. master is rc4 plus documentation commits and
is pushed; the working tree is clean, no stash. Before the tag: `zig build`, `zig build wincal`,
`zig build test` (825 of 835 passed, 10 skipped) and `tests/cli-contract.sh` passed. The offline
rebuild from the tarball was **not** done this time.

**What this session did.** Panel: Wi-Fi reconnects when turned back on, network icon follows
`ip monitor`, `@g` clock code draws the Rosquin glyph. Calendar: no day 0, no Year 0. Terminal
and compositor: input methods (text-input-v3 / input-method-v2), plus a batch of Wayland
protocols and xdg-foreign. PDF viewer: highlight buttons in the toolbar, right click selects
the word, HiDPI pages. Translations: own `.mo` reader (`src/common/i18n.zig`), `tools/i18n.py`,
`po/` (no language shipped). Calendar reference material in `docs/reference/recal/` (left out
of source tarballs by `.gitattributes`). Roadmap for Windows apps:
`docs/roadmap/windows-apps.md` (PDF viewer, calculator, hex editor, in that order).

**Waiting on the owner or the calendar's author.**
- Run `rosquin-calendar.exe` on Windows (never run from here): today's glyph, Go to, a date
  before 1976-09-21.
- The lunar table's day-code column is one lower than ours for moon phases before local noon
  (the dates agree). Which does the author want?
- The table labels the year starting 1975-09-21 as `0`; ours is Year -1 (the owner's rule).
- The table has a four-year cycle code (1-9, then A, B, C...; inferred from the pages) that
  the app does not show. Add it?
- New glyphs are coming from the author. Today's font matches the layers in the reference
  material; rebuild with `scripts/build-rosquin-font.py` when they arrive.
- "Bad font rendering" in the PDF viewer was not reproduced: a sample file is needed.
- Windows apps: say "start" (step 0 is a shared `src/winui` out of `src/calendar/win.zig`).

**Not verified.** The Wi-Fi reconnect on real hardware; `@g` on screen; a composed Chinese,
Japanese or Korean character (the session does not start fcitx5/ibus yet); gamma control,
idle inhibit and gestures with real clients; clicking the new PDF buttons.

**Compositor protocols still missing:** keyboard-shortcuts-inhibit, tablet-v2,
presentation-time, output-power-management (no XML on the dev machine), ext-image-copy-capture,
ext-foreign-toplevel-list, color-management, drm-lease, syncobj. About 100 UI strings are not
wrapped in `tr()`; plural forms are not supported.

**Older, still open (rc3).** The Flatpak install crash was not reproduced; R2-CORE-004 (a
cross-program lock for the calendar state file) is a design question; R2-CALC-008 is partial;
the Software window sometimes opens partly off-screen on a 768 px screen.

**After moving the desktop.**
- The network changes (a static address). Anything that named this machine or the LAN by
  address may need it again: the test machine, and the experimental apk repository.
  Addresses and logins are deliberately not recorded here.
- Local only, not on any remote (safe on this disk, gone if it fails): the branches
  `backup-r2a2` and `worktree-agent-*` (with worktrees under `.claude/worktrees/`; the owner
  has not decided whether to delete them), `docs/bugs/` (git-ignored), `dist/`, the zip in
  `docs/reference/recal/` (git-ignored; its contents are committed).
- In the owner's other repositories, seen on 2026-12-06 and not touched from here: pdf-zig is
  11 commits ahead of its remote and has uncommitted changes (`src/font.zig`,
  `src/font_program.zig`); toml-zig is 1 commit ahead. Push or keep them deliberately.
- Other sessions had processes running at shutdown time (dkbuild helpers, a build in
  util-terminal); they stop with the machine.
- Temporary files under `/stuff/tmp/claude` are disposable.

**The test machine** (FenrirOS: musl, dinit, apk, flatpak, dkde-compositor; a throwaway machine the owner
allows root on and may reinstall; ask the owner for its address and logins, they are not recorded here). Build
there: rsync `src/<app>` to `/root/dkde/src/`, `zig build -Dapp=<app>` (zig fetches the dependencies; do not copy
zig-pkg), copy the binary to `/tmp` (the normal user cannot enter `/root`). Run as the normal user with
`XDG_RUNTIME_DIR=/tmp/dkde-runtime-1000`, `WAYLAND_DISPLAY=wayland-0` and the compositor's
`DBUS_SESSION_BUS_ADDRESS` (read it from `/proc/<pid>/environ`). A plain `su` is **not** a polkit-active session
(flatpak system operations fail with "not allowed for user"): put the shell into the compositor's cgroup first
(`echo $$ > /sys/fs/cgroup/<N>/cgroup.procs`, N from `cat /proc/<compositor pid>/cgroup`). Screenshot with
`grim`. The store has test hooks documented at the top of `src/store/main.zig` (`DKDE_STORE_SEARCH`, `_OUTPUT`,
`_SELECT`, `_ACTION`). The experimental apk repository is on the owner's LAN with `catalog.json` beside
`Packages.adb` (it was down at times; ask the owner). Pointer input without a mouse: `dkde-pointer` (clicks
and moves; it cannot drag). Headless checks on the dev machine: `dkde-compositor --kiosk SCRIPT` under
`WLR_BACKENDS=headless WLR_RENDERER=pixman`, a private short `XDG_RUNTIME_DIR`, `dbus-run-session`, then `grim`.

**Rules learned this session** (also in `docs/rules.md` spirit). Run every build and probe under a memory cap
(`systemd-run --user --scope -p MemoryMax=...`); the dev machine is shared with the owner's own FenrirOS builds
(load 25-30), so a full `zig build` takes 20-30 minutes: use long timeouts and wait, do not start a second one.
Check the real exit code, not a pipe's (`zig build test` prints a "failed command" line even on success). A test
that cannot fail is a bug: assert on the real input (an empty-string slice once stood in for `--user`), and make
sure the test is actually compiled (a `test` inside a struct needs the struct referenced). Never `pkill -f` a
pattern that appears in your own command line. Release steps: bump `.version` in `build.zig.zon` and
`const version` in `src/{compositor,xwm,xcomp}/src/main.zig`, CHANGELOG, commit and push,
`scripts/make-source-tarball.sh`, check an offline build from the tarball (`unshare -rn env -i HOME=empty`),
tag, `gh release create --prerelease` with the tarball, its `.sha256` and the changelog section.

**Next steps, in order.** (1) The author tries the Windows calendar; the owner tries rc4 on the
laptop (input method, Wi-Fi toggle, `@g`, PDF highlighting). (2) The calendar questions above.
(3) Windows apps, per the roadmap, when the owner says to start. (4) The queued taskbar and
Software items. (5) dinit service work waits for the owner's own distro.

## Later on 2026-12-06 (desktop moved; test machine back)

- **Windows ports started** (`docs/roadmap/windows-apps.md`): `src/winui`, pages drawn without
  cairo (now in pdfrender-zig, below), and a first Windows PDF viewer (`zig build winpdf`),
  tried under Wine only.
- **The Windows PDF viewer now selects, finds, marks and saves** (still Wine only), opens
  protected files, has a sidebar, follows links and draws JPEG 2000 scans. Next there: real
  Windows, then a sandbox before any release.
- **dkconsole mode in dkde-term**, opt-in per profile. `src/term/look.zig` (the interface) and
  `consolelook.zig` (over dkconsole's `dkconsole-ui` module); steps 3 to 6 of
  `/stuff/git/dkconsole/docs/DKCONSOLE-MODE-PLAN.md` are in. Tried on a headless screen at 1x and
  2x. Not tried: input methods, pictures from programs, a real desktop. The plan's list of gaps
  is next, if the owner wants it.
- **Ebooks open in dkde-pdf** (`src/pdf/book.zig`, `bookview.zig`; drawing in `isolate.zig`),
  over ebook-zig 0.1.0-rc.5 and pdfrender-zig's `ebookrender`. Next there: Hebrew and other
  right-to-left text (needs a fallback font and reordering in pdfrender-zig), then a final
  pdfrender 0.3.0.
- **The page renderer left this repo** for `BearzRobotics/pdfrender-zig` (0.3.0-rc.2; checkout at
  `/stuff/git/pdfrender-zig`), which util-terminal uses too. Fix drawing faults there, release,
  then `zig fetch --save=pdfrender <url>` here (try it first with `zig build --fork=...`).
  It pins pdf-zig 0.11.0, the released one, as the owner asked; dkde passes it its own pdf-zig
  and image decoder.
- **Tried on the test machine:** Wi-Fi rejoin (rc4's did not work; fixed and verified on its
  radio, running the panel's command rather than clicking the tile), `@g` on an off-screen
  panel (now large, beside both lines), PDF toolbar Highlight and
  Underline, lines of width 0. Still untried: composed CJK text, the new Wayland protocols.
- A fresh FenrirOS install needs `-devel` packages before dkde builds there (gtk4,
  gtk4-layer-shell, wayland, wayland-protocols, cairo, pango, glib, libxkbcommon, libxcb).
- The experimental apk repository is served by the dev machine and works at its new address.

## State

- **v0.3.9-rc4** (2026-12-06): tag `v0.3.9-rc4`; assets `dkde-v0.3.9-rc4.tar.gz` (sha256
  `a3436fd2a079bbd80db5df409723fa7d44c1d6115930db0f236c317c51a39e4b`) and `rosquin-calendar.exe`
  (sha256 `427d196ba23248c23220a5e34b8cdb525ca93c18f315a26adbb7e7d632e8195e`). The dkbuild
  recipe has not been moved to rc4 from here (it was `0.3.9_rc3`; dkbuild forbids `-`).
- pdf-zig 0.11.0 with its OpenSSL backend (needs OpenSSL 3.5 or later). pdf-zig asks that a
  program including OpenSSL be distributed under LGPL 3 or later; dkde is GPL-2.0-or-later.
  That licensing question is the owner's and is not settled.
- The first audit (`docs/bugs/`, git-ignored, 328 findings) and the second (110) are handled;
  `docs/bugs/PROGRESS.md` and `R2-README.md` list what was fixed where.

## Open

1. **PARSE-043** is only partly done (see the signed-file check above).
2. **The page helper is lightly tested**: plain text and fax pages, and killing the helper
   mid-session. Not tried: encrypted files (the password is passed to the helper through
   `render.Document.password`), JPEG 2000, JBIG2 scans, very large files, many documents
   alternating (each switch resends the file). Try these before trusting it.
3. **Greeter**: "Unable to acquire session bus" is logged on the owner's real machine (the
   greeter has no user bus). Source not found here; the text is in none of this host's
   libraries. Ask for the lines around it. `dbus-run-session` around the greeter is a
   guess, not verified.
4. **Compositor**: "Failed to disable CRTC" at console release is wlroots' DRM backend;
   information only, the owner said so.
5. **Not yet tried on real hardware** (also listed in the changelog): login with real
   greetd, real `sudo`, firewalls/AppArmor/SELinux, sleep and lock, VT switching, monitor
   hotplug, several real screens, partitions on real disks, Wi-Fi, Take Ownership with a real
   drive and password prompt, mount-and-chown for non-ext filesystems. The Windows calendar is
   built, not run.
6. **Fixed only in part**: see "Fixed only in part" in the rc's changelog entry.
7. **Rediwm**: items 1–3, the rules file and the JSON socket were approved and are done; implement nothing more from that repository without the owner's say. The write-up was deleted at the owner's request.

## Rules from the owner (do not break)

- **Never modify library code**: `zig-pkg/`, `third_party/`, and the owner's other repos
  (pdf-zig, toml-zig, dkterm). Report library faults instead, with a small file.
- **parted never writes to a real disk.** Test on image files in scratch; no loop devices on
  real storage; in a VM only guest virtual disks.
- **Never use real sudo/root on the host**; never touch real accounts, system files, services
  or the firewall.
- **GUI tests run in a private headless compositor** with `env -i`, a throwaway HOME and
  XDG dirs, a short private `XDG_RUNTIME_DIR`, and `dbus-run-session`. Never run dkde
  programs outside that (`dkde-calc EXPR` opens a window; the CLI is `dkde-calc eval`).
  Before clicking a panel power menu in a test, set the shutdown/restart/sleep/lock/logoff
  commands to harmless ones and put failing stand-ins for `loginctl`, `systemctl`, `poweroff`,
  `reboot`, `halt`, `shutdown`, `zzz`, `pm-suspend`, `sudo`, `swaylock` first on PATH.
- **Run builds and anything executing project code in a capped scope**
  (`systemd-run --user --scope -p MemoryMax=… -p MemorySwapMax=0` with a time limit). The
  machine is often busy; builds can take 10+ minutes. Use background runs, not sleeps.
- New features target only `dkde-compositor`/`dkde-wm`; keep labwc working. Compiz effects are
  off by default. No new calculator functions without a reference calculator (qalc). Don't
  re-add util-unix/util-core dependencies. dinit-specific work waits for the owner's distro.
- Commit as you go; the trailer is
  `Co-Authored-By: Claude Sonnet 5.5 <noreply@anthropic.com>`. Pushes to master are allowed.
  **Releases only when asked.** Never send the owner's name, email or project details to
  outside services.
- Don't edit `/stuff/git/dkbuild` (another session works there) or write under `/mnt/dkbuild`.

## How to work and test

- `zig build` and `zig build test` are separate: tests do not prove the programs compile.
  After touching `src/calendar` or `src/common`, also `zig build wincal`. A new test file
  must be imported in a `test {}` block (`tests/test-reach.py` checks).
- Zig 0.17.1. Locals may not shadow declarations (the usual compile error: `total`, `focus`,
  `keep`). `zig build` takes no `--global-cache-dir`; use `ZIG_GLOBAL_CACHE_DIR`. Offline
  build: `--system zig-pkg`.
- Full suite: `XCB_PREFIX=<prefix> sh tests/all.sh` (graphical start-up is skipped there;
  run the programs headless separately). It includes the protocol and sandbox tests, the
  fake-greetd login test (`tests/greeter.py`) and the compositor socket test.
- Calculator: compare with qalc 5.9.0 (`C`/`F` mean coulomb/farad; use °C/°F). The formula
  baseline checks have known load-dependent timeouts.
- A safety check once blocked a command containing a recursive delete of a temp folder in
  `tests/all.sh`; the test now builds into `zig-out/test-ipc` and deletes nothing. Don't add
  recursive deletes to scripts.

## Where the pieces are

- PDF viewer: `src/pdf/` (`main.zig` window, `session.zig` edits, `signatures.zig`,
  `organise.zig`, `pageops.zig`), pdfrender-zig (renderer; `src/pdf/isolate.zig` is the helper,
  codecs), `src/pdfcheck/`.
- Background work: `src/common/background.zig`, `busybar.zig`.
- Compositor test socket: `src/compositor/src/testipc.zig`, `tests/compositor-ipc.py`.
- Drive ownership: `src/parted/`, `src/files/ownership.zig`.
- Rules and decisions: `docs/rules.md`, `docs/decisions/`.
