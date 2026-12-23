# Tiling mode (Wayland and Xorg)

Asked 2026-12-23. **It already exists** (found the same day; the first version of this note wrongly said not started):

- dkde-compositor and dkde-wm share `layout.zig`: floating or tiling per workspace, one master window on the left and
  the rest stacked on the right, a gap and a master width ratio (`[windows] layout`, `gap`, `master-ratio` in
  compositor.toml). Super+T switches, Alt+Shift+Space floats or tiles the focused window, dialogs and fixed-size
  windows always float, Settings > Windows has the choices. See COMPOSITOR-SPEC.md section 14 and
  dkde-compositor(1).

## What is missing (to build)

- More layouts: columns, rows, a bottom stack, a grid, monocle (one window full, the others behind). A setting
  `[windows] tile-layout` and a key to cycle.
- Keyboard control while tiled: move focus by direction, swap the focused window with its neighbour or with the master,
  grow and shrink the master, move a window to another workspace.
- Dragging the divider between tiles; a tile order that follows a drag.
- Per-monitor layouts, and tiles that survive unplugging a monitor.
- A tiling toggle in the panel's workspace indicator.

All of it stays in the shared pure `layout.zig` (rectangles in, rectangles out) so both back ends are unit-tested without
a display; each back end only applies the rectangles.
