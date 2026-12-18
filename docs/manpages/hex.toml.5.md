% HEX.TOML(5) Version 0.3.9-rc13 | DKDE Manual
% DKDE contributors
% 2026-12-13

# NAME
hex.toml - configuration of the DKDE hex editor (dkde-hex)

# SYNOPSIS
~/.config/dkde/hex.toml

$XDG_DATA_DIRS/dkde/hex.toml (system defaults)

# DESCRIPTION
hex.toml holds the settings of **dkde-hex**(1). All keys are in one table, **[hex]**. The editor writes the folders you choose from its Structure menu and the state of the data inspector itself; the file can also be edited by hand. Search terms: hex editor settings, Kaitai Struct formats folder, ImHex patterns folder, data inspector, disk window size, memory use when opening a disk.

# FILE LOCATION AND PRECEDENCE
```text
  built-in default < system hex.toml ($DKDE_DATA_DIR, <prefix>/share/dkde,
                     or first $XDG_DATA_DIRS/dkde) < ~/.config/dkde/hex.toml
```
Keys missing from your file take the system value and then the default below. A wrong-typed value is ignored with a warning in the log. A syntax error is reported with file, line and column; defaults are used and the file is not overwritten until it is fixed. Unknown keys are kept. Changes are saved atomically under a lock and keep comments. Not verified: whether a running editor re-reads a changed file (the window size and inspector are read at start; the disk window size when a disk window is loaded).

# [hex]
| Key | Type | Default | Meaning |
|---|---|---|---|
| formats-dir | string | "" | Folder of Kaitai Struct .ksy files (for example a clone of kaitai_struct_formats). Empty means ~/.local/share/dkde/formats. Set from Structure > Kaitai formats folder. |
| patterns-dir | string | "" | Folder of ImHex patterns (a clone of ImHex-Patterns with patterns/ and includes/). Empty means ~/.local/share/dkde/patterns. |
| disk-window-mib | integer | 4 | Megabytes (MiB) of a disk or device held in memory at once; clamped to 1-512. Lower it on a machine with little memory. |
| inspector | boolean | true | Show the data inspector (the panel of integers, floats and so on at the cursor). View > Data inspector writes it. |
| width, height | integer | 1160, 640 | Window size in pixels, clamped to 400-10000 by 300-10000. The size to start at. Never written by the program; unset, the window opens as it was last left (**[window-memory]** in dkde.toml(5)). |
| maximized | boolean | false | Start maximised. The size to start at. Never written by the program; unset, the window opens as it was last left (**[window-memory]** in dkde.toml(5)). |

# EXAMPLES
```toml
[hex]
formats-dir = "/home/me/src/kaitai_struct_formats"
disk-window-mib = 16
inspector = true
```

# SEE ALSO
dkde-hex(1)
