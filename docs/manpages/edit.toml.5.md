% EDIT.TOML(5) Version 0.3.9-rc13 | DKDE Manual
% DKDE contributors
% 2026-12-13

# NAME
edit.toml - configuration of the DKDE text editor (dkde-edit)

# SYNOPSIS
~/.config/dkde/edit.toml

$XDG_DATA_DIRS/dkde/edit.toml (system defaults)

# DESCRIPTION
edit.toml holds the settings of **dkde-edit**(1). All keys are in one table, **[edit]**. The menus and the status bar of the editor write several of them when you change an option (word wrap, line numbers, tab width, font, colour scheme and so on), and the Edit page of dkde-settings and any text editor can change them too. Search terms: editor settings, word wrap, tab width, tabs or spaces, font, colour scheme, dark theme, line numbers, right margin, spell check, restore tabs, open in tabs.

# FILE LOCATION AND PRECEDENCE
```text
  built-in default  <  $DKDE_DATA_DIR/edit.toml or <prefix>/share/dkde/edit.toml
                    or first $XDG_DATA_DIRS/dkde/edit.toml
                    <  ~/.config/dkde/edit.toml  ($XDG_CONFIG_HOME/dkde/)
```
Keys missing from your file take the system value and then the default below. A value of the wrong type is ignored with a log warning ("edit.toml: [edit] KEY: expected ..., using default"). A syntax error is reported with file, line and column, defaults are used, and the file is left untouched (and changes made in the window are not saved) until it is fixed. Unknown keys are kept. Changes are written atomically under a lock and comments survive. Values are read when the editor starts; not all keys follow a change made while it runs (not verified).

# [edit]
| Key | Type | Default | Meaning |
|---|---|---|---|
| word-wrap | boolean | true | Wrap long lines. |
| font | string | "Monospace 11" | Pango font description of the text, such as "Fira Code Bold Italic 10.5": family, size (in points; a size in px is converted), weight and style are used, and written back as given. |
| color-scheme | string | "" | Id of a GtkSourceView colour scheme; empty follows the light or dark appearance. Needs GtkSourceView 5. |
| syntax-highlighting | boolean | true | Colour source code by language. |
| line-numbers | boolean | true | Show line numbers. |
| highlight-current-line | boolean | true | Highlight the line with the cursor. |
| right-margin | boolean | false | Draw a vertical line at right-margin-column. |
| right-margin-column | integer | 80 | Column of that line; clamped to 1-1000. |
| tab-width | integer | 4 | Width of a tab in characters; clamped to 1-16. |
| insert-spaces | boolean | false | Tab key inserts spaces instead of a tab character. |
| auto-indent | boolean | true | New lines keep the indentation. |
| show-whitespace | boolean | false | Show spaces and tabs. |
| auto-close-brackets | boolean | true | Typing a bracket or quote types its partner; a typed closer steps over one already there; a selection is wrapped. |
| indent-guides | boolean | true | Thin vertical lines at each indent step. |
| git-integration | boolean | true | Show the git branch in the status bar and bars in the margin beside lines that differ from what is staged (asks `git` in the file's folder for the staged copy; the repository's own filters and hooks are not run). |
| sticky-scroll | boolean | true | A line above the text naming the function, type or section the first visible line is in. |
| lsp-LANGUAGE | string | (none) | Command of a language server for that GtkSourceView language id, for example `lsp-zig = "zls"`. Split on blanks. None is started unless set. |
| overview-map | boolean | false | Mini map of the whole file beside the text. |
| spell-check | boolean | false | Check spelling while typing (needs libspelling). |
| word-completion | boolean | true | Offer words from the text while typing. |
| restore-session | boolean | true | Open the tabs of the last session when started without files. Unsaved text comes back after a crash whatever this is set to. |
| open-in-tabs | boolean | false | A file opened while an editor is running becomes a tab of that window instead of opening another window (needs a session bus). |
| file-panel | boolean | false | Show the folder tree (F9) on start. |
| width, height | integer | 900, 640 | Window size in pixels, at least 400 by 300. The size to start at. Never written by the program; unset, the window opens as it was last left (**[window-memory]** in dkde.toml(5)). |

The extras that need GtkSourceView (syntax colours, line numbers, current-line highlight, right margin, whitespace, overview map, auto-indent, colour scheme) have no effect when the library is missing or when DKDE_EDIT_PLAIN is set.

# EXAMPLES
```toml
[edit]
tab-width = 2
insert-spaces = true
right-margin = true
right-margin-column = 100
open-in-tabs = true
```

# SEE ALSO
dkde-edit(1), dkde-settings(1)
