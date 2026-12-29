% SNIP.TOML(5) Version 0.3.9-rc33 | DKDE Manual
% DKDE contributors
% 2026-12-23

# NAME
snip.toml - configuration of the DKDE screenshot tool (dkde-snip)

# SYNOPSIS
~/.config/dkde/snip.toml

$XDG_DATA_DIRS/dkde/snip.toml (system defaults)

# DESCRIPTION
snip.toml holds the settings of **dkde-snip**(1). Both keys are in one table, **[snip]**. Search terms: screenshot settings, delay before capture, where screenshots are saved.

# FILE LOCATION AND PRECEDENCE
```text
  built-in default < system snip.toml ($DKDE_DATA_DIR, <prefix>/share/dkde,
                     or first $XDG_DATA_DIRS/dkde) < ~/.config/dkde/snip.toml
```
Keys missing from your file take the system value and then the default below. A wrong-typed value is ignored. A syntax error means the defaults are used. **delay** is read when dkde-snip starts; **save-folder** each time a screenshot is saved.

# [snip]
| Key | Type | Default | Meaning |
|---|---|---|---|
| delay | integer | 0 | Seconds to wait before a capture, 1 to 60; 0 or anything else means no wait. **--delay** on the command line wins. |
| save-folder | string | "" | Where screenshots are saved. Empty: the Pictures folder's Screenshots. A leading **~** is your home folder. A relative path is ignored. The folder is made if it does not exist. |

# EXAMPLES
```toml
[snip]
delay = 3
save-folder = "~/Documents/Shots"
```

# SEE ALSO
dkde-snip(1)
