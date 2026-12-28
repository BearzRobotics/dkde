% DKDE-VIEW(1) Version 0.3.9-rc31 | DKDE Manual
% DKDE contributors
% 2026-12-13

# NAME
dkde-view - image viewer (pictures, slideshow, photos, rotate, crop, resize)

# SYNOPSIS
dkde-view [-h | --help] [-V | --version]

dkde-view [--] [FILE | FOLDER | URI]...

# DESCRIPTION
dkde-view shows pictures and moves through the others in the same folder. Pictures are decoded in Zig (PNG, JPEG, GIF, BMP, TGA, QOI, TIFF, PCX, netpbm); gdk-pixbuf reads the rest (WebP, SVG, ICO, HEIF, AVIF, JPEG XL), as far as the installed loaders go. Pictures are read in the background, and the next and previous ones are read ahead, so moving through a folder is immediate. Animated GIF and WebP pictures play, and SVG drawings stay sharp at every zoom.

**Zoom.** A picture opens fitted to the window; small pictures are not enlarged unless **Enlarge Small Pictures** is on. **+** and **-** (or **Ctrl+wheel**, or a pinch on a touchpad) zoom around the pointer; **0** fits the picture, **W** fits its width and **1** shows it at its actual size. A double click goes between fitting and 100%. A zoomed picture moves with the mouse, the arrow keys, the wheel or two fingers. From 200% on, pixels show as sharp squares.

**Moving through pictures.** **Right**, **Page Down** and **Space** show the next picture, **Left**, **Page Up** and **BackSpace** the previous one (with a zoomed picture the arrow keys move it; **Alt+arrows** still change picture); **Home** and **End** the first and last. The wheel also changes picture when the whole picture shows, and so do a mouse's back and forward buttons. The **Go** menu sorts by name (numbers in names in numeric order: img2 before img10), date or size, reversed, and with or without going round from the last picture to the first. The folder is watched: new, removed and renamed pictures appear and go at once, and a picture changed by another program is read again.

**Gallery and Properties.** **Ctrl+F9** shows a strip of thumbnails; they are shared with other programs through the desktop's thumbnail cache. **F9** (or **Alt+Return**) shows the file's details and, for photos, the camera, lens, exposure, aperture, ISO, focal length, flash, date taken and the place, with a link to see it on a map.

**Full screen and slideshow.** **F11** shows only the picture, on black; the pointer hides when still. **F5** starts a slideshow (**Space** pauses it, **Esc** ends it).

**Editing.** **Ctrl+R** and **Ctrl+Shift+R** (or **R** and **Shift+R**) turn the picture; the **Edit** menu also flips it, crops it (**Shift+C**, then drag over the part to keep and press **Enter**) and resizes it. **Ctrl+Z** and **Ctrl+Shift+Z** undo and redo. **Ctrl+S** saves in place, **Ctrl+Shift+S** as a new file (the type follows the name's extension). A JPEG that was only turned is saved by changing its orientation tag, so the picture is not compressed again; a JPEG that has to be written again keeps its camera data. Leaving a picture with unsaved changes asks first.

**Files.** **Ctrl+C** copies the picture, **Ctrl+Shift+C** its location. **F2** renames it. **Delete** moves it to the Trash, with an **Undo** button for a few seconds; **Shift+Delete** deletes it for good after asking. The **File** menu prints the picture, opens it with another program, shows it in its folder and sets it as the wallpaper. A right click shows the most used of these. Pictures dropped on the window open; **Open Recent** lists the pictures opened lately in any program.

Given several files, the viewer moves through just those; given a folder, through its pictures.

Search terms: image viewer, picture viewer, photo viewer, slideshow, zoom, rotate, crop, resize, EXIF, thumbnails, gallery, set wallpaper, WebP, SVG, GIF, HEIC, AVIF.

# CONVENTIONS
Bold represents literal commands, options, and keywords.
Italic or uppercase placeholders represent values supplied by the user.
[item] means optional; item... means repeatable; a | b means alternatives.
-- ends option processing: everything after it is an operand, never an option.
Keys such as Ctrl+R are the defaults and are not configurable.

# OPTIONS
**-h**, **--help**
: Print help to standard output and exit with status 0.

**-V**, **--version**
: Print the version to standard output and exit with status 0.

There are no other options; the behaviour is set in **view.toml**(5) and from the menus. Toolkit options of GLib and GTK (**--gtk-\***, **--gdk-\***, **--gapplication-\***, **--g-fatal-\***) are not rejected. Any other option beginning with **-** ends the run with status 2.

# OPERANDS
FILE | FOLDER | URI
: What to show, zero or more. One file: that picture, and the other pictures of its folder follow (in the order of the **Go** menu). One folder: its pictures. Several operands: just those pictures. Without operands an empty window opens (use File > Open or drop pictures on it). URIs such as sftp:// or smb:// work when GVfs can reach them. Operands are taken as file names, never as shell text. The viewer itself skips any operand that starts with **-** unless it comes after **--**: write **-- -name** or **./-name** for such a name.

# KEYBOARD
| Keys | Action |
|---|---|
| Right, Page Down, Space; Left, Page Up, BackSpace | next, previous picture (a zoomed picture moves with the arrow keys; Alt+arrows still change picture) |
| Home, End | first, last picture |
| + or =, -; Ctrl+wheel; pinch | zoom in, out |
| 0 or F or Ctrl+0, W, 1 | fit, fit width, actual size |
| F9 or Alt+Return, Ctrl+F9 | properties pane, thumbnail strip |
| F11, F5 | full screen, slideshow (Space pauses, Esc ends) |
| R or Ctrl+R, Shift+R or Ctrl+Shift+R | rotate right, left |
| Shift+C | crop (drag, Enter) |
| Ctrl+Z, Ctrl+Shift+Z or Ctrl+Y | undo, redo |
| Ctrl+S, Ctrl+Shift+S | save, save as |
| Ctrl+C, Ctrl+Shift+C | copy picture, copy location |
| F2 | rename |
| Delete, Shift+Delete | move to Trash, delete permanently |
| Ctrl+P, Ctrl+O, Ctrl+W or Ctrl+Q | print, open, close |

# DESTRUCTIVE OPERATIONS
**WARNING.**
* **Save** (Ctrl+S) overwrites the original file in place with the edited picture. A JPEG that was only turned is saved by changing its orientation tag (lossless); a JPEG that was cropped or resized is compressed again at the **jpeg-quality** setting, which loses detail. Save As (Ctrl+Shift+S) writes a new file; the type follows the extension (.png, .jpg, .webp, .tif, .bmp, .ico). If another program changed the file since it was opened, Save asks before writing over it. There is no backup; keep a copy of originals.
* **Delete** moves the file to the Trash (an Undo button shows for a few seconds); **Shift+Delete** deletes it for good after "Delete permanently" confirmation.
* **Rename** (F2) changes the file name on disk.
* **Set as Wallpaper** writes the picture's path to **[wallpaper]** in panel.toml and turns off any wallpaper slideshow folder.
* Leaving a picture with unsaved edits asks first; Discard loses the edits.

# EXIT STATUS
Status	Meaning
0	Normal exit, and **--help** and **--version**.
2	An option was not recognised (message on standard error).
other	Status of GApplication when it could not start, for example no display.

A picture that cannot be read is reported over the window, not by the exit status. A failure to create the window is logged ("cannot create the window: ...") and the program then exits with status 1.

# ENVIRONMENT
XDG_CONFIG_HOME, XDG_DATA_DIRS, XDG_CACHE_HOME, HOME
: Locations of the files below (the thumbnail cache is under the cache or home folder).

DKDE_DATA_DIR
: Read the system defaults from this folder instead of the data directories.

DKDE_LOG, DKDE_LOG_FILE
: Log level (debug, info, warn, error; default warn) and an extra log file ("auto" is $XDG_STATE_HOME/dkde/PROGRAM.log). G_MESSAGES_DEBUG=all shows GLib's own debug messages.

DKDE_EXIT_AFTER_MS
: Test aid: quit normally after that many milliseconds.

# FILES
~/.config/dkde/view.toml
: Settings (see **view.toml**(5)); the menus write several of them.

$XDG_DATA_DIRS/dkde/view.toml
: System defaults.

~/.cache/thumbnails/normal
: The thumbnail cache shared with file managers and other viewers.

~/.config/dkde/panel.toml
: Written by Set as Wallpaper.

$XDG_DATA_DIRS/dkde/style.css
: The stylesheet shared by every DKDE program. Anything in it can be overridden in ~/.config/dkde/style.css.

~/.config/dkde/dkde.toml
: Shared appearance (dark mode, accent colour, font).

# EXAMPLES
Open an empty window (then use File > Open or drop pictures on it):

```sh
dkde-view
```

Show one picture; the other pictures of its folder follow in the order of the **Go** menu, so **Right** and **Left** walk through the folder:

```sh
dkde-view photo.jpg
dkde-view "$HOME/Pictures/Holiday 2026/IMG 0042.jpg"
```

Show every picture of a folder, or only the pictures you name (the viewer then moves through just those):

```sh
dkde-view ~/Pictures/Holiday
dkde-view a.png b.png "c d.png"
dkde-view ~/Pictures/*.jpg
```

Open a picture over the network, when GVfs can reach it:

```sh
dkde-view sftp://host/home/user/pic.png
```

A name that starts with a dash is taken as an option unless it follows **--**, which ends the options (**dkde-view -- -photo.png**; **--** itself is not opened). Or give such a file a path:

```sh
dkde-view ./-scan.png
```

Start a slideshow: open the folder, then press **F5** (**Space** pauses, **Esc** ends). The seconds per picture come from **slideshow-seconds**. Set it, a different order and the other defaults in *~/.config/dkde/view.toml* (see **view.toml**(5)); the viewer also writes keys that you change from its menus, so edit the file while the viewer is closed:

```toml
[view]
fit = "width"
upscale = true
backdrop = "black"
sort = "date"
reverse = true
loop = false
slideshow-seconds = 8
jpeg-quality = 95
```

Use the exit status in a script; an unknown option prints a message on standard error and ends with status 2, and a picture that cannot be read is shown as a message in the window, not as a status:

```sh
dkde-view --version
dkde-view --no-such-option; echo "status $?"
```

**Warning:** **Ctrl+S** overwrites the original picture in place, and a cropped or resized JPEG is compressed again at **jpeg-quality**, which loses detail. **Shift+Delete** deletes the file for good after one confirmation. Work on a copy of originals, and use **Save As** (**Ctrl+Shift+S**) to keep them. See DESTRUCTIVE OPERATIONS.

# DIAGNOSTICS
"Choose a different file type: End the name with .png, .jpg, .webp, .tif, .bmp or .ico."
: Save As needs one of those extensions.

"Only pictures on this computer can be the wallpaper."
: The wallpaper must be a local file.

# LIMITATIONS
* Formats beyond the built-in decoders (PNG, JPEG, GIF, BMP, TGA, QOI, TIFF, PCX, netpbm) depend on the installed gdk-pixbuf loaders.
* A picture of more than 200 million pixels is refused, and so is one that would need more than a third of the memory the computer has free (twelve bytes a pixel while it is shown): "The picture is too large to show." A GIF or WebP whose frames, together, would pass the same limit is refused before it is read; a file over 512 MiB is not read at all.
* Not unique: each start opens its own window.
* Wallpaper only for local files.

# SEE ALSO
**view.toml**(5), dkde-files(1), dkde-snip(1), dkde-help(1)

# VERSION
Describes dkde-view from DKDE 0.3.9-rc31 plus unreleased work. Licence GPL-2.0-or-later. Project: https://github.com/BearzRobotics/dkde
