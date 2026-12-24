# Tiling mode (Wayland and Xorg)

Asked 2026-12-23. **It already exists** (found the same day; the first version of this note wrongly said not started):

- dkde-compositor and dkde-wm share `layout.zig`: floating or tiling (one choice for all workspaces; per workspace is not done), one master window on the left and
  the rest stacked on the right, a gap and a master width ratio (`[windows] layout`, `gap`, `master-ratio` in
  compositor.toml). Super+T switches, Alt+Shift+Space floats or tiles the focused window, dialogs and fixed-size
  windows always float, Settings > Windows has the choices. See COMPOSITOR-SPEC.md section 14 and
  dkde-compositor(1).

## Built 2026-12-23

More layouts (`[windows] tile_layout`: master-stack, columns, rows, bottom-stack, grid, monocle; Super+Shift+T cycles), keyboard focus and swap by direction (Super+H/J/K/L, with Shift), swap with the master (Super+Shift+Return) and resize the master (Super+Ctrl+H/L), in both dkde-compositor and dkde-wm; the choice is also in Settings > Windows. All of the geometry is in `layout.zig` with property tests (no overlap, inside the area, for 1 to 40 windows).

## What is still missing (to build)

- Moving a tiled window to another workspace by key (the existing move-to-workspace keys already do).
- Dragging the divider between tiles; a tile order that follows a drag.
- Per-monitor layouts, and tiles that survive unplugging a monitor.
- A tiling toggle in the panel's workspace indicator.

All of it stays in the shared pure `layout.zig` (rectangles in, rectangles out) so both back ends are unit-tested without
a display; each back end only applies the rectangles.
