# Handoff, 2026-12-27

Where dkde stands, what to do next, and the rules that govern the work. Written for
whoever (person or AI) picks this up. Older dated handoffs were removed once what still
held had moved into the sections below; `git log -- docs/handoff.md` has them.
`ai/HANDOFF.md` is history, superseded by this file.

Read `ai/AGENTS.md` (engineering standards), `docs/rules.md` (rules learned the hard way,
gathered from code comments) and `CONTRIBUTING.md` first.

## Start here (2026-12-28: rc33 cut)

**rc33 (2026-12-28)** is rc32 plus: dkde-term F10 reaches the program, also in the editor's and file manager's terminal panels
(issue #1, `tests/term-f10.py`); dkde-store apk list showed every repository package as installed (`apk query --installed`);
the GTK 4.24 `gtk-interface-color-scheme` warning; `tests/term-session.py` leaves no gvfs mount folder. **The full
`zig build test` was NOT run for rc33**: the build machine's `-devel` packages (the `.dkde-build` virtual package) were purged by an
apk transaction at 21:21 on 2026-12-28, so nothing that links GTK builds normally. dkde-term, dkde-edit and dkde-store were built and
linked with a scratch folder of `lib*.so` symlinks (`--search-prefix`), which does not reach the test build (needs headers). Run the
suite once the devel packages are back. `tests/runtime-independence.sh` reports `FAIL snip: exited with 0 within 4s` headless (not investigated).

## (2026-12-27: rc32 released)

**State of the tree.** `v0.3.9-rc32` is committed (`c7b34184`), tagged, pushed and published as a GitHub pre-release
(https://github.com/BearzRobotics/dkde/releases/tag/v0.3.9-rc32, 2026-12-27) at the owner's request, after audit rounds
R5 to R10 (reports in the git-ignored `docs/bugs/`; every source file is now named in a report). Assets:
`dkde-v0.3.9-rc32.tar.gz` (194 MB) and its `.sha256` (`644e458a29e35b7f98f24256bcd2cbd1893ed4982db7b26d4f838049e1fb9a68`).
The release notes are the CHANGELOG rc32 section. Nothing is unreleased: `CHANGELOG.md` has no `Unreleased` heading until the
next change adds one.

**How the rc32 tarball was made (differs from rc31).** `scripts/make-source-tarball.dksh` could not fetch `arocc` from
codeberg (503, then Zig's git client got `ProtocolError` even after curl answered 200), so on the owner's say-so the tarball was
built by hand with the script's own steps but with the checkout's `zig-pkg/` copied in instead of fetched: `git archive HEAD`,
copy `zig-pkg/` (the rc31 package set plus `dkterm-0.5.0` and `dkconsole-0.7.0-rc11`), `zig build --fetch=all` in the staged
tree and in `src/xcomp` with an empty global cache (it passed without network), then the script's reproducible `tar | gzip -9n`.
The script itself is unchanged and deliberately never copies the checkout's `zig-pkg/`; if codeberg is healthy, use it.

**Cutting the next one.** Bump the version in `build.zig.zon`, `src/compositor/src/main.zig`, `src/xcomp/src/main.zig`,
`src/xwm/src/main.zig` and the `Version` stamps in `docs/manpages` (`sed` the old version), rename the CHANGELOG heading, run
`zig build test -Dwlroots=0.20 --summary all`, run the tarball script (clean tree), tag, push master and the tag, then
`gh release create --prerelease` with the tarball and its `.sha256`. Push, tag and release only when the owner says.
**`gh` and `git push` need the desktop's D-Bus session**: from a shell outside it, export `DBUS_SESSION_BUS_ADDRESS` and
`XDG_RUNTIME_DIR` from `/proc/<dkde-panel pid>/environ` first (see the `session.env` note below); otherwise `gh auth status`
reports the token invalid and `git push` cannot prompt.

**Open after rc32** (none of rc32's changes has run on a real screen, greetd, polkit, dinit, a GPU or a printer):
PDF page layout for select/copy, links, forms and annotations still runs in the GUI process; the Files copy engine's
per-item queryInfo, `archiveui.nameTaken`, trash and Properties writes are on the GTK thread; hex checksums, entropy and
strings now run in background jobs but have no cancel button or progress bar; `exp(1000000)`/`sinh(1000000)` have no time
limit; the Secret Service session is plain (the dh-ietf1024 algorithm was judged not testable here); the greeter
`users` folder is still mode 1777; R9-APP-024 (glyph 'Y', no Spleen source); R8-SHELL-404 and 605 need a screen; the two
`grim` compositor cases are compile-checked only. The owner decides: src/setup says "no D-Bus/AT-SPI" while
`ai/DKDE-SPEC.md` 10.4/12.5 say otherwise, and the spec still calls `-Dapp=` "proposed". `tests/build-dksh.sh` is mode
644 in git (run it with bash).

**Build machine (updated 2026-12-27, later).** The rebuilt FenrirOS package set now has `wlroots0.20-devel` (0.20.3):
`zig build -Dwlroots=0.20` builds the **whole desktop, the compositor included**, with no errors, and
`zig build test -Dwlroots=0.20 --summary all` passes (exit 0; 1182 of 1193 tests, 11 skipped; the "failed command" lines are
the known artefact). A plain `zig build` still asks for `wlroots-0.19`, which is not installed, and fails on that alone.
Not yet done against 0.19. New toolchain facts: mold is the default linker, the Zig bug that stopped it building C software
is fixed, everything is built for a more generic x86_64 (speed may differ, behaviour should not). Still to do before rc32:
the audit, and looking at the compositor code below on a screen (it compiles now; it has never run).

**Compiles since 2026-12-27 (with `-Dwlroots=0.20`), never run (all compositor code):** the snap glide and the preview that grows from the grabbed window
(`anim.zig` `.glide`, `windowanim.zig` `startGlide`/`tickAnimations`, `pointerinput.zig` `stepSnapPreview`/`showSnapRect`,
`main.zig` snap fields and `setMaximized`/`snapTo`/`stepSnap`); the lock-frame retry (`wlr_output_schedule_frame` when a
commit fails while `lock_wait` is set; for the flaky `locked-after-black` test, unproven). If dkbuild's rc31 build
fails in the compositor, the error is in this list: fix it and cut rc32. `anim.zig` has unit tests (11) that pass.

**Built this stretch, tested headless or by unit tests, not seen on a screen** (look at each after a fresh login):

- dkde-term: background picture (`src/term/background.zig`; keys `background-image`, `-fit`, `-opacity`), keyboard copy
  mode (`copymode.zig`, Ctrl+Shift+Space), dkconsole mode **removed** (`docs/decisions/0004-no-dkconsole-mode-in-dkde-term.md`;
  an old profile with `mode = "dkconsole"` logs a warning and loads normal), schemes from dkterm 0.5.0 and from files.
- Settings > Terminal > Custom colours > **Save as scheme**: writes `~/.config/dkterm/schemes/NAME.toml` at once,
  chooses it for the profile on Apply, drops the single-colour overrides; asks before replacing; the colour-scheme
  drop-down lists the files. `schemeWithFiles` (reads `$HOME`/`$XDG_CONFIG_HOME`) has only been type-checked.
- Store catalog signing (`catalog.json.sig`, `[apk] require-signed-catalog`, default off): **dkbuild must publish the
  signature** before it is worth switching on. iCloud/Fastmail discovery allowlist (no iCloud account to test with).
- `session.env` (`$XDG_STATE_HOME/dkde/session.env`, written by `dkde-session`): needs a fresh login; it is what
  makes `gh` work in other ttys (the desktop has its own D-Bus session bus and keyring). Without a session use
  `gh auth login --insecure-storage` or `GH_TOKEN`. In this clone, `gh`/`git push` here needed
  `DBUS_SESSION_BUS_ADDRESS=unix:path=<the desktop's bus> XDG_RUNTIME_DIR=/tmp/dkde-runtime-1000` (the bus path changes
  every login: read it from `/proc/<dkde-panel pid>/environ`).
- `packaging/build.dksh` `SEAT=seatd|logind|auto` (the owner's change, in rc31): the logind path is untested.

**Traps met this stretch**

- The source-tarball script's Zig fetch of `zigimg` and `uucode` (`git+https`) fails with `HttpConnectionClosing` on the
  first try; the retry loop fixes it (a real run needed one retry, 3½ minutes). If it fails six times, `zig fetch` the
  GitHub archive URLs into a private `ZIG_GLOBAL_CACHE_DIR`, not the user's cache. Check the result by unpacking the
  tarball and running `zig build` in it.
- `/tmp` filled up once (0 MB free, 97% used afterwards): scratch folders from tarball tests are large. Clean them.
- The ~14 stray `dbus-daemon`/`gnome-keyring-daemon` processes (parent PID 1) belong to the desktop session; the dksh
  session asked that they are not killed without asking the owner.
- dkterm cache: if a fetch reports a hash mismatch for dkterm, delete a stale `dkterm-0.5.0` entry from `~/.cache/zig/p`.

**Waiting on others:** Orca is not packaged; the owner asked dkbuild. Then run it against each program with
`NO_AT_BRIDGE` removed (spec 10.4). Release gates still open: DKDE-014 (clean-cache build isolation for two or more
dissimilar apps) and DKDE-075 (classify legacy features). Also open: quick-settings flyout overlap. (dhcpcd IPv6: built 2026-12-27, not tried with a real dhcpcd.)

**Next, in order:** (1) wait for the FenirOS rebuild, install the dev packages; (2) full build and `zig build test`,
compiling the compositor; (3) an audit of the desktop (the audit method and past reports are described below; the
unseen list above is part of it); (4) only then cut rc32 and push; (5) the owner's list under "Next, in the owner's
order" below.

## Before that (v0.3.9-rc30 released 2026-12-24)

**rc30** is a pre-release (https://github.com/BearzRobotics/dkde/releases/tag/v0.3.9-rc30): the file conflict window
(`src/files/conflict.zig`; `ops.zig` asks in `process`, before anything is renamed or merged), shake to find that keeps
growing (`[input] shake_size`, 0 = a third of the screen), pointer size and theme on the Mouse page, theme install from
Appearance, archives working in a Files that was running across an upgrade, `dkde-theme` following `$HOME`.

Two rules that came out of it: a program that runs itself again uses `/proc/self/exe`, never the target of that link
(after an upgrade it ends in "(deleted)"); a sandbox `HOME` does not cover a dksh script that uses `sys.user().home`.

**To check on a real machine** (none of rc29 or rc30 has been, beyond the owner using rc29 on the laptop):

- Shake to find: how large and how fast on the laptop's screen; on X11 the new growth was never seen on screen.
- Appearance **Add folder…** (tried headless) and **Add file…** (never clicked).
- The conflict window: Skip, Keep Both, "Do this for all" and drag and drop were not clicked through (unit tests only).
- The PDF viewer opening a document after an upgrade (same fix as Files, not reproduced).
- `dkde-remote` over a real SSH link; the logging switches end to end.

**Waiting for the owner:** greetd forgetting the last session (no fault found: which session, and was it after a
reboot?). **Seen, not looked into:** empty space below the last entry of the Files right-click menu.

**rc29** (same day): dkde-help colouring and indentation, X11 edge resize, shake to find on both sessions, keyboard
layout on the login screen and on-screen keyboard, per-part debug logging (put new diagnostics in a `debug-areas` area,
not in temporary prints), `dkde-remote`. **dkde-wm needs libxcb-shape, -xfixes and -xinput.** `dkde-xcomp` has its own
build (`cd src/xcomp && zig build`): the main `zig build` does not rebuild it.

**rc28** is a pre-release (https://github.com/BearzRobotics/dkde/releases/tag/v0.3.9-rc28): source tarball with the Zig
dependencies plus `.sha256` (no `.deb` attached; `packaging/build-deb.sh` makes one). Before tagging, `tests/all.sh` passed
(it skips `build-isolation.sh` and `runtime-independence.sh`) and the tarball built and installed offline. dkbuild was
told and is building it for the owner's laptop. `CHANGELOG.md` "0.3.9-rc28" lists everything.

What rc28 is: the fixes of the fourth full audit (below), X11 title bars on dkde-compositor, dkde-help's own search
folders, dkman 0.7.7, paste logging, a `wl-clipboard` dependency, and the right mouse column for programs that use the
mouse.

**To check once it is on a real machine** (none of it has been):

- Claude Code in dkde-term: the highlight follows the pointer near the right edge, and a right click pastes what
  Ctrl+Shift+V does. Both were reproduced or traced in tests, not tried by the owner yet.
- X11 title bars with VLC; dialogs staying in front of their window; night light while effects draw.
- The dksh scripts on the laptop (tried on 0.16.0-alpha.7 here, not in a real login; the laptop had 0.14.0).
- Log out and in after installing: a running compositor and terminals stay the old programs.

**Open from the fourth audit** (reports `docs/bugs/R4-*.md`, git-ignored, only in the clone `~/dkde-audit`):

- CAL-04: fixed 2026-12-26 for events (the server's attendees, links and the like are merged back into a push); to-do items (VTODO) too since 2026-12-26 (a server's percent-complete is dropped).
- CAL-05: fixed 2026-12-27 (`davsync.zig`, "items with no state that the server already has"): with the state lost, the server's resources that the state does not list are fetched once and matched to local items by UID; same content is adopted, different content keeps the server's version (ours saved in a file, counted as a conflict), and no second resource is put. Three loopback tests (state lost: same UID same/different, one side only). Not tried against a real server; a calendar of thousands of items costs one GET each at that one sync.
- SET-02: fixed 2026-12-26 for the calendar-server page (adding an account and forgetting its password run away from the window); other keyring callers were not looked for. TRM-012, FIL-012.
- CAL-15: decided and built 2026-12-26: discovery follows another host only inside icloud.com or fastmail.com (same https port); not tried on a real iCloud account. Open: the design of FIL-005. (Store catalog signing: built 2026-12-26 as `catalog.json.sig`, same key as licenses.json; dkbuild must publish the signature.)
- Most audit fixes were unit-tested or driven headless, not clicked through; most compositor medium findings were not
  reproduced one by one.
- The compositor test `locked-after-black` fails now and then (about 1 run in 12, before and after the audit). 2026-12-26: read `screenlock.zig` and the frame handler; no race found; added a retry for a commit that does not happen (unproven, not compiled here). If it still fails, run it with `WLR_DEBUG` and look for "presented no locked frame in time".

**Other open reports:** Brave's submenu placement (not reproduced headless; needs a screenshot from the owner).
dksh note: a signal trap runs only between statements, so a TERM sent during a script's last command waits for it; a caller that kills the
script first never sees the EXIT trap run. An earlier note called this a dksh bug (alpha.7); it did not reproduce on alpha.9, and the report was withdrawn.

**Accessibility (2026-12-26):** spec 10.4 names AT-SPI2 via GTK4 and claims no conformance; the first job is to run Orca against each program with `NO_AT_BRIDGE` removed and write down what it says.

**Next, in the owner's order:** accessibility settings (text size, cursor, reduce motion, sticky/slow keys, high
contrast), store background update check, PDF vector print and multi-page selection, terminal hints/broadcast, window
previews on the taskbar, OSK auto-show on text-field focus, recording, portal backend, then the smaller audit items.
Windows builds of the PDF viewer, calculator and hex editor use GTK4 like `/stuff/git/reio-studio` (the Win32 front ends
in `src/calendar/win.zig` and `src/winui` are frozen).

**Built but never verified:** Replace in Files, compare, git gutter, snippets, macros, Markdown preview, EditorConfig and
F12 navigation in dkde-edit; tiling live on dkde-compositor (dkde-wm was driven live with `tests/wm-live.py`); CalDAV
discovery against a real server; the OSK button on the real login screen; dragging folders to the Files sidebar and
Ctrl+wheel zoom (the virtual pointer cannot do them); the new login screen under a real greetd.

**The owner's checkout** `/stuff/git/dkde` has its own untracked folders (`b h o p z`, Zig cache leftovers); leave
them. Local only there, the owner has not decided about them: branch `backup-r2a2` and the `worktree-agent-*` branches.

## Configuration decisions

`compositor.toml` is deliberately one file (first wins, never merged, no shipped copy). stream, pointer and notify are
command-line tools with no config; charmap, color and clock have no settings (what charmap remembers is state). There is
no Settings page for `snip.toml`.

## Decisions and facts that still hold

- **Colour management is deliberately not offered.** `wp-color-management` and output ICC profiles
  need a renderer that converts colours; wlroots' OpenGL ES one does not, and the effects are written
  for it. Calibration curves work through `wlr-gamma-control`.
- **No translations ship** (the owner wants no machine translations); the `.mo` reader is
  `src/common/i18n.zig`, tools in `tools/i18n.py`, catalogs in `po/`.
- The page helper may not start threads (`RLIMIT_NPROC` 0), which rules out Pango there:
  `src/pdf/shaper.zig` uses HarfBuzz and Fontconfig. The renderer lives in
  `BearzRobotics/pdfrender-zig` (checkout `/stuff/git/pdfrender-zig`, shared with util-terminal): fix
  drawing faults there, release, then `zig fetch --save=pdfrender <url>` here. pdf-zig and pdfrender require the notice in `NOTICE`.
- pdf-zig's OpenSSL backend asks that a program including it be distributed under LGPL 3 or later;
  dkde is GPL-2.0-or-later. That licensing question is the owner's and is not settled.
- Compositor shortcuts do not work under `--kiosk`: test them in an ordinary headless session. After
  any headless run, search the compositor's log for `Assertion` (rc8 aborted at every exit).
- dkconsole mode in dkde-term was removed 2026-12-26 (docs/decisions/0004). A later idea, not decided: dkconsole lends one
  monitor (DRM lease) to the compositor.
- **Windows apps** (`docs/roadmap/windows-apps.md`: PDF viewer, calculator, hex editor, in that order):
  `src/winui` and a first Windows PDF viewer (`zig build winpdf`) exist, tried under Wine only. Say
  "start" before doing more. The Rosquin calendar's open questions (day-code column for moon phases
  before local noon, the year labelled 0, a four-year cycle code, new glyphs from the author,
  `rosquin-calendar.exe` never run on Windows) wait for the owner and the author.
- Style: rules for `window.dkde button` outrank single-class widget rules; a widget that needs its own border or
  background wants a `window.dkde button.<class>` rule.
- A static musl build can mix Zig's `malloc` with mimalloc's `malloc_usable_size`, so resizing a block may crash. Only
  the image decoding child was changed; the PDF helper and dynamic builds were not checked.
- Not yet tried on real hardware: login with real greetd, real `sudo`, firewalls/AppArmor/SELinux,
  sleep and lock, VT switching, monitor hotplug, several screens, partitions on real disks, Wi-Fi
  reconnect, composed CJK text, gamma control, idle inhibit, gestures, tablets.
- Greeter: "Unable to acquire session bus" is logged on the owner's real machine; source not found.
  "Failed to disable CRTC" at console release is wlroots' DRM backend, information only.
- Rediwm: items 1 to 3, the rules file and the JSON socket were approved and are done; implement nothing
  more from that repository without the owner's say.
- Closed audits: the first (`docs/bugs/`, git-ignored, 328 findings) and the second (110) are handled;
  `docs/bugs/PROGRESS.md` and `R2-README.md` list what was fixed where; so were the third (`R3-*.md`, 146 findings).

## Smaller things seen on real machines, not rechecked

- X11: the quick-settings flyout overlaps the taskbar by about 5 px; a snapped window is remembered at its snapped size;
  nothing caps `dkde-wm.log`.
- Remembered window sizes and places were never tried on dkde-compositor.
- (2026-12-26) Checked and no longer open: `dkde-wm.log` is capped (common.log rotates a program's log at 4 MiB while it
  runs); `scripts/dkde-session`'s `seatCheck` handles an elogind login with no seat; the VPN, hidden Wi-Fi and wired-profile
  parts of the Network page exist. Changed, not tried on a real session: a snapped window is remembered at its pre-snap
  size (dkde-wm); `dkde-run --inline` rotates its log; Files lists unmounted online accounts under "Online accounts".
  Still open: the quick-settings flyout overlap (no reproduction here), GOA contacts and mail (IPv6 on the dhcpcd path was added 2026-12-27: `static ip6_address=`, no gateway, untried on a real dhcpcd)
  (decided 2026-12-26: not planned. No dkde mail or contacts program: Thunderbird, which the owner builds, does both; Settings only hands off to the default email program).
- Real-printer paper and maintenance output is unchecked.
- Open against pdfrender-zig when last looked at: 1x2-sampled JPEG corruption, interlaced PNG, CMYK JPEG.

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

FenrirOS on that machine has its own, richer `/lib/dinit.d` service files; installing dkde's there would replace
working login services, so ask the owner first. `docs/bugs/remote/` (git-ignored, holds the login) has scripts to sync a
tree there and run one build at a time.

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
- Commit as you go; the trailer is `Co-Authored-By: Claude <model> <noreply@anthropic.com>`.
  Pushes to master are allowed. Releases when the owner asks (steps below). Never send the owner's
  name, email or project details to outside services.
- Don't edit `/stuff/git/dkbuild` (another session works there) or write under `/mnt/dkbuild`.
- Only stop processes you started, by pid. Never `pkill -f` a pattern that appears in your own command line.

**Release steps.** Bump `.version` in `build.zig.zon` and `const version` in
`src/{compositor,xwm,xcomp}/src/main.zig`; add a section to `CHANGELOG.md`; commit and push; run
`scripts/make-source-tarball.sh` (it refuses a tree with uncommitted tracked changes: from a
`git worktree add --detach` of HEAD in scratch if the owner's tree is dirty); check an offline build
from the tarball (`unshare -rn`, an empty HOME and `ZIG_GLOBAL_CACHE_DIR`); run `zig build` and then
`tests/cli-contract.sh` (stale binaries fail it); `git tag`, push the tag, `gh release create
--prerelease` with the tarball, its `.sha256` and the changelog section; tell dkbuild (it forbids `-`
in versions, so the recipe says `0.3.9_rc28`).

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
- Private X11 session: `Xvfb :N`, then `dkde-wm`, then the app, inside `dbus-run-session` with throwaway `HOME` and XDG
  dirs, `GIO_USE_VFS=local`, `GDK_DEBUG=no-portals`, `GSK_RENDERER=cairo`, `DKDE_SESSION_COMPOSITOR=dkde-wm`, `zig-out/bin`
  on PATH and failing stand-ins for the power commands. Drive it with `xdotool`, shoot with `import -window root`.
- In a `labwc -s` test script end the compositor with `kill $LABWC_PID`, never `$PPID` (as root that shut a machine down).
- After headless tests, look for leftover `dbus-daemon` processes with parent 1: enough of them use up the inotify
  instances and folder-watching tests fail.
- `dkde-pointer` key events from separate runs lose focus on a text entry: send a key sequence in one run.
- Logs on a real session: `~/.local/state/dkde/` (`session.log`, `session.previous.log`, one `dkde-<app>.log` each).

## Where the pieces are

- `dkde-run --inline`: `scripts/dkde-run`, `src/stream/` (`main.zig` capture and input, `input.zig` kitty
  keyboard and mouse parser, `overlay.zig` the Shift+F8 panel, `font.zig`), the compositor's `--app` mode
  in `src/compositor/src/main.zig` (`app_mode`, `buildBindings`, `onNewVirtualKeyboard`).
- Compositor modules split out of `main.zig` (2026-12-23): `screenlock.zig`, `pointerinput.zig` (pointer, constraints, shake), `windowanim.zig`, `overviewui.zig` (Scale, Expo, Alt+Tab), `applyconfig.zig` (compositor.toml, input and settings, autostart). They reach shared state through `main.zig`'s `pub` declarations and `main.server`; a `var` moved out of `main.zig` is used as `name.*` elsewhere. The same split for `src/files/window.zig`: `openwith.zig`, `dragdrop.zig`, `archiveui.zig`, `contextmenu.zig`, `undoui.zig`, `partitions.zig` (free functions taking `*FilesWindow`; `window.zig` keeps `pub const f = mod.f;` aliases).
- Shared GTK helpers: `common.widgets` (`clear`, `margins`, `marginsXY`); do not write those loops again.
- Screens: `tests/gui-smoke.py` starts 14 programs in a private headless labwc and checks each draws and stays up (in `tests/all.sh`; skipped without labwc, grim or dbus-run-session).
- dkde-help: `find.zig` (Ctrl+F bar and marks), `highlight.zig` (code-block colours; pure, fuzzed).
- Tiling: `src/compositor/src/layout.zig` (pure; six layouts, `neighbor`), used by the compositor and dkde-wm (`tests/wm-live.py` `tiling`).
- dkde-edit: `src/edit/lsp.zig` (protocol, pure) and `lspui.zig` (servers, only when `lsp-LANGUAGE` is set); Settings > Text editor writes those keys (`src/settings/editorpage.zig`).
- Config: `compositor.toml` is read from one file (first wins, never merged, no shipped copy) on purpose; `scripts/check-config-defaults.py` now checks its keys against `compositor.toml(5)`. `snip.toml` is new. stream, pointer and notify are command-line tools with no config; charmap, color and clock have no settings (what charmap remembers is state).
- PDF viewer: `src/pdf/` (`main.zig` window, `session.zig` edits, `signatures.zig`, `organise.zig`,
  `pageops.zig`, `book.zig` and `bookview.zig` for ebooks and comics, `isolate.zig` the page helper),
  `src/pdfcheck/`.
- Background work: `src/common/background.zig`, `busybar.zig`. Panel events: `src/panel/linewatch.zig`,
  `sysevents.zig`.
- Compositor test socket: `src/compositor/src/testipc.zig`, `tests/compositor-ipc.py`.
- Drive ownership: `src/parted/`, `src/files/ownership.zig`.
- Rules and decisions: `docs/rules.md`, `docs/decisions/`.

## CalDAV

Two-way sync of one calendar per account: `src/common/dav.zig` (HTTP over `std.http.Client.connect`, own PROPFIND/REPORT because 0.17 has none), `davxml.zig` (xml-zig reader), `davsync.zig` (engine: state file `~/.cache/dkde/caldav/ID.state`, ETag preconditions, server wins on conflict), `caldav.zig` (accounts `["caldav.ID"]` in dkde.toml, Secret Service keyring over GDBus, `syncAccount`), `davtest.zig` (test-only loopback server). UI: `src/settings/davpage.zig`; the calendar syncs on Sync now (`syncwork.Kind.caldav`). The keyring test is skipped unless `DKDE_KEYRING_TEST=1`; run it in `dbus-run-session` with a throwaway HOME and gnome-keyring (see the CHANGELOG note). Tried against Radicale 3.9 (env-driven test `DKDE_DAV_TEST_URL/USER/PASS`) but no other server; a locked keyring prompt is not handled (it says "locked"), and discovery from a server root is built (`davdiscover.zig`, Settings > Online accounts > Find my calendars; tested only against the loopback server).

## dkde-run --inline (not retested since rc11)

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

**Open (dkde-run).**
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

## Added 2026-12-27 (later): drop menu and DKDE's own file picker

- Files: a drag with the **right button** (or Alt held) asks Copy Here / Move Here / Cancel on drop (`src/files/dragdrop.zig`,
  `askDropMode`); the plain drag still moves, Ctrl copies. Compiles; **not click-tested** (no way to drag headless here).
- `src/common/filepicker.zig`: DKDE's own Open / Open several / Save / Select Folder window, to replace `gtk.FileDialog`
  (about 30 call sites; `grep -rn "gtk.FileDialog" src`). API: `common.filepicker.show(options, Data, callback, data)`;
  the callback gets the chosen files, an empty slice when cancelled. **Every caller is converted** (2026-12-27: edit, files Extract To, settings, calc, pdf, view, hex, calendar, parted, term, help, tasks, charmap); the first, dkde-edit's Open/Save As, 
  compiles and was seen in a private X11 session (Ctrl+O and Ctrl+Shift+S draw, Escape closes cleanly, no GTK critical);
  **not clicked through** (navigating, choosing, replace prompt, filters, multi-select). None of the others has been seen on a screen. Not done in the picker:
  Files' bookmarks in the sidebar, mounted drives, type-ahead search, a path bar of buttons.
- No `grim` or `wtype` on this machine. For a screenshot use the private X11 recipe under "How to work and test" (Xvfb,
  `dkde-wm`, `xdotool`, `import`).

## Added 2026-12-27 (evening): no stock GTK dialogs

- Own windows replace GTK's: `common/filepicker.zig` (Open, Save, Select Folder), `common/dialogs.zig` (message and confirmation
  windows; was `gtk.AlertDialog`; the window title is the message), `common/colorpicker.zig` (`show`, and `Button` for
  `gtk.ColorDialogButton`), `common/fontpicker.zig` (`show`, and `button` for `gtk.FontButton`). `grep -rnE "gtk\.(FileDialog|AlertDialog|ColorDialog|FontDialog|FontButton)" src` finds nothing.
- **Printing** (2026-12-27, later): `common/printdialog.zig` is our own print window (printer or Print to File, copies, collate, pages,
  paper, orientation, sides, colour); GTK still lays out and sends the pages. Callers build their `gtk.PrintOperation` in the answer
  and run it with `answer.run(op, parent, &err)`: a printer job runs as `.print`, a PDF goes through GTK's `.export` action
  (a `.print` job to "Print to File" never finishes). Seen: the window, and an editor print to a valid PDF file. **Not tried:**
  a real printer (this machine has no CUPS), view/pdf/calendar printing, page ranges, duplex. The printer list is read in the
  background; CUPS discovery here logs an Avahi error and is slow. `gtk.FileLauncher` (view, "show in folder") draws no dialog.
- `tests/dialogs-x11.py` (in `tests/all.sh`): opens 13 of these dialogs in a private Xvfb + dkde-wm session with xdotool, checks the
  title, that Escape closes it, that the program lives and that its log is clean, and prints a folder of screenshots (it deletes
  nothing: remove the folder). Mouse positions are for a 1280x800 screen; if a toolbar moves, the scenario fails with "no dialog".
  Seen: Open (view, pdf, hex, calc, edit), Save As (edit), delete confirmation (files), Add font (charmap), Run new task, Help
  Folders, Partitions More, Settings accent colour. Not clicked through: choosing in any of them, the Replace prompt, the font picker
  size spinner and the calendar font button.
- X11 note: popup menus (Help Folders, Partitions More) show a black strip at the top without a compositing manager (the known
  `dkde-no-shadow` case).
- **Disk:** `/` filled up (the repo's `.zig-cache` had grown to 25 GB). The caches of dkde and dksh were deleted with the owner's
  consent; the first full build after that is slow. Others: `dkconsole/.zig-cache` 3.9 GB, `~/.cache/zig` 1.1 GB.

## Added 2026-12-27 (night): the R5 audit of the whole tree

Twelve read-only audits (reports in `docs/bugs/R5-*.md`, git-ignored, so they live only on this machine) found
no critical defect. The confirmed ones, and the plausible ones that were real and small, are fixed (see the
Unreleased entries in `CHANGELOG.md`): the calculator's echo recursion (the one High), `LineWatch` use after free
in the panel, hex save/merge and fsync results, store signature handling, davsync delete threshold, elevate stdin
marker, picker lifetimes, compositor integer maths and shutdown order, xcomp memory budget, Files inline-edit use
after free, the greeter's symlink-following writes, and the test scripts that passed when a tool was missing.

Left open on purpose (design work or not confirmed): man pages are not installed (R5-BLD-001; the available
md2man drops tables and leaks the `%` header), PDF text/search/forms run unsandboxed (R5-PDF-002) and page drawing
still runs on the GTK thread with a 30 s deadline (R5-PDF-001), SET-003 (replayed licences.json needs a serial from
dkbuild), TSK-001 (thread-id reuse in the root renice script), panel `Command` open to any session-bus client
(by design, documented), plus the unread parts each report lists. `tests/all.sh` takes `DKDE_ZIG_ARGS` (for
`-Dwlroots=0.20`); tests that cannot run now exit 77 and are counted as skipped, scenarios without a window
title print ALIVE-ONLY. Lesson: the audit fix for the pickers (disconnecting the selection in `onDestroy`)
crashed every file dialog because the model was already gone; `tests/dialogs-x11.py` caught it. Pickers now set
`dead` and free in an idle. Not run for real: anything GUI beyond the dialogs script, the compositor on a screen.

Second pass (same night): the plausible findings were worked through too; each report was re-read against the
code, wrong ones left alone (CMP-010, CMP-011). Still open on purpose: R5-FIL-005 (stats and listing on the main
loop), R5-HEX-004 (salvage reads), R5-PDF-001/002 (drawing and text off the GTK thread, sandbox for everything),
R5-COM-009/015/024/028, R5-SES-006 (greeter decodes pictures in-process, now size-capped), R5-APP-008 (no SIGTERM
handler for drafts), BLD-009/018, the `FileManager1` service and `.desktop` `Exec` bare names (BLD-010), titles for
three dialogs-x11 scenarios. `events.carryOver` now keeps the rule when only the start moves; the editor's own
workaround is redundant and can go. Unread parts (see each report): config.zig, gfx.zig GL internals, effect files,
qemu/, protocols/, files window.zig (~2000 lines), labwc.zig, todos.zig, several settings pages, hex view.zig and
hexpat/parse.zig. Nothing from this pass has been run on a real screen, a real greetd/polkit/dinit, or a printer.

## Added 2026-12-27 (late night): third audit pass, the unread parts, and the opens

Reports `docs/bugs/R6-*.md` (every area; each lists files read and not read) and `R5-*.md` carry the dispositions;
git-ignored, so they exist only on this machine. Highlights fixed: calculator memory keys used freed memory
(R6-CALC-001), laplace/diff hangs and crashes, hexpat macro and recursion bombs, hex/bookmark/format lists that
skipped rows on long names (Delete/Open hit the wrong entry), `%+1` decoded as a byte in URL/trash names,
Bluetooth option injection through a device name, VALARM text overwriting task titles, many window-close
use-after-frees (calendar, pdf, settings, snip, tasks lists), greeter pictures decoded in a forked child and
remembered sessions kept in `/var/cache/dkde-greeter/state` (falls back to the shared folder), edit saves its
drafts on SIGTERM, Files Properties/preview now ask asynchronously, man pages are installed by `tools/md2roff.zig`
(`tests/man-install.sh PREFIX`), PDF page/thumbnail drawing runs in a background job (see below).

Biggest unverified change: PDF drawing moved off the GTK thread (`RenderJob`, `isolate.drawCancellable`,
`Session.pin/retire`). `tests/dialogs-x11.py` never opens a PDF: try real PDFs, close a tab while it draws, and a
hung helper before trusting it. Also not run for real: the compositor output/shutdown changes, greeter stall and
pictures, osk touch fix, Files async windows, parted dialogs, stream overlay, anything needing a printer, greetd,
polkit, dinit, a GPU or a real screen.

Round 11: Find and the OCR scan now lay pages out in the page helper (R5-PDF-002 partly), the compositor's hot-plug lock edge (R5-CMP-014), `to factors` of two large primes (R7-CALC-014) and the stoppable inverses (R7-CALC-015 partly) are fixed; the packaged `state` folder (R5-BLD-009 partly). Still open, with reasons: R5-PDF-002 (layout for select/copy, links, forms, ebook parse stay in the GUI process), R6-FIL-007 (copy engine's own stat/queryInfo calls, archive name checks, trash:
engine state machine, needs a network mount to test), HEX-017 (checksums/entropy on the GTK thread), R7-TSK-005
(`elevate.complete` cannot tell "window closed" from "no window"; settings guards its own callbacks), R5-COM-015
(TZID written without VTIMEZONE), R5-COM-024 (Secret Service plain session), R7-CALC-015 (exp/sinh of a million cannot be ticked), R5-BLD-009 (the `users` folder stays mode 1777: needs a root helper), R5-PNL-004/005 (by design), SET-003 (needs dkbuild). Files never read by any audit: see
the "not read" sections of the reports (mostly test bodies, compositor layout/place/overview/keys/render/
workspaces, hex disk/image/devsearch/buffer/bookmarks/patternrun read only in context, calc uncertain/evaljob/
export). Do not call the desktop fully audited yet.

Fourth pass (R8 reports, the files still unread): `common/dialogs.zig` windows now stop calling back when the
window they are transient for is destroyed first (R8-APPS-017; the callback's context leaks instead of being used
after free). Still never read by any audit: most of edit/editor.zig, doc.zig and other edit files, snip/main.zig
after line 800, stream overlay/font, help main/find, view canvas/gallery/keep/pure, files/window.zig (about
2000 lines), tests/compositor-robust.py lines 330-600, the layer-shell protocol XML (no upstream copy), the
Euclid/networking/statistics lessons, and the prose of the man pages beyond keys and defaults. R8-SHELL-404
(panel layer-shell windows may dangle after the compositor closes the surface) and R8-SHELL-605 (MOVERESIZE
cancel) need a real screen to confirm.

Fifth pass (R9, 2026-12-27): the files still unread were audited (src/edit, src/files/window.zig, view, snip, stream,
help, compositor-robust.py 330-715, xwm c.h, layer-shell XML, Euclid/networking/statistics lessons) and the confirmed
findings fixed. Reports are in docs/bugs/R9-*.md. Not changed: R9-EDT-007 (save rules edit the text by design),
R9-EDT-017 (LSP full-buffer sync needs a worker), R9-APP-008 (find debounce), R9-APP-012 (dialog serial, in common),
R9-APP-024 ('Y' glyph, no Spleen source), R9-MSC-009/010 and the animation checks (testipc has no such key). Not run
on a real screen: the two grim-dependent compositor cases, the Files foreign-drag change (R9-FIL-008), and the
view gallery/loader changes. Still only partly read: snip/main.zig is now read, but man page prose and the unread
tails listed in docs/bugs/R8-*.md remain.

Sixth pass (R10, 2026-12-27): every source file not named in an earlier report was read (settings pages, store
backends, notify/mounts, imgcodec/pcx, common appimage/appinfo/davdiscover, hex, tasks, charmap, snip/annot, the
unread calc tests, all 58 man pages, data, docs and spec files, po/dkde.pot regenerated) and confirmed bugs fixed.
Reports: docs/bugs/R10-*.md. The test suites now clean up after themselves (src/common/testtmp.zig, defer cleanup in
the tests, tests/dialogs-x11.py); after a full run /tmp holds only the live session's dkde-* entries. config.zig's
tmpPath still leaves small folders under .zig-cache. Still open: HEX-017 and the hex strings scan on the GTK thread,
R9-EDT-017, R5-COM-015, R7-TSK-005 (common/elevate), R9-APP-024 (glyph 'Y', no Spleen source), the grim-dependent
compositor cases, and everything that needs a real screen, greetd, polkit, a printer or a GPU. Decide: src/setup says
"no D-Bus/AT-SPI" but ai/DKDE-SPEC.md 10.4/12.5 say otherwise; the spec still calls -Dapp= "proposed" and lists labwc
tests. tests/build-dksh.sh is mode 644 in git (run it with bash).
