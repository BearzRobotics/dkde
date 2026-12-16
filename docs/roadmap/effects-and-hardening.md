# Effects, hardening and the next release candidate

Status on 2026-12-15. This lists what is done, what is left and in what order. It describes
the plan, not behaviour: the manual pages (`compositor.toml.5.md`, `dkde-settings.1.md`) and
the source say what exists now. Nothing here has been run on real hardware yet, only
headless (see "Not verified").

## Why now

`fenriros.dev` is live and this version goes to the public betas, so the work is a hardening
phase (the audit, `docs/bugs/AUDIT-2026-12-14.md`, kept locally) and a larger set of optional
compositor effects. The owner wants "as many effects as we can possibly have", and the X11
versions **after** all of them exist.

## Done (all on `master`)

| Area | What |
|---|---|
| Settings | VPN section on the Network page (import, edit, OpenVPN user name). Network, Sound and Bluetooth pages keep themselves current (`src/settings/poll.zig`). |
| Panel | Start button can show an image (`start-icon`). |
| Test tool | `dkde-pointer` no longer drops the first key or loses Ctrl chords. |
| Effects page | Five tabs: Animations, Windows, Switching, Screen, Fun. |
| Animations | `open-style`, `minimize-style`, `close-effect`: zoom, fade, slide, tv, genie, dream, spin, flip, fall, accordion, random. |
| Weather | `weather` = snow, rain, leaves, petals, fireflies, bubbles, matrix, with `weather-amount` and `weather-speed`. |
| Window look | `shadow-size`, `shadow-strength`, `corner-radius`, `focus-glow`, `focus-glow-color`. |
| Desktops | `workspace-switch` = cube, slide, zoom, cover, fade, flip. |
| Screen | `night-light` with temperature and schedule; hot corners (`[corners]`). |
| Windows | `rollup` action (Super+Shift+R), `rollup-height`; `dim-parent` dims the window a dialog belongs to. |
| Details | `wobble-stiffness`, `wobble-friction`, `motion-blur-amount`, `blur-strength`, `switch-speed`, `zoom-step`. |
| Passwords | `proc.run` and `elevate` scrub every password a command was given from its output, the log and the last-error text; a process holding a password is made non-dumpable (`proc.protectMemory`). |
| Idle | The compositor's idle inhibitor counts only mapped windows. |

## Left, in order

The owner's decision (2026-12-15): do these in order, finish with the audit of the new code
and the documentation pass (`ai/DOCUMENTATION.md`), and then make the next release candidate
without asking again. The test machine (192.168.1.157, FenrirOS, musl) may be used as needed;
it may break; its real session is not disturbed (see "Rules").

| # | Step | Done when |
|---|---|---|
| 1 | Cover-flow Alt+Tab | pure layout module with tests; `switcher = "coverflow"`; Settings row; man page; headless check |
| 2 | Zoom-to-window | action and key; zooms onto the focused window and back; tests; man page; headless check |
| 3 | The X11 port of the effects | the effects of "Done" that can work on X11 do, in `dkde-xcomp`/`dkde-wm`, checked under Xvfb; the rest is listed as not on X11 in the man pages |
| 4 | Hardening audit, open items | each item fixed with a test, or recorded as deferred with the reason |
| 5 | Test machine | current build installed there (labels checked, see the test-machine notes), the new pages and effects run in a private session there |
| 6 | Audit of the new code and the documentation pass | see below |
| 7 | Release candidate `0.3.9-rc14` | see "The next release candidate" |

### 1. Cover-flow Alt+Tab

Windows fanned out like cover-flow. Reuse the per-window textures the switcher and the cube
already render; the layout belongs in a pure, tested module (like `cube.zig`).

### 2. Zoom-to-window

Zoom the screen onto one window (`Post.zoom` and its focus point already exist for the
magnifier).

### 3. The X11 port (last of the effects)

`dkde-xcomp` (compositing manager) and `dkde-wm` (window manager) get the effects of "Done".
What already helps:

* The shaders are shared (`src/compositor/src/fx.zig`); the new shaders (`frag_round`,
  `frag_shadow`, `vertex_pos`) can be linked by `src/xcomp/src/gl.zig` like the others.
* The maths is pure and has no wlroots: `anim.zig`, `cube.zig`, `snow.zig`,
  `nightlight.zig`, `corners.zig`, `wobble.zig`, `filters.zig`, `config.zig`.

What needs real work, to be confirmed by reading `xcomp` when it starts:

* Per-window textures in `xcomp` (animation styles, flat desktop changes, shadow and rounding
  passes) instead of the compositor's scene walk.
* `dkde-wm` cooperation for roll-up (crop or resize), dimming (it knows transient-for) and
  hot corners (pointer position). `dkde-wm` ignores `rollup` today.
* Night light and the colour filters are the cheapest: they only change the final matrix.

Gaps in what is done: a window that is bending or wobbling is drawn without shadow or
rounding until it settles; video (external-image) windows are not rounded.

### 4. Hardening audit, open items

Compositor: wrong-typed `[input]` values are silent, touch is ignored, no cap on the config
size, idle inhibit counts windows on other desktops. Greeter: no live layout switch, visible
prompts not masked. Panel: no cap on an IPC line, wallpaper decoding on the UI thread, icons
rebuild too often. dkde-edit autosave on the UI thread; the drop-down terminal can start
twice. Session scripts: no clean stop on SIGTERM, a 3 s lock assumption, no screensaver
inhibit, stale seatd pid. Administrator dialog: no timeout on the sudo child, non-atomic
service-editor writes, the unlocked password is kept in plain memory. Calc (`1 N to kg m/s^2`,
`x/0`, `1_000`), viewer and hex editor (very large images, UI-thread loads), snip, the disk
tool (loop-device leak, no rollback), the store catalog parser. **Not yet audited:** calendar
UI, the firewall pages of the task manager, seatd, `dkde-xcomp`.

Smaller items alongside: poll the Sound page's volume and mute slider (skip while dragging);
wayvnc / xrdp on the test machine when dkbuild's recipes exist. Windows versions of the PDF
viewer, calculator and hex editor stay in `windows-apps.md`.

### 6. Audit of the new code and the documentation pass (final step)

Everything added since `0.3.9-rc13` is reviewed and documented to the standard in
`ai/DOCUMENTATION.md` (and `docs/manpages/template.md`):

* **Code review of the new code**: compositor effects (`anim.zig`, `cube.zig`, `snow.zig`,
  `corners.zig`, `nightlight.zig`, `wobble.zig`, `gfx.zig`, `fx.zig`, `render.zig`,
  `config.zig`, `main.zig` changes), the settings page and polling, the VPN code, the start
  icon, the password scrubbing and memory protection, and every new X11 piece. Look for:
  unchecked sizes and integer conversions, leaks and ownership, shader and GL state left
  behind, input from the config file, secrets in output.
* **Interface inventory against help and manuals**: every key, action, option and
  environment variable added is in the man page with type, default, range, validation,
  interactions and an example; every program's `--help` still matches.
* **Documentation files**: `compositor.toml.5.md`, `dkde-settings.1.md`, `dkde-compositor.1.md`,
  `dkde-panel` (`start-icon`), the README, `docs/architecture.md`, `docs/handoff.md`,
  `ai/HANDOFF.md`, the CHANGELOG.
* **Checks**: `zig build`, `zig build test`, `python3 tests/doc-coverage.py`, the
  cli-contract, and the representative examples from the manuals run.
* Report what was checked and what could not be.

## Status at the release (2026-12-15)

Steps 1 to 4 and 6 are done: cover-flow, zoom-to-window, the X11 port (checked under Xvfb on
the test machine), the hardening items below, and the review of the new code against
`ai/DOCUMENTATION.md` (man pages, CHANGELOG, handoff). Step 5 was done as the X11 checks: the
xcomp/xwm sources were built and run in a private Xvfb on the test machine; its installed
system and real session were not touched.

Hardening items fixed with tests: password scrubbing and `protectMemory`; settings files over
1 MiB; wrong-typed `[input]` values; the sudo probe watchdog; atomic dinit service saves; the
double drop-down terminal; calc `1_000` and `1 N to kg m/s^2`.
Deferred after rc14 and then done (2026-12-16, in `CHANGELOG.md` under Unreleased): the panel IPC line
cap, touch input, the greeter layout switch and visible prompts, the panel wallpaper on a thread,
dkde-edit autosave on a thread, the unlocked password in a locked page, huge images in the viewer and
hex, snip, parted's loop device, the store catalog. Still open (in `docs/bugs/AUDIT-2026-12-14.md`):
desktop icons rebuild fully on each change, the tray serves one client at a time, start-menu work on the
UI thread, PDF thumbnails on the UI thread, session SIGTERM teardown.

## The next release candidate

Version `0.3.9-rc14`, made after step 6 without asking again (owner, 2026-12-15). Steps:
write the CHANGELOG section from the table above; bump `build.zig.zon` and the `version`
constant in the compositor, `xwm` and `xcomp`; run `zig build`, `zig build test`,
`python3 tests/doc-coverage.py` and the cli-contract; make the source tarball and build it
from an empty home in a network-less namespace; tag, push, `gh release create`.

## Rules for testing the compositor here

* Every headless compositor run sets `DKDE_NO_AUTOSTART=1`, or its autostart starts pipewire,
  wireplumber and the panel and takes the real sound devices.
* Private `XDG_RUNTIME_DIR` and `HOME`, under a capped scope
  (`systemd-run --user --scope -p MemoryMax=...`); after the run nothing may use that
  directory and `pgrep -ax pipewire` shows only the user's own.
* Keyboard shortcuts do not work under `--kiosk`; the test tool's Super chords are not
  delivered reliably, Ctrl+Alt chords are.
* The test machine (192.168.1.157) may break and may be reinstalled, but other people use
  it: run a private session, not its real one. Copying files into `/usr` must not carry
  the source folder's SELinux label (`cp -a dir/. /usr/` once made `/usr` `user_home_t` and
  locked every login out); check with `restorecon -n -v`, never change SELinux's mode, `/etc`,
  PAM or passwords there.
* Never touch a real disk (`dkde-parted`: image files only), never power off the machine,
  never stop a process by name: stop the ones that were started, by id or unit.

## Not verified

Everything above was checked headless (GLES software or radeonsi renderer, private
session), plus unit tests. Not run: real monitors and multi-screen layouts, a real login
session, touch, the hot corners on more than one screen, night light across a real
evening, the new Settings rows beyond the pages that were opened, `dkde-xcomp` with any of
the new effects.
