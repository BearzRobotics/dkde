# 0004 — dkde-term no longer has a dkconsole mode

**Status:** DONE 2026-12-26. **Decided by:** the project owner.

## Decision
dkde-term does not embed dkconsole's renderer any more. dkconsole stays its own program, the modern replacement for
agetty on a virtual terminal; dkde-term is the graphical terminal. A profile that still says `mode = "dkconsole"` loads as
an ordinary profile and the log says the mode is gone.

## Why
The mode existed to give dkde-term what dkconsole did around a terminal. Of that, dkde-term already had Kitty
graphics (and sixel and iTerm2), the mouse and any Pango font; it lacked a background picture and keyboard copy mode.
Both were built into dkde-term the same day (`background-image`, `copy-mode`, Ctrl+Shift+Space), so the mode cost more
than it gave: a second renderer, a 2.5 MB source dependency, its own settings files, and code that the terminal panel
embedded in dkde-files and dkde-edit had to be kept apart from.

## What went
`src/term/look.zig`, `consolelook.zig`, the `dkconsole` dependency in `build.zig.zon` and `src/term/build.zig`, the Mode
row in Settings, `mode` in term.toml, and about ninety lines of the look interface in `view.zig`.

## What is not there any more
Bitmap (PSF) console fonts and the console look, dkconsole's `app` and `run` commands and its key help overlay, and the
shared `~/.config/dkconsole/config.toml`. Use dkconsole itself on a virtual terminal for those.
