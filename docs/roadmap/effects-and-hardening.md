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

### 1. More effects (Wayland compositor)

* **Cover-flow Alt+Tab.** Windows fanned out like cover-flow. Reuse the per-window
  textures the switcher and the cube already render; the layout belongs in a pure,
  tested module (like `cube.zig`).
* **Zoom-to-window.** Zoom the screen onto one window (`Post.zoom` and its focus point
  already exist for the magnifier).
* **Gaps in what is done:** a window that is bending or wobbling is drawn without shadow
  or rounding until it settles; video (external-image) windows are not rounded.

Each new effect is: a pure module or function with tests, a config key in `config.zig` with
range checks, a row on the right Effects tab, man page rows, and a headless GLES check.

### 2. The X11 port (last of the effects, by the owner's decision)

`dkde-xcomp` (compositing manager) and `dkde-wm` (window manager) get the effects of
section "Done". What already helps:

* The shaders are shared (`src/compositor/src/fx.zig`); the new shaders (`frag_round`,
  `frag_shadow`, `vertex_pos`) can be linked by `src/xcomp/src/gl.zig` like the others.
* The maths is pure and has no wlroots: `anim.zig`, `cube.zig`, `snow.zig`,
  `nightlight.zig`, `corners.zig`, `wobble.zig`, `filters.zig`, `config.zig`.

What needs real work, to be confirmed by reading `xcomp` when it starts:

* Per-window textures in `xcomp` (the animation styles, the flat desktop changes, the
  shadow and rounding passes) instead of the compositor's scene walk.
* `dkde-wm` cooperation for roll-up (crop or resize), dimming (it knows transient-for) and
  hot corners (pointer position). `dkde-wm` ignores `rollup` today.
* Night light and the colour filters are the cheapest: they only change the final matrix.

### 3. Hardening audit, open items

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

### 4. Smaller items

* Sound page: poll the volume and mute slider (skip while it is being dragged), or react to
  events instead of polling.
* Install wayvnc / xrdp on the test machine when dkbuild's recipes exist, and check them.
* Windows versions of the PDF viewer, calculator and hex editor: see `windows-apps.md`.

## The next release candidate

Version `0.3.9-rc14`. Steps (the release itself only when the owner asks):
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
* Never touch a real disk (`dkde-parted`: image files only), never power off the machine,
  never stop a process by name: stop the ones that were started, by id or unit.

## Not verified

Everything above was checked headless (GLES software or radeonsi renderer, private
session), plus unit tests. Not run: real monitors and multi-screen layouts, a real login
session, touch, the hot corners on more than one screen, night light across a real
evening, the new Settings rows beyond the pages that were opened, `dkde-xcomp` with any of
the new effects.
