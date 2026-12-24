% HELP.TOML(5) Version 0.3.9-rc27 | DKDE Manual
% DKDE contributors
% 2026-12-24

# NAME
help.toml - configuration of the DKDE help viewer (dkde-help)

# SYNOPSIS
~/.config/dkde/help.toml

$XDG_DATA_DIRS/dkde/help.toml (system defaults)

# DESCRIPTION
help.toml holds the folders **dkde-help**(1) searches besides the system's manual pages. The **Folders** button and the **Colour code blocks** tick box in the window write it. Search terms: custom search directory, own manual pages, search my notes, Markdown folder.

# FILE LOCATION AND PRECEDENCE
```text
  built-in default < system help.toml ($DKDE_DATA_DIR, <prefix>/share/dkde,
                     or first $XDG_DATA_DIRS/dkde) < ~/.config/dkde/help.toml
```
Your list replaces the system one. Changes made by hand are read at the next start.

# [view]
| Key | Type | Default | Meaning |
|---|---|---|---|
| highlight | boolean | true | Colour fenced code blocks that name a language. |

# [search]
| Key | Type | Default | Meaning |
|---|---|---|---|
| folders | list of strings | empty | Folders searched with their subfolders (8 deep, at most 5000 files each) for manual pages (`name.1`, also compressed) and `.md`, `.markdown`, `.txt` and `.rst` files. Hidden files and linked folders are skipped. A path must be absolute or start with `~`; others are ignored. |

# EXAMPLES
```toml
[search]
folders = ["~/notes", "/opt/tool/man"]
```

# SEE ALSO
dkde-help(1)
