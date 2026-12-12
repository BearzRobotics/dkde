# Handoff, 2026-12-12

Where dkde stands, what to do next, and the rules that govern the work. Written for
whoever (person or AI) picks this up. The first section is current. Older dated handoffs
(rc4 to rc9) were folded into the sections below and removed; `git log -- docs/handoff.md`
has them. The older `ai/HANDOFF.md` is superseded by this file.

Read `ai/AGENTS.md` (engineering standards), `docs/rules.md` (rules learned the hard way,
gathered from code comments) and `CONTRIBUTING.md` first.

## Start here (2026-12-12, after v0.3.9-rc11)

**Where it stands.** v0.3.9-rc11 is released as a pre-release (tag `v0.3.9-rc11`, source tarball
sha256 `275b1429e89881c735aaec9ca8acafd3971bffc230b392ac068d963b96f10c58`). master is the release
plus this handoff, and is pushed. Before the tag: release build, `tests/all.sh --quick` (all
passed; skipped: dkde-xcomp for lack of the xcb headers, the fresh-install contract check, lesson
answers, `tests/build-isolation.sh`, `tests/runtime-independence.sh`), and the tarball made from a
clean checkout of the commit. Not done this time: an offline build from the tarball, and
`tests/cli-contract.sh` on wlroots 0.19 and 0.20. dkbuild has not been told about rc11 yet.

**What rc11 changed (all `dkde-run --inline`, found by the owner testing on a dkconsole VT).**
- Ctrl+Q leaves (Ctrl+Alt+Q was blamed for a reboot, see Open). Under `--inline` the compositor
  sets the virtual keyboard's repeat to 0,0 (`DKDE_TTY` set); the terminal repeats.
- `--app` windows are maximized, not fullscreen: Chromium-based browsers hide their tab strip and
  address bar when told fullscreen. A program that asks for fullscreen still gets it.
- Shift+F8 sound panel drawn over the picture (`src/stream/overlay.zig`, Spleen 8x16 in `font.zig`):
  `wpctl status` for outputs and inputs, volume, mute, default; L shows a live level of the chosen
  input (`pw-cat` recording to a pipe, only while shown); cameras listed from
  `/sys/class/video4linux` (index 0 nodes); the key reminder. The user's `[keys]` apply in `--app`;
  Settings opens floating.
- `dkde-stream`: damage-driven capture (`copy_with_damage`; a still screen costs about 1.5 % of a
  core, not 12 %), a refresh every 5 s and on terminal focus-in, a faster pixel conversion, the last
  8 shared-memory segments kept and older ones deleted (a terminal that ignores pictures used to
  fill `/dev/shm`), a key with no release or repeat for 2.2 s is released, held keys are released
  when the panel opens, and the meter's recorder closes inherited descriptors.
- `dkde-run`: names a device the user cannot open and the group that fixes it, and starts no sound
  server when no sound card can be opened. `docs/dkde-run-ubuntu.md` (groups and a fresh login) and
  `docs/dkde-run-resources.md` (what it costs) are new.

**How to test dkde-run --inline without a console.** Run it under a pty whose window size is set in
pixels (`TIOCSWINSZ`), answer the probe (`ESC_Gi=31,...,a=q...` with `ESC_Gi=31;OK ESC\`) and read
the rest: that is a stand-in for dkconsole. Sample every process in the run's cgroup
(`systemd-run --user --scope`): the compositor starts its program with a double fork, so the
process tree misses it. `DKDE_STREAM_STATS=1` logs frame rates. A throwaway HOME and
`XDG_RUNTIME_DIR` as the owner's rules say. Unlink `/dev/shm/dkde-stream-*` left by a killed run.

**The test user.** `dktest` (uid 1001, shell dksh) exists for trying the tty run as another user;
it is in `video audio render input plugdev`. `/stuff/tmp/claude/dktest-setup.sh` (run with sudo)
recreates its groups and a `profile.dksh` that puts `/stuff/git/dkde/zig-out/bin` on PATH. Its
password is the owner's, not recorded. It cannot write in `/stuff/tmp/claude`: give it a folder
with mode 777 for logs.

**Sound on a console, what was learned.**
- Group membership is fixed when a process starts. A user's PipeWire and WirePlumber started at a
  desktop login before `usermod` keep the old groups until every session of that user ends (or a
  reboot); a new tty login is not enough. On Ubuntu a console session also gets no device ACL.
- WirePlumber started before a USB webcam was plugged in did not pick up its microphone;
  restarting it (`systemctl --user restart pipewire wireplumber`) did.
- With some sound cards unopenable, WirePlumber re-probes them in a loop at 15 to 25 % of a core.
- FenrirOS (dkbuild) already has the fixed-GID groups and seatd's group is `video`.

**Not verified on a real console.** The key fixes (stuck key in a search box, the 2.2 s release,
releasing keys when the panel opens), redraw on focus-in, the 5 s refresh, Brave with maximized
windows, and the panel's meter against a real microphone (it worked for the owner on `dktest`).

**Open.**
- **Ctrl+Alt+Q rebooted the owner's machine** once. dkconsole (not dkde) sent the reboot
  (`Ctrl+Alt+Del: asking process 1 to reboot`); its keymap has Boot only on Delete and the keypad
  period, so the probable cause is one of those pressed while Ctrl+Alt were held. dkconsole added a
  log line naming the key (rc6, published, not installed). Not retested.
- **dkconsole sent no key release for digit keys** in kitty keyboard mode (`>11u`), seen in a
  key log. `dkde-stream` works around it; dkconsole has not been told (its session was not running).
- `dkde-run-inline.log` is not capped during a run; a chatty program (a browser) can make it large.
- `dkde-run` on a dkconsole VT of the dinit test machine, from earlier: both HDMI connectors read
  "disconnected" during the test, so it was never seen on a screen; `scripts/dkde-session`'s
  `seat_check` trusts `/run/systemd/seats` and probably has the same elogind no-seat gap
  (a dkconsole login has a session with an empty seat; logind counts only when
  `loginctl show-session $XDG_SESSION_ID -p Seat` names one); `org.a11y.Bus` is refused on that
  image; after SIGTERM the inner shell prints one harmless "Directory nonexistent" message.
  Testing there: no keyboard path from ssh, so inject commands with TIOCSTI into the shell on a VT
  (`/root/inject.py /dev/pts/N 'cmd\n'` after `chvt N`), `dinitctl stop|start seatd`, and send
  commands through `sh -s` (the login shell is not POSIX).
- **Uncommitted in the tree, not from this work:** NOTICE, build.zig, src/common/appinfo.zig,
  src/pdf/book.zig, src/pdf/testdata/README.md, src/pdf/testdata/comic.cbr (the PDF viewer's
  comic work, RAR support). Not in rc11.
- Local only (safe on this disk, on no remote): branches `backup-r2a2` and `worktree-agent-*`
  (worktrees under `.claude/worktrees/`; the owner has not decided to delete them),
  `docs/bugs/` (git-ignored), `dist/`.

## The restyle (v0.3.9-rc10)

- It follows the owner's Google Stitch design. Prompt: `~/dkde/design-prompt.txt`. Export (tokens,
  screen notes, HTML mockups): `/home/dakota/Downloads/dkde/`; renderings in `~/dkde/design/`;
  screenshots in `~/dkde/screenshots/new-look/` (dark in `dark/`).
- Tokens are in `data/style.css` and `src/common/style.zig` (light and dark). Rules for
  `window.dkde button` outrank single-class widget rules: a widget that needs its own border or
  background wants a `window.dkde button.<class>` rule (calendar cells lost their grid this way).
- Login screen themeable: `data/greeter.toml`, `/etc/dkde/greeter.toml`, `src/greeter/theme.zig`,
  per-user wallpapers in `/etc/dkde/greeter-wallpapers/` (home folders are not read, on purpose).
- Task Manager keeps its icons-only side panel (`[tasks] rail-collapsed`).

**Not verified:** the new login screen under a real greetd (seen headless only; keep a text
console to hand), the restyle on real hardware, the Qt window-button and Kvantum fixes with real Qt
programs, Super+E and Super+I on a real session, the seat-loss crash fix (seen on the owner's laptop).

**Left out of the mockups** (build only if the owner wants them): keyboard layout and accessibility
indicators on the login screen; install percentage, size and Cancel in Software; category chips; a
CPU/memory/disk strip in Task Manager; a sidebar toggle in the PDF viewer's toolbar; the saturation
square in the colour picker.

**Waiting on the owner.** A verdict on the new look and login screen. Old `~/.local/state/dkde/*.log`
files on the laptop may hold web addresses a browser wrote into them; deleting them is the owner's choice.

## Decisions and facts that still hold

- **Colour management is deliberately not offered.** `wp-color-management` and output ICC profiles
  need a renderer that converts colours; wlroots' OpenGL ES one does not, and the effects are written
  for it. Calibration curves work through `wlr-gamma-control`.
- **No translations ship** (the owner wants no machine translations); the `.mo` reader is
  `src/common/i18n.zig`, tools in `tools/i18n.py`, catalogs in `po/`.
- The page helper may not start threads (`RLIMIT_NPROC` 0), which rules out Pango there:
  `src/pdf/shaper.zig` uses HarfBuzz and Fontconfig. The renderer lives in
  `BearzRobotics/pdfrender-zig` (checkout `/stuff/git/pdfrender-zig`, shared with util-terminal): fix
  drawing faults there, release, then `zig fetch --save=pdfrender <url>` here. Open against it: 1x2-sampled
  JPEG corruption, interlaced PNG, CMYK JPEG. pdf-zig and pdfrender require the notice in `NOTICE`.
- pdf-zig's OpenSSL backend asks that a program including it be distributed under LGPL 3 or later;
  dkde is GPL-2.0-or-later. That licensing question is the owner's and is not settled.
- Compositor shortcuts do not work under `--kiosk`: test them in an ordinary headless session. After
  any headless run, search the compositor's log for `Assertion` (rc8 aborted at every exit).
- dkconsole mode in dkde-term (opt-in per profile; `src/term/look.zig`, `consolelook.zig`) awaits the
  owner's testing. A later idea, not decided: dkconsole lends one monitor (DRM lease) to the compositor.
- **Windows apps** (`docs/roadmap/windows-apps.md`: PDF viewer, calculator, hex editor, in that order):
  `src/winui` and a first Windows PDF viewer (`zig build winpdf`) exist, tried under Wine only. Say
  "start" before doing more. The Rosquin calendar's open questions (day-code column for moon phases
  before local noon, the year labelled 0, a four-year cycle code, new glyphs from the author,
  `rosquin-calendar.exe` never run on Windows) wait for the owner and the author.
- Not yet tried on real hardware: login with real greetd, real `sudo`, firewalls/AppArmor/SELinux,
  sleep and lock, VT switching, monitor hotplug, several screens, partitions on real disks, Wi-Fi
  reconnect, composed CJK text, gamma control, idle inhibit, gestures, tablets.
- Greeter: "Unable to acquire session bus" is logged on the owner's real machine; source not found.
  "Failed to disable CRTC" at console release is wlroots' DRM backend, information only.
- Rediwm: items 1 to 3, the rules file and the JSON socket were approved and are done; implement nothing
  more from that repository without the owner's say.
- Closed audits: the first (`docs/bugs/`, git-ignored, 328 findings) and the second (110) are handled;
  `docs/bugs/PROGRESS.md` and `R2-README.md` list what was fixed where.

## The test machine

FenrirOS (musl, dinit, apk, flatpak, dkde-compositor): a throwaway machine the owner allows root on and
may reinstall; ask the owner for its address and logins, they are not recorded here. It needs `-devel`
packages (gtk4, gtk4-layer-shell, wayland, wayland-protocols, cairo, pango, glib, libxkbcommon, libxcb)
and `-Dwlroots=0.20`; the package repository is dkbuild's `tests/serve-repo.sh` (or copy packages from
`/stuff/git/dkbuild/repo`). Build there: rsync `src/<app>` to `/root/dkde/src/`, `zig build -Dapp=<app>`
(zig fetches the dependencies; do not copy zig-pkg), copy the binary to `/tmp`. Run as the normal user
with `XDG_RUNTIME_DIR=/tmp/dkde-runtime-1000`, `WAYLAND_DISPLAY=wayland-0` and the compositor's
`DBUS_SESSION_BUS_ADDRESS` (from `/proc/<pid>/environ`). A plain `su` is not a polkit-active session: put
the shell into the compositor's cgroup first. Screenshot with `grim`. The store has test hooks at the top
of `src/store/main.zig`. Pointer input without a mouse: `dkde-pointer`.

## Rules from the owner (do not break)

- **Never modify library code**: `zig-pkg/`, `third_party/`, and the owner's other repos
  (pdf-zig, toml-zig, dkterm). Report library faults instead, with a small file. Depend on GitHub
  releases through `zig fetch`, not local checkouts.
- **parted never writes to a real disk.** Test on image files in scratch; no loop devices on
  real storage; in a VM only guest virtual disks.
- **Never use real sudo/root on the host**; never touch real accounts, system files, services
  or the firewall.
- **GUI tests run in a private headless compositor** with `env -i`, a throwaway HOME and XDG dirs, a
  short private `XDG_RUNTIME_DIR`, and `dbus-run-session`. Never run dkde programs outside that
  (`dkde-calc EXPR` opens a window; the CLI is `dkde-calc eval`). Before clicking a panel power menu in a
  test, set the shutdown/restart/sleep/lock/logoff commands to harmless ones and put failing stand-ins for
  `loginctl`, `systemctl`, `poweroff`, `reboot`, `halt`, `shutdown`, `zzz`, `pm-suspend`, `sudo`,
  `swaylock` first on PATH.
- **Run builds and anything executing project code in a capped scope**
  (`systemd-run --user --scope -p MemoryMax=… -p MemorySwapMax=0` with a time limit). Start the scope
  first and set `HOME`/`XDG_RUNTIME_DIR` inside it with `env` (a changed runtime dir hides the user bus).
  The machine is often busy; a full `zig build` can take 20-30 minutes: use background runs and wait for
  them, do not start a second build.
- New features target only `dkde-compositor`/`dkde-wm`; keep labwc working. Compiz effects are
  off by default. No new calculator functions without a reference calculator (qalc). Don't
  re-add util-unix/util-core dependencies. dinit-specific work waits for the owner's distro.
- Commit as you go; the trailer is `Co-Authored-By: Claude Sonnet 5.5 <noreply@anthropic.com>`.
  Pushes to master are allowed. Releases when the owner asks (steps below). Never send the owner's
  name, email or project details to outside services.
- Don't edit `/stuff/git/dkbuild` (another session works there) or write under `/mnt/dkbuild`.
- Only stop processes you started, by pid. Never `pkill -f` a pattern that appears in your own command line.

**Release steps.** Bump `.version` in `build.zig.zon` and `const version` in
`src/{compositor,xwm,xcomp}/src/main.zig`; add a section to `CHANGELOG.md`; commit and push; run
`scripts/make-source-tarball.sh` (it refuses a tree with uncommitted tracked changes: from a
`git worktree add --detach` of HEAD in scratch if the owner's tree is dirty); check an offline build
from the tarball (`unshare -rn env -i HOME=empty`); `git tag`, push the tag, `gh release create
--prerelease` with the tarball, its `.sha256` and the changelog section; tell dkbuild (it forbids `-`
in versions, so the recipe says `0.3.9_rc11`).

## How to work and test

- `zig build` and `zig build test` are separate: tests do not prove the programs compile. After touching
  `src/calendar` or `src/common`, also `zig build wincal`. A new test file must be imported in a `test {}`
  block (`tests/test-reach.py` checks; it found `plural.zig` unreached in rc11). `zig build test` prints a
  "failed command" line even on success: check the real exit code.
- Zig 0.17.1. Locals may not shadow declarations (also extern names: a local `pipe` or `close` broke a
  build). `std.fmt.bufPrintSentinel` replaces `bufPrintZ`; there is no `std.fs.cwd`. `zig build` takes no
  `--global-cache-dir`; use `ZIG_GLOBAL_CACHE_DIR`. Offline build: `--system zig-pkg`.
- A test that cannot fail is a bug: assert on the real input, and make sure the test is compiled.
- Full suite: `XCB_PREFIX=<prefix> sh tests/all.sh` (add `--quick` to skip the fresh install and lesson
  answers). Graphical start-up is skipped there; run the programs headless separately.
- Calculator: compare with qalc 5.9.0 (`C`/`F` mean coulomb/farad; use °C/°F). The formula baseline
  checks have known load-dependent timeouts.
- Don't add recursive deletes to scripts (a safety check once blocked one in `tests/all.sh`).
- Measure a release build (`-Doptimize=ReleaseSafe`), not a debug one: debug stream code is twice as slow.

## Where the pieces are

- `dkde-run --inline`: `scripts/dkde-run`, `src/stream/` (`main.zig` capture and input, `input.zig` kitty
  keyboard and mouse parser, `overlay.zig` the Shift+F8 panel, `font.zig`), the compositor's `--app` mode
  in `src/compositor/src/main.zig` (`app_mode`, `buildBindings`, `onNewVirtualKeyboard`).
- PDF viewer: `src/pdf/` (`main.zig` window, `session.zig` edits, `signatures.zig`, `organise.zig`,
  `pageops.zig`, `book.zig` and `bookview.zig` for ebooks and comics, `isolate.zig` the page helper),
  `src/pdfcheck/`.
- Background work: `src/common/background.zig`, `busybar.zig`. Panel events: `src/panel/linewatch.zig`,
  `sysevents.zig`.
- Compositor test socket: `src/compositor/src/testipc.zig`, `tests/compositor-ipc.py`.
- Drive ownership: `src/parted/`, `src/files/ownership.zig`.
- Rules and decisions: `docs/rules.md`, `docs/decisions/`.
