% DKDE-HEX(1) Version 0.3.9-rc13 | DKDE Manual
% DKDE contributors
% 2026-12-13

# NAME
dkde-hex - hex editor and disk viewer (binary files, disks, partitions, process memory)

# SYNOPSIS
dkde-hex [-h | --help] [-V | --version]

dkde-hex [--] [FILE]

dkde-hex --device DEVICE

# DESCRIPTION
dkde-hex shows the bytes of a file, a disk or partition, or a running process's memory, as offsets, hexadecimal and text, with a data inspector (integers, floats and more at the cursor). It edits with undo and redo, finds and replaces bytes and text, goes to an offset or sector, lists the strings in the data, and copies a selection as hex, text, a C array, Python bytes, Base64 or an escaped string.

The Structure menu describes the bytes with a format: Kaitai Struct (.ksy) files or ImHex patterns (.hexpat), picked automatically when one matches, with colour highlights and a tree of the fields. Folders of formats and patterns are set in hex.toml, and the menu can download the public collections.

Disk mode (Disk menu) opens a disk or partition read-only, a window at a time, and searches the whole device. Reading a disk needs administrator rights; dkde-hex offers to open it in a second window as administrator. Writing is a separate step: **Enable writing**, then **Write changes**, each confirmed, with a warning if the disk is mounted. A disk can be saved as an image (to a regular file only) or cloned onto another disk; the clone refuses the source itself, a mounted disk and a smaller target, and asks before overwriting.

**Edits to a real disk can make it and its files unreadable. Try disk mode on an image file or a disk you do not care about first.**

Search terms: hex editor, binary editor, hexdump, disk editor, sector editor, disk image, clone disk, dd, process memory, Kaitai Struct, ImHex pattern, data inspector, checksum, entropy, disassemble, bookmarks, compare files, XOR.

# CONVENTIONS
Bold represents literal commands, options, and keywords.
Italic or uppercase placeholders represent values supplied by the user.
[item] means optional; item... means repeatable; a | b means alternatives.
Offsets are shown in hexadecimal unless a field says otherwise. Hex digits are accepted in either case.

# OPTIONS
**--device** DEVICE
: Open DEVICE (for example /dev/sdb or /dev/sdb1, or any file) in disk mode, read-only, a window at a time. The separate-word form is required: **--device=DEVICE** is refused ("unknown option '--device=DEVICE'", exit status 2). If the device cannot be opened for lack of rights, a dialog offers to reopen it in a second window as administrator (that window is started with this option). It must be the first argument.

**-h**, **--help**
: Print help to standard output and exit with status 0.

**-V**, **--version**
: Print the version to standard output and exit with status 0.

The strings **--adjust-vma** and **--depth** that appear in the source are arguments the editor passes to **objdump** (Analyze > Disassemble selection) and to **git clone** (Structure > Get Kaitai formats / ImHex patterns); they are not options of dkde-hex. Toolkit options of GLib and GTK are not rejected; any other option beginning with **-** ends the run with status 2.

# OPERANDS
FILE
: The file to open. **--** ends the options, so a name that starts with a dash can follow it (**dkde-hex -- -dump.bin**); **--** itself is not opened. Only the first operand is used and it must be the first. Without it an empty tab opens. The whole file is held in memory: files over 1 GiB (less when the free memory is under twice the file's size) are refused with "The file is too large". A file that grows while it is being read is refused ("The file grew while it was being read").

# KEYBOARD AND EDITING
| Keys | Action |
|---|---|
| arrows, PageUp/Down, Home, End | move; with Shift extend the selection |
| Ctrl+Home, Ctrl+End | start, end of data |
| Tab | switch between the hex pane and the text pane |
| 0-9, A-F (hex pane); any printable key (text pane) | overwrite the byte at the cursor |
| Insert | insert mode: typing adds bytes instead of replacing (files only) |
| Delete, Backspace | remove bytes (files only) |
| Ctrl+Z, Ctrl+Y | undo, redo |
| Ctrl+C, Ctrl+Shift+C | copy as hex, copy as text |
| Ctrl+X, Ctrl+V, Ctrl+A | cut, paste, select all |
| Ctrl+F, F3, Shift+F3 | find, next, previous (hex bytes, text, or numbers) |
| Ctrl+G | go to offset (or sector in disk mode) |
| Ctrl+J, Alt+Left | follow the value under the cursor as an offset, go back |
| Ctrl+B | add a bookmark |
| F7, Shift+F7 | next, previous difference after Compare with file |
| Ctrl+T, F5 | choose structure format, re-parse |
| Alt+PageUp, Alt+PageDown | previous, next window of a disk |
| Ctrl+N, Ctrl+O, Ctrl+S, Ctrl+Shift+S, Ctrl+W, Ctrl+Q | new tab, open, save, save as, close tab, quit |

In disk mode and process-memory mode the size is fixed: insert and delete are off, and only overwriting is possible.

# MENUS
Edit: copy as C array, Python bytes, Base64 or escaped string; Fill selection with a byte; XOR selection with a key; Reverse selection; swap 16-, 32- or 64-bit units. Analyze: Checksums (MD5, SHA-1, SHA-256 and CRC-32 of the selection or the data), Entropy and histogram, Compare with file (up to 256 MiB), Disassemble selection (runs **objdump -D -b binary -m ARCH --adjust-vma=0xADDR**; needs binutils, binutils-multiarch for other processors), Find strings, Follow value as offset, Bookmarks. View: 8, 16 or 32 bytes per row, uppercase hex, insert mode, data inspector (setting **inspector**), big-endian values. Disk: see below. Structure: Choose format (Kaitai .ksy or ImHex .hexpat), Load definition, Re-parse, Clear, Show colours, Structure panel, Get Kaitai formats and Get ImHex patterns (downloads), choose the two folders.

# DISK AND PROCESS MODE
```text
  open (read-only) --> view window (disk-window-mib, default 4 MiB)
        |                      |  edit in memory
        |                      v
        |             Disk > Enable writing   (confirm)   <- opens device read/write
        |                      v
        |             Disk > Write changes... (confirm, lists sectors, warns
        |                      v               if mounted / swap / LVM / RAID)
        |             only the CHANGED SECTORS are written, then flushed
        +--> Save as image (regular file only) / Clone to another disk
```
Disk > Open disk or partition lists devices found in /sys/block with size, model, and whether they are mounted. Open process memory lists the regions of a running process (read-only; other users' processes and ptrace_scope-restricted systems need administrator rights). A window of the device is held in memory; moving to another window with unwritten edits asks you to write or discard them first. Go to sector accepts a sector number in the device's sector size. File > Save As in disk mode saves a copy of the part shown, never the disk.

# DESTRUCTIVE OPERATIONS
**WARNING: writing to a disk or partition can destroy the file system and all data on it, and cannot be undone.** Test on an image file first. Never write to a disk that is mounted, used as swap, part of RAID/LVM or encrypted volume: the program warns but does not forbid it.

* **File > Save** overwrites the file with the buffer (writing through a symlink to its target, keeping the mode). There is no backup. A failed read is thrown away and the tab forgets the file name so a partial buffer is never saved over the whole file.
* **Disk > Enable writing** (asks "Enable writing to this disk?") then **Write changes** (asks "Write changes to the disk?", stating N sectors will be overwritten) writes each changed sector. If a write fails part of the changes may have been written ("The write failed").
* **Clone to another disk** overwrites the target completely ("Overwrite this disk?"). It refuses the source itself or one of its partitions, a target in use (mounted, swap, and so on) and a smaller target, but it does not check that the target holds nothing you want.
* **Save as image** writes a regular file only; it refuses a device and the file being read.
* Reading a disk or writing needs root: the second window runs as root via sudo (dkde's password dialog); everything done in it has root rights.
* Process memory is read-only.

# EXIT STATUS
Status	Meaning
0	Normal exit, and **--help** and **--version**.
2	An option was not recognised (message on standard error).
other	Status of GApplication when it could not start, for example no display.

Failure to open a file or device is reported in a dialog and does not end the program.

# ENVIRONMENT
XDG_CONFIG_HOME, XDG_DATA_DIRS, XDG_STATE_HOME, XDG_CACHE_HOME, HOME
: Locations of the files below.

DKDE_DATA_DIR
: Read the system defaults from this folder instead of the data directories.

DKDE_LOG, DKDE_LOG_FILE
: Log level (debug, info, warn, error; default warn) and an extra log file ("auto" is $XDG_STATE_HOME/dkde/PROGRAM.log). G_MESSAGES_DEBUG=all shows GLib's own debug messages.

PATH
: **objdump**, **git**, **curl**, **wget** and **tar** are looked up here for disassembly and downloads.

# FILES
~/.config/dkde/hex.toml
: Settings (see **hex.toml**(5)): formats-dir, patterns-dir, disk-window-mib, inspector, and a starting window size if you set one.

$XDG_DATA_DIRS/dkde/hex.toml
: System defaults, with every key.

$XDG_DATA_DIRS/dkde/pdf.hexpat
: A structure pattern for PDF files that ships with DKDE.

~/.cache/dkde/hex-formats.index
: What was learned from each format file, so the folders are not read again at every start. A file is read again only when it is new or its size or modification time changed. Deleting the index makes the next start scan everything.

~/.local/share/dkde/formats
: Kaitai Struct .ksy files, when formats-dir is empty.

~/.local/share/dkde/patterns
: ImHex patterns, when patterns-dir is empty.

~/.local/state/dkde/hex-bookmarks/
: One small JSON file per opened path (named by a hash of the path) holding the bookmarks and comments on byte ranges; written only when you add, change or remove one.

$XDG_DATA_DIRS/dkde/style.css
: The stylesheet shared by every DKDE program. Anything in it can be overridden in ~/.config/dkde/style.css.

~/.config/dkde/dkde.toml
: Shared appearance (dark mode, accent colour, font).

# EXAMPLES
Open an empty tab:

```sh
dkde-hex
```

Open a file. Only the first argument is used and it must be the first; a file larger than 1 GiB is refused. A name with spaces is quoted for your shell:

```sh
dkde-hex firmware.bin
dkde-hex "$HOME/Downloads/Disk Image.img"
```

A file whose name starts with a dash would be read as an option and end the run with status 2; give it a path:

```sh
dkde-hex ./-odd.bin
```

Practise disk mode safely on an image file. Make a blank 8 MiB image, then open it as a "device"; it opens read-only, one window at a time, as a disk would:

```sh
dd if=/dev/zero of=practice.img bs=1M count=8
dkde-hex --device practice.img
```

Then use **Disk > Enable writing**, change some bytes and **Disk > Write changes**: only the changed sectors of practice.img are written. The value must be a separate word (**--device=practice.img** is not understood) and **--device** must be the first argument.

Look at a real disk (reading only; nothing is changed until you enable writing and confirm). If you lack the rights, a dialog offers to reopen it as administrator through sudo:

```sh
dkde-hex --device /dev/sdb
dkde-hex --device /dev/sdb1
```

**Warning:** writing to a real disk or partition can destroy its file system and cannot be undone. Never write to a mounted disk, and check the device name (for example with **lsblk**) before enabling writing. **Clone to another disk** overwrites the target completely. **File > Save** overwrites the file with no backup, so keep a copy of anything important. See DESTRUCTIVE OPERATIONS.

Use the version and the exit status in a script; an unknown option prints a message on standard error and ends with status 2:

```sh
dkde-hex --version
dkde-hex --no-such-option; echo "status $?"
```

Settings go in *~/.config/dkde/hex.toml* (see **hex.toml**(5)). This keeps less of a disk in memory on a small computer, points the Structure menu at clones of the public format collections, and hides the data inspector:

```toml
[hex]
disk-window-mib = 2
formats-dir = "/home/me/src/kaitai_struct_formats"
patterns-dir = "/home/me/src/ImHex-Patterns"
inspector = false
```

# DIAGNOSTICS
"Administrator rights needed"
: Reading a disk needs root. Choose Open as administrator.

"Cannot write to this disk: Writing needs administrator rights."
: Enable writing failed; reopen the disk as administrator.

"Unsaved changes: Write or discard your changes before opening another disk."
: Disk mode keeps one window of edits at a time.

"Target is mounted", "Target too small", "Cannot clone onto the source"
: Clone safety checks; unmount, choose another disk.

"Cannot read this process"
: The process exited, belongs to another user, or ptrace_scope forbids it.

"No format matched this file (N Kaitai formats, M ImHex patterns loaded)"
: No structure applies; use Structure > Choose format, or Get formats.

"objdump is not installed"
: Install binutils.

# SECURITY
Downloads of the Kaitai and ImHex collections use git, or curl/wget with tar, from the public repositories into the chosen folder, only when you ask; format and pattern files are code-like descriptions evaluated by the editor (not shell commands). Disk access runs as root only in the window you chose to open as administrator.

# LIMITATIONS
* The whole file is in memory (1 GiB at most). It is read in the background: the tab is greyed out, with "Reading the file…" in the status bar, until it is all there, and the old content stays until then.
* Insert and delete are not possible in disk or process mode.
* Not verified: behaviour with more than one tab in disk mode.
* **--device** must come first and in the two-word form.

# SEE ALSO
**hex.toml**(5), dkde-edit(1), dkde-parted(1), dkde-help(1)

# VERSION
Describes dkde-hex from DKDE 0.3.9-rc13 plus unreleased work. Licence GPL-2.0-or-later. Project: https://github.com/BearzRobotics/dkde
