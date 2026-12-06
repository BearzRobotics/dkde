# Handoff, 2026-12-05

Where dkde stands after the audit-and-fix run, what to do next, and the rules that
govern the work. Written for whoever (person or AI) picks this up. The older
`ai/HANDOFF.md` is history from November 12–13; this file supersedes it.

Read `ai/AGENTS.md` (engineering standards), `docs/rules.md` (rules learned the hard way,
gathered from code comments) and `CONTRIBUTING.md` first.

## Session handoff, 2026-12-05 (rc3, bug-hunt round 2)

**Where it stands.** v0.3.9-rc3 is released (pre-release) and master equals it plus docs commits. Everything
from the second bug-hunt round is merged: 110 findings, one commit each (`R2-<AREA>-NNN`, see `git log`), all
handled; the full suite (`zig build test`, `zig build`, `tests/test-reach.py`, `tests/session-scripts.sh`,
`tests/cli-contract.sh`) passed before the tag. The owner will install rc3 or the next ISO dual-boot on a
laptop: that is the second real-hardware point of reference.

**What this session did, in order.** (1) Software (dkde-store): Flatpak and apk backends, "Also available
from", an Output pane, icon fallbacks, polkit-friendly flatpak commands, a Software sources page in Settings
(`src/settings/sourcespage.zig`), a Start-menu pin. (2) A round-2 audit by nine auditors (`docs/bugs/R2-*`,
git-ignored; index `R2-README.md`, live checks `R2-10-live-verification.md`, per-batch `R2-PROGRESS-A1..A5`).
(3) Fixes in batches by area, each batch run against the full suite before the next. (4) Extra bugs found while
testing: tooltips were drawn off the bottom edge (the compositor ignored `xdg_popup.reposition`; fixed in
`Popup` in the compositor), and the screenshot toolbar was never re-placed when its window changed size.
The toolbar now sits beside the selection like Flameshot's (`annot.barLayout`), and the hint mentions scrolling.

**Decisions the owner made.** Qalculate is the standard for the calculator; the only deviation allowed is the
decimals setting (so `and`/`or`/`not` are logical outside programmer mode, `1/2(3)` is 1/6, `diff(f,x,n)` is
the n-th derivative). A terminal notice names its pane. Library code (zig-pkg, third_party, other repos) is
never edited: report it instead (zigimg panics are contained by a child process, not fixed).

**Not done / open.**
- The Flatpak install crash in the owner's real session (`General protection exception`, stripped build, store
  0.3.9-rc2) was **not reproduced** with the current build: install and remove of DOSBox ran in a polkit-active
  session without a crash. Unconfirmed whether it is fixed. If it comes back: build with
  `-Doptimize=ReleaseSafe -Dstrip=false`, run it, read `~/.local/state/dkde/dkde-store.log` and stderr.
- R2-CORE-004 (cross-program lock for the calendar state file) is a design question, left open. R2-CALC-008 is
  partial (the solver finds stretches only on a -50..50 grid). Disagreements with Qalculate left alone: `%` as
  mod, space-joined numbers (`2 3`), `x(3)` for an undefined `x`, `1/2[3]`, symbolic logic printing as
  `logic_and(x, 1)`.
- Visible behaviour changes to check by hand: an app started from another app gets its own Task Manager row
  (TASK-005); ending init, the session root or Task Manager's own tree asks first (TASK-004).
- Not exercised in a live session: the compositor, terminal, X11 and Task Manager fixes (tests and headless
  runs only), TASK-001 (affinity dialog), the image child process on real files. xcomp compiles on the test
  machine (it needs the xcb and GLES development files; it builds from `src/xcomp`, not `-Dapp=`).
- Known and unfixed: the Software window sometimes opens partly off-screen on a 768 px screen (cascade
  placement); the apk list shows only guessed apps when no catalog.json is found.
- The owner's mouse problem was hardware (the kernel did not see the device).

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

**Next steps, in order.** (1) The owner tests rc3 / the next ISO on the laptop and reports; triage into
`docs/bugs/PROGRESS.md`-style rows. (2) Reproduce or retire the Flatpak install crash. (3) Hand-check the
Task Manager changes (TASK-004/005), the screenshot toolbar on a real screen, Software sources with a real
second repository. (4) Taskbar icons-only polish and the dkde-store items queued in "State" below. (5) dinit
service work waits for the owner's own distro. (6) One more rc if testing finds things, then the first release.

## State

- **Release candidate 0.3.9-rc3** is out (2026-12-05): tag `v0.3.9-rc3`, asset `dkde-v0.3.9-rc3.tar.gz`,
  sha256 `0a4b9f90ef13e374cc79638edfaec0db68b89211d99faea35f241ede010a651e`. dkbuild recipe version `0.3.9_rc3`.
  It carries the second bug-hunt round (110 findings, all handled; see CHANGELOG), Software (Flatpak + apk),
  and the screenshot fixes. (rc2 was 2026-12-02, sha256 `54ada94508815c47821b337f829261b7beea541ff76333f433ce204a082d31ab`.)
  Queued for after it (owner's requests): **taskbar in icons-only mode** stays icon-sized when a window is
  open, a blue underline marks an open app, a number badge for several windows, hover shows a list to pick a
  window; **dkde-store** (Software; skeleton in src/store, design in docs/appstore.md) needs the apk backend
  (repository given with `--repository http://HOST:8080/x86_64/Packages.adb`, never baked into an ISO), the
  polkit helper and the Flatpak backend.
- Release candidate 0.3.9-rc1 was out as a GitHub pre-release (tag `v0.3.9-rc1`,
  asset `dkde-v0.3.9-rc1.tar.gz`, sha256 `37995d60e0f871f5a1e6c9efc0d15f509e552feee2678d74231972e2b6928c7b`).
  It was built from an empty cache with the network off. dkbuild's recipes carry it as
  `0.3.9_rc1` (dkbuild forbids `-` in versions); the download URL keeps the hyphen.
- **master is ahead of the rc** by the PDF work described below. Nothing after the rc is
  released. The owner chose to wait for real-hardware tests before another candidate.
- **The audit** (`docs/bugs/`, git-ignored, 328 findings): all fixed except the items under
  "Open". `docs/bugs/PROGRESS.md` is the table of what was fixed in which commit.
- `CHANGELOG.md` has an "Unreleased" entry (PDF work) above the 0.3.9-rc1 entry, which has
  the test list and the "Not yet tried" list. Keep both current.

### What changed since the rc (all on master)

- **pdf-zig 0.11.0 with its OpenSSL backend** (`-Dopenssl=true` is set in `build.zig`; needs
  OpenSSL 3.5 or later, so the dkbuild `dkde` recipe needs it as a build and run
  dependency). pdf-zig asks that a program including OpenSSL be distributed under LGPL 3
  or later; dkde is GPL-2.0-or-later. That licensing question is the owner's and is not
  settled.
- **File > Signatures…** (`src/pdf/signatures.zig`): claims, coverage, whether the signed
  bytes are unaltered, changes after signing. Never says "valid". Who signed is checked only
  against certificates in `~/.local/share/dkde/pdf-trust/` (and `time-stamps/`); never one
  a file carries. Revocation is always "not checked" (nothing is fetched). It runs on a
  thread (`common.background`). Test files in `src/pdf/testdata/` are signed with a
  throwaway key.
- **A signed or certified file asks before the first change** (`Session.begin` returns
  `error.SignedFile`; `DocView.askAboutSigned`). The check is cheap and can miss a signature
  that only the full listing finds.
- **Save path**: follows links, keeps attributes (`fsio.saveDocument`), refuses when the file
  changed on disk since it was read (`fsio.stamp`), refuses when another tab holds the same
  file with unsaved changes and reloads clean tabs (`Window.mayWrite`/`wrote`). Reads are
  limited to regular files up to 1 GiB. Split writes each part through `createFileAtomic`
  and removes what it made on failure.
- **Renderer**: matrices cairo cannot use are skipped (`usable`), per-glyph operator and
  component budgets (cff.zig, type1.zig, truetype.zig) and a per-page pattern-cell budget
  (`Work` in render.zig).
- **Pages are drawn in a helper process** (`src/pdfrender/isolate.zig`): the same
  executable run as `dkde-pdf --render-helper`. Landlock (files: fonts and system libraries
  read-only; network on kernel 6.7+), `no_new_privs`, rlimits, a 30 s per-page timeout, and
  a dead helper is replaced. All four drawing sites (`cached`, `thumbSurface`, print,
  Organise preview) go through `render.isolate.renderPage`; `dkde-pdfcheck` still draws in
  its own process on purpose. Without Landlock it runs apart but unshut, and logs that.
  `dkde-pdf --check-sandbox` tests the shutting-in; `tests/all.sh` runs it.
- **Flatten Form** draws read-only fields with non-Western text using an embedded font
  (pdf-zig `widgetsWith`); it refuses when no installed font has the characters.
- **Organise Pages** shows a warning when pages of one file end up in separate pieces
  (links between pieces are lost, shared fields split) or when a source is signed.
- **Files**: right-click a picture, "Set as Wallpaper" (id `wallpaper` in the `item` list;
  users with their own list must add it).
- Earlier in the same run (already in the rc): window-freezing work (`common/background.zig`,
  `busybar.zig`; calculator, hex patterns, calendar sync, Help), the JSON test socket
  (`-Dtest-ipc`, `src/compositor/src/testipc.zig`), drive take-ownership (parted format and
  Files via udisks), image viewer fixes, qalc-matching temperatures.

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
   drive and password prompt, mount-and-chown for non-ext filesystems. Windows calendar is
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
  `organise.zig`, `pageops.zig`), `src/pdfrender/` (renderer, `isolate.zig` helper,
  codecs), `src/pdfcheck/`.
- Background work: `src/common/background.zig`, `busybar.zig`.
- Compositor test socket: `src/compositor/src/testipc.zig`, `tests/compositor-ipc.py`.
- Drive ownership: `src/parted/`, `src/files/ownership.zig`.
- Rules and decisions: `docs/rules.md`, `docs/decisions/`.
