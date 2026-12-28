% DKDE-FILES(1) Version 0.3.9-rc31 | DKDE Manual
% DKDE contributors
% 2026-12-13

# NAME
dkde-files - file manager (browse, copy, move, trash, rename, archives, drives, network locations)

# SYNOPSIS
dkde-files [-h | --help] [-V | --version]

dkde-files [--] [DIRECTORY | FILE | URI]

# DESCRIPTION
dkde-files is the DKDE file manager. It browses local directories, copies, moves, renames and deletes files, uses the trash, shows properties and mounts removable media. **F4** shows a terminal panel below the folder view (the same terminal as dkde-term), started in the current folder; the View menu can send it a **cd** to the folder being shown. The program starts in DIRECTORY, or in the home directory without an operand. Typing in the search box filters the folder by name, ignoring case in any script: plain text matches any part of a name, while text with **\*** (any characters) or **?** (any one character) is a pattern for the whole name, such as **\*.pdf** or **photo?.jpg**. With **Subfolders** pressed (**Ctrl+Shift+F**), the search covers the folders below too. Matches appear as they are found, with a **Location** column (a tooltip in the icon views); **Show in Its Folder** in a result's menu goes to it. **Stop** ends the search and keeps what was found, and **Escape** in the search box clears it. Links to folders are listed but not entered; hidden folders are searched only when hidden files are shown; **/proc**, **/sys**, **/dev** and **/run** are skipped unless the search starts inside one, and so are folders on network file systems and FUSE mounts (sshfs, the gvfs folder) unless the search starts inside one; a folder nested deeper than 64 levels is counted with the ones that could not be read. At most 10 000 matches are listed, and the status line says so, as it does when folders could not be read. The results are not a folder: paste and **New Folder** are off, and files cannot be dropped on empty space there. Files deleted or renamed afterwards leave or change in the list (after a move, or a change by another program, only where the folder can be watched: up to 128 folders with matches), and new files appear only when you search again. Subfolder search is off in the Trash. The path bar shows the folder as crumbs (click one to go there, click the empty part or press **Ctrl+L** to type a path (**~** is your home folder; the path of a file opens the folder that holds it); **⋮** holds the folder's actions). The button beside the search box switches between list and icons, and its menu sets the view and the sort order. While files are being copied or moved, a round progress button appears in the header; it opens the list of operations, with the time left and a cancel button for each. With gvfs installed, **File > Connect to Server** (or **Ctrl+L**) opens **sftp://**, **ftp://** and **smb://** locations (typing **ftp:**, **smb:**, **samba:** or **ssh:** is enough), asking for a password when the server wants one; connected servers appear under Network in the sidebar. Without gvfs only local folders are available. Anything that needs administrator rights is run through the configured elevation helper after a confirmation.

Search terms: file manager, explorer, Nautilus, Thunar, Dolphin, browse folders, copy, move, rename, delete, recycle bin, trash, unzip, extract, compress, zip, mount USB drive, network share, sftp, smb, ftp.

# CONVENTIONS
Bold represents literal commands, options, and keywords.
Italic or uppercase placeholders represent values supplied by the user.
[item] means optional; item... means repeatable; a | b means alternatives.
-- ends option processing: everything after it is an operand, never an option.
Keys such as Ctrl+L are the defaults and are not configurable.

# OPTIONS
**-h**, **--help**
: Print help to standard output and exit with status 0.

**-V**, **--version**
: Print the version to standard output and exit with status 0.

There are no other public options. **--service** is a background mode: it answers the D-Bus name org.freedesktop.FileManager1 (ShowFolders, ShowItems, ShowItemProperties) that browsers and other programs call for "show in folder", and opens a Files window on the folder for each call; D-Bus starts it when it is needed, so it is not for typing. **--archive-extract** and **--archive-pack** are internal helper modes (see ARCHIVES) and are not for typing. The string **--no-user-interaction** that appears in the source is an argument dkde-files passes to **udisksctl unmount**, not an option of dkde-files. Toolkit options of GLib and GTK (**--gtk-\***, **--gdk-\***, **--gapplication-\***, **--g-fatal-\***) are not rejected. Any other option that starts with **-** ends the run with status 2.

# OPERANDS
DIRECTORY
: A folder to show first, as a path or a URI (a relative path is relative to the current directory); the home folder when omitted. Only the first operand is used and it must be the first argument. If it names an archive file (see ARCHIVES), the folder containing it is shown and the archive is opened. If it names any other file that is on this computer, the folder holding it is shown with the file chosen. Only one location is opened per start; use tabs for more. To open a name that starts with **-**, give an absolute or **./** path.

# KEYBOARD
| Keys | Action |
|---|---|
| Ctrl+T, Ctrl+W | new tab, close tab |
| Ctrl+Q | quit |
| Ctrl+L | edit the location (path or server address) |
| Alt+Left, Alt+Right | back, forward |
| Alt+Up, Backspace | up one folder |
| F2 | rename |
| Ctrl+X, Ctrl+C, Ctrl+V | cut, copy, paste |
| Delete | move to the Trash (the keys that cut, rename, trash or delete work only with focus in the file list, not in the sidebar, the path bar or the tabs) |
| Shift+Delete | delete permanently (asks first) |
| Ctrl+H | show or hide hidden files |
| Ctrl+Shift+N | new folder |
| Ctrl+Shift+F | search subfolders too |
| Ctrl+D | add a bookmark (the folder you are in). A folder can also be bookmarked from its right-click menu, or by dragging it onto the sidebar's free space |
| Ctrl+Shift+C | copy the location (path) of the selected items, or of the open folder |
| Ctrl+Shift+M | create a symbolic link ("Link to NAME") beside each selected item |
| Ctrl++, Ctrl+-, Ctrl+0 | zoom the icons in, out, back to normal size (also Ctrl with the mouse wheel, and View, Zoom In, Zoom Out, Normal Size); the level, 50% to 300%, is kept in files.toml |
| Alt+Enter | properties |
| F4 | terminal panel below the folder |
| Menu, Shift+F10 | context menu |

While a text field is being edited only the Ctrl shortcuts work.

# UNDO AND REDO
**Ctrl+Z** takes back, and **Ctrl+Shift+Z** (or Ctrl+Y) does again, the last rename, move, copy, move to Trash, or new folder, file or link made in a Files window; Edit has both. Up to 50 steps are kept while the window is open. Undo never overwrites and never deletes: a name that has been taken in the meantime stops it with a message, and what a copy or a new item made goes to the Trash. A copy is not made again by Redo, and Redo of a file made from a template makes an empty one. Pastes that replaced or renamed something, failed in part, or went to a server are not recorded. A move to another drive cannot be undone, and the earlier steps are forgotten with it. Deleting permanently cannot be undone.

# THUMBNAILS
In the icon views (not Details) a picture shows its own thumbnail. Thumbnails other programs made in ~/.cache/thumbnails are used as they are; for pictures that have none, dkde-files makes one on a background thread (the ones in view first) and saves it there in the freedesktop format, so other programs can use it too. Only files on this computer are looked at, and a picture over the size limit (**thumbnail-max-size** in files.toml(5)) or of more than about 100 megapixels gets none. A thumbnail is made again when the picture changes. **thumbnails = false** turns it all off.

# COMPARE
With exactly two files selected, **Edit, Compare Two Files** (or the right-click entry) shows a unified diff of them, made by **diff**(1), in **dkde-edit**. The diff is saved as dkde-compare-XXXXXX.diff in the runtime folder (/tmp without one), which goes away when you log out. Two identical files say so. Folders and files on servers are not compared.

# QUICK PREVIEW
**Space** on one selected item opens a small window with a look at it: a picture shown to fit, the first 64 kB of a text file, or the icon, type and size of anything else (a folder, an archive, a program). Space or Escape closes it. Nothing is opened for editing or run. Only files on this computer are read, and a picture over 64 MB is not decoded.

# RENAME MANY
Select two or more items and choose **Edit, Rename Many** (**Shift+F2**, or the right-click menu). The **Name** pattern builds each new name: **[N]** is the name without its extension, **[E]** the extension with its dot, **[C]** a counter (start and number of digits below). **Find** and **Replace with** then change text in the result, and **Letters** can make it lower or upper case (plain ASCII letters only). The list shows every old and new name, and what is wrong with one: empty, not a name (a slash, "." or ".."), too long, the same as another new name, or already used by a file you did not select. Nothing is renamed until all are fine. Names that swap or shift (a to b, b to a) go through a temporary name, so none is replaced; if a rename fails the rest is left as it was and the message says which. Undo (Ctrl+Z) puts the names back.

# CHECKSUMS
Properties of a file has a **Calculate** button under Checksums: it reads the file on a background thread and shows its MD5, SHA-1, SHA-256 and SHA-512, which can be selected and copied. A box under them takes a published checksum (a bare one, or a line from sha256sum) and says which of the four it matches, or that it matches none. Nothing is read until you press it. MD5 and SHA-1 are for comparing downloads with a published value; they are not safe against someone who makes files on purpose.

# STATUS BAR AND PROPERTIES
The status bar under the list says how many items the folder holds (or how many are selected) and how much free space the drive has. A server that cannot report its free space shows no number. **Properties** on a folder counts what is inside it on a thread of its own: the total size (the sum of the file sizes, not the space they take on the disk), the number of files and folders, and how many folders could not be read. Links are counted but never followed.

# DESTRUCTIVE OPERATIONS
**WARNING.** Operations that remove or overwrite data:

* **Delete** and the **Trash** button move files to the Trash (freedesktop trash, also on other drives) and can be undone with Restore, but a Trash on a drive that is full or read-only may refuse.
* **Delete Permanently** (Shift+Delete, or in the Trash) and **Empty Trash** remove files for good. Each asks "Delete permanently?" or "Empty the Trash?" first and says it cannot be undone. Recovery needs a backup.
* **Dragging files** between folders or Files windows moves them; hold **Ctrl** to copy. Drag with the **right mouse button** (or hold **Alt**) and a small menu asks on letting go: **Copy Here**, **Move Here** or **Cancel**. Files let go on the Trash are trashed.
* **Paste and drag and drop** that meet a name already taken open a window showing both, with their size (a folder: how many items) and when each changed. **Replace** overwrites the old file; for a folder the button is **Merge**, which adds what is new and still asks before replacing any file in it. **Keep Both** adds the new one as "name (copy 1)". Type another **Name** and choose **Rename** to use that. **Skip** leaves this one, **Cancel** stops the whole paste. **Do this for all** repeats the answer for the clashes of the same kind (files, or folders) that follow; merging all folders does not replace any file without asking. A file cannot replace a folder, or a folder a file. A **cut** (move) removes the original after copying.
* **Run as Administrator**, **Open Folder as Administrator**, mounting and unmounting drives without udisks use the elevation helper (sudo, with a password dialog of dkde's own). Everything done in a window opened this way runs as root: take care.
* **Extract Here** and **Extract To** create files; they stop at 16 GB or a million entries and do not overwrite outside the destination (see ARCHIVES).
* Custom commands (**[context-commands]** in files.toml(5)) run any shell command you configured on the selection.

# EXIT STATUS
Status	Meaning
0	Normal exit.
1	In the helper modes only: the archive could not be unpacked or packed (a sentence is printed on standard output).
2	An option was not recognised (message on standard error).
other	Status of GApplication when it could not start (for example no display).

A failure to create the window is logged ("cannot create the window: ...") and the process then ends without a window; the exit status is 1.

# ARCHIVES
Archives (zip, tar and its gz, xz, bz2 and zst forms, 7z, rar, iso, cpio, deb, rpm) are read and written with libarchive; no other program is needed. Open an archive (double-click, **Open**, or type its path in the path bar) and it shows as a folder: the first crumb is the archive's name, **Up** at its top returns to the folder it is in. **Open in New Tab** and **Open in New Window** work on an archive too, and so does starting the program with an archive as the operand. **Extract Here** unpacks into a new folder next to the archive, named after it; **Extract To…** asks for the folder. **Compress to .zip, .tar.gz, .7z** (and .tar.xz, .tar.zst, which can be added to the menus) pack the selection into the folder being shown; folders and symbolic links are kept.

An archive is opened by unpacking a copy into ~/.cache/dkde/archives/ (once; opening it again reuses the copy, and copies older than three days are removed), so what is shown is only a copy: dragging files out of that view copies them, changes in it are not written back to the archive, and files cannot be pasted, dropped or made there; extract to keep files. A copy in which something was changed anyway (saved from an editor) is not removed. Opening a large archive takes as long as unpacking it. Unpacking refuses file names with .. or absolute names and removes symbolic links that lead out of the folder. Setuid, setgid and sticky bits and write access for group and others are not kept. Anything left out is listed when the unpacking ends; a full or failing disk stops it. It also stops at 16 GB or a million entries. Password-protected archives are reported and not opened. The work runs in a separate process (**dkde-files --archive-extract ARCHIVE FOLDER** and **--archive-pack FORMAT ARCHIVE FOLDER NAME...**, which are for dkde-files itself), so a damaged archive cannot stop the window.

# ONLINE ACCOUNTS
Accounts added in **dkde-settings**(1) > Online accounts that have files (Nextcloud or ownCloud, Google Drive, OneDrive, through GNOME Online Accounts) are offered by gvfs's GOA volume monitor (Debian and Ubuntu: **gvfs-backends**, and the account's own files switch on in GNOME Online Accounts). While one is not mounted it is listed in the sidebar under **Online accounts**; clicking it mounts it (asking for a password if needed) and shows its files. Once mounted it is listed under **Network** like any other server. Not checked against a real account here: this machine has none.

# PHONES AND CAMERAS
When gvfs has the MTP, gphoto2 or afc backend (Debian and Ubuntu: **gvfs-backends**, with **libmtp-common** or **mtp-tools** for the udev rules), the sidebar has a Phones and cameras section. It lists a plugged-in device even before it is mounted; click it to mount it and show its folders. An Android phone must be unlocked and set to File transfer (MTP) in its USB notification, or the mount fails with a message saying so. Right-click a mounted device in the sidebar to disconnect it. The section follows plugging and unplugging while the window is open. The files are read and written by gvfs, and programs that open a file by path need **gvfs-fuse** (the device is then under /run/user/UID/gvfs). Nothing is shown when the backend is not installed.

# ENVIRONMENT
XDG_CONFIG_HOME, XDG_DATA_DIRS, XDG_STATE_HOME, XDG_CACHE_HOME, HOME
: Locations of the files below. The archive cache is under the cache folder.

DKDE_DATA_DIR
: Read the system defaults from this folder instead of the data directories.

DKDE_LOG, DKDE_LOG_FILE
: Log level (debug, info, warn, error; default warn) and an extra log file ("auto" is $XDG_STATE_HOME/dkde/PROGRAM.log). G_MESSAGES_DEBUG=all shows GLib's own debug messages.

DISPLAY, WAYLAND_DISPLAY, XAUTHORITY, XDG_RUNTIME_DIR
: Passed on to programs started as administrator so they find the desktop.

DKDE_DEBUG_OPEN_TAB, DKDE_DEBUG_OPEN_MENU
: Developer switches that open a tab or the context menu one second after start. Not for normal use.

# FILES
~/.config/dkde/files.toml
: Settings (see **files.toml**(5)); written when the view, the sort order, the hidden-files switch or the bookmarks change.

$XDG_DATA_DIRS/dkde/files.toml
: System defaults.

~/.cache/dkde/archives/
: Unpacked copies of opened archives; copies older than three days are removed at each start.

~/.local/share/Trash, TOPDIR/.Trash-UID
: The Trash folders used (freedesktop.org trash specification).

$XDG_DATA_DIRS/dkde/style.css
: The stylesheet shared by every DKDE program. Anything in it can be overridden in ~/.config/dkde/style.css.

~/.config/dkde/dkde.toml
: Shared appearance (dark mode, accent colour, font).

~/.config/dkde/term.toml
: Profile of the terminal panel (F4); see **term.toml**(5).

# EXAMPLES
Open the home folder:

```sh
dkde-files
```

Open a folder, given as a path (relative to the folder the command is run in), with a name that has spaces quoted for your shell, or as a URI:

```sh
dkde-files /usr/share/applications
dkde-files "$HOME/Pictures/Holiday 2026"
dkde-files file:///usr/share/doc
```

Open the folder you are in, for example from a terminal:

```sh
dkde-files .
```

Open a folder whose name begins with a dash. A bare name would be read as an option (status 2), so give a path:

```sh
dkde-files ./-old
```

Only the first operand is used and it must be the first argument; use tabs (**Ctrl+T**) for more folders. If the operand is an archive, the folder holding it is shown and the archive is opened:

```sh
dkde-files ~/Downloads/photos.zip
```

Network locations need gvfs. Start the program, press **Ctrl+L** and type one of these (typing only **smb:** or **sftp:** is enough to start):

```text
sftp://user@host/home/user
smb://server/share
ftp://ftp.example.org/pub
```

Search: type **\*.pdf** in the search box for every name ending in .pdf, **photo?.jpg** for photo1.jpg, photo2.jpg and so on, or plain **report** for any name containing it. Press **Ctrl+Shift+F** first to include subfolders; **Escape** in the search box clears it.

Show hidden files, list view and a size sort from the start: set these in *~/.config/dkde/files.toml* (see **files.toml**(5)). dkde-files rewrites the file when you change the view, so edit it while the program is closed:

```toml
[files]
show-hidden = true
view = "details"
sort = "size-desc"

[bookmarks]
paths = ["/home/me/Projects", "/srv/share"]
```

Add your own right-click entry that checksums the selected files and shows the result in the editor. The command is run by a shell on your files with your rights; **%F** is all selected files, quoted for you, and the label must also be listed (as **cmd:Checksum**) in a [context] list:

```toml
[context]
quick = "cut;copy;paste;rename;trash;cmd:Checksum"

[context-commands]
Checksum = "sha256sum %F | dkde-edit"
```

Check the exit status in a script: 0 after a normal close, 2 for an unknown option such as `dkde-files --bogus`, with the message on standard error.

**Warning:** **Shift+Delete** (and Empty Trash) removes files for good after one confirmation, and **Replace** in the window that asks about a taken name overwrites the old file. Anything started as administrator runs as root. See DESTRUCTIVE OPERATIONS.

# DIAGNOSTICS
"cannot create the window: ERROR"
: The main window could not be built; see the log (DKDE_LOG=debug).

"Cannot move to Trash"
: The Trash refused (read-only or full drive, no Trash on that mount). Use Delete Permanently only if you are sure.

"Some items could not be deleted", "The Trash could not be emptied completely"
: Permissions or a busy file; the first failure is shown with "and N more".

"Nothing to restore"
: Only what lies directly in the Trash can be restored; open the Trash and choose the item there.

"Could not open as administrator"
: The elevation helper failed or was cancelled; the message carries sudo's reason.

"files.toml: [files] view: expected ..., using default" (log)
: A key of the wrong type; see **files.toml**(5).

# SECURITY
* Operands and file names are never interpreted as shell text. Custom commands quote %f, %F and %d for the shell, but the command template itself is run through a shell: only put commands you trust there.
* Archives are unpacked defensively (no .. or absolute names, links that lead out removed, setuid/setgid/sticky bits dropped).
* The administrator password goes only to sudo's standard input; it is not stored.

# LIMITATIONS
* Not unique: each start makes a new window (the application is not single-instance, because the session has no session D-Bus for it); tabs and Open in New Window are inside one process.
* Network locations need gvfs; phones and cameras need the gvfs MTP, gphoto2 or afc backends.
* Changes in an opened archive are not written back.

# TROUBLESHOOTING
The Trash is missing on a USB drive
: A Trash is created on the drive when needed as TOPDIR/.Trash-UID; a drive mounted without write permission cannot have one.

Phone does not show files
: Unlock it and choose File transfer (MTP); install gvfs-backends.

# SEE ALSO
**files.toml**(5), **term.toml**(5), dkde-settings(1), dkde-edit(1), dkde-help(1)

# VERSION
Describes dkde-files from DKDE 0.3.9-rc31 plus unreleased work. Licence GPL-2.0-or-later. Project: https://github.com/BearzRobotics/dkde
