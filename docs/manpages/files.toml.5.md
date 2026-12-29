% FILES.TOML(5) Version 0.3.9-rc33 | DKDE Manual
% DKDE contributors
% 2026-12-13

# NAME
files.toml - configuration of the DKDE file manager (dkde-files)

# SYNOPSIS
~/.config/dkde/files.toml

$XDG_DATA_DIRS/dkde/files.toml (system defaults)

# DESCRIPTION
files.toml holds the settings of **dkde-files**(1): how folders are shown and sorted, whether hidden files show, the sidebar bookmarks, the entries of the right-click menu and your own menu commands. It is TOML. dkde-files writes the **[files]** and **[bookmarks]** keys itself when you change the view, the sort order, Show Hidden Files or the bookmarks; the Files page of dkde-settings and a text editor can change all of it. Search terms: file manager settings, default view, list or icons, sort order, hidden files, bookmarks, custom context menu, open with, checksum command.

# FILE LOCATION AND PRECEDENCE
```text
  system defaults  $DKDE_DATA_DIR/files.toml, <prefix>/share/dkde/files.toml
                   or the first $XDG_DATA_DIRS/dkde/files.toml     (lowest)
        |
  user file        $XDG_CONFIG_HOME/dkde/files.toml  (~/.config/dkde/)  (highest)
```
Keys missing from your file take the system value, then the built-in default. A value of the wrong type is ignored with a warning in the log and the default is used. A file with a syntax error is reported (file, line, column), the defaults are used, and the file is not overwritten until it is fixed (changes made in the window are then not saved). Unknown keys are kept and ignored. Changes are saved with an atomic replace under a lock, and comments in the file survive.

# [files]
| Key | Type | Default | Meaning |
|---|---|---|---|
| show-hidden | boolean | false | Show files whose names start with a dot. Ctrl+H toggles and saves it. |
| show-system-partitions | boolean | false | Also list unmounted EFI and recovery partitions of internal disks in the sidebar. Also in Settings, Files. |
| view | string | "details" | One of details, list, small, medium, large (icon sizes). The older value "grid" means medium; any other text is reported in the log and means details. |
| thumbnails | boolean | true | Show a picture's own thumbnail in the icon views (not in Details). Thumbnails already in ~/.cache/thumbnails (made by other programs) are used, and missing ones are made for pictures on this computer and saved there. Read when a window opens. |
| thumbnail-max-size | integer | 50 | A picture larger than this many megabytes (1 to 4096), or of more than about 100 megapixels, gets no thumbnail made. |
| zoom | integer | 100 | Icon size in percent of the normal one: 50, 60, 70, 80, 90, 100, 115, 130, 150, 175, 200, 250 or 300 (another number is taken to the nearest). Written when you zoom with Ctrl++, Ctrl+- or Ctrl+0. |
| sort | string | "name-asc" | One of name-asc, name-desc, modified-desc, modified-asc, size-desc, kind-asc; anything else is reported in the log and means name-asc. |

# [bookmarks]
| Key | Type | Default | Meaning |
|---|---|---|---|
| paths | array of strings | [] | Folders listed in the sidebar, in order. Ctrl+D, the folder's right-click menu, or dropping a folder on the sidebar adds one; the sidebar menu renames, moves up or down, or removes one. |
| labels | array of strings | [] | Names you gave bookmarks, each "PATH" and the name joined by a tab. Written by Rename in the sidebar menu; a bookmark without one shows its folder's name. |

# [context]
The right-click menu is built from lists of ids separated by ";". "--" is a separator. Spaces around ids are ignored; an id that is not valid for the selection is left out. Entries of the form **cmd:LABEL** run the command of the same label in [context-commands].

| Key | Default |
|---|---|
| quick | "cut;copy;paste;rename;trash" (the row of buttons at the top) |
| item | "open;open-tab;open-window;open-with-choose;run;run-admin;exec;appimage-menu;wallpaper;bookmark;copy-location;link;rename-many;compare;--;extract;extract-to;compress-zip;compress-targz;compress-7z;restore;delete-permanent;--;properties" |
| folder | "new-folder;new-file;new-from-template;open-window;terminal-here;open-admin;toggle-hidden;bookmark;copy-location;empty-trash;--;properties" (on empty space) |

Ids: cut, copy, paste, rename, trash, delete-permanent (shown only in the Trash), restore, open, open-tab, open-window, open-with-choose, properties, new-folder, run, run-admin (needs administrator rights), exec, appimage-menu, wallpaper, terminal-here, bookmark (on a folder: that folder; on empty space: the open one), copy-location (the path of the selection, or of the open folder), link (a symbolic link beside each selected item), rename-many (the Rename Many dialog; shown for two or more items), compare (a diff of the two selected files, shown in dkde-edit), new-file (an empty file), new-from-template (one entry per file in the Templates folder), toggle-hidden, empty-trash, open-admin, extract, extract-to, compress-zip, compress-targz, compress-7z, compress-tarxz, compress-tarzst. The last two are available but not in the default list.

# [context-commands]
Each key is a label and each value a shell command. In the command, **%f** is the first selected file, **%F** all selected files (separated by spaces), **%d** the folder being shown and **%%** a percent sign. The paths are quoted for the shell. Add **cmd:LABEL** to a [context] list to show it. Example:

```toml
[context-commands]
Checksum = "sha256sum %F | dkde-edit"

[context]
item = "open;open-tab;--;cmd:Checksum;--;properties"
```
The command runs through a shell as you, so it can do anything you can: do not paste commands you do not understand. It is started with **sh -c** in the folder being shown and is not waited for; its output is not shown by dkde-files (it goes where dkde-files' own standard output goes), so make it open a program, as the example does.

# SECURITY
Commands in [context-commands] run with your rights. Keep the file private to your account (it is in your home folder).

# SEE ALSO
dkde-files(1), dkde-settings(1)
