% COMPOSITOR.TOML(5) Version 0.3.9-rc32 | DKDE Manual
% DKDE contributors
% 2026-12-13

# NAME
compositor.toml - settings of the DKDE Wayland compositor (dkde-compositor) and the X11 window manager (dkde-wm): layout, window placement, keyboard shortcuts, input devices, virtual desktops, window rules, mouse gestures and desktop effects

# SYNOPSIS
~/.config/dkde/compositor.toml

$XDG_CONFIG_HOME/dkde/compositor.toml (when XDG_CONFIG_HOME is set)

$DKDE_COMPOSITOR_CONFIG (an explicit path that replaces both)

# DESCRIPTION
compositor.toml is a TOML file read by **dkde-compositor**(1), by **dkde-wm**(1) (the X11 window manager) and by **dkde-xcomp**(1) (the X11 compositing manager). The three programs share the parsing code, so one file configures whichever of them runs your session. The pages of **dkde-settings**(1) for windows, effects, shortcuts, keyboard, touchpad and desktops write it; it can also be edited by hand with any text editor.

Search terms: window manager settings, tiling or floating windows, window gaps, snap to screen edge, window placement, remember window size and position, window rules, always on top, sticky window, keyboard shortcuts, keybindings, hotkeys, key repeat, keyboard layout, natural scrolling, tap to click, pointer speed, virtual desktops, workspaces, mouse gestures, animations, blur, desktop cube, wobbly windows, colour filter, magnifier, zoom, Alt+Tab switcher.

Every key is optional. A missing file, a missing table or a missing key means the built-in default shown below. There is no system-wide copy of this file: unlike most DKDE configuration files, compositor.toml has no counterpart under **$XDG_DATA_DIRS/dkde/**, so the defaults are the ones compiled into the programs.

# FILE LOCATION AND PRECEDENCE
```text
  built-in default in the program                                  (lowest)
        |   (there is no system file for compositor.toml)
        v
  which file is read - first match wins, the files are NOT merged:

    1. $DKDE_COMPOSITOR_CONFIG                   (any path; highest)
    2. $XDG_CONFIG_HOME/dkde/compositor.toml
    3. $HOME/.config/dkde/compositor.toml
    4. none of these (no HOME): defaults only
        |
        v
  a key present and valid in that file replaces the default
  a key that is missing or wrong keeps the default
```
The whole file is read again on every change, starting from the defaults each time. A key you delete is therefore back at its default after the next save; nothing from an earlier version of the file lingers. If **DKDE_COMPOSITOR_CONFIG** is set, the other two locations are not looked at at all.

The same pattern applies to the keyboard layout, where several sources compete:

```text
  [input] layout / variant / options in compositor.toml     (highest)
        |
  XKB_DEFAULT_LAYOUT, XKB_DEFAULT_VARIANT, XKB_DEFAULT_OPTIONS
  already in the environment of the program
        |
  KEY=VALUE lines in ~/.config/labwc/environment (or
  $XDG_CONFIG_HOME/labwc/environment); a variable that is already set
  in the environment is not overridden by this file
        |
  libxkbcommon's own default (us)                           (lowest)
```
Settings > Keyboard writes the labwc environment file (for the login screen and for labwc) as well as this file.

Reading, watching and errors:

- The compositor watches the folder that holds the file (inotify: close-after-write, moved-in, deleted, moved-out) and applies a change at once. Editors that save by writing a new file and renaming it are handled. **kill -HUP** *PID* also reads it again (dkde-compositor only; dkde-wm and dkde-xcomp rely on the file watch). At startup the folder is created if it is missing (one level only, mode 0755) so the watch can be set up.
- To dkde-compositor, and to every program that is starting, a syntax error makes the whole file count as absent: the log says **compositor.toml is not valid TOML; using the defaults** and every setting, including your shortcuts and rules, goes back to its default until the file is fixed. This differs from panel.toml, which keeps the settings in force, and from a running dkde-wm or dkde-xcomp, which keep them too (**not valid TOML; keeping the settings in use**), as they do while the file is missing.
- A wrong value (wrong type or out of range) is reported and only that key falls back to its default; the rest of the file is used. Each report is one line on standard error (the compositor's log), in the form **FILE: [table] key = VALUE: expected RANGE; using DEFAULT**. See DIAGNOSTICS.
- Unknown tables and unknown keys are ignored without a message, so a misspelled key silently has no effect. Compare the spelling with the tables below. Names with a dash (**edge-snap**) and names with an underscore (**master_ratio**) are not interchangeable: they are spelled exactly as shown.
- Key and value text is case-sensitive: **"Tiling"** is not **"tiling"**.
- The file is not written by the compositor. Only Settings and you write it.

# [windows]
| Key | Type | Default | Meaning |
|---|---|---|---|
| layout | string | "floating" | How windows are arranged: **"floating"** (windows keep the size and place they have) or **"tiling"** (one master window on the left, the others stacked on the right). Super+T switches at run time. Anything else is reported and floating is used. |
| tile_layout | string | "master-stack" | How tiled windows share the screen: **"master-stack"** (one master on the left, the rest stacked on the right), **"columns"**, **"rows"**, **"bottom-stack"** (master on top, the rest side by side under it), **"grid"** or **"monocle"** (every window fills the area; the one in front shows). Super+Shift+T cycles through them for the session. |
| gap | integer | 6 | Pixels between tiled windows and between them and the screen edge. 0 to 200. |
| master_ratio | number | 0.55 | The master window's share of the width when tiling. 0.1 to 0.9. An integer such as **1** is outside the range and reported; write **0.5**, not **.5** (TOML needs the leading zero). |
| focus | string | "click" | **"click"** or **"follow"**. **"follow"** makes keyboard focus follow the mouse. Implemented in **dkde-wm** only; dkde-compositor always focuses on click and ignores the value (an invalid value is still reported by both). |
| edge-snap | boolean | true | Dragging a window to a screen edge snaps it: left or right half, a corner quarter, the top edge maximizes. A preview shows where it will land. A snapped window dragged away by its title gets back the size it had before it was snapped, under the pointer. |
| snap-layouts | boolean | true | While a window is dragged to the top of the screen, a card of more layouts (thirds, mixed) appears; dropping on it fills the zone and offers the other windows for the empty zones (snap assist). Needs **edge-snap**. When either is false the preview is hidden. |
| snap-layout-choices | array of integers | [1, 5, 6, 7] | Which of the eight layouts the card offers, numbered 1 to 8 in reading order: 1 two halves, 2 two thirds and one third, 3 one third and two thirds, 4 three thirds, 5 four quarters, 6 a half and two quarters, 7 two quarters and a half, 8 top and bottom. **dkde-snap**(1) (Super+Z) shows the same ones. An empty list shows no card (the top edge then maximizes) and makes Super+Z show all eight; numbers outside 1 to 8 are skipped with a warning. Chosen in Settings, Personalization, Windows. |
| snap-windows | boolean | true | Dragged windows meet (stick to) the edges of other windows and of the screen. |
| placement | string | "cascade" | Where a new floating window opens: **"cascade"** (each one offset from the last), **"center"**, **"smart"** (where it covers the other windows least) or **"pointer"** (centred on the pointer). A matching rule with **position**, **x** or **y** wins; remembered geometry also wins. |
| rollup-height | integer | 36 | How tall a window is left when rolled up (the **rollup** action), in pixels, 16 to 120: its title bar. |
| remember-geometry | boolean | true | A floating window opens as big and where it was when its program last closed it (per application id on Wayland, per WM_CLASS instance on X11). Skipped for dialogs, windows a rule sizes or places, and tiled windows. Does nothing while **[window-memory] enabled** is false in dkde.toml(5). Stored in **$XDG_STATE_HOME/dkde/window-geometry** (see FILES). |
| inactive-opacity | number | 1 | Opacity of windows that do not have the focus, 0.1 to 1; **1** means no dimming. An integer is accepted too (**1**). A value outside the range is reported and 1 is used. |

# [workspaces]
| Key | Type | Default | Meaning |
|---|---|---|---|
| count | integer | 4 | Number of virtual desktops, 1 to 9. Super+1 to Super+9 switch, Super+Shift+1 to 9 carry the focused window. If you lower the count, windows on desktops that no longer exist move to the last remaining one, and the active desktop becomes the last one if it was removed. A non-integer is reported and 4 is used. |

# [input]
Keyboard and pointer devices. These are applied to real devices (virtual keyboards bring their own keymap). On Wayland the keyboard is set through xkb; on X11, **dkde-wm** runs **setxkbmap** and **xset r rate** for the layout and repeat keys and ignores the pointer keys (use xinput there).

| Key | Type | Default | Meaning |
|---|---|---|---|
| layout | string | unset | xkb layout, for example **"us"**, **"de"**, **"us,ru"**. Unset leaves it to XKB_DEFAULT_LAYOUT and the labwc environment file. On X11 the value may contain only letters, digits and the characters **, : ( ) + - .**; anything else is refused with a warning. |
| variant | string | unset | xkb variant, for example **"intl"**. |
| options | string | unset | xkb options, for example **"ctrl:nocaps"** or **"grp:alt_shift_toggle"**. |
| repeat_rate | integer | 25 | Key repeats per second, 1 to 200. |
| repeat_delay | integer | 600 | Milliseconds before a held key repeats, 100 to 3000. |
| natural_scrolling | boolean | unset | Scroll direction like a phone, for touchpads and mice that libinput reports as supporting it. Unset leaves the device's own setting. A string is reported and ignored. |
| tap_to_click | boolean | unset | Tapping a touchpad clicks. Unset leaves the device's own setting. |
| numlock | boolean | true | Num Lock is on when the session starts, so the number pad types digits. A string is reported and true is used. |
| shake_to_find | boolean | true | Shaking the mouse hard makes the pointer grow, for as long as it is shaken (up to **shake_size**), and shrink back a moment after the shaking stops. |
| shake_size | integer | 0 | The most the shaken pointer grows, 2 to 64 times its size; 0 lets it grow to a third of the height of the screen. Settings has it on the Mouse page. Other values are reported and 0 is used. |
| pointer_speed | number | unset (acts as 0.4) | libinput pointer acceleration from -1 (slowest) to 1 (fastest). If the key is missing, the compositor uses **0.4** (a little faster than libinput's own 0) on every pointer with acceleration. Out of range values are ignored (reported), which also means the 0.4 stays. |

If the layout in the file is not valid xkb, the log says **the keyboard layout in compositor.toml is not valid; keeping the current one**. When the environment variable **DKDE_TTY** is set (as **dkde-run --inline** does), the key repeat timer of virtual keyboards is switched off, because the terminal that feeds them repeats held keys itself.

# [keys]
Keyboard shortcuts, added on top of the built-in set. The table maps a key to an action; both are strings.

```toml
[keys]
"W-Return" = "exec dkde-term"     # Super+Enter opens the terminal
"A-Tab"    = "none"               # remove a built-in shortcut
"W-S-Left" = "move-to-prev"
"W-C-A-S-F1" = "exec notify-send hello"
```

**Key syntax.** Zero or more modifier letters, each followed by **-**, then an xkb key name: **S** Shift, **C** Ctrl, **A** Alt, **W** Super (the logo key). Examples: **C-A-t** (Ctrl+Alt+T), **A-S-Tab**, **W-Left**, **Print**, **XF86AudioMute**. The key name is looked up case-sensitively first and then without regard to case; a single capital letter (**W-Q**) means the same key as the small one (**W-q**: Shift is written **S-**); **"W-minus"** and **"W-equal"** name the - and = keys. A bare **Super_L** (no modifier) fires when it is pressed and released with nothing in between. A key name that xkb does not know is logged (**unknown key name in a shortcut**) and the binding skipped.

**Replacement rule.** A binding for a key replaces whatever that exact key and modifier set did before, including a built-in one. **"none"** only removes. Entries in **[keys]** are applied after the built-in set. Do not bind the same key twice in one file; which entry wins is not specified.

**Locked screen.** No action runs while the screen is locked.

**Actions.** An action is one of the following words. Actions that act on a window act on the focused (top) window.

| Action | Effect |
|---|---|
| exec COMMAND | Run COMMAND through the shell, detached. A command starting with **dkde-** keeps the compositor's log; other commands run with their output discarded. An empty command is invalid. |
| quit | End the session (the compositor exits). |
| close | Ask the window to close. |
| next-window, prev-window | Alt+Tab style window cycling; with **[effects] switcher** set, opens or steps the preview switcher. |
| maximize, fullscreen | Toggle. |
| float | Take the window out of the tiling, or put it back. |
| toggle-layout | Switch between floating and tiling. |
| cycle-tile-layout | Tiling: the next arrangement (master-stack, columns, rows, bottom-stack, grid, monocle). |
| focus-left, focus-right, focus-up, focus-down | Tiling: move focus to the window in that direction (in monocle, to the previous or next window). |
| swap-left, swap-right, swap-up, swap-down | Tiling: the focused window changes places with its neighbour in that direction. |
| swap-master | Tiling: the focused window becomes the master; the master swaps with the next window. |
| tile-grow, tile-shrink | Tiling: widen or narrow the master by 5 percent of the area. |
| workspace N | Go to desktop N (1 to 9; **workspace 0** and above 9 are invalid). |
| workspace-prev, workspace-next | Previous or next desktop, wrapping around. |
| move-to-workspace N | Carry the window to desktop N (1 to 9). |
| move-to-prev, move-to-next | Carry the window to the neighbouring desktop. |
| snap REGION | Put the window in a region of the screen and keep it out of the tiling. REGION: **left-half, right-half, top-half, bottom-half, left-third, middle-third, right-third, left-two-thirds, right-two-thirds, top-left, top-right, bottom-left, bottom-right**. |
| snap-step DIRECTION | Super+arrow as in Windows 11. DIRECTION: **left, right, up, down**. A window that is not snapped goes to the left or right half (Up maximizes it); from a half, Up and Down go to the quarters; from a quarter, Up and Down go back to the half or to the whole screen, and Left and Right to the neighbouring quarter; Right on the left half (Left on the right half) gives the window back its size from before it was snapped; Down on a maximized window or a bottom quarter does the same. A press that would leave the screen does nothing. |
| put POSITION | Move the window, keeping its size: **top-left, top, top-right, left, center, right, bottom-left, bottom, bottom-right**. |
| sticky | On every desktop, or back to one. |
| rollup | Roll the window up to its title bar, or back down (the Wayland compositor; **[windows] rollup-height** says how tall the bar is). |
| above, below | Keep the window over or under the others (toggle). |
| show-desktop | Minimize every window of the desktop, or bring them back. |
| opacity-up, opacity-down | Change the focused window's opacity by 0.1 steps. |
| scale | Show every window of the desktop to pick one (needs **[effects] scale**). |
| expo | Show every desktop as a tile (needs **[effects] expo**). |
| zoom-in, zoom-out, zoom-reset | Magnify the screen (needs **[effects] zoom** and the GLES renderer). |
| zoom-window | Zooms the screen onto the focused window so that it fills most of the output (92 percent of the side that limits it, at most 8 times), keeping the window in the middle; the same action again, or **zoom-reset**, zooms back out. Does nothing when the window already fills the output, while the screen is locked, or without **[effects] zoom** and the GLES renderer. **zoom-in** and **zoom-out** leave it and follow the pointer again. |
| next-filter | Step through the colour filters. |
| show-pointer | Draw a ring around the pointer to find it. |
| lens, fire, paint, paint-clear | Magnifying lens, flames at the pointer, draw on the screen, wipe the drawing (each needs its **[effects]** key). |
| group, next-tab, prev-tab | Window tab groups (needs **[effects] groups**). |
| shelf | Shrink the window to a thumbnail at the screen edge, or bring it back (needs **[effects] shelf**). |
| none | Do nothing; as a value in **[keys]** it removes the shortcut. |

An invalid key or action is reported as **[keys] "KEY" is not a key; ignored** or **[keys] "KEY" = "ACTION": not an action; ignored**, and a value that is not a string as **[keys] "KEY": expected a string; ignored**.

The **built-in shortcuts** are in effect unless you remove or replace them. Console switching (Ctrl+Alt+F1 to F12) always works and cannot be changed here.

| Keys | Action |
|---|---|
| Super (tap) | exec dkde-panel msg toggle-menu (Start menu) |
| Ctrl+Alt+T | exec dkde-term |
| Ctrl+Alt+L | exec dkde-panel msg lock |
| Ctrl+Alt+Delete | exec dkde-panel msg power |
| Ctrl+Shift+Escape | exec dkde-tasks |
| Print, Shift+Print | exec dkde-snip, exec dkde-snip --full |
| XF86AudioRaiseVolume, XF86AudioLowerVolume, XF86AudioMute | dkde-panel msg volume-up, volume-down, volume-mute |
| XF86MonBrightnessUp, XF86MonBrightnessDown | dkde-panel msg brightness-up, brightness-down |
| Ctrl+Alt+Left, Ctrl+Alt+Right | workspace-prev, workspace-next |
| Ctrl+Alt+Shift+Left, Ctrl+Alt+Shift+Right | move-to-prev, move-to-next |
| Alt+Tab, Alt+Shift+Tab | next-window, prev-window |
| Alt+F4 | close |
| Super+A, Super+F | maximize, fullscreen |
| Super+Left, Right, Up, Down | snap-step left, right, up, down (as in Windows 11: halves, then quarters, maximize, and back) |
| Super+Z | exec dkde-snap (the layout picker) |
| Super+Ctrl+Alt+Shift+A to M | the regions that **dkde-snap**(1) presses through the virtual keyboard (A left-half, B right-half, C top-half, D bottom-half, E left-third, F middle-third, G right-third, H left-two-thirds, I right-two-thirds, J top-left, K top-right, L bottom-left, M bottom-right) |
| Super+T | toggle-layout |
| Super+Shift+T | cycle-tile-layout |
| Super+H, J, K, L | focus-left, focus-down, focus-up, focus-right |
| Super+Shift+H, J, K, L | swap-left, swap-down, swap-up, swap-right |
| Super+Shift+Return | swap-master |
| Super+Ctrl+H, Super+Ctrl+L | tile-shrink, tile-grow |
| Super+D | show-desktop |
| Super+W | scale |
| Super+Shift+E | expo |
| Super+E | exec dkde-files |
| Super+I | exec dkde-settings |
| Super+= , Super+- , Super+0 | zoom-in, zoom-out, zoom-reset |
| Super+Shift+Z | zoom-window |
| Super+Ctrl+F | next-filter |
| Super+P | show-pointer |
| Super+M | lens |
| Super+Shift+F | fire |
| Super+Shift+P, Super+Shift+C | paint, paint-clear |
| Super+C | put center (brings a window whose title bar is off screen back to the middle) |
| Super+G, Super+], Super+[ | group, next-tab, prev-tab |
| Super+Shift+S | shelf |
| Super+Shift+R | rollup |
| Super+Ctrl+Up, Super+Ctrl+Down | opacity-up, opacity-down |
| Super+Shift+Space | float |
| Super+Shift+Escape | quit |
| Super+1 to 9 | workspace 1 to 9 |
| Super+Shift+1 to 9 | move-to-workspace 1 to 9 |

Alt+left-drag moves a window and Alt+right-drag resizes it from the nearest corner; these mouse gestures are not part of **[keys]**. Under **dkde-compositor --kiosk** there are no shortcuts and **[keys]** is ignored; under **--app** only Alt+Tab, Alt+Shift+Tab, Alt+F4, Shift+F8 (Settings on the Audio page) and your **[keys]** exist.

# [[rules]]
Per-window rules: an array of tables, one **[[rules]]** block per rule. A rule says what to do with a window whose application id or title matches.

```toml
[[rules]]
app_id = "mpv"
floating = true
position = "bottom-right"
opacity = 0.95

[[rules]]
title = "*Preferences*"
workspace = 2

[[rules]]
app_id = "dkde-calc"
width = 420
height = 640
above = true
```

**Matching.** **app_id** and **title** are globs: **\*** matches any run of characters (including none), **?** exactly one character; matching ignores case; the whole text must match, so **"firefox"** does not match **"firefox-esr"** but **"firefox\*"** does. If both are given, both must match. A rule with neither is reported (**[[rules]] needs an app_id or a title to match; ignored**) and dropped, so it can never match everything. On Wayland the id is the window's xdg app_id; for an X11 program under Xwayland it is its WM_CLASS class. dkde-wm matches the WM_CLASS instance or class, and the title.

**Order.** All matching rules apply, in file order, field by field: a later rule overrides an earlier one only for the fields it sets. Put general rules first and specific ones after.

**When.** The rules are evaluated once, when the window first appears. Changing a window's title afterwards, or editing the rules, does not move windows that are already open; the new rules apply to windows opened after the change.

| Key | Type | Meaning |
|---|---|---|
| app_id | string (glob) | Application id to match (class on X11). |
| title | string (glob) | Window title to match, as it is when the window appears. |
| floating | boolean | **true** keeps the window out of the tiling; **false** tiles it. |
| workspace | integer, 1 to 9 | Open on that desktop. A number above **[workspaces] count** is ignored at run time. Out of 1 to 9 the key is reported and ignored. |
| sticky, above, below | boolean | On every desktop; over all windows; under all windows. **above** and **below** exclude each other (setting one true clears the other). |
| maximized, fullscreen | boolean | Open maximized or fullscreen. |
| opacity | number, 0.1 to 1 | Window opacity (an integer **1** is accepted). |
| position | string | Place the window: **top-left, top, top-right, left, center, right, bottom-left, bottom, bottom-right**, keeping its size. |
| x, y | integer, -20000 to 20000 | Position in pixels (absolute coordinates on the screen layout). If only one is given, the other is the work area's own edge. They win over **position** and over **placement**. |
| width, height | integer, 50 to 20000 | Size in pixels. |

Any key with a wrong type is reported (**[[rules]] KEY: expected true or false; ignored**) and that key alone is dropped; the rest of the rule is kept. A rule that sets size or place also turns off the remembered geometry for that window.

# [gestures]
Mouse gestures: holding **Super** and dragging with the **right** mouse button draws a stroke; letting go runs the action. Needs **[effects] gestures = true**. The stroke is reduced to the directions it went in: **L**, **R**, **U**, **D** (left, right, up, down), repeated directions merged; moves shorter than 28 pixels are ignored. A name is one to six of these letters. The values are the actions of **[keys]**.

```toml
[effects]
gestures = true

[gestures]
"DR" = "close"           # down, then right
"LR" = "show-desktop"
```
The built-in gestures are **L** workspace-prev, **R** workspace-next, **U** maximize and **D** show-desktop; your entries are checked first. An invalid name is reported (**[gestures] "KEY" is not a gesture (one to six of L R U D); ignored**).

# [effects]
All effects are off by default. dkde-settings writes these keys on its Effects page. "GLES" means the effect needs wlroots' GLES2 renderer (the default on real hardware, **WLR_RENDERER=gles2**); with the pixman software renderer it switches itself off and the log says **effects: not using the GLES renderer; zoom and colour filters are off**. On X11 the same keys apply to **dkde-wm** and **dkde-xcomp**; see COMPATIBILITY for which are implemented there. A key of the wrong type is reported and treated as off.

| Key | Type | Default | Meaning |
|---|---|---|---|
| animations | boolean | false | Windows fade and grow when opened or restored, shrink when minimized, and fade when closed. A window that is snapped, maximized or put back glides from its old rectangle to the new one, and the outline shown while a window is dragged to an edge grows out of the window and follows the target (the glide needs GLES; without it the window jumps). Parts need GLES. |
| animation-ms | integer | 200 | Duration of those animations in milliseconds, 50 to 2000. |
| scale | boolean | false | Enables the **scale** action (Super+W): every window of the desktop at once; click one or press Return to choose, Escape leaves. |
| expo | boolean | false | Enables **expo** (Super+Shift+E): every desktop as a tile; click one, or drag a window onto another tile. |
| switcher | string | "off" | **"off"**, **"strip"**, **"ring"** or **"coverflow"** (the window in front faces you, large, with the others standing turned on both sides; the turn needs the GLES composer, without it they stand flat). Alt+Tab shows window previews: Tab steps, Shift+Tab goes back, releasing Alt picks the window, Escape cancels. |
| trailfocus | boolean | false | Windows further back in the focus order are more see-through, instead of one dimming for all unfocused windows. |
| opacify | boolean | false | Windows on top of the one the pointer is over turn see-through. |
| shelf | boolean | false | Enables **shelf** (Super+Shift+S). |
| groups | boolean | false | Enables tab groups: **group** (Super+G), **next-tab**, **prev-tab**. |
| gestures | boolean | false | Enables the mouse gestures above. |
| filter | string | "none" | Colour filter for the whole screen (GLES): **none, negative, grayscale, sepia, high-contrast, protanopia, deuteranopia, tritanopia**. The last three simulate how the screen looks with that colour-vision deficiency; they are not corrections. Super+Ctrl+F steps through them at run time. |
| close-effect | string | "fade" | How a closing window goes (GLES): **fade**, **burn** (flames climb the window and burn it away), **shatter** (it breaks into pieces of glass that fall), or **random** (one of the three each time). It also takes the styles of **open-style**: **slide**, **tv**, **genie**, **dream**, **spin**, **flip**, **fall**, **accordion** (a genie runs down into the bottom middle of the screen). None of them runs with **animations** off. |
| open-style | string | "zoom" | How a window appears and comes back from minimized (needs **animations**; the bending styles need GLES and are a fade without it): **zoom** (grow and fade), **fade**, **slide** (rises into place), **tv** (switches on like an old TV), **genie** (grows out of the bottom middle of the screen, where the taskbar is), **dream** (wavy), **spin**, **flip** (turns about its vertical axis), **fall** (drops in, tipping), **accordion**, or **random** (one of them each time). |
| minimize-style | string | "zoom" | How a window is minimized: the same names as **open-style**; **genie** runs it down into the bottom middle of the screen, **zoom** shrinks it toward there. |
| pointer-trail | string | "none" | Little lights behind the pointer (GLES): **none, sparkle, comet, rainbow**. |
| click-effect | string | "none" | What a click leaves (GLES): **none, burst** (sparks fly out), **stars**. |
| zoom | boolean | false | Enables Super+= , Super+- , Super+0 magnification around the pointer (GLES). |
| lens | boolean | false | Enables Super+M, a round magnifying lens that follows the pointer (GLES). |
| wobbly | boolean | false | Windows swing like jelly when dragged, snapped or maximized (GLES). |
| blur | boolean | false | Blur what is behind translucent windows (GLES). |
| motion-blur | boolean | false | A faint trail behind moving things (GLES). |
| cube | boolean | false | Switching desktops turns a cube (GLES; at least three desktops). |
| snow | boolean | false | Snow falls over the desktop (GLES). |
| workspace-switch | string | "none" | How the screen changes when another workspace is chosen (GLES): **none**, **cube** (a turning cube, three or more workspaces), **slide**, **zoom** (pulls back, slides, comes forward), **cover** (the new workspace slides over the old), **fade** (cross-fade) or **flip** (turns over like a card). **cube = true** is the same as **workspace-switch = "cube"**; a **workspace-switch** other than none wins. |
| night-light | boolean | false | The screen turns warmer between **night-light-start** and **night-light-end**, over half an hour at each end, and joins any **filter** in use (GLES). |
| night-light-temperature | integer | 3500 | The colour temperature in kelvin, 1000 to 6500; lower is warmer, 6500 changes nothing. |
| night-light-start, night-light-end | string | "21:00", "07:00" | Times of day as **HH:MM**, 24-hour, local time. The schedule may run past midnight; the same start and end means all day. |
| wobble-stiffness | integer | 100 | How hard a wobbly window snaps back, as a percent of the usual, 25 to 300. |
| wobble-friction | integer | 100 | How quickly a wobbly window settles, as a percent of the usual, 25 to 300; lower swings for longer. |
| motion-blur-amount | integer | 50 | How much of the last frame the **motion-blur** effect mixes in, as a percent, 10 to 90. |
| blur-strength | integer | 2 | How strongly **blur** blurs the background, 1 (light) to 4 (heavy). |
| switch-speed | integer | 100 | How fast **workspace-switch** changes desktops, as a percent of the usual, 25 to 300. |
| zoom-step | integer | 25 | How much each magnifier step (Super+= and Super+-) zooms, as a percent, 10 to 100. |
| dim-parent | integer | 0 | While a dialog has the focus, the window it belongs to (the dialog's parent window) is drawn darker by this many percent, 0 to 80; 0 is off. Needs the GLES renderer. |
| shadow-size | integer | 0 | A soft shadow the compositor draws under each window, in pixels, 0 to 60; 0 is off. For windows that draw none of their own (GTK programs draw theirs). Needs the GLES renderer. |
| shadow-strength | integer | 45 | How dark the shadow is, as a percent, 5 to 100. |
| corner-radius | integer | 0 | Cuts window corners round, in pixels, 0 to 30; 0 leaves them square. Maximized and full-screen windows stay square. Needs the GLES renderer. |
| focus-glow | boolean | false | A soft glow around the window that has the focus. Needs the GLES renderer. |
| focus-glow-color | string | "#4a90d9" | The glow's colour as **#rrggbb**. |
| weather | string | "none" | Things that fall or drift over the desktop (GLES): **none, snow, rain, leaves** (autumn leaves), **petals** (blossom), **fireflies** (blinking, wandering lights), **bubbles** (rising rings), **matrix** (columns of falling green light). **snow = true** is the same as **weather = "snow"**; a **weather** other than none wins. |
| weather-amount | integer | 100 | How many of them, as a percent of the usual number, 1 to 100. |
| weather-speed | integer | 100 | How fast they move, as a percent, 25 to 300. |
| water | boolean | false | Ripples spread from the pointer as it moves (GLES). |
| fire | boolean | false | Enables Super+Shift+F: flames follow the pointer (GLES). |
| paint | boolean | false | Enables Super+Shift+P to draw on the screen with the pointer, Escape to stop, Super+Shift+C to wipe (GLES). |

Super+P (show-pointer) draws a ring around the pointer without any **[effects]** key.

# [corners]

Hot corners: an action that runs when the pointer rests in a corner of a screen.

| Key | Type | Description |
|---|---|---|
| top-left, top-right, bottom-left, bottom-right | string | An action as in **[keys]** (for example **scale**, **expo**, **show-desktop**, **workspace-next**, **lens**). The pointer must be within three pixels of the very corner; it runs once, and the pointer has to leave and come back to run it again. A corner that touches another screen is not a corner. |
| delay-ms | integer | How long the pointer waits in the corner first, 0 to 5000 (default 250). |

```toml
[corners]
top-left = "scale"
bottom-right = "show-desktop"
delay-ms = 300
```

# EXAMPLES
A tiling layout with wider gaps, a US keyboard with Caps Lock as Ctrl, and six desktops:

```toml
[windows]
layout = "tiling"
gap = 10
master_ratio = 0.6

[input]
layout = "us"
options = "ctrl:nocaps"

[workspaces]
count = 6
```

Floating windows that open where the pointer is, dim when unfocused, and are remembered:

```toml
[windows]
placement = "pointer"
inactive-opacity = 0.85
remember-geometry = true
snap-windows = true
```

A few effects (these need the GLES renderer for blur):

```toml
[effects]
animations = true
animation-ms = 150
switcher = "strip"
blur = true
```

Try a different file without touching your own, from a terminal in a nested session (the compositor only starts inside another Wayland session or on a free console; use a scratch file path of your choice):

```text
DKDE_COMPOSITOR_CONFIG=/tmp/test-compositor.toml dkde-compositor
```

# FILES
**~/.config/dkde/compositor.toml**
: This file.

**$XDG_STATE_HOME/dkde/window-geometry** (default **~/.local/state/dkde/window-geometry**)
: Remembered window geometry, one program a line: **NAME X Y WIDTH HEIGHT**, with a comment at the top. At most 500 programs, sizes of at least 80 by 40 pixels and at most 16000. Written when a floating window closes and its geometry changed; the state folder is created one level deep only, so if its parent does not exist nothing is remembered. Safe to delete. Shared by dkde-compositor and dkde-wm.

**~/.config/labwc/environment**
: KEY=VALUE lines read at start (not on reload); each variable not already set is set. Settings > Keyboard writes XKB_DEFAULT_* there.

**~/.config/dkde/autostart**
: A shell script that replaces the compositor's built-in session programs; not part of this file.

**~/.config/dkde/dkde.toml**
: Read by dkde-wm for the accent colour, dark mode and font of its title bars; not configuration of this file.

# DIAGNOSTICS
Reports appear in the compositor's log (standard error, or **~/.local/state/dkde/dkde-compositor.log** when Settings > For developers has log files on), as **PATH: MESSAGE**. dkde-wm and dkde-xcomp print the same messages prefixed with a time. To see them, run **dkde-compositor** from a terminal, or read the log file, after saving the file.

**compositor.toml is not valid TOML; using the defaults**
: The file has a syntax error somewhere. Find it with a TOML checker or by reading the file; everything is at default until it is fixed.

**[windows] gap = 300: expected 0 to 200; using 6**
: A number outside its range. The same shape is used for **repeat_rate, repeat_delay, count, animation-ms, master_ratio, pointer_speed** (that one says "ignored").

**[windows] layout = "dwindle": expected "floating" or "tiling"; using floating**
: An unknown word. Likewise for **placement**, **focus**, **switcher** (**expected off, strip, ring or coverflow**) and **filter** (**not a filter; using none**).

**[windows] snap-windows: expected true or false; using true**
: A boolean written as text (**"true"**) or a number. Booleans must be bare **true** or **false**.

**[[rules]] needs an app_id or a title to match; ignored**
: A rule with neither key.

**unknown key name in a shortcut: NAME**
: The key part is not an xkb key name; check it with **xev** or **wev**.

**the keyboard layout in compositor.toml is not valid; keeping the current one**
: **[input]** layout, variant or options was refused by xkb.

# SECURITY CONSIDERATIONS
**exec** shortcuts run arbitrary commands as you, so protect the file as you would a shell profile: it should be writable only by you. The compositor does not check the file's permissions. The file is read from your own account only, but **DKDE_COMPOSITOR_CONFIG** can point anywhere; do not set it from untrusted input. On X11 the keyboard layout and key repeat values are passed to **setxkbmap** and **xset** through the shell; dkde-wm refuses values with characters outside letters, digits and , : ( ) + - . and quotes the layout.

# CONCURRENCY AND ATOMICITY
Settings and editors may write the file while the compositor is running; the programs re-read it after the write finishes. A half-written file that is not valid TOML is treated as a syntax error until the next write completes, which may briefly reset all settings. Prefer saving with an editor that writes to a temporary file and renames.

# COMPATIBILITY
The same file is read by **dkde-compositor** (Wayland), **dkde-wm** and **dkde-xcomp** (X11), so a setting can be silently unused by the one you are running:

| Setting | dkde-compositor | dkde-wm | dkde-xcomp |
|---|---|---|---|
| [windows] layout, tile_layout, gap, master_ratio, placement, snap-windows, edge-snap, snap-layouts, snap-layout-choices, remember-geometry | yes | yes | no |
| [windows] focus = "follow" | no (always click) | yes | no |
| [windows] inactive-opacity, [[rules]] opacity, trailfocus, opacify | yes | sets _NET_WM_WINDOW_OPACITY | applies it |
| [workspaces], [keys], [[rules]], [gestures] | yes | yes | no |
| [input] keyboard | yes | via setxkbmap, xset | no |
| [input] natural_scrolling, tap_to_click, pointer_speed | yes | no | no |
| animations, open-style, close-effect, blur, blur-strength, cube, workspace-switch, switch-speed, snow, weather, water, motion-blur, motion-blur-amount, filter, zoom, zoom-step, zoom-window, lens, night-light, shadow-size, shadow-strength, corner-radius, focus-glow, dim-parent | yes (GLES) | no | yes |
| rollup, rollup-height, [corners] | yes | yes | no |
| scale, expo, switcher (strip, ring, coverflow), wobbly, wobble-stiffness, wobble-friction, fire, paint, shelf | yes | no (logged once) | no |
| groups, gestures | yes | yes | no |

Keys may be added in later versions; unknown keys are ignored, so a newer file works with an older program. dkde-compositor replaced labwc as the default compositor; labwc has its own configuration (**~/.config/labwc/**) which this file does not affect.

# LIMITATIONS
A file larger than 1 MiB is not read (the programs behave as if it were not there). A value of the wrong kind in **[input]** (a number where text goes, text where a number goes) is reported and ignored. There is no per-output or per-workspace configuration. **[[rules]]** cannot match on anything besides application id and title. A **[keys]** entry cannot pass modifiers other than Shift, Ctrl, Alt and Super.

# SEE ALSO
dkde-compositor(1), dkde-wm(1), dkde-xcomp(1), dkde-settings(1), dkde-snap(1), panel.toml(5)

# VERSION
This manual describes dkde 0.3.9-rc32 and the work after it. The file format has no version number of its own.
