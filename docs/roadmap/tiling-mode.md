# Tiling mode (Wayland and Xorg)

Requested 2026-12-23: an optional tiling mode for the desktop, on both dkde-compositor (Wayland) and dkde-wm (Xorg).

Status: planned, not started. Floating stays the default; tiling is a switch, so nobody gets it by surprise.

Per the labwc deprecation decision, it targets dkde-compositor and dkde-wm only, not labwc.

## Scope

- A per-workspace layout setting: floating (today), or tiled. A window can still be floated on request, and dialogs, popups and fixed-size windows always float.
- Layouts, in this order: master and stack, columns, and a binary split (like i3/bspwm). The split and the master ratio can be changed from the keyboard and by dragging the divider.
- Keyboard first: focus, move, swap, resize, toggle float, change layout. Keys go in `compositor.toml` and the WM's own config. Mouse drag-to-tile keeps working with the existing snapping.
- Gaps and border width are settings. Per-monitor layouts, with windows keeping their tile when a monitor is unplugged and replugged.
- A tiling toggle in Settings (Windows or Keyboard page) and in the panel's workspace indicator.

## Shared design

One layout engine in `src/common`, pure geometry: windows and a layout in, rectangles out. Both back ends use it, so it is unit-tested and fuzzed without a display. Each back end only applies the rectangles (xdg-toplevel configure on Wayland, ConfigureWindow on X11) and tracks which windows are tiled.

## Open questions

- Whether a window that asks for a size (a terminal with a cell grid) is rounded to its size increments or left with a gap.
- How tiling mixes with the existing edge snapping and with the panel's reserved area (exclusive zones).
- Whether labwc users get anything: no, by the decision above.
