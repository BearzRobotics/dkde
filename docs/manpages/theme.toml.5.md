% THEME.TOML(5) Version 0.3.9-rc32 | DKDE Manual
% DKDE contributors
% 2026-12-13

# NAME
theme.toml - a DKDE theme

# DESCRIPTION
A theme is a folder NAME holding theme.toml and, optionally, style.css and the pictures theme.toml names. It lives in **~/.local/share/dkde/themes/NAME** (one user; **$XDG_DATA_HOME/dkde/themes/NAME**) or **PREFIX/share/dkde/themes/NAME** (everyone; also each **XDG_DATA_DIRS** folder). Folders named in **DKDE_THEME_PATH** (colon-separated, each holding theme folders) are searched first, to try a theme without installing it; the first folder that holds the name wins. NAME is the theme's id: letters, digits, dot, dash and underscore, at most 64 characters, not starting with a dot. A theme.toml larger than 256 KiB is not read. The theme in use is **theme** under **[appearance]** in **dkde.toml**(5), which Settings > Appearance sets. **dkde-theme**(1) makes an empty theme, checks one and tries one.

Every group and key is optional. What a theme does not set stays as the built-in look gives it. The values go in this order, later ones winning:

```
  built-in defaults
      <  the system files (share/dkde/*.toml)
      <  THE THEME
      <  the user's own files (~/.config/dkde/*.toml)
```

So a distribution can ship a theme as its look, and a person's own choice still beats it. Choosing a theme in Settings removes the person's own values for the keys the theme sets, so the theme shows at once. A theme with a mistake is skipped as a whole and the built-in look stays; the reason goes to standard error of the program.

Paths (**image**, **slideshow-dir**, **background**, **logo**) may be relative to the theme folder, absolute, or start with **~/**.

# [theme]
name
: The name shown in Settings; the folder name when empty.

description, author, license, version, url
: For people, kept with the theme. Settings shows the **name**; **dkde-theme list** prints the id, name, folder and description.

# [appearance]
The keys of **[appearance]** in **dkde.toml**(5): **accent**, **dark**, **font**, **monospace-font**, **icon-theme**, **ui-icon-theme**, **cursor-theme** (the mouse pointer; its size is the user's own, under **[accessibility]**). **export-toolkits** is about the machine and cannot be set by a theme. Icon themes and fonts a theme names must be installed (under **share/icons** and **share/fonts**); the theme folder holds only what is named by path.

# [colors], [colors-light], [colors-dark]
Colours of the interface, any colour GTK reads (**#rrggbb**, **rgb()**, **rgba()**, a name, **shade()**). **[colors-light]** and **[colors-dark]** apply only to that scheme (**dark** in **[appearance]**, or the person's own choice) and win over **[colors]**. A value that is not a plain colour is ignored. The keys, with the stylesheet variable each sets:

```
  bg  fg  chrome-alt  surface  surface-dim  container  fg-dim  outline
  outline-strong  selection  primary  success  warning  caution  danger  osd
```

**fg-dim** sets **@dkde_fg_dim**, **bg** sets **@dkde_bg**, and so on. The **accent** is in **[appearance]**.

# [wallpaper]
The keys of **[wallpaper]** in **panel.toml**(5): **image**, **color**, **fit**, **slideshow-dir**, **slideshow-minutes**.

# [terminal]
Defaults for every terminal profile that does not set the key itself (**term.toml**(5)): **color-scheme**, **color-background**, **color-foreground** and **color-0** to **color-15**.

# [greeter] and [greeter-colors]
The login screen (**greeter.toml**(5)): **[greeter]** has **background** and **logo**; **[greeter-colors]** has **background**, **panel**, **panel-text**, **card**, **card-border**, **text**, **accent** and **input**, as **[colors]** does in greeter.toml. The login screen takes the theme named in the system **dkde.toml**, since no one is signed in; **/etc/dkde/greeter.toml** still wins over it.

# style.css
Extra GTK rules, loaded after dkde's stylesheet and the colours above and before the person's own **~/.config/dkde/style.css**. The colours are available as **@dkde_accent**, **@dkde_bg** and the rest. Only plain rules: keep pictures and fonts in theme.toml.

# FILES
NAME/theme.toml, NAME/style.css, NAME/wallpapers/, ...
: As above, under a themes folder.

# EXAMPLES
```
[theme]
name = "Midnight"
description = "Dark, purple accent"

[appearance]
accent = "#c678dd"
dark = true

[colors-dark]
bg = "#14141f"
surface = "#1d1d2b"

[wallpaper]
image = "wallpapers/stars.png"
```

# SEE ALSO
**dkde-theme**(1), **dkde.toml**(5), **panel.toml**(5), **term.toml**(5), **greeter.toml**(5)
