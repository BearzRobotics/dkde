% VIEW.TOML(5) Version 0.3.9-rc13 | DKDE Manual
% DKDE contributors
% 2026-12-13

# NAME
view.toml - configuration of the DKDE image viewer (dkde-view)

# SYNOPSIS
~/.config/dkde/view.toml

$XDG_DATA_DIRS/dkde/view.toml (system defaults)

# DESCRIPTION
view.toml holds the settings of **dkde-view**(1). All keys are in one table, **[view]**. The viewer writes the ones you change from its menus (fit, enlarge, backdrop, order, going round, which panes show) and the window size when it closes; the file can also be edited by hand. Search terms: image viewer settings, fit to window, enlarge small pictures, transparent background, checkerboard, sort order, slideshow speed, JPEG quality, sharp pixels, thumbnail strip.

# FILE LOCATION AND PRECEDENCE
```text
  built-in default < system view.toml ($DKDE_DATA_DIR, <prefix>/share/dkde,
                     or first $XDG_DATA_DIRS/dkde) < ~/.config/dkde/view.toml
```
Keys missing from your file take the system value and then the default below. A wrong-typed value is ignored with a warning in the log. A syntax error is reported with file, line and column; defaults are used and the file is not overwritten until it is fixed. Unknown keys are kept; saving keeps comments. Values are read when the viewer starts.

# [view]
| Key | Type | Default | Meaning |
|---|---|---|---|
| fit | string | "best" | How a picture fits when opened: "best" (all of it) or "width". Any other text means best. |
| upscale | boolean | false | Fitting may enlarge pictures smaller than the window. |
| backdrop | string | "checker" | Behind transparent parts: checker, black, white or none. Any other text means checker. |
| sort | string | "name" | Order of a folder's pictures: name (numbers in numeric order), date or size. Any other text means name. |
| reverse | boolean | false | Reverse that order. |
| loop | boolean | true | Next after the last picture goes to the first. |
| gallery | boolean | false | Show the thumbnail strip (Ctrl+F9). |
| properties | boolean | false | Show the properties pane (F9). |
| statusbar | boolean | true | Show the status bar. |
| slideshow-seconds | integer | 5 | Seconds per picture, clamped to 1-3600. |
| jpeg-quality | integer | 92 | Quality when a JPEG has to be written again, clamped to 10-100. |
| sharp-from | number | 2.0 | From this zoom (2 = 200%) pixels show as sharp squares; clamped to 1-32. An integer is accepted. |
| width, height | integer | 960, 680 | Window size in pixels. The size to start at. Never written by the program; unset, the window opens as it was last left (**[window-memory]** in dkde.toml(5)). |
| maximized | boolean | false | Start maximised. The size to start at. Never written by the program; unset, the window opens as it was last left (**[window-memory]** in dkde.toml(5)). |

# EXAMPLES
```toml
[view]
fit = "width"
backdrop = "black"
sort = "date"
reverse = true
slideshow-seconds = 10
```

# SEE ALSO
dkde-view(1)
