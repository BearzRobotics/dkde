# Changelog

All notable changes to DKDE. Versions are the git tags (`vX.Y.Z`); the commit log has the detail.

## Unreleased

- **Viewer, Snip, Stream, Help: audit round 9.** The Viewer no longer lets its canvas hold a deleted picture (Move to Trash with the next picture not yet read) or read one freed by leaving a crop; the 15 ms poll stops once the queued read-ahead is dropped; the thumbnail strip is built only while it is shown (and for at most 5000 pictures); an animated WebP is bounded by frames times canvas size and a GIF whose blocks cannot be followed is not played; a failed redraw after an edit or Undo keeps the pixels instead of losing them; the Trash lookup reads only fresh records and the recent list tests only the ten it shows; printing checks that the window is alive; EXIF text that is not UTF-8 is cleaned before GTK sees it and long values are cut instead of hidden; the file is not held three times while decoding; zooming a very large picture no longer scales it on the window's thread; crops and resizes keep at most 1 GiB of undo copies. Snip: a scroll-region coordinate no longer overflows on two or more monitors. Stream: the camera list is read by a child process (no `popen` on the main loop), the sound panel is not opened where it cannot be drawn, a half key sequence is dropped by the pause and the tail of an overlong one is not typed, `fail` removes the shared-memory pictures, and a version 1 or 2 screencopy compositor gets its copy. Help: a page renders to at most 32 MiB (nested lists and wide tables stop with "not enough memory"), large code blocks are left uncoloured and at most 200 000 colour spans are applied. Not changed (`docs/bugs/R9-apps.md`): R9-APP-008 (find cost per keystroke), R9-APP-012 (a serial number for answers to closed windows; needs `common.dialogs`), R9-APP-024 (the 'Y' glyph; no Spleen source at hand).
- **Edit: audit round 9.** The Git gutter's answers are cancelled when the window is destroyed, so a slow `git show` no longer reads a freed editor, and a file too large to compare shows no bars instead of bars at stale lines; closing a tab takes its hover popover off first; a tab's buffer handlers are disconnected when it is freed; the language server gets no text of a buffer over 4 Mi characters, and a slow server's queue keeps only the newest change per file; diagnostics and macro text no longer store a slice shorter than its allocation; `%+1` is no longer decoded in a `file://` URI; a regular expression that exceeds the matcher's limits says "Pattern too complex", and at most 5000 matches are highlighted; a file with `\r\r\n` line ends is kept byte for byte instead of losing a CR on save; `.editorconfig` in `/` gives the right relative path; a font family with a quote, backslash, brace or semicolon is not put in the CSS; a fold whose start mark collapsed no longer asks for line -1; a cancelled Save As question gives back the tab's old EditorConfig settings; a session tab with a very long path is kept for the next start; Sort Lines makes each collate key once. Not changed (see `docs/bugs/R9-edit.md`): the save rules still edit the buffer before the write (documented, undoable), synchronous file reads, the language-server client structs at exit, command splitting without quotes. 
- **Miscellaneous audit round 9 (compositor test runner, xwm build, Learn lessons).** `tests/compositor-robust.py` stops a compositor that fails to start, waits for a killed one, counts a `struct.error` as a failed case, finds `grim` through the runner's PATH, and no longer passes vacuously in `unlock-exclusive`, `layer-drag`, `dialog-stays-in-front` and `turned-buffer`; dkde-wm's build lists cairo and pango, shares one library list between program and tests, takes `-Dxcb-include-dir`, and no longer includes unused headers. Learn: Euclid Book I lessons are in order (I.5 no longer comes before I.4), the figures of postulate 2, common notion 3 and I.15 are correct, XIII.13 and XIII.18 construction text is corrected, and small number and wording fixes in X.72, XIII.13-17, Shannon's law, the normal distribution and confidence intervals. Details: `docs/bugs/R9-misc.md`.
- **Files: audit round 9.** Create Link no longer hands GTK a name without its terminating NUL; switching to another window while renaming in place no longer renames the file, and closing the window during a rename only releases the edit; crumbs, sidebar places, bookmarks and a mounted drive's path are used exactly (spaces and a trailing dot kept); going to the folder that is already open no longer adds a Back entry; Open in New Tab decides every folder before the first tab replaces the selection; a prompt goes with its window and answers Cancel to its owner; a drag from another program that was answered through the Copy/Move menu is told it was not taken, so the source cannot delete its originals; a failed allocation in remove/trash no longer makes the completion handlers walk arrays of different lengths; the clipboard's text slots no longer carry non-UTF-8 bytes. Details: `docs/bugs/R9-files.md`.
- **Hex, Calculator, Files, Viewer, Snip, Stream, Help: audit round 8.** Hex checks that the device it reopens to write is the one it read, and a device with a sector size of 0 no longer loops; the Viewer no longer reads a freed window when it is closed while a question, picker or dialog is open; Files no longer panics on an archive with no modification time and no longer leaks in Undo; Stream restores the terminal when it fails after starting; Help no longer reads a freed path when a page redirects; Snip says when a screenshot could not be named or saved; eleven Learn lessons had wrong text or values, and `check-lessons` no longer reports a false problem. Open: the shared question dialog still calls back after its owner is gone (`common/dialogs.zig`, patch in the report). Details: `docs/bugs/R8-apps.md`.
- **Tests, tools, packaging, data, manual pages: audit round 8.** A theme can no longer add GTK or Qt settings through a line break in its font, icon or cursor name; `dkde-theme install` keeps the old theme if the move fails; `tests/osk-type.py` uses a free X display and a throwaway home; tests that could pass without testing (`build-dksh.sh`, `gui-smoke.py` and `compositor-robust.py` with an unknown name, `calc-compare/fuzz.py`, one config test, the man-page cross-reference check) now fail when they should; the greeter pages name the right folder for the remembered session; `data/tasks.toml` lists every value. Details: `docs/bugs/R8-tests-docs.md`.
- **Panel, Terminal, On-screen keyboard, Window manager, setup scripts: audit round 8.** A terminal profile whose command cannot start no longer leaks its widgets on every try; a NaN or huge wheel delta no longer panics or floods the alternate screen; a wide background picture header no longer overflows; "Save Output As" to a place without a local path says so; the start menu, desktop and taskbar free what they built when a step fails; `dkde-panel msg` with a non-UTF-8 command no longer crashes; the keyboard accepts four-modifier chords, no longer leaks on `toggle`, and keeps DPMS state across two `screenOff`; the window manager masks configure requests; `dkde-session` no longer fails at the end when HOME is unset. Report `docs/bugs/R8-shell.md`.
- **Compositor, wldesktop, idle, xcomp: audit round 8.** A display change answered after Settings' page was closed no longer reads freed memory; dkde-idle survives a logind reply without a descriptor; dkde-xcomp skips the blur when its buffers cannot be made (as the Wayland compositor does), reads its settings folder's change events within bounds, and can be stopped with TERM even if its starter blocked the signal; the window-geometry memory and the wl_seat no longer leak. Details: `docs/bugs/R8-compositor.md`.
- **Hex editor and Task Manager: audit round 7 (items left open).** A disk or process window with a bad sector is shown (the unreadable bytes as zeros, said in the status line, and writing that window is refused) instead of failing whole; a `.hexpat` that moves the position back with `$ =`, formats huge text, or reads a 128-bit bitfield no longer crashes the editor, and a `.ksy` with a computed endianness that asks `_root`, or an instance that reads bits, no longer crashes it; copy-as, Disassemble and text windows have size limits; a failed Save As keeps the tab's old name. In the Task Manager the root renice/ionice script drops thread ids that no longer belong to the process, the process and list tables are freed after GTK has taken them apart, its dialogs close with the main window, and the firewall's add-rule dialog finds its chain by name. Open: checksums and entropy still run on the window's thread, and a password prompt's answer after its window is gone (`common/elevate.zig`); see `docs/bugs/R6-hex-tasks.md`.
- **PDF viewer and Calendar: audit round 7.** Pages, thumbnails and ebook pages are drawn by the page helper on a thread of their own, so a hung or slow page no longer freezes the window (print and the organiser still draw in place); a closed tab takes its popovers off the page area first; the helper may no longer send signals or read other processes; text layouts kept per document are capped; the OCR language list no longer blocks the window. Calendar and task windows, rows and menus no longer read a freed allocator when the main window closes first, and an event or task edit that runs out of memory is not saved as a copy. Not done: text layout, search and forms still run in the window's process (`docs/bugs/R6-pdf-calendar.md`).
- **Files, Parted, Edit, Snip, Viewer, Clock, Stream: audit round 7 (items left open).** Files no longer asks a server on the window's thread for Properties, Quick preview, Open With, the right-click menu facts, a server's crumb name, a folder dropped on the sidebar, a start-up address, the progress row or the conflict window (the list's own answer is used, or the question is asynchronous); the copy engine's own checks are still on the main loop. Parted's dialogs refuse OK when the selection moved while they were open. Edit saves its drafts and session when it is sent SIGTERM, no longer leaks a path per autosave, no longer reads a freed panel when the Replace in Files window outlives the editor, ignores Find in Files hits that name a file outside the searched folder, no longer waits on a dead network share for Open, Reload or the recent list, folds a deeply indented file in one pass and says when the Markdown preview is cut. The sound overlay of dkde-stream no longer waits for wpctl; a scrolling snip on a near-blank page is no longer stitched with a guessed shift; an alarm in a daylight-saving gap, also at midnight, is set for the first minute after the gap. Round 7 reports: docs/bugs/R6-files.md, R6-apps.md.
- **Panel, Terminal, On-screen keyboard, Login screen, Window manager: audit round 7 (items left open).** The login screen no longer hands pictures that other accounts leave for it (background, profile picture) to gdk-pixbuf: they are read as plain files of at most 8 MiB and decoded in Zig in a child process; its remembered sessions and layouts live in a folder of its own, so a file planted in the shared folder cannot block them; a greeter message that stalls half way fails after 5 s instead of freezing the screen; a layout name too long for its buffer no longer shifts the choice, and up to 1024 layouts are offered. The panel reads every battery whose type says so (a macsmc battery, not a mouse's), builds applets without leaking on failure and without a 4096-byte limit on their change check, and frees the start picture's error and texture. A Super+right gesture stops growing past 8192 points, leaving a snapped window clamps its offset, the on-screen keyboard lists custom layouts from the same folders it reads them from and clamps a strut at a negative monitor position, and the terminal ignores a NaN scroll delta, refuses OSC 52 text that is not UTF-8, clamps a huge font size, keeps the rest of a command name after a bad byte, stops `distrobox list` that never answers, and no longer reads a freed window's allocator when moving a tab fails. Not changed: `dkde-theme install` removes the old theme before moving the new one in (not this area's file), the panel's battery icon in `common/power.zig` still reads only BAT0 to BAT3, and the terminal's regex search still runs on the window's thread.
- **Manual pages are installed as manual pages.** `zig build` converts `docs/manpages/*.md` to roff with `tools/md2roff.zig` (tables, lists, code and emphasis kept) into `share/man/manN`, so `man dkde-term` works (the .deb gzips them); the session entries and the "show in folder" D-Bus service name `$PREFIX/bin` programs in `packaging/build.sh` and `build.dksh`; `-Dapp=calc` and the like no longer configure the PDF, e-book and picture libraries; the three `dialogs-x11` scenarios without a title check that the screen changed; Help lists a page that is both DKDE's own and installed once. Details: `docs/bugs/R6-build-docs.md`.
- **Calculator: audit round 7 (items left open).** `2^(1/4000000000)` no longer hangs; `exp` and powers beyond the range of a double are "too large", not 0; `∞` works in limits and an infinite integral limit is refused instead of echoed; long library functions, factor searches and graphs of recursive functions end at the time limit or Cancel; a prime near 2^63 is factored at once; results over 4095 bytes are no longer dropped from the entry, Copy, Memory and the history; the graph refuses a range it cannot draw; a variable with a very long name can be forgotten; `dkde-calc eval` prints long answers whole. `docs/bugs/R6-calc-math.md`, `R6-calc-ui.md` and `R5-calc.md` have the details and the two left open (a number with two large prime factors; a few functions that cannot be stopped early).
- **Calculator maths: audit round 6.** `sqrt` of a number above 2^63 no longer panics; `x^(10^30)` is no longer shown as `x^0`; `x/10^31` and `10^40 x` are bracketed so they read back right, and fractional powers stay fractions; `laplace(t^12, t)` no longer hangs and nested powers in `ilaplace` are bounded; `diff` of a function that calls itself gives a recursion error instead of crashing, and a high-order `diff` obeys the time limit; `sin(10^30*pi)` is 0; a decimal beside an exact form that cancelled away is computed numerically instead of shown wrong; Show Work no longer chokes on `(x+1)^2000` or a long run of `expand(`; `expreg`/`powreg`/`logreg` with all x alike report an error. Open: `2^(1/4000000000)` in `num.zig` (see `docs/bugs/R6-calc-math.md`).
- **Compositor and idle: audit round 7.** A settings file that is not understood and then runs out of memory no longer leaks its warning texts; a blur that the graphics driver cannot make buffers for (a very large screen) is skipped instead of drawn as garbage; a window is no longer dropped from the focus order, and a screen or keyboard no longer goes untracked, when memory runs out; dkde-idle frees an idle watch it cannot keep. (Not run on a GPU; the compositor and idle tests and the compositor robustness harness passed.)
- **PDF viewer and Calendar: audit round 6.** The calendar's morning scroll timer and its event rows no longer touch freed memory when the window closes; paging past the year 1 or 9999 (or a tiny window on Windows) no longer panics; the PDF password dialog no longer reads its own freed record; a failed allocation while opening a PDF no longer leaves the new document under the old file's path (Save could overwrite it); a crafted form rectangle, a huge page stack or a stale text selection no longer traps; closing a tab frees its thumbnail list. (Windows front ends cross-built, not run; the pdf and calendar tests and the dialogs scenarios passed.)
- **Common and Settings: audit round 7 (items left open).** Settings no longer touches its window, the Date & time page, the Sound page or the CalDAV page after they are closed while an administrator command, a file picker, a form or a question is still open (they are freed after the last answer, and a picker or form goes with the window that asked); a password sent to a command is wiped from GLib's copy too; a floating series with an UNTIL in UTC stops at that moment; dates and times with a sign are refused; the config queue, the log's first message and the style provider no longer leak or race. Still open: a VTIMEZONE in written calendars, an encrypted Secret Service session.
- **Common and Settings: audit round 6.** A calendar task's reminder text no longer replaces its title and notes; closing every window of an app no longer walks a window list that closing one may change; a keyboard shortcut or window rule with a quote, `<`, `&` or a control character is refused instead of breaking rc.xml or compositor.toml; a Bluetooth device whose name fakes a listing line can no longer pass an option to `bluetoothctl`; a frame with a bad stride from the compositor or X no longer reads outside its buffer; two quick clicks on a Start menu pin's remove button no longer index past the list; the Date & time page no longer writes into freed memory when it closes; a leaked bus reference per notification and a leaked menu context per window are released; the state folder is private (0700). (Not run on a real screen; the settings build and tests and the dialogs scenarios passed.)
- **Files and Parted: audit round 6.** A file size of 2^63 or more reported by a server no longer aborts the Size column or Properties; a menu closed while its row or window is being taken down no longer unparents a freed popover; the quick preview (Space) reads a picture's size in pixels first and refuses what thumbnails refuse; a dead server's name is asked for once, not at every step; a bookmark with a long name or a drive with a long label keeps its row in the sidebar; dkde-parted's size bar cannot overflow on a partition table that reaches past an image.
- **Panel, Terminal, On-screen keyboard, Login screen: audit round 6.** A panel applet whose command ends no longer reads its record after freeing it; rebuilding the on-screen keyboard's layout releases held keys and no longer lets a cancelled touch read a freed key; the login screen survives greetd going away mid-write (SIGPIPE) and shows an error; a program's progress above 100% shows as 100% in the tab. (Not run against a live greetd or on a touch screen; the five apps' tests and the dialogs scenarios passed.)
- **Hex and Tasks: audit round 6.** A hostile `.hexpat` can no longer exhaust memory (macros that expand into themselves; one token budget) or the stack (chained `?:`, `=` or nested `<...>`), and `..` at the end of a file no longer reads past it; a `.ksy` with a very long expression chain, a most-negative enum key, a malformed type text or an import that imports 100 more is refused or cut off instead of trapping; a `#pragma magic` offset near 2^64 no longer overflows on every file open; a symlink loop in the format folder stops the scan; corrupt bookmark numbers no longer overflow the view; the bookmark, format, disk and process-region lists keep their rows aligned with their data when a name is long (Delete, Edit and Open acted on the wrong entry); Delete resets a half-typed hex digit. Task Manager needed no change. (Not run on a real screen; the hex and tasks tests and the dialogs scenarios passed.)
- **Calculator window: audit round 6.** The memory keys (MC, MR, MS, M+, M−) no longer read a button record that `setMode` had freed; Forget, Remove formula and the Learn refresh no longer leave a callback or old lesson text behind when the window closes or the lessons change; Cross, Segment and the other geometry tools drop shape and point indexes that Erase, Clear or a lesson's `clear` removed; the unit box, the memory keys and the graph's range boxes stop at the window's short time limit instead of 8 seconds; a line over 2048 bytes is not typeset; a manual rate that the rate table would drop is refused with a reason; Open Session cancels a running calculation first. (Not clicked through; the build, the calc tests and the dialogs scenario passed.)
- **Viewer, Edit, Snip, Pointer: audit round 6.** A very thin picture no longer overflows the resize dialog's keep-proportions arithmetic; `%+1` in a Trash record or URL-decode transform and `\x+1` in unescape are no longer taken as bytes; a link target of exactly 4096 bytes no longer writes past the save-target buffer; the screenshot picker and editor ignore a drag that ends while their window is being destroyed; `dkde-pointer --size 0x0` is refused. (Not run on a real screen.)
- **Compositor: third audit round (settings, GL, effects).** `master_ratio = nan` and `pointer_speed = nan` are refused with a warning; the blur behind a translucent window no longer overflows an integer conversion for a window far off screen; the workspace cube is skipped if the workspace count drops below three while it turns; reading `compositor.toml` frees what it had read when memory runs out. (Not run on a real screen.)
- Calculator: graphing and the solver count open evaluations (error instead of a stack overflow), `sum`/`prod` with their own index work in graphs, calculus functions are refused there, and `primepi`/`nthprime` previews stop at large n.

- **PDF and Calendar: remaining audit items.** The page helper's seccomp list also refuses ptrace, process_vm, pidfd, kcmp, perf_event_open, bpf and userfaultfd, and the helper is not dumpable; a document over 1 GiB is not sent to it; a search keeps at most 10000 matches; an ebook chapter with no pages no longer underflows; a note or form dialog left open while text recognition finishes (or the tab closes) is refused or closed instead of editing another object. The Calendars window frees its state after its rows are gone.
- **Hex and Tasks: remaining audit items.** An edit that cannot be recorded (out of memory) is no longer applied, and undo/redo keep the edit if they fail; a bookmark near the top of the number range cannot overflow; a disk window's reference copy is made before the window is replaced; Get formats refuses a folder that has anything in it, not only one the library knows; an image name that is a FIFO fails instead of freezing the window; the Kaitai interpreter caps the bytes `+` and `reverse` build (16 MiB each, 64 MiB together). Firewall rules take only addresses that parse (`ab.cd.ef.12` was sent to nft and iptables to be resolved as a host name) and Properties lists at most 20000 open descriptors.
- **Panel, Terminal, Window manager, Greeter, Guest, dbus: second audit round.** The panel's control socket reads a command split over several writes whole; a settings write that changes nothing about the wallpaper no longer decodes it again on every screen; the tray ignores a unique bus name that is not the sender's; a toast or tray item that cannot be stored no longer leaks. The terminal shares one decoded background picture between panes, gives back the buffer a big inline picture needed, and keeps its old size when a resize fails. dkde-wm regrabs its shortcuts only when a key they use changed (the on-screen keyboard changed one key per letter) and ignores a snap onto a monitor that was unplugged mid-drag. The login screen decodes another account's picture only up to 8 MiB and 4K pixels. `dkde-guest` also requires the account's comment to be `Guest` and its password locked, and the dinit `dbus` service reports ready once the socket exists (**the last is not run against a real dinit**).
- **Files, Parted, Edit, Snip, Viewer, imgcodec: remaining audit items.** Files: a connection, paste or drag menu answered after the window closed is dropped; Alt asks Copy or Move for a drag from another Files window too; a left-button drag clears a right-button drag that never began; permanent delete stops at a folder with another drive mounted in it and says so; the directory entry offset comes from the target's own struct. Parted predicts that deleting an extended partition removes its logical partitions. Edit: a language server that cannot be set up is stopped and its buffers freed; a failed save no longer keeps the new encoding settings; the Review window closes with the editor; a print that fails before it starts frees its job and a bad page number is ignored; text typed since the last timer tick is kept when the window is destroyed without a close request. Snip creates screenshots (and reserves their names) for this user only from the first byte, so two captures cannot choose one name; the viewer's thumbnails are made 0600 from the start and checked by size as well as time; the image decoding child is limited in address space.
- **Files, Parted, Edit, Compositor, xcomp: audit fixes.** Inline rename no longer reads its record after the entry freed it; Rename Many refuses names that are not UTF-8 instead of leaving files under hidden temporary names; a copy that replaced something clears the undo journal; NTFS resizes no longer force a volume flagged for a check; partition scripts stop if the device never appears. The compositor clamps input-method rectangles and X11 geometry, tests every output head before applying any, and stops the backend before the scene; it will not read a settings file that is not regular. dkde-xcomp caps the total window texture memory, no longer draws unsupported depths as black, and keeps the cube's face count for the whole turn. The editor ignores an `.editorconfig` that is not a regular file, parses long Markdown lines in linear time, refuses deeply nested language-server messages, ends a failed server, and reports a regex that gave up in Replace All.
- **Compositor, wldesktop, snap, xcomp, build: remaining audit items.** An unplugged monitor's output is forgotten so a replugged one gets the screen power request; finished output modes are dropped; a pending screenshot is cancelled at shutdown; a failed overview, output or layer-surface setup is undone instead of left half made; tab groups stop at 32; a window's pid 0 no longer counts as the same program. dkde-snap's assist drops closed windows and no longer passes LD_PRELOAD on. dkde-xcomp keeps the filter chosen with the key across a config reload, does not motion-blur for weather, and cannot miss SIGTERM between its loop test and its sleep. The greetd config names the installed greeter session under another PREFIX, the Fluent theme installs its licence and authors, `tests/runtime-independence.sh` stops a hung program, `tests/all.sh` checks dkde-xcomp too, and panel.toml(5) documents `clock-font`.
- **Calculator: a long run of "(" no longer overflows the stack; closing the window during an exchange-rate update or the Learn load is safe; runaway functions and nested wrappers are bounded.** The stacked-fraction echo stops nesting at 100 levels. The rate fetch and the lesson loader detach from a window that has been closed. A graph or a search stops a user function that calls itself exponentially, `solve(` keeps the cancel flag and time limit, `factor(` runs its inner entry once and `solve(`/`factor(`/`expand(`/`simplify(` nest at most 16 deep. `f(n) = sum(k, k, 1, n)` and `x = sum(…)` work, `solve(eq, y)` needs y in the equation, `(-1)^(10^10)` works, the smallest floats print correctly, `--bits` takes only 8, 16, 32 or 64, `render` reports an SVG it could not write, and a state file with `\r\n` lines or an oversized number loads safely.
- **PDF and Calendar: OCR asks before it replaces a signed file; a hung page helper freezes the window once, not twice; moving an imported repeating event keeps its rule.** Recognise Text on a signed document asks first (it drops the signature). The page helper has one deadline for the whole exchange and a timed-out page is not retried; a page that cannot be drawn says so and cancels a print. Changing the start day of an event with BYDAY/COUNT/UNTIL/EXDATE keeps those. A long task title is cut with an ellipsis, a very long single event is no longer drawn as starting every day, the import question counts the file off the window's thread, and a second queued import is refused with a message instead of leaking the first.
- **Common, Settings, Store: audit fixes.** An oversized catalog or licence signature is refused, not taken as unsigned, and a failed fetch clears the kept signature so one repository's cannot judge another's. dhcpcd's fixed address form refuses several IPv4 addresses and a DNS typed for an automatic family. DAV sync keeps local items when the server suddenly lists most of them as gone. `elevate` puts every command's input behind the marker, so a password line never reaches it. The file and Print pickers no longer answer into a window that is already gone.
- **Common, Settings: remaining audit items.** `carryOver` keeps an event's rule and skipped days when only its first day moved. iCalendar: `COUNT=0` is refused, a yearly rule with a long INTERVAL goes on, an EXDATE in UTC on a zoned series removes the series' own day, `PT5` (no unit) is refused, an escaped comma does not split a category, a changed occurrence with an unreadable day is left out of the file, and a negative year or a run of continuation bytes cannot trap or loop. DAV: an IPv6 `Host` header has its brackets, a `102 Processing` answer is read past, a long resource name no longer makes the sync's side files unwritable, a failed write of fetched items makes them fetched again instead of looking deleted here, and a failed state write is logged. `wantsPassword` takes only an answer that is entirely sudo's; allocation failures in `makeJob`, `proc.runInput` and the keyring session free what they made; dotted TOML keys fall back to the library; Print keeps its own copy of the file name; a colour button whose page was rebuilt no longer calls it. Settings: the time zone box goes back when the change is cancelled or fails, and the network-time switch follows a clock change; the Network and lid/power pages free themselves after a pending administrator command; display output names that could break out of quotes are not written to `display.sh`; printer and job names that look like options are ignored; dhcpcd.conf marker lines with blanks or CRLF are replaced, not duplicated; a group change goes on after one group fails; Administrator on a system with no sudo, wheel or admin group is refused with a message.
- **Session: the login screen no longer writes through planted links; polkit agent restarts; remote and window-manager fixes.** The greeter saves the remembered session and layout with an O_EXCL/O_NOFOLLOW write and a rename, so a link in the shared cache folder is replaced, never followed. Its keyboard button ends the keyboard it started instead of starting another. `dkde-polkit` runs in a restart loop (X11 and labwc autostart), retries a refused registration, and the X11 session says when `dkde-idle` gives up. `dkde-remote new` removes its private /tmp runtime folder. dkde-wm saves remembered window places by rename and leaves a RESOURCE_MANAGER bigger than it read untouched; `Pointer.open` closes its connection on error.
- **Hex and Tasks: a save between two nibbles no longer hides the edit; write-back errors on images and disks are reported; Go to sector cannot overflow; disk priority reaches every thread.** The second nibble of a byte typed after a save keeps the buffer modified. fsync of an image or a written disk is checked ("Image not finished" / "The write failed"). The disassembly temp folder is removed on every failure path, a corrupt format index no longer leaks, and Tasks drops its unused process-tree helper.
- **Build and tests: skipped tests are reported as skipped; theme archives are checked for links before unpacking.** Tests that cannot run (no Xvfb, grim, labwc, dksh) exit 77 instead of 0, `tests/all.sh` counts them and accepts `DKDE_ZIG_ARGS=-Dwlroots=0.20`, and removes its temporary folders. `dkde-theme install` refuses link, hard-link and device members from the listing, before anything is written. `build.sh check` and PACKAGING.md/README name libx11, libXtst, xkbcommon and OpenSSL 3.5; NOTICE lists every compiled-in package with its version.
- **Panel: no use of a freed monitor at shutdown; icon files capped by size in pixels; one notification-centre rebuild; terminal paints the last output after the child exits.** The quick-settings monitors (`ip monitor`, `pactl subscribe`) clear their owner's pointer when they free themselves, and a line that is not UTF-8 is skipped instead of ending the watch. Icons named by path (notifications, tray, applets) are refused above 4 million pixels.
- **Files: no blank space below the last entry of the right-click menu.** The menu was measured before it had its style sheet (buttons at GTK's height, not ours) and the popup was sized from that; it is now measured inside the popover. Seen on screen on X11 for a file, a folder, several items and empty space.
- **CalDAV: a lost sync state no longer duplicates events.** Items with no state that the server already has are matched by UID (adopted when equal; when different the server's is kept and ours saved in a file) instead of being put on the server a second time under another name. Tested against the loopback server only.
- **Network without NetworkManager: a fixed IPv6 address.** The dhcpcd page has a Fixed address (IPv6) section: an address with its prefix length and IPv6 DNS servers, written into the same marked block of /etc/dhcpcd.conf as `static ip6_address=` (the servers join the one `static domain_name_servers=` line). There is no gateway field: dhcpcd.conf has no static IPv6 router option. Checked and unit tested; not tried against a real dhcpcd (none here).
- **Dialogs of our own:** message and confirmation windows, the colour chooser and the font chooser no longer come from GTK (Open, Save and Select Folder already did). The Print window is ours too (printer or PDF file, copies, pages, paper, sides, colour). `tests/dialogs-x11.py` opens them in a private X11 session.
- **A file picker of our own** (`common.filepicker`) instead of GTK's stock dialog; every program's Open, Save and Select Folder windows use it. Seen open and close in a headless session; not clicked through.
- **Files: drag with the right button (or Alt) to choose.** Letting go shows Copy Here / Move Here / Cancel; the plain drag still moves, Ctrl copies. Compiles; not click-tested (a headless run cannot drag).
- **Terminal: dkterm 0.5.0, and colour schemes of your own.** The sixteen built-in schemes now all come from termcore (dkde-term no longer keeps a list of its own). A scheme can also be a file, `NAME.toml` in `~/.config/dkterm/schemes` (or under `$XDG_CONFIG_HOME`), `/etc/dkterm/schemes` or `/usr/share/dkterm/schemes`, with `background`, `foreground` and sixteen `ansi` colours; name it in `color-scheme`. A file named like a built-in scheme replaces it, and yours wins over the system's. A file over 4096 bytes or of the wrong shape is ignored. The Settings colour-scheme drop-down lists the files too, and Terminal > Custom colours has a name box and **Save as scheme**, which writes the colours shown to `~/.config/dkterm/schemes/NAME.toml` and chooses it (an existing file is replaced only after asking). Not yet seen on a screen.
- **Packaging:** `make-source-tarball` tries a Zig dependency fetch up to six times.

## 0.3.9-rc31 (2026-12-26)

- **Removed: dkconsole mode in dkde-term** (`mode = "dkconsole"`, the Mode row in Settings, the dkconsole build dependency). Its keyboard copy mode and background picture are now part of the normal terminal; what is gone is the PSF bitmap-font look, dkconsole's `app` and `run` commands and key help, and its shared config file. A profile that still has `mode = "dkconsole"` loads as a normal one, with a line in the log. See docs/decisions/0004.
- dkde-term: keyboard copy mode in the normal terminal (Ctrl+Shift+Space; `copy-mode` in `[shortcuts]`, listed on the Terminal shortcuts page): move with the arrows or h j k l, w/b, 0/$, g/G, PageUp/PageDown; v or Space marks, V marks lines, y or Enter copies, Esc or q leaves. Ported from dkconsole's selector, which it no longer needs for this. Tested on a terminal without a window (words, lines, edges); the key handling and the cursor drawing were not tried by hand.
- dkde-term: a background picture. `background-image` (a path, `~/` allowed), `background-image-fit` (cover, contain, stretch, center, tile) and `background-image-opacity` (percent) in a profile, and the same three rows under Settings > Terminal > Appearance. The picture is drawn over the background colour and under the text, and follows `opacity`; open tabs change at once. Not drawn in dkconsole mode. Tested by reading and fitting a real file; **not looked at on screen** (a window was opened for five seconds without trouble, but not seen).
- Calendar sync: changing a task here keeps what the server has of it that dkde does not model (links, parent task, attendees), as events already did (CAL-04). A server's percent-complete is dropped, as it would contradict done.
- Compositor: when the commit that should present a locked frame does not happen, the screen asks for another frame at once instead of waiting out the lock's one-second limit (a suspected cause of the occasional `locked-after-black` failure; **not compiled or run here**, so unproven).
- Session: dkde-session writes `~/.local/state/dkde/session.env` (the session bus address and runtime dir, mode 0600) and removes it at the end, so a text console or ssh login can `. ` it and reach the session's keyring (`gh`, git credential helpers) without a shared /run/user. Put `[ -r ~/.local/state/dkde/session.env ] && . ~/.local/state/dkde/session.env` in the shell profile to do it at every login (documented in dkde-session(1) and the setup checklist). With no session at all there is no keyring: use `gh auth login --insecure-storage` or `GH_TOKEN`.
- Compositor: snapping is smoother, as in Windows 11. With `[effects] animations` on (and GLES), a window that is snapped, stepped with Super+arrow, maximized, restored or pulled off a snapped place glides between the two rectangles over `animation-ms`, and the snap outline shown while dragging grows out of the window and eases to each new target. **Written without a wlroots build here: the compositor was syntax-checked and the glide's arithmetic unit-tested (`anim.zig`), but it has not been compiled or looked at on a screen.** Needs a build and a look on a machine with wlroots 0.19.
- Spec 10.4 now names the accessibility API (AT-SPI2 through GTK4) and what is not covered, and says conformance is not claimed: no screen reader has been tried, and the session's `NO_AT_BRIDGE=1` may hide the apps from one.
- Calendar: finding calendars from an iCloud or Fastmail address may now continue on another host of that provider's own domain (iCloud answers from numbered hosts such as p01-caldav.icloud.com), so iCloud can be added; any other server still has to be entered by its own address (CAL-15). Tested with look-alike hosts; not tried against a real iCloud account.
- Store: `catalog.json` is checked against `catalog.json.sig` when the repository publishes one (RSA SHA-256 by a key in /etc/apk/keys, as for `licenses.json`). A wrong signature is ignored; with `[apk] require-signed-catalog = true` so is a missing one. Off by default until dkbuild signs its catalogs. The catalog only names and classifies apps; apk still checks the packages themselves.
- Settings: adding or removing a calendar server no longer waits for the keyring on the window's own thread (a locked or slow keyring used to freeze Settings for up to 8 seconds); the keyring call runs away from the window (SET-02). Compiles; not tried against a real keyring.
- Calendar sync: changing an event here no longer strips what the server has of it that dkde does not model (attendees, organizer, links, attachments, sequence, status). They are copied from the server's current copy into what is sent (`ics.mergeUnmodeled`); to-do items are still sent with only what dkde keeps (CAL-04).
- Settings: Default apps has an **Email** role (the program for `mailto:`, such as Thunderbird), and an Online accounts entry that offers mail or contacts has **Open in your mail program**. dkde has no mail or contacts program; Thunderbird does both.
- Windows 11 style snapping, in dkde-compositor and dkde-wm: **Super+arrow now steps** (new action `snap-step left|right|up|down`): left or right half, Up maximizes, from a half Up and Down reach the quarters, Down on a maximized window or a bottom quarter gives back the size before snapping. A snapped window dragged away by its title gets its earlier size back under the pointer. Super+arrow used to snap straight to a half (`snap left-half` and the rest are unchanged and can still be bound in `[keys]`). dkde-wm and the new logic are built and tested; the compositor change is **not compiled** (wlroots is missing on this machine).
- dkde-wm: a window snapped to a region (by a shortcut or by dragging to an edge) is remembered at the size and place it had before it was snapped, not at the snapped size. Compiles; not tried on an X11 session.
- dkde-run: `--inline` gives the programs `DKDE_LOG_FILE` (the inline log), so the log rotates at 4 MiB while running instead of growing without end. Not run against a compositor here.
- Files: an online account with files (Nextcloud, Google Drive, OneDrive through GNOME Online Accounts) is listed in the sidebar under **Online accounts** before it is mounted; a click mounts it. Not yet tried against a real account.
- Settings, Network: **Connect to a hidden network...** (name and password) and **Add wired profile...** (an Ethernet profile for the first wired adapter, to edit for a fixed address). Names are checked before they reach nmcli.
- Settings: **Terminal shortcuts** page (Apps, and a button on the Terminal page) lists every dkde-term shortcut. Change a key by pressing the new one, switch it off to give it back to the program in the terminal (vim, tmux, macros), or reset it; a key another action already has is refused. Written to term.toml `[shortcuts]` by Apply, read by terminal windows opened afterwards. The list of actions and defaults is now one table (`common.termkeys`) shared by dkde-term and Settings.
- Session: `dkde-session --inline` draws the whole desktop inside a terminal that shows kitty graphics (kitty, dkconsole 0.7.0-rc5 or later), with no seat, display or input device needed: it works from a terminal window, ssh or dkconsole. Ctrl+Q leaves. Tested by `tests/inline-session.py`.
- Session: with elogind (or systemd-logind) running, `dkde-session` and `dkde-greeter-session` now ask libseat for logind, so a seatd left running beside it can no longer take the seat and leave the compositor with a blank screen. A login with no seat (a terminal window, ssh) is told so, instead of failing in the compositor.
- dkde-run: on a logind system, a login with no seat is told to use `--inline` or a text console, instead of being asked to start seatd.
- Packaging: `SEAT=seatd|logind|auto` (default auto: logind when elogind is installed). With logind the dinit greetd service does not depend on seatd and no seatd service is installed.
- Files: a mounted removable drive in the sidebar has an eject button (Unmount); a mounted phone or camera has one too (Disconnect).
- Taskbar: clicking the button of a program with several windows brings back the one used last (the next one if it is already in front), instead of making you choose; the hover list still picks a particular window.
- Panel: a "Network disconnected" notice comes only when the network stays gone for 20 seconds, so a Wi-Fi drop that returns at once says nothing (it and the "connected" notice used to appear in pairs).
- Compositor: Xwayland is given the default pointer, so X programs that set none no longer show no pointer.
- Polkit: the authentication dialog is smaller and tidier (narrower, smaller icon, long text wrapped, the program name shortened in the middle).
- Terminal: **copy-on-select is now off by default.** Highlighting text only sets the primary selection (middle-click paste), so it no longer replaces what you copied in another window; turn it on in Settings, Terminal, "Copy on select". A mouse release that selected nothing no longer empties the primary selection.

- Terminal: the session (windows, tabs, splits) is written a few seconds after it changes and when dkde-term gets
  SIGTERM or SIGHUP, so a logout no longer loses it. Every window comes back, not only the last one, and the last tab
  stays in the session when its shell ends (typing `exit`). A damaged session file cannot start more than 8 windows,
  32 tabs in each, 16 panes in a tab.
- Terminal: double-click selects a word and triple-click a line; dragging a selection above or below the text scrolls
  it; the mouse wheel scrolls `less`, `man` and `vim` (arrow keys, as xterm's alternate scroll).
- Terminal security: desktop notices from programs are titled "Terminal" and the pane's name, so a program cannot pass
  one off as another application's; the clipboard-changed notice also appears when a second, different text is put
  there within 10 seconds; pasted text is wiped from memory after use; new profile keys `images` (turn pictures off,
  also in Settings) and `images-extra-formats`. iTerm2 inline images are PNG and JPEG unless `images-extra-formats`
  is set (GIF, WebP and BMP go through gdk-pixbuf's loaders); Kitty and sixel pictures are not affected.
- Terminal: pictures share about 256 MB for the whole program instead of 128 MB for every pane (and each of its two
  screens); the surfaces of pictures scrolled out of view are freed past 48 MB. A search reads at most the newest
  50 000 lines (the count says so); `scrollback-lines` is limited to 1 000 000 everywhere. A large paste no longer
  slows down as it is sent, and the terminal no longer wakes every 10 ms while one is waiting to be taken. The
  pointer moving over text does less work. The drop-down terminal finds gtk4-layer-shell wherever the system loader
  does, keeps the whole command line when it restarts itself, and is sized for the monitor it appears on.
- Terminal: every key the terminal takes is now in `[shortcuts]` and can be changed or freed with `""` (copy and paste,
  prompt jumping, Shift+PageUp/Down, Shift+Insert); the old extra keys (Ctrl+=, Alt+Shift++ ...) end when their action is
  given a shortcut of its own. The notice after a program ends names the pane's real close shortcut. The Cancel, Paste,
  Open and Close buttons are translated.
- Terminal: curly, dotted, dashed and double underlines and the underline colour (SGR 58) are drawn; blinking text
  (SGR 5) blinks, unless animations are off (Reduce motion). The block cursor covers a wide character whole and uses
  its bold or italic font. Addresses are found however many there are in one row.
- `dkde-osk type CHORD...` types key chords such as `ctrl+shift+t` through the virtual keyboard without showing the
  keyboard (for scripts and tests); on Wayland through the virtual keyboard, on X11 with XTEST as real keys.
- Terminal: when the first tab cannot start (a profile whose program does not exist) dkde-term says why and ends,
  instead of leaving an empty window, and it no longer leaks what it had made. The terminal panel in Files and Edit
  no longer closes itself on freed memory if its window goes at the moment the shell ends.
- Terminal: a starting folder that is gone no longer stops a tab from opening (the home folder is used); `~` works in
  a profile's `directory`. Container names that start with `-` are not offered.

## 0.3.9-rc30 (2026-12-24)

- Shake to find: the pointer keeps growing while you shake, up to a third of the screen's height. Settings > Mouse has
  the limit (`[input] shake_size`, 2 to 64 times; 0, the new default, is automatic).
- Pointer size and pointer theme are on the Mouse page (the size is still under Accessibility too).
- Appearance can install a theme from its folder or a packed file.
- Files could not open any archive, and the PDF viewer could not draw new documents, if they had been running since
  before a package upgrade.
- `dkde-theme` follows `$HOME` for where it installs a theme.
- Files: when a name is taken, a window compares the two and offers Replace or Merge, Keep Both, Rename, Skip and
  "do this for all". Folders are no longer merged without asking.

## 0.3.9-rc29 (2026-12-24)

**Packagers:** dkde-wm now needs libxcb-shape, libxcb-xfixes and libxcb-xinput; `dkde-remote` is a new script (wayvnc and x11vnc are optional and should not be installed by default).

- dkde-wm: windows that draw their own shadow (`_GTK_FRAME_EXTENTS`) are supported, so GTK windows can be resized by their edges again while dkde-xcomp runs; dkde-xcomp adds no second shadow to them, and says it is compositing only while it is (idle, it made GTK windows impossible to resize by their edges).
- dkde-compositor: shake to find the pointer works. The big pointer picture was never loaded, so it did nothing; and mice that report hundreds of times a second could not set it off.
- dkde-compositor: programs that run as root (GParted from the menu) can open their windows. They ended right after the password prompt.
- **Pointer theme and size** (Settings, Accessibility): pick any installed pointer theme or add one from a folder, at any size up to 96. It now applies to the whole session, not only DKDE's programs, and a DKDE theme can carry one (`cursor-theme` in `theme.toml`; `dkde-theme` knows the key).
- **Steam games in the Start menu** when Steam is the Flatpak: DKDE makes a shortcut for each game Steam made one for, and removes it when Steam's goes.
- **Login screen: a keyboard layout chooser** next to the on-screen keyboard button. It starts on the system's layout and remembers each account's choice.
- The on-screen keyboard follows the layouts the real keyboard is set to, unless you list your own (it always started on `us`).
- Files: the icons at the top of the right-click menu stay in place, greyed when they do not apply (Paste no longer stretches across the menu).
- **dkde-remote**: the whole desktop from another machine over SSH (`share` the session on screen, or `new` one with no screen); needs the optional `wayvnc` or `x11vnc`. No network port is opened.
- **Detailed logging per part** (Settings > For developers, `[developer] debug-areas`, `DKDE_DEBUG_AREAS`), followed by running programs.
- **Reduce motion** now stills window animations and moving effects, on Wayland and X11.
- X11: the layout card offers only the layouts chosen in Settings (`snap-layout-choices`).
- **Shake to find the pointer on X11** too (dkde-wm; needs libxcb-shape, -xfixes and -xinput).
- dkde-help: a **Colour code blocks** tick box (`[view] highlight` in help.toml), and dksh code is coloured by its own keywords.
- dkde-help: pages are laid out like manual pages: headings at the margin and the text set in under them, Markdown and man pages alike.

## 0.3.9-rc28 (2026-12-24)

- dkde-term: programs that use the mouse (Claude Code, vim, tmux) are told the right column. Their highlight and clicks landed to the right of the pointer, further the further across.
- The .deb depends on wl-clipboard: without it, a program in the terminal that reads the clipboard through an X11 tool gets nothing from a Wayland program's copy.
- dkde-term: the log says what asked for each paste, when a right or middle click went to the program in the terminal, and when a program set the clipboard. No text is logged.
- Built against dkman 0.7.7.
- dkde-compositor: clicking a window no longer puts it over its own dialog ("save before closing?", "close all tabs?").
- dkde-compositor: maximized and fullscreen windows follow a monitor that goes or changes; the Alt+Tab switcher no longer leaves another window over the one with the keyboard; scrolling and gestures count as activity; a video behind the lock no longer keeps the screen on; night light also applies while effects draw the screen; the log stays small; smaller fixes to roll-up, tiling and Super.
- dkde-help: a **Folders** button adds your own folders of manual pages, Markdown, text and reST files to the list (help.toml).
- Fixes from a full audit. Data loss and crashes: CalDAV `https` sync crashed, and a lost calendar file could empty the server; saving a task cut long notes; three ways Files could lose files; the editor ran a repository's git commands on open and could delete folded text; crashes in the terminal, dkde-snap, dkde-osk and the compositor. Many smaller fixes across the desktop; see the commit log.
- Known: editing a synced calendar item still drops attendees and links on the server (a copy of the old one is kept first).
- dkde-compositor: **X11 programs have title bars** (VLC, xterm and others that run through Xwayland): title, minimize, maximize/restore and close; drag to move, double-click to maximize, resize from the edges. Programs that decorate themselves, menus, splash screens and fullscreen windows get none. Needs pango and cairo to build. Fixed: **Super+Shift+R on an X11 window ended the compositor** (and with it the session).

## 0.3.9-rc27 (2026-12-23)

- dkde-help: **find in the page** (Ctrl+F; Enter/F3 next, Shift+Enter/Shift+F3 previous, Esc closes) with every match marked and a "3 / 12" count, and **syntax highlighting** of fenced code blocks that name a language.

- Architecture clean-up: `common.widgets` (clear, margins) replaces 49 copies of the same GTK loops; `compositor/main.zig` and `files/window.zig` are split into modules (screen lock, pointer, animations, Scale/Expo/switcher, applying settings; open with, drag and drop, archives, context menu, undo, partitions); `tests/gui-smoke.py` starts 14 window programs headless and checks each draws and stays up; dkde-snip gets `snip.toml` (delay, save-folder); the compositor's keys are checked against `compositor.toml(5)`; two test files that never ran (calendar editor, pointer input) now run.

- dkde-settings, Online accounts: **Find my calendars** for CalDAV servers. Enter the server's address, user and password and it lists the user's calendars (principal and calendar-home-set discovery, RFC 4791 and 6764), so a full calendar address is no longer needed. Tested against the in-process test server; other real servers are untried.

- dkde-compositor and dkde-wm: **more tiling layouts and keyboard control**. `[windows] tile_layout` (master-stack, columns, rows, bottom-stack, grid, monocle; also in Settings > Windows); Super+Shift+T cycles layouts; Super+H/J/K/L moves focus between tiles, with Shift swaps places; Super+Shift+Return makes a window the master; Super+Ctrl+H/L resizes it.

- dkde-settings: **Text editor page** (Apps) to set up language servers for dkde-edit: a command per language with a Found / Not installed check, a button that fills in the servers found in PATH, and rows for other languages. Written to `edit.toml` at once.

- dkde-edit: **many editor features**. Select next occurrence (Ctrl+D) and select all occurrences; go to matching bracket; auto-closing brackets and quotes (and wrapping a selection); indent guides; reopen closed tab (Ctrl+Shift+T); bookmarks (Ctrl+F2, F2); go to symbol (Ctrl+Shift+O) and a command palette (Ctrl+Shift+P); **Replace in Files** with a diff preview before anything is written; **.editorconfig** support; compare against the file on disk or another tab; **git** branch and changed-line bars in the margin; code folding (indentation, Markdown sections); snippets (built-in and `~/.config/dkde/edit-snippets.txt`); text transforms (Base64, URL, escapes, HTML entities, tabs/spaces, trim, reverse, unique lines); macros (record, play, play to end of file); sticky header naming the enclosing function or section; Markdown preview; insert date/time. Optional **language server** support (diagnostics, hover, go to definition) for languages with an `lsp-LANGUAGE` key. New `edit.toml` keys: auto-close-brackets, indent-guides, git-integration, sticky-scroll.

- dkde-store: **free vs non-free software**. A package the repository marks non-free (a signed `licenses.json` beside the catalog) gets a "Not free software" badge with the reason; a drop-down shows all, only free, or hides non-free (remembered); each package page explains its licence in plain words (permits, requires, forbids) with a link to the full text. Unreviewed packages are never badged, and a file whose signature does not match a key in /etc/apk/keys is ignored. Tested with a real repository key; no repository publishes `licenses.json` yet, so the live flow is untried.

- dkde-calendar / panel: **to-dos with a due day and time now remind you** (a desktop notification at the due time), and open to-dos show in the month grid ("1 task") and in the day panel. New `[reminders] command` in dkde.toml runs your own program for every reminder (an event's or a to-do's) with the kind, title, time and place as arguments, so you can connect msmtp, ntfy or signal-cli yourself; dkde sends no email or text. The event editor's fields scroll on a short screen with Save and Cancel kept in view.

- dkde-calendar: **CalDAV sync**. Add a calendar on your own server or provider (Radicale, Nextcloud, Baïkal, Xandikos, Fastmail) in Settings > Online accounts > Calendar servers, then Sync now: events and tasks go both ways, deletions too, and on a conflict the server's version is kept. The password is stored in the desktop keyring (Secret Service), never in a file; https only. Reads the server's answers with the xml-zig library. Tested against an in-memory server and against Radicale 3.9; not yet against Nextcloud, Baïkal, Xandikos or Fastmail.
- dkde-calendar: **drag events** to a new day or time in the Week and Day views, and **Print** (Options menu) for the month, week, day, agenda or tasks. Fixed: the Week/Day title went back to the month name after an event was saved.
- dkde-calendar: **Tasks** view (to-dos with due day and time, priority, calendar, labels and notes; Overdue/Today/Upcoming/No date/Done), exported to and imported from .ics as VTODO.
- dkde-settings **About** now also shows the OS version and website (from os-release), the machine model, swap, graphics adapters (named from pci.ids), each display, firmware (UEFI or BIOS), the session type and the DKDE version; Copy puts it all on the clipboard for a bug report.
- **dinit services now install to `/lib/dinit.d`** (not `/etc/dinit.d`, which stays for your own and wins); Task Manager and Settings find them there. dkde-calendar: an event can have its own **time zone**; shown and reminded at your local time, written to .ics with its TZID.
- dkde-calendar: **several local calendars** (Work, Clients, Personal) with a colour each, a **Calendars** menu to show or hide them and your online calendars, and **labels** on events that the search finds. Exported as X-DKDE-CALENDAR and CATEGORIES in .ics files and kept by sync.
- dkde-calendar: an event can have several reminders (a day before, an hour before, 15 minutes before ...): "Add another reminder" in the editor. Each fires on its own, and each is written and read as its own alarm in .ics files.
- dkde-calendar: the event editor can now set how an event repeats: every N days/weeks/months/years, chosen weekdays ("every weekday"), the 2nd Tuesday or last Friday or last day of a month, and an end (never, after N times, on a date). The rule is saved as a standard RRULE, so it exports and syncs. A rule that came from an imported calendar and is more than the editor can show is kept as it is.
- New in dkde-calendar: **Week, Day and Agenda views** (hour grid with overlapping events side by side, a pinned day header and all-day strip, a now line, double-click to make an event at that time) and an **event search** box (title, place, notes). The chosen view is remembered.
- New: **Settings > Accessibility**: text size (75-250 %), pointer size, high contrast (black/white with strong outlines, over any theme), reduced motion and an always-visible focus ring. Every DKDE program follows them at once (`[accessibility]` in dkde.toml). Not yet: a screen reader (the terminal and canvas apps expose no text to it), sticky/slow keys.
- New: **dkde-osk**, an on-screen keyboard for the login screen and the desktop. It types through a virtual keyboard, so it works in any program. Every layout and variant of the system's xkb data is available from its layout button (with a search box), and you can write **custom layouts** as small text files (`~/.config/dkde/osk/NAME.layout`, any characters). Shift is latched (twice to hold), Caps and Ctrl/Alt/Super/AltGr work, and the key caps change with them. Buttons for it are in the quick-settings flyout, the login screen's top bar (`[indicators] items`, "keyboard") and Settings > Keyboard, which also sets the layouts to switch between, the key height and whether windows keep clear of it. Works on Wayland (virtual keyboard) and on X11 (a dock window, typing through XTEST); it does not yet appear by itself when a text field is focused.
- Panel: the calendar that opens from the clock has an **Open in Calendar** button, which starts your calendar program on the selected day (`[panel] calendar-app`, else the program set for calendar files, else dkde-calendar). dkde-calendar takes `--date YYYY-MM-DD`.
- Files: an archive this program cannot unpack (a password-protected 7z or zip, or a method it lacks) is now opened with the program set for that type (for example File Roller), instead of only showing an error. If there is no other program, the error is shown as before.
- Panel: notifications now have **action buttons** (a program's own buttons; its "default" action is a click on the notice), **Do Not Disturb**, **muted programs**, a **notification history** (quick settings > Notifications, or `dkde-panel msg notifications`), and a choice of corner and popup time (`[notifications]` in panel.toml, Settings > Taskbar). Critical notifications still pop up in Do Not Disturb. `dkde-notify` gained `-u` (urgency) and `-a` (program name).
- Files: **New File** (an empty file, named "New File" or the next free "New File (2)") and **New from template**, one entry per file in your Templates folder, on the empty-space menu and in File, New File. **Copy Location** (Ctrl+Shift+C) puts the path of the selected items, or of the open folder, on the clipboard. **Create Link** (Ctrl+Shift+M) makes "Link to NAME" beside each selected item. The ids are `new-file`, `new-from-template`, `copy-location` and `link` in `files.toml`; a menu list of your own needs them added by hand.

- Files: **zoom**. Ctrl++, Ctrl+- and Ctrl+0 (or Ctrl with the mouse wheel, or View, Zoom In, Zoom Out, Normal Size) make the icons of every view smaller or bigger, from 50% to 300%; the level is saved as `zoom` under `[files]` in `files.toml`. Not yet tried: Ctrl with the mouse wheel in a running session (the keys and the menu were).
- Files: the **status bar shows the free space** of the open folder's drive ("3 items — 1.5 TB free"; nothing for a place that cannot say), and **Properties counts a folder's contents** in the background ("3.0 kB, 3 files, 2 folders"), stopping if the window is closed. Links are counted, not followed. The size is the sum of the file sizes, not the space on the disk.
- Files: **Compare Two Files**: a unified diff of the two selected files, opened in the editor.
- Files: **Quick preview** (Space): a picture, the start of a text file, or the facts about anything else, in a small window that Space or Escape closes.
- Files: **Rename Many** (Shift+F2): a name pattern with the name, extension and a counter, find and replace, and case, with a live list of old and new names and what is wrong with each. Swaps and shifts of names are done through temporary names. The pattern and plan engine is tested, and a fuzz test carries random plans out on a model folder and checks nothing is lost or replaced.
- Files: **Checksums** in Properties of a file (MD5, SHA-1, SHA-256, SHA-512), worked out on a thread when you press Calculate, with a box to paste a published checksum and see whether it matches. Tested against the published vectors, and a fuzz test hashes random data whole and in pieces.
- Files: bookmarks can be **renamed, moved up and down** from the sidebar menu (names kept in `[bookmarks] labels`). Fixed: choosing an entry of that menu that rebuilt the sidebar (such as Remove from bookmarks) could freeze the window in a loop of "Tried to remove non-child" warnings.
- Files: **View > Sort by** entries (name, date, size, type) in the menu bar, ticked to match the view button and the column headers.
- Files: **Undo and Redo** (Ctrl+Z, Ctrl+Shift+Z, Edit menu) for rename, move, copy, move to Trash and new folder, file or link. Nothing is ever overwritten or deleted by an undo; a copy goes to the Trash. Tested with a journal fuzz test that renames, undoes and redoes at random and checks no file is lost.
- Files: **thumbnails** of pictures in the icon views. Ones already in `~/.cache/thumbnails` are used; missing ones are made on background threads (what is in view first), saved there in the freedesktop format, and made again when the picture changes. Only files on this computer, and only pictures under a size limit. Settings, Files has a switch and the size limit; `thumbnails` and `thumbnail-max-size` in `files.toml`. Not for PDFs or videos yet (their thumbnails are used when another program made them).
- `dkde-pointer` can press the keys **equal**, **minus**, **delete**, **backspace**, **home** and **end**.

## 0.3.9-rc26 (2026-12-22)

- Files: a folder can be **bookmarked from its right-click menu** ("Add to Bookmarks" on a single selected folder bookmarks that folder; on empty space it still bookmarks the open one) and **by dropping folders on the sidebar's free space or a heading**. Ctrl+D is unchanged. The default item menu in `data/files.toml` now lists `bookmark`; a menu list of your own in `files.toml` needs it added by hand.
- Files: a folder the system cannot watch (no inotify instance left for the user, or a server that cannot watch) is **listed again every 3 seconds** instead of freezing at its first listing, and a warning is logged. Unchanged rows stay as they are, so selection and scroll position are kept.
- Panel: choose which screen carries the taskbar (`screen` in `panel.toml`; Settings, Taskbar, "Show taskbar on").
- Checked again and still fixed: non-ASCII names in zip and 7z archives (extract, browse, compress) and the full program path for long paths in the Task Manager.
- Known and not fixed: Brave's hamburger-menu submenus drawing off the screen's right edge (not reproduced headless); the selection offset inside Claude Code. Dropping a folder on the sidebar to bookmark it was built and compiled but could not be tried in a running session, because the headless virtual pointer cannot start a real drag.

## 0.3.9-rc25 (2026-12-21)

- **The session D-Bus is now DKDE's standard for talking between running programs** (spec 12.5, DKDE-025). The panel answers its commands on `org.dkde.Panel` (method `Command`); `dkde-panel msg` and `dkde-reload panel` ask there first and use the old socket when there is no bus or no panel on it, so the Start-menu and volume keys still work without one. The compositor and window manager are still reloaded with SIGHUP (deferred, spec 18).
- **`dkde-reload styles`** makes every running program with a window read `~/.config/dkde/style.css` and the theme's stylesheet again, through the D-Bus signal `org.dkde.Reload.Styles` (nothing is watched or polled; a program of an older version ignores it). It is part of plain `dkde-reload`, `dkde-panel msg reload` also re-reads `style.css`, and `dkde-theme install` runs it, so a theme's stylesheet shows at once.
- Settings, Date & time: a **Clock font** setting (font and size, with a Theme font reset) for the taskbar clock, saved as `clock-font` in `panel.toml`.
- Terminal: at `info` level a click logs the cell it landed on and the text the terminal holds from there, and a finished selection logs what it copied, to find why a selection inside a full-screen program (Claude Code) starts several characters from the pointer. Known and not fixed: an emoji with a variation selector (such as the warning sign) takes one cell but is drawn two cells wide.

- Settings, Terminal: the built-in `dksh` profile is shown (and can be edited, for example to switch it to dkconsole mode) even when `term.toml` has no profile yet; the first change saves it. Adding a first extra profile keeps `dksh` beside it.
- Compositor: **Num Lock is on** when a keyboard is found (`numlock = false` under `[input]` in `compositor.toml` leaves it off). **Super+C** centres the focused window, to bring back one whose title bar is off screen (Alt+drag also moves any window).
- Terminal: the "Clipboard changed" notice shown when a program sets the clipboard (OSC 52) can be turned off: Settings, Terminal, "Tell me when they do", or `osc52-notice = false` in a profile.
- Known and not fixed: Brave's hamburger-menu submenus drawing off the screen's right edge (not reproduced headless); the selection offset inside Claude Code.

## 0.3.9-rc24 (2026-12-21)

- **Clipboard logging.** The terminal now logs, at `info` level, every change of the clipboard and of the primary selection (and whether this terminal or another program now holds it), every paste (which selection, how many bytes), and a paste that fails or finds no text (`warn`, it used to vanish silently). The compositor logs every request to own the clipboard or primary selection: which program had the focus, the first type offered, the serial, and whether it was taken or ignored because a newer owner held it. Read them in `~/.local/state/dkde/dkde-term.log` and `dkde-compositor.log` (the default level is `warn`: set `DKDE_LOG=info`, or the log level in Settings, Developer). This is to find out why a right-click Paste gave old text.

## 0.3.9-rc23 (2026-12-20)

- Terminal: with `DKDE_LOG=debug`, each paste logs whether it read the clipboard or the primary selection and how many bytes, to track down a right-click Paste that gave old highlighted text.

## 0.3.9-rc22 (2026-12-20)

- **"Show in folder" from browsers opens the default file manager.** `dkde-files --service` answers `org.freedesktop.FileManager1` (ShowFolders, ShowItems, ShowItemProperties) on the session bus; D-Bus starts it on demand (`dkde-files.FileManager1.service`). For an item the folder opens with the item chosen (`dkde-files FILE` does the same). If another file manager is the default, the service hands the folder to it. The panel and Settings, Default apps, keep `~/.local/share/dbus-1/services/org.freedesktop.FileManager1.service` in step with the default, so Files wins over another file manager's service file only while it is the default.
- Files, icon views: less empty space between icons, and long names wrap anywhere over up to three lines instead of staying on one.
- Files: Rename (F2 or the menu) edits the name in place, in the list or under the icon, instead of opening a window. Enter or a click elsewhere keeps it, Esc cancels.
- Settings, Default apps: two apps with the same name (two "Files") now show their desktop-file name too, so the right one can be chosen as the file manager.

## 0.3.9-rc21 (2026-12-20)

- **Screens are blanked by power mode, not by disabling them.** dkde-compositor serves `wlr-output-power-management` and dkde-idle uses it, so the outputs keep their mode and place while dark. Before, screen-off disabled every output, and on an AMD card the GPU could power down and fail to bring the display back. Without the protocol, dkde-idle falls back to disabling the outputs as before.
- **dkde-idle checks the screens came back.** About 1.5 seconds after waking it looks, and switches any screen still dark on again, up to three times. Each power change is in its log.
- **PDF viewer: the arrow, Page Up/Down, Home and End keys scroll** even when the page does not have the keyboard focus (a freshly opened document).
- **Taskbar: a pinned app no longer gets a second button** when two desktop entries share one window class (Brave has two).
- **Terminal: a colour scheme changed in Settings applies to open tabs,** not only new ones.
- **Terminal, linux scheme: bold text in the default colour is bright white,** as on the Linux console, and faint text is two thirds of its colour, as in xterm.
- **`dkde-theme pack` and `dkde-theme install`:** make a `.tar.gz` or `.zip` of a theme and install one for you (`~/.local/share/dkde/themes`) or for everyone (`--system`). Archives that climb out of their folder, hold links or are over 256 MB are refused.
- **Printers page redesigned.** One page: your printers, then those found on the network and USB, added with one click or by IP address. When none is found it says whether the computer sees a USB printer and what to check.
- **Software works with apt** (Debian, Ubuntu): browse, install, update and remove system packages. Remove lists every package that would go before asking.
- **Software has a Firmware page** (when `fwupdmgr` is installed): devices, available updates with their notes, and installing them after a warning.
- **Terminal: dragging works in programs that take over the mouse** (Claude Code, vim, tmux, htop). The held button was not reported, so a drag looked like a hover.
- **Terminal: fixed a freeze** (one core busy, window dead) after closing a tab or moving it to another window while other tabs stayed open.
- **Text editor: fixed a double release** of dates when listing recent files.
- **Image viewer: fixed a use of freed widgets** when closing a window with the gallery filled.
- **Taskbar: New window** is in an open app's right-click menu.
- **Taskbar: fixed a use-after-free** when buttons were removed or the bar was rebuilt.
- **Calendar, Character Map, Clock, Color, Help, Hex, Partitions, PDF and Software windows now match their launchers,** so pinning them no longer gives a second, generic button.
- **The `.deb` requires swaylock,** without which the screen cannot be locked on Wayland.

## 0.3.9-rc20 (2026-12-19)

- **Settings has a Files page:** hidden files, view, sort, sidebar folders, the right-click menu, your own menu commands, and the switch below. An open Files window follows the changes. The keyboard shortcuts are as before.
- **Files lists unmounted partitions of internal disks,** such as a Windows (NTFS) partition; a click mounts it. Before, only removable drives were listed. EFI and recovery partitions stay hidden unless you turn on **Settings, Files, Show EFI and recovery partitions**.

## 0.3.9-rc19 (2026-12-18)

- **Software has a new design.** A Home page (updates, featured apps, categories), a sidebar with icons and counts, app pages with a screenshot, developer, license and website, a System/Flathub switch, and **Open** and **Update** buttons. Search puts what you typed first and no longer rebuilds thousands of rows on each key. Installs without root can be cancelled.
- **Software: closing the window during an install no longer stops it.** The window hides, and you are told when it ends.
- **Software: Update all for system packages** refreshes the package index first; with an old index it did nothing.
- **Software now uses the desktop's stylesheet;** its window never had it.
- **Settings, Date & Time: a switch for network time.** It turns the time service (chronyd, or systemd's) on or off; with it off the computer runs from its hardware clock. Setting the date and time by hand switches it off, so it is not undone.
- **Software no longer crashes when Install is clicked** for a Flatpak app. It rebuilt the page under the button still being clicked.
- **Software stays on the app after installing or removing it,** and says how it ended. Before, it went back to Featured apps with no word. Its right-hand side now has a scroll bar that stays in view.
- **Compositor: closing windows no longer burn or shatter with Window animations off.**
- **Terminal: dkconsole mode uses dkconsole 0.7.0-rc11.** It draws the block, braille and prompt marks console fonts lack, names the running program on the status bar (`{title}`), and takes dkconsole's new default colours (`linux`; a `color-scheme` in dkconsole's settings keeps another).
- **An icon in place of the Start button** (`[panel] start-label = false`): the picture alone, sized to the bar, without the word or the coloured button. Settings, Taskbar now has this switch and a box for the picture (`start-icon`).
- **Login screen: rounded corners**, set by `[layout] corner-radius` in `greeter.toml` or in Settings, Login screen (0 is square).
- **Settings:** the section name above a page is a link back to its list; the Display page shows the screen picture with one screen too, in the theme's colours; Appearance and Taskbar have group headings.
- **Picking a calendar in Date & time now changes the taskbar date**: a Rosquin calendar gives the day's glyph with its date.

## 0.3.9-rc18 (2026-12-18)

A third audit: 146 findings, all fixed except two that are fixed in part (the last line). The commit log has each one by its `R3-` number.

- **Data loss:** non-ASCII file names survive extracting, browsing and compressing zip and 7z (some were left out or stored damaged). The hex editor asks before dropping unwritten edits of a disk or process, and "Discard" then "Cancel" no longer loses a tab's edits. The image viewer no longer deletes a neighbouring picture after the shown one is renamed or removed elsewhere. dkde-parted leaves an image that is attached to a loop device alone. Store: "Remove" removes the app the question named. The calculator keeps variables named `a` or `m` and reads a large saved state again.
- **Security:** the PDF helper's sandbox also refuses io_uring; a pipe in the greeter's session folder can no longer hang the login screen; a firewall rule with protocol "Either" keeps its port; Task Manager's "Allow" no longer widens a parent profile or replaces an earlier SELinux allow.
- **dkde-compositor:** fixes for crashes (removing a touch screen, ending a one-shot pointer lock, a huge window size), for a lock screen that could not be unlocked after a monitor was unplugged, for fullscreen, X11 menus, rotated screens and dragging.
- **X11:** a hot corner with `exec` no longer ends the session; tab groups and the taskbar behave; dkde-wm and dkde-xcomp keep the settings in use when the file is broken.
- **Panel, calendar, settings, tasks, terminal, viewers, calculator and scripts:** many smaller fixes; a huge `DURATION` in a calendar feed no longer aborts, and the calculator's "holds over a stretch" answers are right.
- **Images in a static musl build:** the decoder no longer crashes on good files.
- **Fix: `packaging/build.sh install` with a relative `DESTDIR`** installed the programs into `$PREFIX` itself. It is now taken as a folder under where the script was run from.
- **Fix: the standalone Windows calendar builds again** (broken since themes were added).
- Checks: `tests/all.sh` passes again. Tests in 12 files that were never run now are, and `start-icon` is listed in the shipped `panel.toml`.
- **Fixed in part:** the calculator's time limit does not cover printing a huge value such as `exp(2*10^6)`; `scripts/check-config-defaults.py` still pools key names by group across data files.

## 0.3.9-rc17 (2026-12-17)

- **Lock files are no longer beside the config files** (nor beside the calculator's and editor's saved state). They are in `$XDG_RUNTIME_DIR`, or in `/tmp/dkde-<uid>` when it is not set. The `*.toml.lock` files already in `~/.config/dkde` can be deleted once dkde has been restarted.
- **An online-calendar refresh no longer rewrites `calendar.toml`.** The time of the refresh is now kept in `~/.local/state/dkde/feeds-updated`; an old `feeds-updated` line in your file is ignored and can be removed. Unchanged window-state files are no longer rewritten either.
- **Apps no longer write window sizes to their configs.** The picture viewer, terminal, editor, Task Manager and hex editor keep the last size in `~/.local/state/dkde`. A `width`, `height` or `maximized` in your own config is now the size to start at and always wins. **If you want remembering back, delete those lines**: earlier versions (and `dkde-setup --write-config`) wrote them into your files, and they cannot be told from ones you typed.
- **Settings, Windows: "Remember window sizes"**, with a switch for each of those apps, and the compositor's "Remember each program's size and place". The main switch off also stops the compositor and dkde-wm remembering places.

## 0.3.9-rc16 (2026-12-17)

- **`dkde-theme palette [FILE]`** writes a colour worksheet (SVG, or PNG with ImageMagick) for working out a theme with an artist: every colour a theme can set, its normal value, a box to fill and a box for the hex value.
- **Fix: `packaging/build.sh` and `build.dksh` changed the permissions of everything under the install prefix** (`chmod -R` on `/usr`, not on the staged files; rc14 and rc15). Run as root, even with `DESTDIR` set, it made every file there readable by all and removed group and other write; run as an ordinary user, the build stopped with an error. Only the files dkde installs are changed now. If you ran either script as root from rc14 or rc15, restore the system's file modes (reinstall the packages, or your package manager's fix command).

## 0.3.9-rc15 (2026-12-16)

- **Touch screens work in dkde-compositor.** A touch focuses and raises the window it lands on and goes to that surface (up to ten fingers); before, touch devices were ignored.
- **Login screen:** the password field names the keyboard layout in use and follows a switch (Alt+Shift is added when there are several layouts and no `grp:` option); the answer to a prompt the sign-in system marks visible is shown as typed, not masked.
- **The padlock's password sits in a locked page of its own** (never swapped to disk, not in dumps) while Settings or Task Manager is unlocked.
- **Fewer freezes:** the wallpaper is decoded on a thread (dkde-panel); dkde-edit writes its recovery drafts on a thread; dkde-hex reads a file in the background; dkde-snip writes its PNG on a thread. A GIF or WebP is checked frame by frame against the memory limit, and the picture size limit follows the free memory (dkde-view).
- **dkde-panel:** the control socket reads at most 4096 bytes of a command and gives a client 5 seconds to send it.
- **dkde-snip:** a scrolling capture stops at 256 MiB. **dkde-parted:** a loop device attached for an image step is detached again when a later step fails. **dkde-store:** a large apk catalog is read in linear time, one byte that is not UTF-8 no longer loses a list, and package names are passed after `--`.

## 0.3.9-rc14 (2026-12-15)

- **New: effects for the compositor, all optional and off by default** (Settings > Effects, in five tabs; every key is in `compositor.toml`(5)). Window open and close styles (zoom, fade, slide, tv, genie, dream, spin, flip, fall, accordion, random; burn and shatter on close); weather (snow, rain, leaves, petals, fireflies, bubbles, matrix); window shadows, rounded corners and a focus glow; dimming of the window a dialog belongs to (`dim-parent`); night light (`night-light*`); desktop-switch styles (`workspace-switch` = cube, slide, zoom, cover, fade, flip); window roll-up (Super+Shift+R, `[windows] rollup-height`); hot corners (`[corners]`); zoom onto the focused window (Super+Shift+Z); Alt+Tab as a strip, a ring or a cover-flow; detail options (`wobble-stiffness`, `wobble-friction`, `motion-blur-amount`, `blur-strength`, `zoom-step`, `switch-speed`).
- **New: the effects on X11.** `dkde-xcomp` draws the open and close styles, shadows, rounded corners, the focus glow, dimming of a dialog's parent, the weather, night light, the flat desktop changes and zoom onto the active window; `dkde-wm` has roll-up and hot corners. Not on X11: the Alt+Tab previews, wobbly windows, the shelf, fire and paint (Settings hides the wobble rows there; the compatibility table in `compositor.toml`(5) lists each).
- **New: VPN on the Network page.** WireGuard and OpenVPN (NetworkManager plug-in) profiles: Connect, Disconnect, Forget, Import from file, Edit (automatic connection, addresses, DNS, send all traffic through the VPN, an OpenVPN user name). The Network, Bluetooth and Sound pages look again while they are on screen (a shared timer that runs only then), so a device or connection another program changes appears without a refresh.
- **New: a picture on the Start button** (`[panel] start-icon`: a file or a theme icon name).
- **Passwords never reach a screen or a log, even when a program crashes.** A command's output is scrubbed of the password it was given (stdin password, secret arguments, the sudo password) before it is shown or logged; a process that holds a typed password is made non-dumpable and writes no core file (sudo, new-account, Wi-Fi and login passwords). The two quick questions put to sudo ("does it need a password", "is this password right") are ended after 30 seconds.
- **Hardening: settings files over 1 MiB are not read** (compositor, window manager, compositing manager); a value of the wrong kind in `[input]` is reported and ignored; a dinit service edited in Task Manager is saved by writing a new file and moving it into place; two quick `dkde-term --dropdown` runs start one terminal, not two (a lock held for the life of the first); an idle inhibitor counts only while its window is mapped.
- **dkde-calc: `1_000` is 1000** (an underscore between digits groups them, as in Qalculate), and a conversion to a product of units keeps the product (`1 N to kg m/s^2` is 1 kg·m/s², not 1 N).
- **dkde-pointer: `hold KEYS` and `letgo`** keep modifiers down across commands (for testing Alt+Tab); the first key of a run is no longer lost (it waits for the virtual keyboard's keymap to reach the focused program).
- **Audits.** Many fixes from the full audit of 2026-12-14 (files, edit, term, panel, help, greeter, session scripts, wm, compositor, xcomp, parted, store, stream, calendar, hex, viewer); each is a line below or in the commit log.

- **Fix: dkde-xcomp could put the desktop window over the applications** (they vanished while the window manager still showed them). Its stacking list is now re-read from the X server whenever an event disagrees with it, instead of guessing from the sibling a ConfigureNotify names.
- **Fix: dkde-xcomp, started while windows were already open, left them blank.** Its request to repaint went to a window's children only; a window with no frame around it (the usual case under dkde-wm) now gets the request itself. `dkde-xcomp` writes the next finished frame to a PPM picture on SIGUSR1 (`DKDE_XCOMP_DUMP=path`), a test aid.
- **Settings > Display, shorter.** The picture of the screens is lower, its labels stay inside their boxes, and only one display's settings show at a time (choose it in the picture or in "Settings for"), instead of one card per screen in a long column.
- **Settings opens larger** (1120x800, never bigger than the first monitor), so the long pages fit without resizing the window.
- **Fix: dkde-notify reports delivery.** It waits (up to two seconds) for the notification daemon and exits 1, with the reason in the log, when there is no session bus or no daemon; it used to exit 0 either way.
- **Fix: dkde-hex accepts `--device=PATH` and says when `--device` has no device; `dkde-help -- NAME` opens the page NAME.**
- **Fix: dkde-calc knows the Qalculate names the Functions pane listed (average, variations, psi, productlog), and `eval --base`, `--bits` or `--decimals` without a valid number is a usage error instead of an expression.**
- **Fix: make-source-tarball fetches into a cache of its own,** since an old entry in the global Zig cache made it report hash mismatches.
- **Fix: dkde-pointer and dkde-stream crashed on musl when a log setting asked for glib debug output.** The log set-up called a weak glib symbol that is null in programs not linked to glib; it is looked up with `dlsym` now.
- **Fix: programs the compositor autostarts (polkit, pipewire) outlived the session.** `dkde-session` marks its environment (`DKDE_SESSION_MARK`) and ends every process that carries the mark when the session ends, since the detached ones are no longer in its session id. `DKDE_SEATS_DIR` lets the tests pretend there is no logind; the no-seat test now runs everywhere.
- **Session: no usable seat stops the session.** `dkde-session` now exits with status 1 and says why when a Wayland session has neither logind/elogind nor a usable seatd socket (before, it went on and the compositor failed with "no seat"). An X11 session started from a tty runs the same check first when the X server (XLibre, or an Xorg built with libseat) is linked with libseat. Where seatd is not installed at all, libseat's own backend is still allowed.
- **dksh versions of the developer and packaging scripts.** `packaging/build.dksh`, `scripts/dev-session.dksh` and `scripts/make-source-tarball.dksh` sit beside the sh ones, which stay for now; `tests/build-dksh.sh` checks that `build.dksh` stages exactly what `build.sh` does.
- **New: themes.** A theme is a folder (`share/dkde/themes/NAME/`, or `~/.local/share/dkde/themes/NAME/`) with a `theme.toml` and optionally a `style.css` and wallpapers. It sets the colours, fonts and icon theme of every program (`[appearance]`, and `[colors]`, `[colors-light]`, `[colors-dark]` for each `@dkde_*` variable), the wallpaper, the terminal colours and the login screen. It is chosen with `[appearance] theme` in `dkde.toml` or Settings > Appearance > Theme, and sits between the system defaults and the user's own files, so a person's own choice still wins (choosing a theme in Settings clears their values for what it sets). `dkde-theme new NAME [DIR]` makes an empty, commented theme folder with a Makefile and notes for icons and fonts; `dkde-theme check`, `list` and `try` (open a program with a theme chosen, nothing installed). New manual pages `dkde-theme(1)` and `theme.toml(5)`; `docs/theming.md` has the model. `Config.removeKey` now works in staged mode.
- **Fix: the login screen crashed when a second account was picked.** In the list style, choosing another account moved the sign-in box (password entry, button, message) between rows, and taking it out of a row freed it; the next use of the entry crashed the greeter (greetd then showed the screen again, with the other account never selectable). The box and the desktop-menu button are now kept alive while they move.
- **The installed scripts are dksh.** `dkde-session`, `dkde-run`, `dkde-reload`, `dkde-seatd`, `dkde-greeter-session` and `dkde-greeter-start` are now `#!/usr/bin/dksh` scripts (dksh 0.14.0 or newer becomes a run-time requirement; the sysvinit service scripts and the build and test scripts stay `sh`). Their help, options and exit statuses are unchanged. `dkde-session` reads the login environment from `/etc/dksh/profile.dksh` and `~/.config/dksh/profile.dksh`, and falls back to importing `/etc/profile` and `~/.profile` (run in a one-off `sh`) when neither loads. The text handed to `sh -c` (the compositor's `--app` line, the X11 session body) is still sh.
- **New: `dkde-reload`.** Asks the running panel (`dkde-panel msg reload`), compositor and X11 window manager (SIGHUP) to read their settings files again, for when a hand edit is not noticed (a linked dotfile, a network home). `--dry-run` shows what it would do; programs that cannot be asked are listed. `dkde-wm` now re-reads its settings on SIGHUP, as the compositor already did.
- **Snap layouts: choose which ones.** `[windows] snap-layout-choices` (Settings, Windows, "Layouts on the card") picks which of the eight layouts the card at the top of the screen and Super+Z offer. The default is four: two halves, four quarters, a half with two quarters, and two quarters with a half. The card shrinks to what is chosen; with none chosen it is not shown and the top edge maximizes. The existing switches (`edge-snap`, `snap-layouts`) still turn snapping or the card off.
- **Compositor: a window thrown at the top of the screen maximizes.** A title bar dragged to the top edge in one fast movement was dropped where it stood: the pointer had already left the window, so the program was told it left and never started the move. While a button is held the pointer now stays with the window it was pressed on (the implicit grab), and the top edge, a side or a corner is checked as soon as the drag starts.
- **Settings: fonts chosen in place.** The terminal profile font and the interface font are a searchable family list, a size box and a sample line in the settings row, with no separate font window (GTK's dialog jumped about while scrolling). New **Monospace font** (`[appearance] monospace-font`) sets fontconfig's "monospace" and the Qt fixed font, so the terminal, the editor and other programs follow it.
- **Login screen: the slideshow picture is shared too.** The panel copies the wallpaper it is showing (the slideshow's current picture, or the single image) for the greeter, again at each change, and logs a warning when `/var/cache/dkde-greeter/users` is missing or not writable.
- **Command-line checks.** `--opt=value` for an option that takes a value is now refused (`unknown option '--opt=value'`, status 2) instead of being accepted and ignored; give the value as the next argument. A bare negative number (`-3`, `-0.5`) is an operand, so `dkde-pointer scroll -3` scrolls up. `--` ends the options in dkde-edit, dkde-files, dkde-hex and dkde-view (`dkde-edit -- -notes.txt`) and is not opened as a file. `dkde-calc eval --help` (also `-h`, `--version`, `-V`) prints help or the version instead of evaluating. dkde-pdfcheck exits 2 for a bad command line and 1 when the `--report` file cannot be written. dkde-wm and dkde-xcomp accept `-V`. dkde-files and dkde-view exit 1 when the window cannot be created. The `dkde-panel msg` usage line lists every command.
- **dkde-calendar `--help` and `--version` write nothing.** The font copy `~/.cache/dkde/RosquinGlyphs.ttf` is written only when the window starts.
- **Disk Manager: New image no longer overwrites.** A path that already has content, a device or a symlink is refused (`PATH already exists: choose a name that is not in use`); an existing empty regular file is still filled.
- **Terminal: `restore-session` is now off by default.** Tabs and splits no longer come back at the next start unless `restore-session = true` is set in `[terminal]` (Settings > Terminal > Reopen last tabs). With it off the saved session file is written empty.
- **Terminal: dkterm 0.4.0.** The `linux` colour scheme now comes from termcore.

- **Documentation audit.** Every program's manual page was rewritten against its source (options, operands, environment, files, configuration keys with defaults, exit statuses, diagnostics, security, examples, diagrams). New pages: dkde-session(1), dkde-stream(1), rosquin-calendar(1), dkde-greeter-session(8), dkde-greeter-start(8), dkde-seatd(8), and the configuration references dkde.toml(5), panel.toml(5), term.toml(5), compositor.toml(5), greeter.toml(5), files.toml(5), edit.toml(5), hex.toml(5), view.toml(5), calc.toml(5) and calendar.toml(5). Corrections include: dkde-wm does frame windows; dkde-notify exits 0 without a session bus; the padlock is per program; there is no night-light control; dkde-store has a Flatpak provider; the undo list of dkde-pdf survives a save; flags once listed as dkde options (`--rcfile`, `--redo-ocr`, `--share-printers` and others) belong to the tools dkde runs. `--help` of every program lists its options, operands, environment, exit status, examples and the manual page; `--help` can now be up to 16 KiB (it was cut off silently at 2 KiB). `tests/doc-coverage.py` (in `tests/all.sh`) checks that every program has a page with the standard sections, that its `--help` options are in the page and that `--help` names the page.

- **Date & time: seconds.** Settings > Date & time > Set date and time takes `YYYY-MM-DD HH:MM:SS` as well as `YYYY-MM-DD HH:MM`. The clock formats list gained "12-hour with seconds" and "24-hour with seconds", and any custom format that prints seconds (`%S`, `%T`, `%s`, `%X`, `%r`, `%c`) makes the panel clock tick every second (a clock without seconds still wakes once a minute).

- **Terminal: Alt+letter reaches the program.** The terminal's menu titles (File, Edit, View, Panes, Tabs) had Alt mnemonics, so Alt+P opened the Panes menu instead of reaching vim (and Alt+F, Alt+E, Alt+V, Alt+T the same way); the menu then held the keyboard, so pasting failed too. The titles have no mnemonics now; Settings > Terminal > "Alt menu shortcuts" (`[terminal] menu-mnemonics`, off by default, read when a window opens) brings them back. Paste is Ctrl+Shift+V (Ctrl+Alt+V is not bound; `[shortcuts] paste` in term.toml moves it). Not changed: the embedded terminal panel in dkde-files and dkde-edit sits under menus that still have Alt mnemonics.

- **Terminal: the Linux console's own colours by default** (new scheme `linux`: black `000000`, red `AA0000`, grey-white `AAAAAA`, bright variants at `55` and `FF`; the old default, Campbell, gave a near-black `0C0C0C`, pinkish red `C50F1F` and cream-ish white). A profile that names `campbell` or another scheme keeps it. **Your own colours:** Settings > Terminal > a profile > Custom colours sets the background, text and each of the 16 ANSI colours over the chosen scheme (`color-background`, `color-foreground`, `color-0` to `color-15` in the profile, as `#rrggbb`); "Back to the scheme's colours" removes them.
- **Screenshot tool: the toolbar moves, and its button names stay on the screen.** Drag the grip at the toolbar's left edge; it stays where it is put (and on the screen) while the area changes. The names of the buttons are now drawn inside the editor, beside the bar, not in separate tooltip windows, which ended up off the screen when the bar sat at the bottom (Ctrl+A, the whole screen).
- **Settings > Date & time: the time zone shows the real one.** A system zone that the zone list leaves out (`Etc/UTC`, `Etc/GMT+5`, anything renamed) was not found, so the box showed its first entry as if it were set. The current zone is now added to the list and selected.

## 0.3.9-rc13 (2026-12-13)

- **Windows remember their size and place.** A floating window opens as big, and where, it was when its program last closed (dkde-wm; the Wayland compositor has the same code, not yet run on a real session). Settings > Windows has the switch (`[windows] remember-geometry`, on by default); a `[[rules]]` entry for the program wins; the places live in `~/.local/state/dkde/window-geometry`.
- **X11 flyouts** (calendar, quick settings, desktops) no longer have a black strip along their edge.
- **Login screen: a list of accounts.** Every account is a bubble in a column on the left; the chosen one opens for its password, with a round button on its right to pick the desktop when more than one is installed. Behind it is that account's own desktop background (the panel leaves a scaled copy, with the profile picture, in `/var/cache/dkde-greeter/users`; `[greeter] share-background` and `share-picture` in `dkde.toml` turn each off). `[layout] style = "card"` in `/etc/dkde/greeter.toml` brings back the old single box; `[theme] user-background = false` stops using the accounts' pictures. Packagers: that folder is mode 1777.
- **Settings: administrator-only controls stay grey until the padlock is unlocked** (accounts, login screen, time zone and clock, network address, lid and power button, software sources, printer changes); the add-user, password, full-name and groups forms open inside the page instead of in pop-up windows.
- **New accounts join the device groups** a person at the desk needs (video, render, audio, input, cdrom, plugdev, dialout, lp, lpadmin, kvm, network or netdev, bluetooth; those that exist), ticked by default in the add-user form; the administrator group is still added only for administrators.
- **Settings > Display: drag the screens into place and choose the main display.** A picture of the screens drawn to scale; drag one and it snaps against another (edges line up, never overlapping or floating free), click one and "Make this the main display" (the panel, start menu, power window and desktop icons follow it; on X11 it is also the RandR primary), and "Mirror all".
- **Task Manager: every column can be dragged to a width** (the stretching name and description columns blocked it; an empty column after the last one now takes the spare room). dinit's system services show their state and PID as soon as the padlock is unlocked, without a prompt; the "Show states" button stays grey until then.
- **Task Manager > Services: Start, Stop, Restart, Enable and Disable stay grey until the padlock is unlocked** (your own session's services excepted), and the list reads itself again when the padlock opens or closes.
- **Greeter remembers each account's last session** (a `<user>.session` file beside the picture copies; the account's own choice returns when it is picked, the last choice by anyone is the fallback).
- **X11: right-click menus no longer show a black box around them** (a popover's shadow margin is not transparent without a compositing manager; context menus drop the shadow on X11). Seen in the terminal's right-click menu.
- **X11 effects settings no longer stick:** removing compositor.toml (or moving it away) now takes effect at once in dkde-wm, dkde-xcomp and the compositor (only saving was watched), and dkde-wm clears the opacity it set on windows when inactive-opacity or trailfocus is turned off (windows stayed translucent).
- **Settings > Windows, Where each program opens:** give one program its own size, place (centre, edges, corners), desktop or maximized state; rules are added and removed on the page (they are the `[[rules]]` of compositor.toml). The settings manual page now covers the padlock, Display, Power and battery, Printers, Login screen, Windows rules and Software sources.
- **Task Manager under X11:** the right-click menu on a process row opened and closed at once (never appeared); it shows now. Dinit services of the shell-script kind no longer show `!/bin/sh` as their description.
- **Battery:** the bar's battery icon and percentage turn red at or below the warning level (Settings > Power, default 15%) while not charging. The critical-battery action now defaults to power off at 5% (both configurable in Settings > Power), so the laptop shuts down cleanly before the battery dies, and a second "plug in" reminder comes halfway between the warning and critical levels (10% by default); "Show battery percentage in the bar" was already in Settings > Panel. dkde-files shows modified times in local time, not UTC.
- **X11 session fixes:** the Ctrl+Alt+Delete power window covers the screen and centres its buttons (it sat clipped in a corner, behind the panel); the arrow beside Shut Down in the start menu opens its Sleep/Restart/Log Off menu instead of closing the whole start menu; popovers lose their black shadow, corners and arrow box where there is no compositing manager. dkde-session falls back to the plain GIO volume monitor (`GIO_USE_VFS=local`, `GIO_USE_VOLUME_MONITOR=unix`) when the session bus cannot start gvfs, so dkde-files no longer waits minutes for it.
- **Settings > Login screen** (under Accounts): style (list or one box), position, width, the account's own background, a fallback picture and logo, colours, the top bar, and each account's own choice to share its background and picture. "Apply" writes `/etc/dkde/greeter.toml` as the administrator; keys the page does not show and comments in the file stay. It says so when greetd runs a different login screen.
- **Settings > Printers rebuilt.** A card for each printer (name, status, location, default, jobs waiting, and what it reports in words: toner low, out of paper, jam), a window for each with its name and location, default, pause and resume, test page and removal, the account's print options (paper, two-sided, colour, resolution) and its queue with cancel; and an Add window that finds printers on the network (`ippfind`) and on USB and adds them driverless. Ink and toner levels show as coloured bars on each card and in the window (a USB printer is asked at its own address, which ipp-usb provides, since CUPS' queue does not pass them on), with a warning when one is low. "Change driver" (and "Driver" when adding) searches the drivers CUPS knows by make and model, so a printer that is not driverless can use HPLIP or another maker's driver. The window also shows the paper trays (how full each is, and what paper is loaded) and has a Maintenance tab: find the printer (it flashes or beeps), CUPS' clean and alignment-page commands when the driver has them, and HP's own cleaning, alignment and colour tools for an HP printer. Printers can be shared: one switch for the whole computer (`cupsctl --share-printers`) and one for each printer.
- **dkde-session says why an X11 start will fail** (no `xauth`, `/tmp/.X11-unix` not owned by root, a console the user cannot open) instead of leaving only the greeter back on screen.

## 0.3.9-rc12 (2026-12-12)

- **Icons: your icon theme wins.** The Microsoft Fluent UI place icons (folders, home, trash, drives) that dkde-ui carried now sit in a hidden `dkde-ui-places` theme behind the chosen icon theme, so the file manager sidebar follows your theme and the Microsoft ones only fill gaps.
- **dkde-color has an eye dropper.** "Pick from screen" freezes the screen, shows a magnifier at the pointer, and a click takes that colour (Esc cancels).
- **Terminal: the selected tab is readable** (light text on the dark tab whatever the theme gives buttons).
- **The default terminal profile is `dksh`** (was Default). A configuration that names Default keeps working.

## 0.3.9-rc11 (2026-12-12)

- **dkde-run --inline, found by testing on a real console.**
  - **Ctrl+Q leaves** (it was Ctrl+Alt+Q, which a console could mistake for a reboot request).
  - **No more repeating key.** Under `--inline` the compositor no longer runs a key repeat of its own (the terminal repeats), and `dkde-stream` releases a key the terminal never released (a terminal that drops the release of a digit left it down).
  - **Browsers keep their tab strip and address bar:** `--app` windows are maximized, not fullscreen (a program that asks for fullscreen, like a video, still gets it).
  - **Shift+F8 sound panel** drawn over the picture: volume, mute and default for outputs and inputs, a live level bar for an input (L, listens only while shown), the cameras, and a reminder of the keys.
  - **Your `[keys]` apply under `--app`** too, and the Settings page (Sound) opens as an ordinary window.
  - **`dkde-run` says which device a user cannot open** (webcam, sound, GPU) and which group fixes it; `docs/dkde-run-ubuntu.md` has the steps for Ubuntu. It starts no sound server when no sound card can be opened (WirePlumber would spin on them).
- **dkde-stream costs far less.** A still screen is no longer converted and sent 30 times a second (about 12 % of a core, now 1.5 %); a moving one takes half as long a frame. `docs/dkde-run-resources.md` has the numbers.
- **Fixed: dkde-stream filled /dev/shm** when the terminal did not free the pictures (every picture is 4 MB at 1360x742; thousands piled up). It keeps the last 8 and deletes the rest, and all at exit.
- **Fixed: a key held when the sound panel opened stayed down** in the program.
- **Fixed: the level meter's recorder kept the terminal and the compositor's socket open.**
- **PDF viewer opens comics and FictionBook files.** CBZ, CB7 and CBT comic archives (one picture per page, scaled to fill the window; the page box and the status line count pictures) and FB2 books (bare or zipped) open like EPUB and MOBI; they are also offered in "Open with". CBR (RAR) files are recognised but cannot be read: the reader for them is C code that parses untrusted files, and dkde builds ebook-zig without it.
- **Ebooks: ebook-zig 0.1.0-rc.9.** Fixes a model-made audit's findings: MOBI books with an unclosed `<head>` lost all their text, `white-space: pre-wrap` lost line breaks, and small damaged files could make the reader allocate gigabytes.
- **Panel: network notifications and a battery percentage.** A popup when the computer connects to a network or loses its connection (a disconnect is announced only if it lasts four seconds, so a Wi-Fi roam stays quiet), with a switch in Settings > Taskbar (`[panel] network-notifications`, on by default). A second switch (`[panel] battery-percent`, off by default) writes the charge beside the battery icon in the bar.
- **dkde-run: launch profiles, and a clear message when seatd is missing.** `dkde-run -p NAME [ARGS]` starts the program a `NAME.toml` describes (command, arguments, `[env]`, folder; looked for in `~/.config/dkde/run`, `/etc/dkde/run` and the data folders), and `dkde-run --list-profiles` lists them. On a console with no seat backend it now says to start and enable seatd instead of waiting for ever, and its private runtime folder is removed reliably.

## 0.3.9-rc10 (2026-12-11)

- **A new, consistent look.** One window template across the apps (title bar, menus, tabs, toolbar, content, status bar), flat controls with 4px corners, and a matching dark mode.
- **Login screen redesigned** after LightDM's Slick Greeter: a wallpaper, a bar along the top, a login box with arrows between accounts. Themeable with /etc/dkde/greeter.toml.
- **Terminal:** the menus are behind one button in the title bar.
- **PDF viewer:** the tabs sit above the toolbar, and the page on a dimmed backdrop.
- **Software:** featured apps, source badges, a page of facts for each app, and a strip that shows an install is running.
- **Image viewer:** a toolbar. **Power window** (Ctrl+Alt+Delete): five buttons with icons; Escape or a click outside closes it.
- **Super+E opens Files and Super+I opens Settings.** The Expo overview moves to Super+Shift+E.
- **Fixed: Qt programs drew some widgets black** with Kvantum installed.
- **Fixed: Qt programs had no window buttons.** The compositor did not answer a request about decorations made before a window's first picture.
- **Taskbar buttons can be dragged to another place.** The order of pinned apps is saved.
- **Software and Software sources showed debug messages as apps and remotes** when "Show GTK and GLib debug messages" was on. That setting now affects dkde's own programs only.
- **Terminal: dkconsole mode uses dkconsole 0.7.0-rc3.** Its `app` commands open the program as an ordinary window.
- **Text editor: Tools > Open Files in This Window.** With it on, files opened while the editor is running become tabs there instead of opening another window.
- **dkde's log files hold only dkde's messages.** Programs started from the panel, Files or a shortcut wrote into them, so a browser left the web addresses it visited in `dkde-panel.log`. Delete old logs in `~/.local/state/dkde` if that matters to you.
- **Fixed: a compositor crash when the seat is lost** (seen at shutdown).
- **Start menu search: a settings page says that it is one.** Searching "terminal" looked like it listed the Terminal twice.

## 0.3.9-rc9 (2026-12-11)

- **Fixed: the compositor crashed every time it exited** (at log off and shutdown) in 0.3.9-rc8.
- **Ctrl+Alt+Delete opens the power window:** Lock, Sleep, Log Off, Restart, Shut Down.
- **Terminal: closing a window with an idle shell no longer warns, whatever the shell** (it did with dksh).
- **`dkde-run PROGRAM`: one program full screen on a console, without a desktop.** Wayland and X11 programs; it returns the program's exit status when the program ends.
- **Desktop: right-click a picture and choose Set as Wallpaper.** Files and the image viewer already had it; the desktop's own icons did not.

## 0.3.9-rc8 (2026-12-10)

**Release candidate 8.** Indicators that follow events, input methods on demand, translation support, drawing tablets, right-to-left ebooks, newer screen capture and shortcut inhibit. Built and tested on FenrirOS with wlroots 0.20 in a headless session; not yet used on a real desktop, and no real tablet was available. Not included: colour management (our renderer cannot convert colours). No translations ship yet. No Windows programs are attached.

- **Compositor: drawing tablets work.** They did nothing before. A program that understands pens (`wp-tablet-v2`) gets pressure, tilt and the other readings; over anything else the pen acts as a mouse, its first barrel button as the right button. Not tried with a real tablet. Buttons and rings on the tablet itself are not passed on.
- **Ebooks in Hebrew, Arabic and other scripts that need shaping are readable.** Lines run right to left, and a font that has the letters is found and shaped with HarfBuzz (they showed as boxes). Selection and search follow. The PDF viewer now links HarfBuzz, which GTK already uses.
- **Compositor: newer screen capture, and shortcut keys for virtual machines.** Offers `ext-image-copy-capture` (whole screens), kept from sandboxed programs as the older capture is, and `keyboard-shortcuts-inhibit`, so a virtual machine or remote desktop can receive Super and the other shortcuts while it has the keyboard; Super+Escape takes them back.
- **Compositor: builds against wlroots 0.20 again.**
- **Translations are possible for much more of the desktop,** with plural forms. No languages ship yet.
- **Compositor: new windows open fully on the screen.** The cascade ignored the window's size, so a large one (Software, on a screen 768 pixels high) could start partly off the bottom or the side.
- **Input methods start when they are needed, and only then.** dkde starts fcitx5 or IBus if the system's language is Chinese, Japanese or Korean and one is installed, or if you choose one under Settings, Keyboard. Otherwise none runs: their own autostart entries are left alone.
- **Panel: the indicators follow changes at once, from events.** Volume, mute and the output in use (through `pactl subscribe`, or `pw-mon` without it); the charger and battery; radio switches and airplane keys; the clock after waking from sleep, being set, or a new time zone. The open quick settings pop-up redraws as answers arrive, so it no longer opens with old values. Before, these waited for the once-a-minute poll, which remains as a fallback.
- **PDF viewer: pdf-zig 0.13.0, pdfrender-zig 0.3.0-rc.6 and ebook-zig 0.1.0-rc.7.** Calibrated and ICC colours are converted as they say; layers follow the document's rules for on-screen viewing; books follow much more of their own styling (hidden page numbers and running headers are left out); soft hyphens no longer show. pdf-zig's release notes say it has not been reviewed for security. A reading place saved in a book by rc5 to rc7 may come back a little off.
- **Help viewer: dkman 0.7.4** (was 0.5.1), with md-zig 0.8.0, gtroff-zig 0.7.1 and regex-zig 0.8.0. No change in what it shows.

## 0.3.9-rc7 (2026-12-09)

**Release candidate 7.** The same as rc6 with dkconsole 0.7.0-rc2, the version that adds dual-monitor support to the console. The terminal's dkconsole mode does not use that feature (it is one window), so what it does is as in rc5. Tried on a headless screen only.

- **Terminal: dkconsole 0.7.0-rc2.** Its new "next screen" key is left to the console.

## 0.3.9-rc6 (2026-12-08)

**Release candidate 6.** Since rc5: PDF pages are drawn better. dkconsole mode is the same as in rc5. No Windows programs are attached to this one.

- **PDF viewer: "fi", "fl" and other joined letters are drawn.** They showed as a single "f" ("f les" for "files") in many documents.
- **PDF viewer: pdf-zig 0.12.0 and pdfrender-zig 0.3.0-rc.4.** Mesh shadings, transparency groups with soft masks, and clipping to text are now drawn.
- **A `NOTICE` file says which PDF libraries are used**, as their licence asks; it installs to `share/doc/dkde/`. Packagers should ship it.

## 0.3.9-rc5 (2026-12-08)

**Release candidate 5, for testing dkconsole mode in the terminal.** It is off unless a terminal profile chooses it. Also since rc4: ebooks in the PDF viewer, the page renderer as its own package, and fixes to the panel and PDF viewer. dkconsole mode was tried on a headless screen only, not on a real desktop. No Windows programs are attached to this one.

- **Terminal: an optional dkconsole mode, for testing.** Choose it per profile (Settings, Terminal, **Mode**; or `mode = "dkconsole"`). The pane looks and works like dkconsole, from dkconsole's own settings: its fonts and colours, status bar, clock, background picture, scroll bar, key help (Shift+F1), keyboard copy mode and custom key commands. Normal mode is unchanged and stays the default.
- **The PDF viewer reads ebooks (EPUB, MOBI, AZW3).** Contents sidebar, pages that fit the window, text size, links and pop-up footnotes, selection and copy, search, night mode, and each book opens where it was left. Pages are drawn in the same sandboxed helper as PDF pages. Not yet: right-to-left or fallback fonts (Hebrew shows as boxes), marking up, printing, DRM.
- **PDF viewer: closing a window with several tabs no longer touches widgets that are already gone.**
- **PDF viewer: double and triple click select the word and the line.** The selection was made and then wiped by the same click.
- **The PDF page renderer is now its own package, [pdfrender-zig](https://github.com/BearzRobotics/pdfrender-zig)**, so other programs can use it. The viewer draws as before; its sandboxed page helper moved to `src/pdf/isolate.zig`.
- **Panel: a bigger Rosquin glyph in the clock.** With `@g` at the start or end of the clock format, the glyph stands beside both lines, nearly as tall as the bar. In the middle of other text it stays small and now sits level with it.
- **Panel: Wi-Fi really comes back after being turned on again.** rc4's reconnect tried once, 2 seconds after the radio returned, which is before a scan has found the network (6 to 7 seconds on the laptop hardware tried): it failed. It now tries for up to half a minute.
- **PDF viewer: the thinnest lines are drawn.** A line a PDF asks for with width 0 (common in drawings and tables) was not drawn at all; it is now one pixel wide.
- **Windows PDF viewer, first version (`zig build winpdf`, `dkde-pdf.exe`).** Open a file (dialog, command line or drop), scroll, zoom, fit width or page, go between pages; select and copy text, find, highlight, underline and strike out, undo and save; password-protected files; a sidebar with the outline and page thumbnails; links. JPEG 2000 images (the whole page in many scanned books) are decoded by OpenJPEG, built in; JBIG2 by pdf-zig, and the few it cannot read are pale boxes. Tried under Wine only, not on Windows. Pages are drawn without cairo (pdfrender-zig's canvas, over z2d).

## 0.3.9-rc4 (2026-12-06)

**Release candidate 4.** Since rc3: the Rosquin calendar follows the author's rules (no day 0, no Year 0) and was checked against his lunar table, translations, input methods for Chinese, Japanese and Korean, many more Wayland protocols in the compositor, and PDF highlighting in the toolbar. Not run on a real machine: the Wi-Fi reconnect, a composed CJK character, the new Wayland protocols with real clients.

- **Windows calendar (`rosquin-calendar.exe`, attached to the release).** Built from the same rules as dkde-calendar, so it has the no day 0 / no Year 0 numbering below. It was built and its tests pass, but it has not been run on a Windows machine from here.
- **Rosquin calendar checked against the author's lunar table** (`docs/reference/recal/`): all moon-phase dates on the pages sampled (1975 to 2073, about 290 of them) agree with the table. The table's own day-code column is one lower for phases before local noon (a rounding in the spreadsheet); the calendar's codes follow the dates.

- **Calendar: no day 0 and no Year 0.** The Rosquin day code skips 0 (the day before day 1, 1976-09-21, is day −1) and so does the year: 1976-09-21 starts Year 1 and the year before it is Year −1, matching the lunar table. Today, 2026-11-06, is in Year 51 (was 50). Go to a date takes negative codes and years and refuses 0. The moon-phase glyph is unchanged for the same dates.
- **Translations.** Text now follows the language chosen in Settings, Language & region (`LANG`, `LANGUAGE`): programs read standard GNU `.mo` catalogs from `locale/<lang>/LC_MESSAGES/dkde.mo` in their data folder (their own reader, because musl has no gettext), and show English where a string has no translation. `po/dkde.pot` is the template (1182 strings); `tools/i18n.py` extracts it, merges updates and compiles `po/<lang>.po`; `po/README.md` explains how to add a language. No language is shipped yet. Plural forms are not supported yet.
- **Compositor: more Wayland protocols.** Clipboard managers (data control, wlr and ext), night-light tools (gamma control), video players and presentations that keep the screen awake (idle inhibit), touchpad gestures (pointer gestures: swipe, pinch, hold), and the small ones browsers and games ask for (single-pixel buffer, alpha modifier, content type, tearing control, xdg dialog, system bell, toplevel icon). Clipboard managers and gamma control are blocked for sandboxed programs.
- **Compositor: input methods.** dkde-compositor relays zwp_text_input_v3 and zwp_input_method_v2, so an input method (fcitx5, ibus) can be used: a text field is told when its window has the keyboard, the input method is told what the field holds, what it composes goes to the field, the input method gets the keys while it holds the keyboard, and its candidate window opens next to the cursor. The input-method protocol is blocked for sandboxed programs.
- **PDF viewer: highlighting where you need it, and sharper pages.** Highlight, Underline and Strike out are buttons in the toolbar, and a right click on a word with nothing selected selects it first, so the right-click menu always offers them. Pages are drawn at the screen's scale (2x, 3x), so text is no longer a soft picture stretched up on a scaled screen.
- **Terminal: input methods.** dkde-term now talks to the input method (ibus, fcitx5 or GTK's own compose keys), so Chinese, Japanese and Korean can be typed: the text being composed shows underlined at the cursor and the candidate window opens next to it. Compose and dead keys work too. Needs an input method running (and, under dkde-compositor, the text-input protocol that is the next compositor step).
- **Panel clock: the day's Rosquin glyph.** A new clock code `@g` draws the day's Rosquin glyph in the Rosquin Glyphs font (built into the panel), for example `clock-format = "@g %-I:%M %p\n@N @d"`. It works in any clock calendar.
- **Panel: Wi-Fi comes back by itself, and the network icon follows at once.** Turning Wi-Fi (or airplane mode) back on asks NetworkManager to join a saved network, which it no longer did after a manual disconnect. The network icon is updated the moment a link or address changes (`ip monitor`) instead of at the next once-a-minute check; the slow check stays as a fallback.

- **Terminal: sixel and iTerm2 pictures.** dkde-term now shows sixel graphics (`img2sixel`, `chafa -f sixels`, `lsix`, mpv's sixel output) and iTerm2 inline images (`imgcat`, OSC 1337 `File=`; PNG, JPEG, GIF and anything else GDK reads; `width`/`height` in cells, `px`, `%` or `auto`, `preserveAspectRatio`; `inline=0` downloads are ignored, never written). libghostty-vt only knows the Kitty protocol, so `src/term/imgproto.zig` decodes them in front of the parser and hands it a Kitty picture: placement, scrolling and deletion are the Kitty code's. Primary device attributes now report sixel. Pictures are bounded (10000 px a side, 16 million pixels, 32 MB of sixel data). **Fixed with it:** a picture a program printed before the window's first resize was sized for a terminal of unknown cell size, so the cursor moved too few rows and later text was drawn over it (Kitty pictures too).

- **Terminal: more of libghostty-vt's protocols.** Progress (OSC 9;4) and program status reports (OSC 7501: working, blocked, done, error) show as a mark at the front of the tab's label (`45%`, ⚙, ❓/🔒/🔑 for a blocked program, ✖, ✔; "done" clears when you look at the tab; a reset clears all). The colour-scheme query (CSI ? 996 n) is answered from the scheme's background, so neovim and helix pick light or dark. Kitty drag and drop (OSC 72): a program that registered for drops is told about the drag and gets the dropped files (as `text/uri-list`) or text instead of a paste; copy only. Kitty pictures shown by Unicode placeholders (yazi and image.nvim in tmux) draw, and animated Kitty pictures play. iTerm2 multipart pictures (`MultipartFile`, `FilePart`, `FileEnd`) work. **Crash fixed:** painting a 4-byte character followed by a combining mark or variation selector (many emoji) overflowed an integer in debug and safe builds. **Command-finished notices:** a shell that marks commands with OSC 133 (fish, nushell, any zsh setup, not only our scripts) now gets a desktop notice when a command that ran `notify-after` seconds (profile setting, default 10, 0 is off) ends while the pane is not being looked at; our bash and zsh scripts already sent their own (with the command's name), and the terminal gives way to theirs, so there is never a double notice. **Clipboard reads and window resize requests, both off by default:** `osc52-read = true` lets a program read the clipboard (OSC 52 `?`, Kitty OSC 5522), only while its pane is in view, answered from a kept copy of the text (up to 512 KB) because the library needs an immediate answer; each read raises a notice, and a refused read says how to enable it. `allow-resize-requests = true` lets CSI 8 ; rows ; columns t resize the window (20 to 400 columns, 5 to 200 rows). Checked headless (the clipboard round trip, the refusal, the resize). There is no "ask me" prompt: the library wants the answer at once, and a prompt would have to freeze the terminal.
- **pdf-zig 0.11.0** (was 0.9.0): long-term signatures (PAdES B-LT and B-LTA validation data and document time stamps), document information, page labels and attachments, Symbol/ZapfDingbats/MacExpert fonts. dkde builds and its tests pass with it; dkde itself does not use the new signature calls yet.

## 0.3.9-rc3 (2026-12-05)

**Release candidate 3.** Since rc2: the second audit round (110 findings fixed), Software with Flatpak and apk, and the screenshot fixes below. Needs real-hardware testing like rc2.

**Round 2 of the bug hunt (2026-12-05): 110 findings, all handled.** Nine auditors re-read the tree assuming it was still wrong (none Critical, 5 High, 39 Medium, 66 Low); each fix has its own commit (`R2-<AREA>-NNN`) and a test. Highlights:
- **Crash fixed:** Task Manager's processor-affinity OK read freed memory (a crash in release builds). Image decoding (zigimg panics on some JPEG/PNG/PNM files) now runs in a child process, so a bad file makes the viewer fall back instead of exiting. The PDF page helper's sandbox now refuses every socket call (it still allowed UDP and unix sockets), and its self-test checks that.
- **Calculator follows Qalculate** (the standard; only the decimals setting may differ): comparisons use full precision (`pi*1e13 < pi*1e13+1` is true, `exp(1000) > 1` is true), degree mode applies to the complex fallback (`asin(2)`, `tan(90)`), `sin`/`cos`/`tan` of huge arguments are right or an error, `isprime` works above 2^63, `normdistinv` keeps its digits in the tail, `rpm`, `frac` of negatives, `factor(360)`, `diff(f, x, n)` takes `n` as the order, `eval` knows `ans`. `and`, `or`, `not`, `!`, `&&`, `||` are logical outside programmer mode (`not 5` is 0; bits use `~`, `&`, `|`), and a bracket after `/` binds like a number (`6/2(3)` is 1, as in Qalculate; the guide's `6 ÷ 2(1 + 2)` example now says 1 and why). The solver names stretches and excluded points.
- **Software:** a long name or summary no longer hides a row or opens the wrong app; the status text, the search words and a change made during a read are kept safely; one catalog per repository; Software sources never overwrites a repository list it could not read, builds each edit from the file as it is now, and refuses remote names that look like options; sizes are read in the C locale.
- **Files:** Compress skips sockets, fifos and unreadable files and says which; a move out of a read-only folder no longer reports success; the Trash view's shortcuts agree with its menu; "Keep Both" keeps `.tar.gz` whole. Editor drafts are created private. Calendar: `DURATION`, UTC `UNTIL`, reminders relative to the end; sync leaves no readable private copies; a state file that cannot be parsed is not overwritten.
- **Task Manager:** root actions work on a process whose name has a newline; ending init, the session root or Task Manager's own tree asks first; an app started from another app gets its own row; GPU use, user sorting, the affinity boxes and efficiency mode fixed.
- **Compositor, terminal, X11:** popups (tooltips) are kept on the screen when a program asks to place them again; pointer constraints hold only for the focused window; a huge virtual-keyboard key code cannot overflow; terminal wheel, selection, paste, notification and title fixes (a terminal notice now names its pane and is rate limited); a dock's strut reserves the right monitor, window titles are valid UTF-8; dkde-xcomp fixes (wallpaper pixmap, selection takeover, EGL clean-up).
- **Screenshot:** the toolbar is placed again when the window changes size and stays beside the selection (below, above, or as a compact block to the side, as Flameshot does); the hint now also explains scrolling capture; a scrolling capture that stitched nothing no longer saves an empty picture.
- **Install and tests:** `INIT=systemd packaging/build.sh install` keeps the distribution's `greetd.service`; tests that never ran (two Settings tests), tests that checked an empty string, and a sandbox self-test that could not fail were fixed; `tests/all.sh` runs wincal and lists what it skips.
- **Decisions to know:** `diff(f, x, n)` now means order `n`; `1/2(3)` and `not 5` follow Qalculate; R2-CORE-004 (a cross-program lock for the calendar state file) is left as a design question.

- **Software: Flatpak, Update all and icons.** Flathub apps appear beside apk ones (the Flatpak source is used only if `flatpak` is installed; remote in `[flatpak] repositories`), installs and removals of Flatpaks need no sudo (flatpak asks polkit). The Updates view has "Update all", which runs each source's update in turn and stops at a failure. Rows and the detail page show the app's icon. Checked with fake `apk` and `flatpak` in a headless session; no real install yet.
- **Software: more complete.** Output button (what each command printed), icons from other installed themes and from Flathub's appstream data (fetched once, with descriptions), "Also available from" now matches differing spellings and has a "Show in…" button, Flatpak changes no longer pass `--noninteractive` (it made flatpak refuse instead of asking polkit), catalog is `catalog.json`, and Software is pinned in the Start menu by default. Settings > Apps > **Software sources** edits the apk repositories and the system Flatpak remotes behind the administrator padlock. Test hooks: `DKDE_STORE_SEARCH`, `DKDE_STORE_SELECT`/`DKDE_STORE_ACTION`, `DKDE_STORE_OUTPUT`. **A crash when installing a Flatpak on a real session was reported and not reproduced**; builds for testing keep their symbols.
- **Software reads and changes apk packages.** `dkde-store` lists what the repositories offer (one `apk query` call, 0.2 s for 3,260 packages), marks what is installed and what can be upgraded, and installs or removes through the administrator password dialog, showing why a command failed. Sources are providers: one whose tool is missing is skipped, and another system (apt, pacman) adds a file instead of changing the window. Repositories can be set in `~/.config/dkde/store.toml` (`[apk] repositories = [...]`); nothing is built in. The repository can publish `dkde-catalog.json` beside `Packages.adb` to say which packages are apps (see docs/appstore.md); without it the list is a guess and noisy. Checked with a fake `apk` replaying the real index and in a headless session; **no real install or removal yet, no Flatpak yet.**
- **Icons-only taskbar, as on Cinnamon.** (Replaces the "icons-only by default" line of rc2's list: the default had not really changed, `data/panel.toml` still said `show-labels = true`; it is now `false`.) A button stays icon-sized when its app is open. An open app has an accent-blue bar underneath (a pinned app that is not running has none), longer for the active window; several windows of one app show their number as a badge on the icon instead of a pill beside it; resting the pointer on such a button shows the list of its windows to pick from (it stays while the pointer is on the button or the list). With titles on, nothing changes except that the bar is blue. Checked in a headless session; not on a real screen.
- **Sound starts by itself.** The default session autostart (dkde-compositor's built-in one, `dkde-session --x11`, and the example `data/labwc/autostart`) now starts PipeWire, then WirePlumber and pipewire-pulse once PipeWire's socket is up, when they are installed. Nothing is started when the socket is already there (something else, such as systemd user units or a dinit user service, runs the audio stack). Before, they were installed and nothing started them, so no sound played; the dkbuild recipe carried a patch for this, which can be dropped from the first release that has this. A user's own `~/.config/dkde/autostart` still replaces the default, so it needs the same lines.

## 0.3.9-rc2 (2026-12-02)

**Release candidate 2, for testing on real hardware.** Since rc1: the fixes found on the first real test machine (Wi-Fi, polkit prompts, Services on dinit, errors that say why, games, an unplug crash), a smaller snap overlay with an off switch, an icons-only taskbar by default, and a first version of the Software app. The 12 findings that wait for the new pdf-zig are still open.

**Worth trying**
- Settings > Network: join a Wi-Fi network (with and without a password); a failure now says why.
- Task Manager > Services on FenrirOS; any action that needs a password (a polkit dialog should appear).
- Drag a window to the top of the screen: the layout card is smaller; Settings > Windows turns it off.
- A game that grabs the mouse (Proton/SDL), and unplugging a screen with windows open: the compositor must stay up.
- Software (Start menu): shows a sample list only; Install and Remove do nothing yet.

**Found on the real test machine (2026-12-02), for the first full release**
- **Settings could not join a Wi-Fi network, and said nothing.** Two causes. (1) NetworkManager answered "Insufficient privileges" because the polkit rule it shipped trusts only a `network` group that does not exist; the dkbuild package (networkmanager r8) now also trusts an administrator (`wheel`) in an active local session. (2) The Network page wrote every message into the label the device list rewrites on each refresh, and the command's error output was thrown away. There is now a separate message line under the device list that shows what `nmcli` said, and the password form is not offered when the failure was a permission or a network that is gone. The password is sent with its newline, which `nmcli --ask` needs.
- **Why a command failed is now kept.** `common.proc` reads every command's standard error: the last line goes into the warning in the program's log (`failed (4): nmcli ...: Not authorized...`; before, only the exit code, and the reason only at debug level), and `proc.lastError()`, `lastErrorDetail()` and `explain()` give it to the callback, which shows it. Used by the Network and Bluetooth pages, the airplane toggle, the firewall and SELinux pages, Files (mounting a drive, opening an archive) and the hex editor (download, disassembly). The firewall page no longer says "firewalld is not running" when the tool said something else.
- **Task Manager > Services showed nothing** on FenrirOS: dinit started as `/sbin/init` calls itself `init`, which was read as "not a service manager this page knows". A plain `init` is now told by what the manager leaves behind (`/run/dinitctl`, `/etc/dinit.d`).
- **No password dialog ever appeared** for polkit prompts: `dkde-polkit-ui` rejected the `--uid` option dkde-polkit passes it ("unknown option '--uid'"); the shared command-line parser did not list it.
- **Games can grab the mouse; a crash when a screen is unplugged.** From the test machine (Fable under Proton: the mouse did nothing, Alt+Tab did nothing). dkde-compositor now offers pointer constraints and relative pointer (locked or confined pointer with relative motion, as mouse-look needs; the cursor hint is honoured when a lock ends) and xdg-activation (a program is raised only with a token that came from input). All three are allowed in sandboxes (Flatpak/Steam). The compositor aborted when the TV's HDMI output dropped (`Assertion failed: wl_list_empty(&output->events.bind.listener_list)`): while an output went away, the layout change moved windows against its still-existing scene output, which sent a window "enter" for it after its destroy signal and left a listener behind; the scene output is now destroyed first. Not yet offered: keyboard-shortcut inhibit (left out on purpose: it would make Alt+Tab out of a game harder), output power management, pointer gestures. Not tested with a real game or a real unplug; the protocol test passes.
- **New: dkde-store, "Software" in the menu (skeleton).** Categories, Installed and Updates views, search, and an app page, over a sample list; Install and Remove do nothing yet. The apk (default) and Flatpak backends, the polkit helper and the repository catalog follow (docs/appstore.md).
- **The window close button no longer turns red on hover** (it uses the same grey highlight as minimize and maximize), and **the taskbar is icons-only by default** (`[panel] show-labels = false`; Settings > Taskbar "Show window titles" turns titles on). Existing configs that set the key keep their choice.
- **Errors shown for the sudo paths too.** `common.proc.explainWith` and `reasonDetail` give the last line an elevated command said (the `message` of an `elevate` callback, or the `out` of a failed `runCapture`). Now shown: signing a user out (Task Manager > Users), reading a service's override or definition file, a service change in Startup apps, and the firewall (ufw, nft) and AppArmor/SELinux reads, which used to say only "Could not read…".
- **The snap overlays are smaller, and the layout card can be switched off.** The card shown at the top of the screen while dragging a window is 424x144 px (was 534x186); the Super+Z picker is about 500 px wide (was 750) with a light dim (16%, was 38%); the snap-assist cards after a drop are at most 320x240 in the middle of their zone, not the whole zone. New setting Settings > Windows > "Show snap layouts when dragging to the top" (`[windows] snap-layouts` in compositor.toml, default on, dkde-compositor and dkde-wm): off, dragging to an edge or corner still snaps and the top edge maximizes, but no card and no assist.
- Checked in a nested X11 session (Xephyr inside the Wayland session, own D-Bus): dkde-wm, dkde-xcomp and the panel start; Start menu, Settings and Task Manager open with window titles, taskbar entries, focus and Maximize/Restore working. Not checked: a real X server on a VT, the greeter's X11 path, the Super key, snapping, Alt+Tab, effects.

**PDF viewer moves to pdf-zig 0.9.0, built with its optional OpenSSL backend** (OpenSSL 3.5 or later is now needed to build and run dkde-pdf; the program is then GPL together with OpenSSL, which the pdf-zig notes say is to be distributed under LGPL 3 or later: your call, not checked by me).
- **File > Signatures…** lists each signature, what it claims about itself, what part of the file it covers, whether the signed bytes are unaltered, and whether the file changed after signing. It never says who signed (dkde trusts no certificate) or that anything is "valid", and it says the checking is unreviewed. It runs away from the window.
- A signed or certified file asks before the first change (what is added goes after the signature).
- Bookmarks on pages with `/UserUnit`; scans with JBIG2 pictures now draw through pdf-zig's own decoder (jbig2dec still takes what that one hands on).
- Fixed from the audit: PARSE-026 (a zero or non-finite matrix no longer blanks the rest of the page), PARSE-033 (saving follows links, keeps owner and links, refuses if the file changed on disk), PARSE-036 (OCR copy removed at quit), PARSE-037 (pdfcheck skips linked folders, unique image names), PARSE-040 (saving over a file open in another tab), PARSE-041 and PARSE-039 (Organise Pages warns about signatures and pieces), PARSE-042 (a failed Split removes the parts it made), PARSE-044 (only regular files, at most 1 GiB, are read).
- Also fixed: PARSE-025 (a glyph may run only so many operators and visit so many pieces, and a page only so many pattern cells), and Flatten Form now draws read-only fields with non-Western-European text with an embedded font instead of refusing (it still refuses when no installed font has the characters).
- **Pages are drawn in a helper process (PARSE-034).** dkde-pdf starts itself as `dkde-pdf --render-helper`, hands it the file's bytes and gets pixels back, so the parsers and C decoders (stb, OpenJPEG, jbig2dec) no longer run in the window's process. The helper has no file access beyond the font folders and system libraries (Landlock), no network on kernel 6.7 or later, and limits on memory, time and processes; a page that takes over 30 s gets it killed, and a helper that dies is replaced. Where the kernel has no Landlock it still runs apart, and says so in the log. Printing draws a raster of the page. `dkde-pdf --check-sandbox` tests the shutting-in; it is in tests/all.sh.
- **Who signed:** certificates (DER or PEM) in `~/.local/share/dkde/pdf-trust/` are trusted for signers, and in its `time-stamps` folder for time stamps. Only those; never one a file carries. The Signatures window then says whether the signer's certificate leads to one of them. Revocation stays "not checked": nothing is fetched.
- **Files:** right-click a picture, Set as Wallpaper (it also turns off the slideshow folder, as the viewer's entry does). Names in your own `[context-menu] item` list need `wallpaper` added to show it.

## 0.3.9-rc1 (2026-11-30)

**Release candidate, for testing on real hardware.** Since 0.3.8: every remaining finding of the audit is fixed except 12 in the PDF reader and its renderer, which wait for the new pdf-zig. A few are fixed only in part; see the end of this entry.

**Worth trying on the test machine**
- Sign in from the login screen. After any crash or freeze, sign in again and save the report (Settings > For developers): the previous session's log is in it.
- On a spare USB stick (**formatting erases it**): format it as ext4 with "Take ownership" ticked and add a file. Then format it unticked, open it in Files and use Take Ownership….
- The things listed under "Not yet tried" below.

**Not yet tried on a real boot or real hardware:** the login screen with a real greetd (it passes against a stand-in), real `sudo`, firewalls, AppArmor and SELinux, sleep and the screen lock, switching consoles, plugging and unplugging monitors, several real screens, partitions on real disks, Wi-Fi against a real access point, taking ownership with a real drive, udisks and password prompt, and the mount-and-change-owner step for btrfs, xfs and the other filesystems that are not ext. The Windows calendar is built but not run.

**Crashes fixed that 0.3.8 still has:** Ctrl+T and Ctrl+W ended the Help viewer; right-clicking a day ended the calendar.

**Behaviour changes worth knowing**
- Calendar: repeat rules such as "the second Tuesday" are worked out, events are read in their own time zone, and a rule that cannot be worked out shows its first day only. Reminders for subscribed meetings sent in UTC now use local time.
- Calculator: converting to something that is no unit is an error instead of the entry written back; products of letters print with a dot ("2x·y"), so they read back the same; a system of curved equations gives each solution found; long sums stop after a few seconds.
- The login screen no longer lists X11 sessions that expect it to start the X server.
- Disabled autostart entries and AppImages removed from the menu stay that way.

**Windows that keep answering**
- Calculator: Enter works the entry out away from the window. One that takes a while shows "Working…" with Cancel (or Esc); before, the window froze, for 14 seconds and more with some equations. Show Work is written only for answers that come quickly. Reverse-notation keys, still worked out in the window, now stop after 1 second.
- Hex editor: patterns, including the ones tried to recognise a file, run away from the window on a copy of the bytes, with Cancel. Editing goes on meanwhile.
- Calendar: imports and syncs run away from the window, which shows that it is working and waits to be edited. Closing it lets the write finish.
- Help: the list of manual pages and each page are read away from the window.

**Image viewer**
- A picture saved under another name no longer shows, or saves, its edits under the old name; after Discard the picture is read afresh with the turn its file says.
- Saving keeps the colour profile, XMP and captions between PNGs and between JPEGs, and asks before writing over an original that would lose something (16-bit colour, information the new format cannot hold).
- A small file that claims an enormous picture is refused from its header, before memory is taken for it.

**Calculator temperatures now follow qalc**
- On one scale the numbers are worked as they stand, as before: `10 °C + 5 °C` is 15 °C.
- Mixing units, each is the temperature it names, in kelvin: `100 °C + 10 K` is 383.15 K (it gave -163.15 °C).
- Multiplied or divided by another temperature unit, a temperature is taken in kelvin: `8.314 J/(mol*K) * 25 °C` is 2478.8 J/mol. A bracket is worked out in kelvin first, so a difference stays one: `5 W/(m*K) * (30 °C - 20 °C)` is 50 W/m.
- `100 °C / 50 °C` is 2, not 2 °C/°C.
- One difference from qalc is kept: in `5 J/°C * 20 K` a "per °C" is a degree of difference, so the answer is 100 J.

**New**
- Formatting a drive that stores file owners (ext2/3/4, btrfs, xfs and some others) can make the new top folder yours, so you can write to it. On by default for removable and USB drives.
- Files offers **Take Ownership…** in the top folder of a drive under `/media`, `/run/media` or `/mnt` that you cannot write to. It uses udisks, which asks for an administrator password, and changes only the top folder.
- The session's and the login screen's previous logs are kept (`session.previous.log`, `dkde-greeter-<uid>.previous.log`), so signing in again after a crash does not wipe the evidence. The saved report includes them. The login screen's are in `/tmp`, which many systems empty at boot.
- Tests: the whole login screen against a stand-in greetd (`tests/greeter.py`), and a check that every compositor protocol has been allowed to or blocked from sandboxed programs (`tests/protocols.py`).
- `docs/rules.md` gathers the rules that are easy to break.
- For testing only: a compositor built with `-Dtest-ipc` has a read-only socket that tests can ask about windows and screens and wait on. Releases do not have it.

**Fixed**
- Admin rights and setup: passwords are wiped so the compiler cannot skip it; each setup question reads a whole line; the seatd service follows the install prefix; SECURITY.md is corrected.
- Settings and Task Manager: one password for the firewall and AppArmor pages; an editor saves to the item it read; config files that cannot be read are never overwritten; the dhcpcd.conf rewrite keeps the rest of the file; AppArmor profile files are found by what they declare; a hung sound or network service no longer hangs Settings.
- Files, editor and Help: shell keys reach the editor's terminal; Save As saves the tab that asked; the Find box is wide enough to read; large deletions no longer freeze search results; Help shows files that are not UTF-8.
- Calendar: downloads time out; calendars too large are reported instead of cut short; editing keeps reminder times the list does not offer; the editor shows whole dates.
- Calculator: unit names, exact symbolic output, eigenvalues, Cholesky, factoring, small p-values, two-equation steps, hangs when drawing far from zero, and two calculators overwriting each other's saved state.
- Settings storage: saving one list keeps the others; writes go through symlinked config files; calendar notes are not written or lost by looking at a day.
- Hex editor: pattern files cannot overflow the stack or fill memory; a failed reload cannot be saved over the file; saving keeps symlinks.
- Tests: `tests/all.sh` runs every check; several tests that could not fail now can.

**Fixed only in part**
- Imported calendar series do not follow another zone's daylight saving time, and some rarer repeat rules are not shifted between zones.
- A JPEG with camera data but no orientation tag is still recompressed when only turned.
- "km2", "sq m" and "L/100km" work in the calculator's Unit pane but not in an entry.
- The partition self-test's new checks have not been run (they need root).

## 0.3.8 (2026-11-29)

**Pre-release, for testing on real hardware.** Every audit finding for the compositor, dkde-wm and dkde-xcomp, the terminal, and the panel and desktop services is now fixed, along with many elsewhere: 225 of the audit's 328 findings, counting 0.3.7's 49.

**The main one to try:** in 0.3.7 and earlier the compositor and the panel could talk to each other without end, more so with the Start menu open. It is a likely cause of a desktop that froze when the Start menu was opened, but no full freeze was reproduced, so only real hardware can confirm it.

Checked by tests and, for much of the window work, in a headless compositor (once with GPU rendering). **Not yet tried on a real boot or real hardware:** the login screen with a real greetd, real `sudo`, firewalls, AppArmor and SELinux, sleep and the screen lock, switching consoles, plugging and unplugging monitors, several real screens, partitions on real disks, and Wi-Fi against a real access point.

**If something freezes or fails:** Settings > For developers can save a report with the logs.

**Behaviour changes worth knowing:** sandboxed programs can no longer capture the screen or send input; while the screen is locked only real keyboards and pointers work (no on-screen keyboard); Task Manager asks before actions that can lock you out; pasting a line that ends in a line break asks first; links in the terminal that are not plain web or mail addresses are shown before they open.


**Panel**
- **Fixed**: the snap menu could press the wrong keys after you rebound them, or none on DKDE's own window managers.
- **Fixed**: the screenshot editor could open on the wrong screen, stretched.
- **Fixed**: a second panel took over the first one's command socket; right-clicking a desktop icon also opened the wallpaper menu; the password prompt for "Run as administrator" now shows the command; dialogs showed as untitled taskbar buttons.
- **Fixed**: odd X11 window titles, old screen-capture protocols and unplugged screens.
- **Fixed**: bad tray registrations left stuck icons, and animated icons reloaded everything many times a second.
- **Fixed**: calendar reminders could be missed after a restart or sent twice after the clock went back; long titles were replaced by "Calendar event".
- **Fixed**: a second screenshot in the same second replaced the first, bad scroll regions could crash, and pixelated text is now harder to read back (bigger blocks).
- **Fixed**: a menu or calendar left open while the panel rebuilt could be used after it was gone.
- **Fixed**: notifications lost text after a "<", showed numbered characters raw, and urgent ones from other programs vanished after a few seconds.
- **Fixed**: very large numbers in panel.toml or from the backlight crashed the panel or the idle program.
- **Fixed**: after a charger or settings change, blanked screens could stay off and a dimmed screen stay dim; waking turned on screens you had switched off.
- **Fixed**: auto-lock could stop without notice: the idle program is now restarted if it ends, and a mistake in panel.toml no longer turns locking off.
- **Fixed**: a failed shutdown on critical battery was silent; you are now told, and the computer is put to sleep.
- **Fixed**: after another program changed the volume, a volume key could jump it back up to the old level.
- **Fixed**: in the Clock app, alarms and timers ran late after sleep or a clock change.
- **Fixed**: with the auto-hide bar, a monitor change could crash the panel; debug messages filled the session log as the mouse moved.
- **Fixed**: startup apps could be skipped at a later login.
- **Fixed**: every change of a window's title made the panel read its settings and search all installed programs several times, so busy windows made it lag.
- **Fixed**: a very long notification stalled the panel and could cover the screen or not appear. Titles and text are now cut to size.
- **Fixed**: notification icons given as file addresses were often not found.

**Terminal**
- **Fixed**: bash read the system-wide bashrc twice; programs run in the terminal inherited files it had open; a terminal-only install left out the shell integration.
- **Fixed**: pasting one line ending in a line break now asks first, the question shows the text, and a second paste cannot replace it.
- **Fixed**: `dkde-term -e` with a missing program stayed running unseen; closed panes left zombie processes; a folder name could add tabs to the saved session.
- **Fixed** (X11, dkde-wm): several smaller crashes and glitches, including keyboard layouts with brackets such as `us(intl)`.
- **Fixed**: in zsh, going into a folder with a crafted name could change the clipboard or send other commands to the terminal, and folders with "#" or "?" in their names broke New Tab.
- **Fixed**: in zsh, your own settings were not loaded if your .zshenv moved them (ZDOTDIR).
- **Fixed**: in bash, the "command finished" notification never appeared.
- **Fixed**: typing from an on-screen keyboard or a typing tool arrived garbled, and keys remapped in the keyboard layout (Caps Lock as Escape, for one) were ignored.
- **Fixed**: any program's output could replace the clipboard unnoticed. Only the terminal in view may now, up to 100 kB, with a notice.
- **Fixed**: Ctrl+click opened whatever a link really pointed to. Links that are not plain web or mail addresses, or whose text differs, are shown first, and hovering shows the target.
- **Fixed**: a tiny picture claiming a huge size could freeze or kill the terminal.
- **Fixed**: after SSH, New Tab and Split could silently do nothing.
- **Fixed**: dragging a selection while output poured in could read freed memory.
- **Fixed**: programs in the drop-down terminal inherited the library it preloads for itself.

**Window manager (dkde-compositor)**
- **Fixed**: the compositor and the panel could talk to each other without end (hundreds of messages a second, more with the Start menu open), because every redraw of a panel window made the compositor re-configure all of them. This could slow the desktop to a standstill.
- **Fixed**: lowering the number of desktops left windows on the removed ones unreachable.
- **Fixed**: X11 programs could not be moved or resized by title bars they draw themselves, or bring their own windows forward.
- **Fixed**: with several screens, every panel and wallpaper was laid out on one of them, and maximize, fullscreen and edge snapping ignored which screen the window was on.
- **Fixed**: after switching consoles or unplugging a monitor, a screen you had switched off could come back over another, or every screen stay dark. Settings now stay with the monitor, not the socket.
- **Fixed**: after a resolution change the lock screen kept its old size, and the password box could be off screen.
- **Fixed**: programs with virtual keyboards could switch to another console, also while locked.
- **Fixed** (X11, dkde-wm): programs that resize themselves left their frame the old size.
- **Fixed** (X11, dkde-xcomp): it follows resolution and monitor changes, no longer leaks server resources, and skips absurdly large windows instead of stalling.
- **Fixed**: menus could open off screen; a shortcut's key release reached the program; asking for maximize or fullscreen before showing a window misplaced it, and the screen asked for was ignored.
- **Fixed**: closing or minimizing the only window you could see could leave typing going to a hidden or minimized window, or one on another desktop.
- **Fixed**: a window that appeared or was clicked took the keyboard from a launcher or prompt that had asked to have it.
- **Fixed**: while locked, gestures and the shelf still worked, a taskbar could switch desktops (leaving the lock screen unable to take typing), a closing window's picture was drawn over the lock cover, and an overview left open took the clicks.
- **Fixed**: after a typing tool exited, the next change of focus might not reach the program.
- **Fixed**: the minimize button of programs that draw their own title bar did nothing.
- **Changed**: sandboxed programs (Flatpak and others that use the security-context protocol) can no longer record the screen, type or click for you, manage windows or outputs, draw panels or lock the screen. Other programs are as before.
- **Changed**: while the screen is locked, input from programs (wtype, virtual keyboards and pointers, on-screen keyboards) is ignored; only real devices reach the lock screen.

**Task Manager**
- **Fixed**: on dinit, Show definition and Edit only looked in `/etc/dinit.d`, so packaged services could not be seen or edited. An edit of a packaged service is saved as a copy in `/etc/dinit.d` (or your own folder).
- **Fixed**: with iptables, the Firewall page showed no IPv6 rules or policy, so "Policy: drop" left all IPv6 traffic allowed while looking locked down. Both are listed, and each is changed with its own program.
- **Fixed**: the firewalld view did not show sources, forwarded ports, masquerading or that a zone accepts everything else; removing a source port could remove the rule for the same destination port instead; and every change reloaded the firewall, dropping rules that were not saved. Changes now go to the running firewall and the saved settings.
- **Fixed**: with the padlock open, switching the security or firewall tool (or Settings > Revert) while an administrator command ran could crash when it finished.
- Task Manager now asks before turning the firewall off (or ufw on), changing what happens to traffic no rule covers, making SELinux or a domain permissive, disabling or weakening an AppArmor profile, removing or disabling a policy module or port label, and relabelling. It warns when dropping by default could cut open connections.
- **Fixed**: the ufw status line said "denyed".
- **Fixed**: "Run new task" as administrator left Task Manager stuck behind its dialog until the program was closed, and a talkative program could hang.
- **Fixed**: a new nftables or iptables rule was added after a rule that already took all traffic, so it did nothing. It now goes just before it.
- **Fixed**: Security > Allow… never worked. It now does, and an AppArmor rule that the profile will not load with is taken out again (it could have left the program unconfined).
- **Fixed**: the firewall page could crash after rules failed to load, which large rule sets did because output was cut at 1 MB.
- **Fixed**: priority, disk priority, efficiency mode and processor choice changed only a program's first thread.
- **Fixed**: showing a large service log read all of it (which could freeze the window or run out of memory); a log that is a pipe or a device never finished.

**Settings**
- **Fixed**: saving a network connection could delete extra addresses, turn a hotspot into an ordinary connection or change DNS behaviour. Only what you change is saved, all addresses are shown, and other methods can be kept as they are.
- **Fixed**: without NetworkManager, networks whose names have accents, quotes or backslashes were shown garbled and could not be joined.
- **Fixed**: without NetworkManager, other users could read the Wi-Fi password from the process list while connecting.
- **Fixed**: changing one regional format could delete your language setting (`C.UTF-8` or an unlisted spelling) or a `LANGUAGE` list set by hand. Only the setting you change is written now.
- **Fixed**: when Apply could not write a settings file, the changes were thrown away although the message said they were still pending.
- **Fixed**: Revert listed every pinned Start menu app twice.
- **Fixed**: connecting to Wi-Fi without NetworkManager turned off every other saved network, even when the password was wrong.
- **Fixed**: applying a second display change while the first awaited confirmation made Revert keep the unconfirmed mode.

**Files and editor**
- **Fixed**: files trashed on other drives disappeared from the file manager and kept using space. Each drive's Trash that holds something is now in the sidebar; Restore and Empty Trash cover them.
- **Fixed**: delete, Move to Trash, restore and Empty Trash froze the window while they ran, as did copying small files on network and FUSE drives. They run in the background (without a progress bar or Cancel).
- **Fixed**: a long drive name made the file manager's sidebar scroll sideways.
- **Fixed**: errors while deleting were ignored, and Empty Trash dropped the records of items it could not delete (they could no longer be restored). Failures are now reported; trashing a selection carries on past one that fails. The editor refuses pipes and devices, which could freeze it.
- **Fixed**: saving in the editor broke hard links, could change a shared file's owner or group, and dropped access lists and other attributes. A settings file that is a link (as dotfile tools make) was replaced by an ordinary file.
- **Fixed**: in the editor, Ctrl+X, Ctrl+V, Ctrl+A, Ctrl+Z and other editing keys typed in the Find, Replace or Go to Line box acted on the document (Ctrl+A then Ctrl+X in Find emptied it).
- **Fixed**: a draft restored after a crash could be saved over a file that had changed since, without a warning. The editor now says the file changed and asks before saving.
- **Fixed**: files that failed or were skipped were counted as copied, and every failure opened its own dialog. The summary now says how many failed or were skipped, with one report at the end.
- **Fixed**: copying or moving a folder onto a link of the same name wrote into the link's target.
- **Fixed**: Restore from Trash worked anywhere and could move an unrelated file of the same name; it now only restores what is in the Trash.
- **Fixed**: Properties > OK renamed files whose names are not valid UTF-8, even when only changing permissions.
- **Fixed**: selecting a folder together with items found inside it (search results) moved the items out on their own, or stopped partway through trashing.
- **Fixed**: a file with one stray CR could be saved with every line end turned into CR.
- **Fixed**: Replace All stopped at 100000 matches without saying so.
- **Fixed**: a Find in Files result with a long path made later rows open the wrong file.
- **Fixed**: adding an AppImage could miss its name and settings (a memory error).

**Packaging**
- **Fixed**: `packaging/build.sh install` overwrote existing system files under `/etc` (greetd, its PAM file, dinit services) with no copy kept. Yours now stay and the new version goes beside as `.dkde-new`. `PAM_FORM` is chosen from what the system has, so a Debian-style system no longer gets a login setup that cannot sign anyone in.

**Partition editor**
- **Fixed**: on an image file, queued operations could run out of order (a format could land on a partition created later in the queue). They now run in the order shown. You are told when reading the disks again drops the queue.

**Administrator actions**
- **Fixed**: a command that failed with a message about authentication was taken for a wrong password, and run again after it had already run as administrator.

**Calculator**
- **Fixed**: in degree or gradian mode, `integral`, `taylor`, `laplace` and `ilaplace` worked in radians without saying so; results involving angles now say it, and Show Work for a derivative follows your angle unit like the answer does.
- **Fixed**: `dsolve` ignored conditions it could not use, or moved them to another point; they are now refused.
- **Fixed**: cumulative Poisson, gamma, chi-square and beta values were badly wrong for large arguments.
- **Fixed**: definite integrals gave numbers for integrals that diverge, 0 for a narrow peak or a very wide range, and refused some that come to 0. Only the digits the error estimate supports are shown.
- **Fixed**: limits gave confident wrong values (`limit(sin(x), x, inf)`, `floor(x)` at 1, `(1-cos(x^4))/x^8` as 0). A limit is now given only when the values settle, from both sides; one that grows without bound says so.
- **Fixed**: a negative high-precision number to a whole power fell back to ordinary precision.
- **Fixed**: tidying changed values: `(-x)^0.5` became `−√x`, `(x^2)^0.5` became `x`, and derivatives, integrals and Show Work printed through it could be wrong. A power is now only shared out over a product when that is always true.
- **Fixed**: the equation solver listed false solutions where a function is too small to tell from zero (`exp(x) = 0` gave 20), and left real ones out (`sin(x) = 0` showed no positive ones, `sqrt(x) = x/50` missed 2500). It now keeps the solutions nearest 0 and says when there are more.
- **Fixed**: every use of π or ln 2 kept 4 KB of memory for good; long searches could take gigabytes.
- **Fixed**: Open Session with a wrong or empty file erased your history, variables, functions and My Formulas. Other files are now refused, what you had is backed up first, and My Formulas are kept (a session adds its own to them).
- **Fixed**: many typed entries closed the calculator (huge numbers or unit powers, far-off dates, a list where one number belongs), some while still being typed; Show Work did the same on ordinary entries such as `1/2 + sin(1)`.
- **Fixed**: `1/2 pi` and `1/2 m` were read as 1/(2π) and 0.5 per metre; a space after the divisor now ends it, so `1/2 ft + 1 in` works. `1/2π` still means 1/(2π).
- **Fixed**: `floor(ln(e^3))` gave 2 (and `ceil`, `int` and `mod` could be off in the same way).
- **Fixed**: the derivative of your own function mixed up its arguments (`diff(f(y, x), x)` gave 0).
- **Fixed**: `quadreg` gave wrong coefficients for x values such as years.
- **Fixed**: `ipmt` and `ppmt` were wrong for payments at the start of the period.

**dkde-edit**
- **Fixed**: with several editors running, one could show, overwrite or delete another's unsaved text, and after a crash only one editor's text came back. Each now has its own session; a new one takes over only those of editors that have ended.

**Locking and sleep**
- **Fixed**: the computer could sleep without the screen being locked: nothing checked whether the lock command worked, sleep did not wait for it, and only the idle timer locked at all (not Start > Sleep, `dkde-panel msg sleep`, a low battery, the lid or the power key).
- **Changed**: with Lock before sleeping on, dkde does not put the computer to sleep when the screen cannot be locked (no locker installed, or the command fails), and says so. A critically low battery still sleeps. With logind or elogind, a lid or power-key suspend waits for the lock; that suspend cannot be stopped if locking fails.

**dkde-panel**
- **Fixed**: matching other toolkits to dkde’s look replaced your GTK and Qt settings files, without a copy. Only dkde’s own settings are changed now, gtk.css just imports dkde.css, your file is first copied to `<file>.dkde-orig`, and links are left alone. Files replaced by earlier versions cannot be brought back by this.
- **Fixed**: Log Off did nothing in the dkde sessions (it ran `labwc --exit`), and Shut Down and Restart did not go through logind: the shipped settings overrode what dkde would have chosen. They are now empty, which means "what fits"; the old values left in a settings file are treated the same.
- **Fixed**: in the X11 session the panel and the programs started from it did not know they ran under dkde-wm, so Settings wrote labwc's files and Log Off aimed at labwc.
- **Fixed**: any program on the session bus could crash the panel with unexpected tray icon or menu data, and right-clicking a tray application that updated its icon could crash it too.
- **Changed**: a `.desktop` file on the Desktop is a launcher only when it is executable or is (a link to) a file owned by root, as installed applications are. Others show their file name, and opening one asks before running it (it could pose as a document and run any command).
- **Fixed**: each time the desktop was rebuilt (a screen added or removed, the taskbar moved, screens switched off), the old desktop icons stayed behind, still reacting to every change in the Desktop folder.
- **Fixed**: Log Off, Shut Down, Restart and pinning or unpinning from the Start menu could crash the panel (Log Off did in the 0.3.7 build). Without logind the password window went with it, so shutting down could not be completed.

**dkde-snip**
- **Fixed**: saving a screenshot (Ctrl+S) could crash the tool, losing the copy on the clipboard (it did in the 0.3.7 build).

**X11 displays**
- **Fixed**: with two or more screens, applying a change to one in Settings crashed Settings. A change the X server refuses part way now puts the screens back instead of leaving them off.

**dkde-tasks**
- **Fixed**: Save for restart could leave the boot firewall file holding nothing but `flush ruleset`, and overwrote hand edits and (with iptables) kept no copy at all, while saying it had. It now asks first, keeps a dated copy in `/var/lib/dkde/backups/firewall`, and replaces a file only with a complete listing that loads.
- **Fixed**: firewall rules could be described as the opposite of what they do, or as covering all traffic when conditions were not understood. Such rules are shown as written (iptables) or say there is more (nftables).
- **Fixed**: saving an AppArmor profile left a copy of the old one in `/etc/apparmor.d`, which AppArmor loads too, so a change could be undone at the next start. Copies now go to `/var/lib/dkde/backups`; ones left behind are moved there at the next save of that profile (until then, remove `/etc/apparmor.d/*.dkde-backup` by hand). A profile that fails to load is put back.
- **Fixed**: a service file, override or profile that was not UTF-8 (or too large) opened as an empty or partial editor, and Save then emptied or deleted it. Such files are no longer offered for editing.
- **Fixed**: ending, pausing or reprioritising a process could hit a different one that had taken its number while a question or the password window was open. A process is now matched by its number and start time, also in the command run as root. End process tree reads the processes afresh.
- **Fixed**: removing a firewall rule used its position in the list as it was last read, so another rule could be removed (even the one letting SSH in) once anything had changed the rules, a second click included. iptables rules are removed by their full text; ufw only while the number still holds the same rule. Remove asks first, showing the rule.
- **Fixed**: adding an nftables or iptables rule with a From address passed the command whatever was left in memory instead of the address.
- **Fixed**: in the Services, Startup, Users and firewall lists, a search or refresh could crash the Task Manager, or move the selection to a different row just before Stop or Remove. The selected row is followed, and nothing is selected once it is gone.

**dkde-settings**
- **Fixed**: three crashes: ticking a second calendar while one was updating; reopening the Bluetooth page while it was still reading; and leaving the Display page (or a screen changing) during the Keep changes countdown, which also lost the Keep button.

**dkde-pdf**
- **Fixed**: Flatten Form could write `?` over characters beyond Western European (Greek, Cyrillic, Chinese and so on) and remove the real values. Such fields are drawn with an embedded font first; a read-only one stops the flatten instead.
- **Fixed**: damaged or hostile fonts and absurd page sizes in a PDF could crash the viewer and lose unsaved work in every tab.
- **Fixed**: deleting a note could fail or crash.
- **Fixed**: after Undo past the last save and a new edit, the file could be shown as saved and closed without asking, losing the edit.
- **Fixed**: Reload (F5) discarded unsaved annotations, form entries and recognised text without asking.

**dkde-hex**
- **Fixed**: some structure patterns, or ordinary ones on unusual data (a 128-bit GUID), crashed the editor, every time the file was opened since patterns run by themselves.
- **Fixed**: a Strings, entropy or Bookmarks window left open after its tab was closed could crash the editor when used. Such windows now close with the tab.
- **Fixed**: typing a hex digit after the last byte (also after Undo or Select All), or jumping to a bookmark past the end, could crash the editor.
- **Fixed**: turning disk writing on or off during a clone or imaging filled the rest of the target with zeros.
- **Fixed**: one bad sector lost up to 4 MiB of good data around it in a clone or image (and 8 MiB from a search). Only the bad sectors are lost now, a copy stops if the source fails in any other way, and a search says what it could not read.
- **Fixed**: Save As with a disk open made the saved file what the tab edited; Revert then Write changes could put the file's contents on the disk. Save As now saves a copy and leaves the disk's edits unwritten, and opening a file closes the disk.

**dkde-view**
- **Fixed**: cropping or resizing a photo kept the old picture in its camera data (the thumbnail and the maker's previews), from which what was cut off could be had back. They are removed.
- **Fixed**: saving an animated PNG or a multi-page TIFF replaced it with the one picture shown. It is saved under another name.
- **Fixed**: a damaged TIFF, TGA or PCX file could crash the viewer, and the PDF viewer when a PDF carried one. TIFF and TGA are read by the system's image library, PCX by a new reader of dkde's own.
- **Fixed**: while the next picture was loading, Delete, Rename, editing and saving acted on a picture not yet shown, or saved the old one over it. They now wait for it.
- **Fixed**: Delete permanently and Rename act on the file their question named, even if the folder changed meanwhile, and the slideshow waits while they are open.

**Calendar and notifications**
- **Fixed** (Windows calendar): long titles, places and notes, as imports bring, could write past the program’s buffers, and long notes were cut and saved shortened. It is now also built with safety checks.
- **Fixed**: once calendar.toml grew past 1 MiB it was saved but could not be read: every event disappeared and later saves were refused. It may now be 64 MiB, and nothing is saved that could not be read back. A calendar already in that state reads again.
- **Fixed**: a small calendar feed full of daily repeats could use gigabytes of memory. A calendar now shows at most 50,000 events.
- **Fixed**: a calendar feed or drive label that was not UTF-8 could crash the panel when it showed a notification, and some calendar data crashed dkde-calendar or Settings.
- **Fixed**: editing an event with notes of 1024 bytes or more emptied them on Save, and long titles and places were cut.
- **Fixed**: the files holding secret calendar addresses and your appointments could be read by other users of the computer. They are now private, also ones written before.

**dkde-compositor**
- **Fixed**: any program could crash the compositor, ending the session, through the workspace protocol; tiling with a wide gap or very many windows aborted it; and clicking an overlay (the panel’s menus and notifications use one), or an X11 window changing its kind while open, could corrupt its memory.

**Window manager and terminal**
- **Fixed**: dkde-term could crash, ending every shell, when a pane or tab closed while a paste, a question, the rename box or the Save Output window was waiting on it.
- **Fixed**: Ctrl+C and Ctrl+\ did nothing in programs started by a desktop shortcut or the autostart (a terminal opened with Ctrl+Alt+T among them).
- **Fixed**: dkde-wm crashed on unusual window sizes, panel reservations or move requests from programs.
- **Fixed**: with two terminal windows, closing one could later crash dkde-term and every shell in it, when its settings changed.

**Login screen**
- **Fixed**: every question from the sign-in system was answered with your password, and its messages were never shown. An expired password or a one-time code can now be dealt with: later questions are shown for you to answer, messages such as a locked account appear, and the screen stays responsive while it waits (choosing another user cancels).
- **Fixed**: with labwc as the login screen's compositor (the backup), anyone could open a terminal before signing in (Super+Return, or the menu on the desktop). It now starts with a configuration of dkde's that offers nothing.
- **Fixed**: without logind, the session and the login screen used a folder in `/tmp` that another user could have made first, putting their sockets (and the password typed at the login screen) within that user's reach.
- **Fixed**: signing in through the login screen came straight back to it, with the dkde sessions (every release since 0.3.3). greetd joins the session command into a shell line, so `env ... dkde-session` ran only `env`; the X11 entry lost `--x11`. To get in with an older version, set `Exec=dkde-session` in `/usr/share/wayland-sessions/dkde.desktop`.
- **Fixed**: `~/.local/state/dkde/session.log` and `/tmp/dkde-greeter-<uid>.log` were never written under greetd, which connects its sessions to a terminal. For greetd's `initial_session`, use `env DKDE_SESSION_LOG=1 dkde-session`.

## 0.3.7 (2026-11-28)

**Pre-release**, for the same reason as 0.3.6: dkde-compositor as the default session and login screen has still not been tried on a real boot. This release is made early to get fixes out, above all the one below. It fixes the first 49 problems of a code audit (all those rated critical among them); work on the rest continues.

**If you use 0.1.0 to 0.3.6, do not shrink ext2, ext3 or ext4 partitions with dkde-parted.** When the filesystem check ended with anything but success, which includes a successful repair of a small error, the filesystem was not made smaller but the partition was still cut, **destroying data**. Growing could silently leave the filesystem at its old size. If you have shrunk one, check it without changing it: `e2fsck -f -n /dev/...` on the unmounted partition.

Checked by tests and, for much of the window work, in a headless compositor. **Not yet tried with a real `sudo`, on real disks or on real drives**: administrator commands, partition changes, and mounting and unmounting. Closing Files during a copy, the editor's two reload fixes and the folder listing error were checked by building and reading the code only.

**Dependencies**
- **Optional**: `udisks2` (named `udisks` on some distributions). Files uses it to mount removable drives; without it, mounting asks for the administrator password. Drives are listed without it.
- **Removed**: util-unix and util-core, for now. dkde reads `/etc/passwd` and `/etc/group` with its own small parser. Using a library for account changes is a proposal to discuss later (`docs/roadmap/account-management.md`).

**dkde-files**
- **Added**: the search box takes wildcards: `*.pdf`, `photo?.jpg`.
- **Added**: the Subfolders button (Ctrl+Shift+F) searches the folders below too, showing where each match is, with Stop and Show in Its Folder.
- **Fixed**: the file manager could crash while closing (a debug build did every time it was closed straight after opening).
- **Fixed**: files appearing in a background tab were filtered by the search text of the tab being looked at.
- **Fixed**: searching ignored case only for unaccented English letters.
- **Fixed**: permanently deleting or emptying the Trash followed links to folders and deleted what they pointed to. Moving a file onto itself by another path, with Replace, deleted it.
- **Fixed**: extracting or compressing could delete or overwrite existing files named `*.part`, and a selected item named like the new archive was left out.
- **Fixed**: sparse files were packed with their data shifted. Files left out when unpacking are now listed, a full or failing disk stops the unpack, and unpacked archives keep no links leading outside, no setuid or setgid bits and no write access for others.
- **Fixed**: copied folders got default permissions, so a private folder became readable by others; a folder listing that failed part way was treated as complete.
- **Fixed**: keys typed in the terminal panel or a text field (Delete among them) acted on the selected files.
- **Fixed**: closing during a copy or move stopped it without asking.
- **Fixed**: work saved inside an opened archive was removed after three days. Pasting, dropping and New Folder are now refused there.
- **Fixed**: removable drives mounted with the administrator password lacked `nosuid,nodev`, and a drive’s label could choose where it was mounted. Unmounting uses `udisksctl` when installed.
- **Changed**: Empty Trash asks first. A crash in Properties with very long owner names is fixed.

**dkde-settings**
- **Fixed**: a new or changed password lost any spaces at its start or end, so it could not be used to log in as typed.
- **Changed**: when a new user's password cannot be set, the account is removed again (a home folder that was already there is kept). A new administrator is made in one step.

**dkde-pdf**
- **Added**: Annotate > Stamp or Watermark puts a diagonal line of text, or a picture such as a logo or scanned signature (not a digital signature), on chosen pages.
- **Added**: File > Organise Pages reorders, rotates, deletes, extracts, splits and merges pages and adds blank ones. The result is always a new file; the originals are not changed. Leaving a page out is not redaction.
- **Added**: lists that take several entries can have several selected; a field or the whole form can be reset to its defaults; and Annotate > Flatten Form turns a filled form into page content (not redaction: the file keeps the earlier version).
- **Added**: the status line says when part of a page cannot be shown, and `dkde-pdfcheck` reports what pages use that is left out or approximated (`omit-` notes).
- **Added**: links work. Links within a file go to their place; web and email links are shown and opened only after you agree. Other kinds (such as `file:` addresses and actions that start programs) are never opened.
- **Fixed**: with the page fitted to the window width (the usual way a file opens), the scrollbar could be shorter than the document, so its end could not be reached. The first click in a document could also jump back to the top.
- **Added**: form fields and text boxes can be filled with text beyond Western European, such as Greek, Cyrillic or Chinese: a suitable installed TrueType font is found and embedded (it used to be drawn as `?`). Needs the fontconfig library, which GTK already uses. See `dkde-pdf(1)` for the limits.

**PDF library**
- **Changed**: pdf-zig 0.6.0 (from 0.2.2), which is LGPL-2.0-or-later (it was MIT up to 0.2.2). It fixes crashes, hangs and unbounded memory use on malformed files, and edits that could damage a saved file. Form fields and annotations saved without a picture of themselves are now drawn, and search and text extraction include those values.

**License**
- **Changed**: dkde is now licensed under the GNU General Public License, version 2 or later (`GPL-2.0-or-later`); releases up to 0.3.6 were MIT. Source files carry an SPDX header. Third-party code, icons, fonts and protocol files keep their own licenses.

**dkde-parted**
- **Fixed**: an ext2/3/4 partition could be cut around a filesystem that had not been made smaller (see above).
- **Fixed**: a root filesystem under encryption, LVM or RAID showed no mounts, so the running system disk could be repartitioned.
- **Fixed**: queued changes are checked against the disks again before they are applied, including right after the password is typed, so another drive that took the name is not touched.
- **Fixed**: shrinking could make a filesystem up to 1 MiB larger than its partition, and a partition with unrecognised contents could be cut. It can no longer be shrunk.
- **Fixed**: `--selftest` could overwrite and delete an existing file; it now refuses.

**Administrator actions**
- **Fixed**: with a `sudo` that asks for no password, the typed password went into whatever the command read: saved files, new accounts’ passwords, root shells.
- **Fixed**: commands that printed anything could be killed (formatting FAT32 or swap, resizing ext filesystems), large error output froze the program, and closing the password window during a command could crash it.

**All programs**
- **Changed**: in questions about deleting, discarding or overwriting, Enter no longer confirms; it does what Escape does.
- **Added**: log files say which version ran, when and on what, and record error dialogs, failed commands and administrator actions (passwords and keys are left out). Large logs are rotated, and a new account now gets a log folder.

**dkde-edit**
- **Fixed**: reloading a deleted file emptied the document, Reload discarded unsaved text without asking, and Save All wrote over changes made by other programs.

**dkde-calendar**
- **Fixed**: saved events lost their all-day and reminder settings (existing files are repaired when read).
- **Fixed**: importing a repeating event kept only its last changed day. Repeats, skipped and changed days are now kept, and exported.
- **Fixed**: syncing with a file could lose events. It now merges both sides, refuses to write when either cannot be read whole, and keeps backups of what it removes.

**dkde-calc**
- **Fixed**: some limits and Taylor series used all of the memory. A crash when closing the calculator is fixed.

**dkde-compositor and dkde-wm**
- **Fixed**: while the screen was locked, another program’s panel could receive the typed password, and an open menu could keep the lock screen from getting any keys.
- **Fixed**: closing an X11 window could end the whole session in dkde-compositor.
- **Fixed**: quitting or crashing dkde-wm destroyed the windows of running programs.

**Other**
- **Fixed**: dkde-hex could clone or image onto storage in use, or onto its own source. A damaged AppImage no longer crashes the panel at every start.
- **Changed**: the source tarball carries only the dependencies the build uses.
- **Fixed**: `packaging/build.sh` without `install`, described as only building, installed into the system. It now writes to `zig-out/stage/`.

## 0.3.6 (2026-11-27)

**Pre-release.** dkde-compositor is now the default for the session and the login screen, and that has not been tried on a real boot: the new `--kiosk` login screen, the fix for windows that start fullscreen or maximized, the default session and an actual fall back to labwc are untested (the fall back scripts were tried with stand-in programs). If the login screen gives trouble, set `command = "env DKDE_GREETER_COMPOSITOR=labwc dkde-greeter-session"` in `/etc/greetd/config.toml`. Console switching was tested in a VM, before the other changes here; not on real hardware or with two monitors. On X11, the picture can stay off after returning from another console until the output is turned off and on with `xrandr`.

**Building**
- **Changed**: a plain `zig build` now builds dkde-compositor and dkde-wm too, so it needs wlroots (`-Dwlroots=0.20` for 0.20) and the X11 libraries. `-Dcompositor=false` and `-Dwm=false` leave them out. `-Dapp=compositor`, `-Dapp=wm`, `zig build test-compositor` and `test-wm` are new; `zig build test` runs their tests. dkde-xcomp is still built from `src/xcomp`.
- **Fixed**: `dkde-wm` and `dkde-xcomp` printed `--version` and `--help` on stderr instead of stdout.

**Default compositor** (labwc deprecation, step one)
- **Changed**: the Wayland session and the login screen run **dkde-compositor** by default. labwc is the backup: it is used when dkde-compositor is not installed or fails in its first ten seconds, or when it is chosen (the "dkde (labwc, backup)" login entry, Settings > Windows, `compositor=labwc` in `session.conf`, `DKDE_GREETER_COMPOSITOR=labwc`). New features come to dkde-compositor and dkde-wm only. labwc support is removed later, after real use of the new compositor.
- **Note if you used labwc:** an empty `session.conf` now means dkde-compositor. Shortcuts and mouse or touchpad settings made for labwc (`~/.config/labwc/rc.xml`) are not carried over; set them again in Settings, or keep labwc. (The keyboard layout in labwc's `environment` file is still read.)
- **Added**: `dkde-compositor --kiosk COMMAND`, for the login screen: no shortcuts, no X11 programs.
- **Changed**: login entries are now `dkde.desktop` (dkde) and `dkde-labwc.desktop`; `dkde-compositor.desktop` is gone. The login screen lists "dkde" first (it preselected the X11 session when both were installed).
- **Fixed**: dkde-compositor ignored a window that asked to start fullscreen or maximized. XDG autostart programs could be skipped after signing in again under dkde-compositor on a system without logind.

**Dependencies**
- **Changed**: toml-zig 0.3.0 (all four manifests) and DKTermCore (dkterm) 0.2.1. DKTermCore is LGPL-2.0-or-later from 0.2.0 (it was MIT). It now builds libghostty-vt in dkde's optimize mode instead of always ReleaseFast, so safe builds check the parser of terminal output. toml-zig 0.3.0 refuses some input it used to accept, such as a float too large for 64 bits.

**dkde-hex**
- **Changed**: Kaitai `.ksy` files are read with yaml-zig 0.3.1, fetched as a package. The vendored zig-yaml and the text rewriting it needed are gone. A description that uses YAML aliases is refused. The format index cache is rebuilt once.
- **Fixed**: some descriptions were read wrongly. Over kaitai_struct_formats: enum members were missing in `mach_o`, `python_pyc_27` and the three SOME/IP formats; about a hundred bit fields in `ttf` were read as unnamed bytes; escapes such as `\n` and `\x00` in `dex`, `uf2`, `tplink_minifs` and ID3v2 were kept as typed; and the iNES magic lost its `NES`.

**dkde-charmap**
- **Changed**: covers every assigned Unicode block (332, from Unicode 16) instead of 26, skips unassigned code points, and shows each character's Unicode name, UTF-8 bytes and a large preview. A search box finds characters by name words, by the character itself or by code point (`U+00E9`, `0xe9`). Large blocks and results are paged, the last 16 characters picked are kept, combining marks are drawn on a dotted circle, and Enter in the text field copies it. The name data is generated from the `unicode-data` package by `scripts/gen-charmap-data.py`.
- **Added**: private-use fonts (Rosquin Glyphs, RE_iO Script). A font drop-down draws everything in the chosen font, the three Private Use blocks list exactly the characters that font defines with the font's own glyph names, Rosquin Glyphs is built in, the + button adds a TTF/OTF file without installing it, and the font, block, recent characters and added files are remembered.

**dkde-compositor** (optional Compiz-style extras; everything below is off by default, set in Settings > Effects or `[effects]` of compositor.toml; docs in `src/compositor/README.md`)
- **Added, window management**: `[[rules]]` (by application id or title: floating, workspace, sticky, above, below, maximized, fullscreen, opacity, position, size), `placement` (cascade, center, smart, pointer), edge magnetism when dragging (`snap-windows`), dimming of unfocused windows (`inactive-opacity`) and trail focus, Opacify, the actions `put`, `sticky`, `above`, `below`, `show-desktop` (Super+D), `opacity-up/down`, tab groups (Super+G, Super+] / Super+[), the shelf (Super+Shift+S) and mouse gestures (Super + right button; `[gestures]`).
- **Added, with a wlroots render pass** (works with any renderer): window animations (open, minimize, restore), Scale (Super+W), Expo (Super+E) and the Alt+Tab switcher with previews as a strip or a ring.
- **Added, with our own GLES composer** (`src/gfx.zig`, pure Zig; needs the GLES2 renderer): close animations, whole-screen colour filters (negative, grayscale, sepia, high contrast, protanopia, deuteranopia, tritanopia simulations), a screen magnifier (Super+=, Super+-, Super+0) and lens (Super+M), wobbly windows, blur behind translucent windows, motion blur, a desktop cube (tilted, with a top and a floor reflection), snow, water ripples, flames at the pointer (Super+Shift+F) and drawing on the screen (Super+Shift+P), plus Super+P to find the pointer.
- **Fixed**: Ctrl+Alt+F1 … F12 did nothing; they now switch consoles. Also fixed what a switch (including `chvt`) or an unplugged screen would run into: the compositor read freed memory when the settings were reloaded after a mouse or touchpad had been removed; panels and other layer surfaces on a removed screen were not told they were closed; a screen that appeared while locked had no black cover; the lock screen got no keyboard focus if it came up before the keyboard; and a returning screen lost its mode, scale, rotation and position.
- **Fixed**: the GLES composer asked wlroots for a new swapchain every frame and leaked all its buffers; the compositor was killed for running out of memory within two minutes in the VM. It now uses the output's own swapchain.
- Window rules, placement, key and gesture parsing, animation timing, overview and cube geometry, wobble physics, filters, snow, fire and gestures are pure modules with unit tests, shared with dkde-wm and Settings through `shared.zig`.

**dkde-xcomp (X11 compositing manager)**
- **Added**: `src/xcomp`, a pure-Zig X11 compositing manager (XCB Composite, Damage and XFixes; EGL and GLES2 on the overlay window; the compositor's own shaders and effect code). It does real window opacity (`_NET_WM_WINDOW_OPACITY`: `inactive-opacity`, trail focus, Opacify, rule opacity), open and close fades, blur behind translucent windows, the desktop cube, colour filters, the screen magnifier, the lens, water ripples, motion blur, snow and the pointer finder. It composes only while a setting needs it and starts and stops at run time. `dkde-session --x11` starts it; dkde-wm forwards the zoom, filter, lens and finder keys to it; Settings > Effects lists what X11 can do. Scale, Expo, the switcher previews, wobbly windows, the shelf, fire and paint stay Wayland only. Packaging: `XCOMP=no`, `XCB_PREFIX=DIR`.
- **Changed**: the shader sources and the frame settings moved from `gfx.zig` into the shared `fx.zig`.
- **Fixed**: the first frame with a post effect (filter, zoom, lens, motion blur) sampled an empty texture for one frame in the Wayland GLES composer.
- Verified in the QEMU VM: the cube (tilted, with trails), the lens, and motion blur on a dragged, wobbling window. dkde-xcomp is verified under Xvfb and on a real Xorg (modesetting, software EGL) in the VM with the real keys: opacity, snow, filters, zoom, the lens, the cube and water ripples. Untested: a real GPU, texture-from-pixmap (it uses GetImage), multi-monitor, high DPI, screen-size changes while composing.

**dkde-wm (X11)**
- **Added**: parity with the compositor for everything that needs no compositing: `[[rules]]` (WM_CLASS and title), `placement`, `snap-windows`, `put`, `sticky`, `above`, `below`, `show-desktop`, tab groups, mouse gestures, and window opacity (`inactive-opacity`, trail focus, Opacify, `opacity-up/down`, rule opacity) as `_NET_WM_WINDOW_OPACITY` for a compositing manager such as picom. The visual effects are done by dkde-xcomp (above), which dkde-wm sends the zoom, filter, lens and finder keys to.

**Settings**
- **Added**: an Effects page (Personalization) with a switch or picker for each effect (animations and their length, Scale, Expo, the switcher, colour filter, zoom, lens, wobbly, blur, motion blur, cube, snow, water, fire, paint, trail focus, Opacify, gestures, shelf, groups, opacity of unfocused windows). The Windows page gains where new windows open and whether dragged windows stick to edges. Written to compositor.toml and applied at once; under labwc the page says effects need DKDE's own Wayland compositor; under dkde-wm it works and hides the effects X11 does not have (Scale, Expo, switcher, wobbly, shelf, fire, paint).

**Packaging and tests**
- The compositor now also needs the GLESv2 and EGL development files (`glesv2`, `egl`); `packaging/build.sh` checks for them and `PACKAGING.md` lists them. It still builds against wlroots 0.19 and 0.20 (musl).
- The QEMU test recipe gained a GPU-enabled VM with VNC screenshots (`src/compositor/qemu/README.md`), and the alpha test plan lists what only real hardware can show. The recipe also covers X11: Xorg, dkde-wm and dkde-xcomp in the ISO (the musl build needs the cairo, pango and glib `-devel` packages unpacked with `apk extract`). `dkde-xcomp` now builds on musl (the monotonic clock came from a C struct that translate-c made opaque).

## 0.3.5 (2026-11-21)

- **Fixed**: Shut Down and Restart in the start menu asked for the administrator password on machines running elogind or systemd-logind. They now run `loginctl poweroff` / `loginctl reboot` there, which logind authorizes for the active local session, so no password is asked (the session must be registered with logind, e.g. `pam_elogind`). Without logind (dinit, SysV) nothing changes: `poweroff` / `reboot` still go through the password dialog. The critical-battery power-off uses the same rule, and `shutdown-command` / `restart-command` in panel.toml still override it.

## 0.3.4 (2026-11-20)

dkde-calc, checked against independent references:
- **Fixed**: solving a finance formula for its unknown could crash the calculator (a panic in the big-number gcd: Compound interest for the principal, Future value of regular payments, loan payments and others). Roots between 0 and the first search point were missed (pH for the hydrogen concentration, Sound level, Information in an outcome, Gravitation for r, Pressure for the area). Roots next to a pole or the edge of a domain were missed (Number of payments for the amount, Angle between vectors). Solving `nCr(n + 4, 4) = x` ran for minutes. A pole such as 0 in `n^(-3) = 3` was reported as a root.
- **Checked**: every calculator line and exercise answer in the 650 lessons (1,844 entries) against mpmath, scipy and sympy: 1,821 agree, none disagree, 23 cannot be checked from the command line (binary and hex display conversions, multi-bit logic gates). Every formula in the Formulas pane, solved for each of its letters, against sympy: 1,273 agree and none give a wrong value (95 are beyond sympy's solver). The scripts are in tools/calc-compare (verify_lessons.py, verify_formulas.py).
- **Command line**: `dkde-calc eval` takes `--solve` (as the Formulas pane works), and `--programmer --base N --bits N`.

Dependencies: util-unix 0.4.0, util-core 0.1.0 (new), dkman 0.5.1.

Also in this release:

- **Learn**: a new Networking course (12 lessons): VLSM subnet planning, route aggregation, IPv6 address space, ports and NAT, serialisation and propagation delay, TCP throughput and the Mathis formula, loss and retransmission, queueing, Nyquist and Shannon capacity, decibels and link budgets, Ethernet frame overhead, and availability.
- **Learn**: three more courses of 12 lessons each. Statistics (mean, median and spread, quartiles and outliers, the normal, binomial and Poisson distributions, Bayes' theorem, confidence intervals, t-tests, sample size, correlation, regression). Electronics (Ohm's law, series and parallel, dividers, LED resistors, Kirchhoff, RC timing and filters, reactance, resonance, op-amps, battery life, transistor switches and PWM). Finance (compound interest, APR and APY, present value, annuities, loans and extra payments, inflation, CAGR, NPV and IRR, risk and return, retirement, exchange rates and premiums).
- **Formulas**: 13 statistics, 20 electricity and electronics, and 14 finance formulas added for the new lessons.
- **Learn**: a Differential Equations course (12 lessons): what an equation says, growth and decay, Newton's cooling, linear first order, RC charging, separable equations, logistic growth, Euler and Runge-Kutta steps, the characteristic equation, springs and damping, and the Laplace transform. Answers are checked against the calculator's solver and by substituting back with nearby-point slopes.
- **Formulas**: the Formulas pane now covers what the lessons teach (282 to 428): algebra identities and the quadratic, calculus (power rule, Newton's method, Taylor), trigonometric identities, 2 × 2 and 3D linear algebra, bits, subnets and Hamming codes, caches, paging, Bloom filters, passwords and brute force, RSA and Diffie-Hellman, a Networking group (delay, TCP, queues, Shannon, decibels, availability), Euclid's geometry (chords, tangents, polygons, the five regular solids), plus statistics, electronics, finance and a Differential equations group (cooling, logistic growth, Euler steps, springs and damping).

## 0.3.3 (2026-11-17)

dkde-calc learning and geometry:
- **New functions**: modinv, popcount (bitcount), nand, nor, xnor, parity, bitlen, tobcd, frombcd, f32bits, f32, f64bits, f64.
- **Fixed**: calc crashed (heap corruption) after Learn's refresh and a click on Next step; the written-out steps used the wrong allocator. Learn's lesson list now shows a one-line description under each title, and the dropdown names each unit.
- **Learn** (loads in the background with a "Loading lessons..." message, from a one-file index cache made on first use and refreshed with the refresh button; can be moved to a window of its own for a second screen; never open at start-up, so calc opens at once; with a pane or Learn beside it the keys are smaller and stop growing, and the window widens to fit the pane): lessons are TOML files (data/learn, and your own in ~/.local/share/dkde/learn) with drawing, calculator, written-out solution and graph lines per step and practice questions that check your answer. Courses: Euclid's Elements (all 13 books, 465 propositions), arithmetic, algebra, trigonometry, calculus, linear algebra, and Computing (24 lessons; steps can put the calculator in Programmer mode with a base and word size on the maths in programming: binary, hex and octal, converting between them, two's complement, bitwise operations and shifts, powers of two and overflow, modular arithmetic, ASCII, hex colours, binary fractions, bits and logarithms, IP subnets, XOR checksums, counting, Boolean algebra, Gray code, base64, floating point). Computer Science (42 lessons, adding logic gates and adders, Hamming codes, fixed point and BCD, IEEE 754, UTF-8 and UTF-16, memory layout, caches, paging, CIDR, bandwidth and latency, amortised cost, exponential growth and recursion depth; 44 matching formulas in the Formulas pane beyond the basics: Big-O, hashing, the birthday problem, integer division, bit tricks, endianness, Luhn and CRC, the Euclidean algorithm and modular inverses, vectors, transforms, interpolation, Bezier curves, bytes and gamma, random number generators, RSA with small numbers, entropy, Huffman codes, floating-point error, time and dates, probability for algorithms, recursion and recurrences, divide and conquer and the Master theorem, graphs, binary trees, the cost of sorting, counting paths and dynamic programming). The lesson files are read only when Learn is first shown, so calc starts as fast as before.
- **Geometry**: colours and shading, a 3D mode (parallel projection, drag to turn) for solid geometry, and Cross tools for compass-and-straightedge work.
- **Command line**: `dkde-calc eval|steps|render|check-lessons`.

Fixes from the first test on real hardware (dinit):
- **Login screen**: a session picker (every installed session entry: labwc, dkde-compositor, dkde-wm), remembered between logins. Logging out ends everything the session started, so the next login no longer shows two panels.
- **No more aborts at File > Save As / Choose picture** on systems without compiled GSettings schemas: dkde compiles them into its cache.
- **dkde-tasks**: the Services page finds dinit when `/proc/1` is hidden; firewall on/off uses dinitctl under dinit; the Security page no longer crashes when the padlock is opened with SELinux (endless recursion); `sudo dkde-tasks` finds the user's display.
- **Panel**: Shut down and Restart ask for the password where there is no logind (dinit).
- **dkde-term**: the X on a tab closes it.
- **dkde-files**: the Trash is created when first looked at; right-click on a sidebar place (default folders, bookmarks, drives) offers Open, new tab, new window, terminal, remove bookmark, unmount; unmounted drives are listed and mounted on click.
- **dkde-parted**: a moving bar while a change is made.
- **Settings**: searching lists matching pages from every category, each a link; the mouse default speed is a little faster (0.4); Display: arrangement of several screens (main display, left/right/above/below, mirror) and a switch for the taskbar on other screens.
- **dkde-calc: stacked fractions.** Fractions are drawn the way they are written on paper, the numerator over the denominator with a bar, powers raised, roots with their bar and parentheses that grow with what is inside. A typeset copy of the line appears above the entry while you type; the history, the tape and the result preview use it too. View > Stacked Fractions turns it off; View > Results as Fractions shows exact results as 1/2 instead of 0.5. **Fraction key** (a/b, or Ctrl+/), like the n/d key of a TI: it puts an empty top and bottom above and below a bar; type the top, press Tab, type the bottom. A number just before the cursor becomes the top. (First of three requests: geometry drawing and a learning section follow.)
- **dkde-calc: Geometry pane** (View > Geometry, Ctrl+Shift+G): draw points, segments, lines, circles, polygons and angles on a grid (snap on or off, pan, zoom). Drag a point and every length, angle and area built on it follows. The measurements are listed under the canvas (lengths and midpoints, slopes and line equations, circle radius, area and circumference, polygon area and perimeter, triangle kind, angles in degrees and radians); click one to put its number in the entry.
- **dkde-calc: colours and shading in Geometry**: eight colours for lines and shapes, a Shade switch that fills circles, polygons and angles, and a Colour tool to recolour a shape; a Cross tool marks where lines and circles meet.
- **dkde-calc: Learn view (Euclid's Elements)** (View > Learn, Ctrl+Shift+L). It stands beside whatever pane is open (Graph, Geometry, History...), so a lesson and its figure are on screen together. Each lesson gives Euclid's statement, then steps you advance one by one while the figure is drawn in colour on the Geometry canvas, and ends with the proof. Written so far: the foundations (definitions, the five postulates with the parallel postulate shaded, the five common notions) and propositions I.1 to I.4. The remaining propositions of the thirteen books follow, book by book (`ai/LEARN-EUCLID.md`).
- **dkde-calc on the command line**: `dkde-calc eval`, `steps`, `render` (a lesson's figure to PNG or SVG) and `check-lessons`, with no window, using the same engine and figure drawing. Lessons are now TOML files (`data/learn/`, and your own in `~/.local/share/dkde/learn/`) with `draw` lines for the figure and `calc` lines to try in the calculator.
- Specs and README: X11 and the compositor are no longer described as non-goals.

## 0.3.2 (2026-11-16)

### Packaging
- **dkde-compositor and dkde-wm are packaged**: `packaging/build.sh` builds and installs both (and the `dkde-compositor` Wayland session entry) from the release tarball's vendored dependencies. `COMPOSITOR=no` / `WM=no` leave one out; `WLROOTS=0.19|0.20` and `XCB_RANDR_PREFIX` pick libraries. `packaging/PACKAGING.md` lists their build and run-time needs.

## 0.3.1 (2026-11-15)

### Desktop on our own display servers (experimental, separate packages)
- **dkde-compositor** (`src/compositor`, wlroots): a Wayland compositor with floating and tiling windows, workspaces, configurable shortcuts, layer-shell, taskbar and workspace protocols, output management, screen lock, idle, Xwayland and screen capture. See `src/compositor/README.md` and `dkde-compositor(1)`.
- **dkde-wm** (`src/xwm`, XCB): an X11 window manager with ICCCM/EWMH, workspaces, floating and tiling, Alt-drag, and the same shortcuts and settings file as the compositor. See `dkde-wm(1)`.
- **`dkde-session --x11`** (or `type=x11` in `~/.config/dkde/session.conf`) starts an X11 session: dkde-wm, the panel, polkit. `data/dkde-x11.desktop` is the xsessions entry.
- **dkde-wm on several monitors**: a work area per monitor, windows open where the pointer is, tiling/maximize/snap per monitor; size hints honoured; title bars (accent colour, dark mode and font from dkde.toml, live) with minimize, maximize and close buttons (and resize edges) for windows that draw no frame of their own; `[windows] focus = "follow"`. Needs `libxcb-randr0-dev` and the cairo and pango development files to build.
- **dkde-panel runs on X11**: bars are dock windows with struts, the wallpaper a desktop window, the Start menu a window beside the bar.

### Power
- **Dim the screen** before it locks or turns off (Settings > Power & lock): the backlight goes down to a chosen level and comes back when you move; it never brightens a screen already dimmer than that. Needs `brightnessctl` (or `light`).
- **Different times on battery**: one switch, then dim, lock, screen-off and sleep times for when the computer runs on its battery; `dkde-idle` notices the change of power source within 15 seconds.
- **Lid and power button**: what closing the lid (on battery, on mains) and pressing the power button do, written to a login-manager drop-in (`50-dkde.conf`) through the administrator padlock. Not tried on a real machine.

### Administrator padlock
- The padlock's timeout is a setting (Settings > Accounts > User, minutes; 0 keeps it open until the program closes).
- **Unlock once**: Services, Security and Firewall in Task Manager have a padlock in the command bar. Click it, give the password once, and the pages read their information and run every action without asking again. The padlock shows open (blue) while unlocked; click it to lock. It locks by itself after five minutes without an action, or when Task Manager closes. The password lives only in that program's memory (never in a file, command line or environment); if sudo stops accepting it, the padlock closes and the dialog returns. Locked, everything works as before (a password per action).
- Settings has the same padlock in its title bar, for the pages that change the system (time zone, network address, printers, accounts).
- Log times are local time now, not UTC.

### For developers
- **Settings > System > For developers** (only DKDE programs are affected, and only those started after a change): log level, keeping each program's log in `~/.local/state/dkde/<program>.log`, GTK and GLib debug messages, GTK's inspector shortcut (Ctrl+Shift+I), open or delete the log folder, **Copy report** / **Save report** (versions, session, kernel, tools present, settings and the end of every log, in `report.txt`) for a bug report. The log level also applies to dkde-compositor (wlroots levels error, info, debug) and dkde-wm (a debug trace of the events it handles), and with log files on, each program's stderr itself goes to its log file, so a crash's stack trace and GTK's own warnings are kept. Every program, including dkde-polkit, dkde-snap, dkde-pointer and dkde-pdfcheck, now uses the shared logging. The choices are kept in `~/.config/dkde/developer.toml`; `DKDE_LOG` and `DKDE_LOG_FILE` in the environment still win. Every program now writes a "starting" line at debug level, so its log file exists as soon as it runs.

### Calculator
- **Show Work in Programmer mode**: AND, OR and XOR lined up bit by bit, shifts, NOT, a negative answer as its two's complement (invert, add one), decimal to binary by repeated division, and grouping bits into hex and octal digits.
- **Programmer mode fits a 720-pixel screen**, also with the tape open: tighter keys and base rows, a short tape there, and the calculator column scrolls when a screen is shorter still, so the keypad is never pushed off the bottom.
- **Menus taller than the screen** (View) no longer show a sideways scrollbar, and the vertical one is slim with room left for it, so it does not cover the shortcut keys.

### Window snapping (compositor and window manager)
- **Snap assist**: after a window is dropped on a zone of the layout card, the zones still empty each list the other open windows; choose one and it goes there (Wayland and X11). It closes when every zone is filled or on Esc.
- **Drag to an edge**: drop a window on the left or right edge for that half, on a corner for that quarter, on the top edge to maximize; a tinted outline (blue bars on X11) shows where it will go while you drag. Settings > Windows has a switch (`[windows] edge-snap` in compositor.toml). **Layout card at the top** (as in Windows 11): drag a window to the top of the screen and a card with the eight arrangements (halves, thirds, quarters, mixed) appears; move onto a zone, which lights up with an outline of where the window will go, and drop. Dropping on the very top edge still maximizes. Super+Z keeps offering the same layouts from the keyboard.
- **dkde-wm now moves and resizes windows that draw their own title bar** (`_NET_WM_MOVERESIZE`), which is every GTK 4 program; before, only Alt-drag worked on X11.

### Compositor and window manager shortcuts
- dkde-wm no longer lets a cascaded wide window hang off the right or bottom edge of the screen.
- Workspaces are now **Super+1…9** (Super+Shift+1…9 carries a window), layout toggle **Super+T**, float **Super+Shift+Space**, quit **Super+Shift+Escape**. They were Alt+digit and friends, which took keys programs use for their own menus and modes (the calculator's Alt+1…3).

### Screenshots
- **dkde-snip works on X11** too (full screen, region and scrolling capture); the scrolling capture turns the wheel through XTEST. On a machine without a mouse the compositor now gives programs a pointer once a tool such as dkde-snip creates a virtual one, and scrolling screenshots were checked end to end on both display servers (a 400-line page stitched into one tall picture).

### Task Manager
- **Choose the backend yourself**: Settings has a Firewall backend (automatic, firewalld, ufw, nftables, iptables, none) and a Security module (automatic, AppArmor, SELinux, none) setting that override detection, and the pages are rebuilt for the choice at once.
- **Page buttons wrap into rows** instead of a sideways scroll bar above each page: the buttons of Services, Users, Startup apps, Security and Firewall flow onto as many rows as the window width needs.
- **Services page without the command line**: timers and sockets, dependencies and "needed by", the unit's definition, editing an override (or dinit's service file), reverting to the packaged definition, reset-failed (one or all) and daemon-reload.
- **Starts in seconds instead of tens of seconds on a slow disk.** The window's remembered state (columns, sort, widths) was saved through GLib, which flushes to disk (fsync) before renaming; a window saves several times as it opens, and each save stalled the program for 4–18 s on a busy btrfs disk. State is now written with a plain atomic rename, no flush. Every program that remembers state through `common.state` benefits.
- **Security page** (AppArmor or SELinux, only where one runs), complete from the GUI: profiles and modes, enforce / complain / disable, edit a profile (checked before it replaces the file) and start a new one; SELinux mode now and at boot, relabel, settings, policy modules, port labels and file labels; the recent refusals told in plain words, with **Allow…** writing the AppArmor rule or SELinux module that would permit one (shown first). Everything goes through the administrator prompt; input never reaches a shell.

- **Firewall page** (firewalld, nftables, ufw or iptables, whichever is installed or running): rules in plain words, add and remove, chain policies and saving for restart (nftables, iptables), firewalld zones, ufw defaults; chains owned by another manager are read-only; input is validated and never reaches a shell.

### Settings
- **Windows page** (Personalization): floating or tiling, the gap, the main window's width, focus following the mouse (X11), and which window system starts at the next sign-in (labwc, DKDE compositor, DKDE X11 window manager; written to session.conf).
- **Apply no longer waits on the disk**: settings, the autostart entries, the locale file, display.sh, the calendar's files and setup's files are replaced by a rename with no flush first (`fsio.tryWrite`); the flush could hold a program for many seconds on a busy disk.

### Settings follow the session
- **Settings > Keyboard shortcuts, Mouse & touchpad, Keyboard layout and Virtual desktops** edit `~/.config/dkde/compositor.toml` when the session is DKDE's own compositor or window manager, and labwc's files under labwc. The compositor and dkde-wm **watch the file and apply changes at once** (no reload command), and both now end the session on SIGTERM. They announce themselves to the programs they start (`DKDE_SESSION_COMPOSITOR`, `DKDE_SESSION_PID`), which is how Settings knows, and the default Log Off command follows.
- dkde-wm applies `[input]` layout, variant, options and key repeat with `setxkbmap` and `xset`; touchpad options are not offered on X11. The shortcut list is `keys.defaults` plus `[keys]`, one table for both programs.

### Shared desktop API
- **`common.desktop`**: one interface for windows, workspaces, outputs and screenshots, with capability discovery; programs no longer touch Wayland or X11 directly. Backends: `src/wldesktop` (Wayland protocols) and `src/x11desktop` (EWMH over XCB). The panel's taskbar and workspace switcher, dkde-snip's capture and dkde-idle's screen off/on use it.
- **Outputs on both backends**: listing, mode changes and power through the shared API (Wayland output management; X11 RandR 1.3+, one screen-size-aware configuration). **Settings > Display** and dkde-idle use it, so neither needs `wlr-randr` any more; on X11 the Scale row is hidden (RandR has none) and `display.sh` is written with `xrandr` commands.
- **dkde-idle on X11**: polls the idle time (MIT-SCREEN-SAVER) and switches the screen off with DPMS; lock detection picks xsecurelock, i3lock, slock or xlock there. The X11 session starts it.
- Building the panel, idle and settings now needs the XCB development files (`libxcb1-dev`, `libxcb-randr0-dev`).

## 0.3.0 (2026-11-15)

### Window snapping
- **dkde-snap (Super+Z):** a snap-layout picker as an overlay: halves, two-thirds and a third (both ways), thirds, quarters, a half beside two quarters (both ways) and top/bottom halves. Click a zone and the focused window moves there. The zones are 13 labwc regions with their own shortcuts (Super+Ctrl+Alt+Shift+A…M), written into `rc.xml` by dkde-setup and by Settings > Keyboard shortcuts > take over; dkde-snap follows any rebinding.
- **Every program can be snapped to half a screen.** The calculator (865 → 616 px least width; the side panes scroll sideways), the calendar (745 → 520), the task manager (929 → 506) and the colour tool no longer hold the window wider than 640 px. The calendar (712 → 325), colour tool (478 → 320) and task manager (552 → 290) also fit a quarter tile on a 720p screen.

### Calculator
- **Show Work** now lays the steps out as a column of equations with a note beside each, the way a solution is written by hand, and covers `dsolve`, `taylor`, `laplace` and `ilaplace`; the power rule for integrals is shown in its pieces.
- **`dsolve`:** first-order linear equations and second-order constant-coefficient equations with a constant right side, with initial conditions (`y(0)=…`, `y'(0)=…`).
- **`taylor(f, x, a, n)`** with exact coefficients for sums, products and quotients of series (Laurent series at poles); **`limit`** now tries the exact series first and gives `limit(x·ln x, x, 0) = 0`, and a limit that grows without bound is detected.
- **`laplace(f, t)` and `ilaplace(F, s)`** for sums of `c·tⁿ·e^(at)·{1, sin, cos, sinh, cosh}(bt)` and for rational functions (partial fractions).
- **Fixes:** `gcd(0, 0)` and `taylor(…, -1)` aborted the program; a divergent integral (`integral(1/x, x, 0, 1)`) returned a number and is now an error; an identity (`x^2 = x^2`, `0x = 0`) listed thousands of roots and now says any number works.

### Fixed
- **Escape closes every dialog** (28 of them, in dkde-files, hex, pdf, view, parted, tasks, settings, calendar and the administrator prompt); GTK windows do not do this by themselves.
- **dkde-edit:** Ctrl+C in the terminal panel reached the text, not the shell.
- **dkde-hex:** an empty or short file logged a GTK assertion about the scrollbar range.

### Earlier in this release

### Calculator
- **dkde-calc: sessions.** File ▸ Save Session… / Open Session… (`.dkcalc`) keep the history, variables, functions, memory and own formulas in a file. Matrices, complex numbers and amounts with units are now kept between runs too. Nonlinear systems (`x^2+y=3; x-y=1`) are solved approximately by Newton's method.
- **dkde-calc: units in entries.** `5 ft + 3 in`, `60 mph to km/h`, `5 kg * 2 m/s^2` (= 10 N), `100 °C to °F`, `sqrt(9 m^2)`, `1 GiB to MB`, `sin(30 deg)`. Exact dimensional arithmetic over about 120 units with SI and binary prefixes (also written out: `kilometers`, `mebibyte`), physical constants (`c`, `planck`, `k_B`, `N_A`, `q_e`, `g0`…), and the mismatch of units is reported. `/` reads as Qalculate does: `10 m / 2 s` divides by `2 s`, `1/2pi` is 1/(2π).
- **dkde-calc: systems of equations.** `x+y=5; x-y=1` (equations side by side) or `multisolve([x+y=5; x-y=1], [x, y])` solve linear systems exactly; a system with no single answer is reported.
- **dkde-calc: complex numbers and matrices**, checked against Qalculate (145 cases). `i`, `(2+3i)*(4-i)`, `sqrt(-4)`, `(-8)^(1/3)`, `ln(-1)`, `abs`, `arg`, `conj`, `re`, `im` and the trigonometric functions of complex arguments; exact while the parts are fractions. Matrices as `[1, 2; 3, 4]` (stored with `M = …`): `+ − × ÷`, powers and `^-1`, `det`, `inv`, `adj`, `cofactor`, `rk`, `rref`, `transpose`, `trace`, `identity`, `dot`, `cross`, `norm`, `row`, `column`, `element`, `horzcat`, `vertcat`, `lsolve`. List statistics on them: `mean`, `median`, `mode`, `percentile` (nine methods), `quartile`, `decile`, `iqr`, `stdev`, `var`, `cov`, `pearson`, `spearman`, `rank`, `trimmean`, `winsormean`, `geomean`, `harmmean`, `rms` and more. `log` stays base 10 (Qalculate's is natural).
- **dkde-calc: show an answer another way.** `255 to hex`, `0.75 to fraction`, `7/3 to mixed`, `100 to base 36`, `0.5 to bin`, `2024 to roman`, `12.5 to sexagesimal`, `3725 to time` (seconds as h:mm:ss), `360 to factors`, `0.25 to percent`, `to decimal`, `to scientific`, `to engineering`. The answer is also previewed while typing.
- **dkde-calc: 100 more functions**, checked against Qalculate 5.9.0 (211 reference answers in the tests): hyperbolic and inverse reciprocal trig (`sech`, `asec`, `acot`…), `exp2`, `exp10`, `gamma`, `beta`, `digamma`, `erf`, `erfc`, `erfinv`, `probit`, `zeta`, `lambertw`, `sigmoid`, `logit`, `heaviside`, `ramp`, `kronecker`; number theory (`isprime`, `nextprime`, `prevprime`, `nthprime`, `primepi`, `totient`, `fibonacci`, `factorial2`, `hyperfactorial`, `superfactorial`, `derangements`, `bernoulli`, `powmod`, `div`, `rem`); probability distributions (normal, binomial, Poisson, exponential, gamma, chi-square, Weibull, beta, t, F, Cauchy, logistic, Pareto, Rayleigh, with inverses) and the spreadsheet money functions (`pv`, `fv`, `pmt`, `nper`, `rate`, `ipmt`, `ppmt`, `effect`, `nominal`, `sln`, `syd`…).
- **dkde-calc: 48 more formulas** in the Formulas pane (investments and loans, more geometry, electronics and computers).
- **dkde-calc fixes:** a whole number of 300 digits or more (`2^1000`, `200!`) aborted the program when shown; it now shows as scientific notation from its exact digits. A result below a billionth was shown as 0; it is now shown as d.ddd×10^-n. `nCr(7, 8)` is 0, not an error.

### Added
- **dkde-hex: PDF structure.** A bundled `pdf.hexpat` shows the header, the last `startxref` and the table it points to.
- **dkde-hex: checksum note.** Before writing to a disk holding ext2/3/4, XFS, btrfs, exFAT or F2FS, the confirmation says that the filesystem checksums its metadata, which this editor does not recompute, and names the tool to use (e2label/tune2fs, xfs_admin, e2fsck, fsck.exfat, fsck.f2fs).
- **dkde-hex and dkde-files: Open as administrator** found the program by name through `env`/`sudo`, which fails when the program is not in PATH (run from a build folder); it now uses the path next to the running program.
- **dkde-hex: hostile files.** Sizes, shifts, bases, bit widths and floats taken from a file are checked instead of cast, so a corrupt file is refused with a message and cannot abort the editor.
- **dkde-hex: format index.** The Kaitai and ImHex folders are indexed in `~/.cache/dkde/hex-formats.index`; only new or changed files are parsed at start (a 500-file scan went from over a second to under 30 ms).
- **dkde-hex: more formats work.** Kaitai instances honour `if:` before `pos:`, and `parent:`; ImHex gains `$ = offset`, `std::mem::find_sequence(_in_range)`, `find_string(_in_range)`, `std::time::to_utc/to_local/format` and `sizeof` of a structure. ELF, JPEG, ZIP and tar now describe in full; a file's format is chosen among all candidates for the first that parses without error (a WAV file is no longer taken for AVI).
- **dkde-hex** is back: the hex editor (disk mode, data inspector, Kaitai Struct and ImHex structure views), restored from before the restructure and moved to `hex.toml`, `--help`/`--version` and the per-program build.

## 0.2.0 (2026-11-13), first alpha

### Added
- **Files: archives through libarchive.** An archive opens like a folder (double-click, Open, Open in New Tab, Open in New Window, a path in the path bar, or as the program's operand); the first crumb is the archive's name. Extract Here and Extract To…; Compress to .zip, .tar.gz, .7z (and .tar.xz, .tar.zst for custom menus). Reads zip, tar (gz, xz, bz2, zst), 7z, rar, iso, cpio, deb and rpm. Unpacking runs in a helper process, refuses `..`, absolute names and symlinks that leave the folder, and stops at 16 GB or a million entries; password-protected archives are reported.
- **Files: phones and cameras.** MTP (Android), PTP and iOS devices have a sidebar section, are mounted on click, disconnect with a right-click, and follow plugging and unplugging (needs gvfs-backends).
- **Files: servers** (sftp, ftp, smb) with a Nautilus-style path bar and progress, and live folders at scale.
- **Settings: Network** through NetworkManager (devices, Wi-Fi, saved connections, a connection editor); without it, Wi-Fi through wpa_cli plus a fixed IPv4 address written to dhcpcd.conf. The Wi-Fi password is sent on stdin, not on the command line.
- **Settings: Online accounts.** Optional read-only calendars: `.ics` links, and Google calendars through GNOME Online Accounts (no password or token stored). Reminders include them.
- **Settings: Date & time Calendar.** The taskbar clock can show the date in any calendar dkde-calendar has: Gregorian, Julian, Fixed, the three Rosquin layouts, Chinese, Hebrew, Coptic and Ethiopian (`panel.clock-calendar`).
- **Settings: default apps** are DKDE's own (dkde-files, dkde-edit, dkde-view, dkde-pdf, dkde-term) until you choose otherwise, with Image viewer and PDF viewer rows.
- **dkde-calc:** exact arithmetic, equations, formulas, calculus, units, dates in every calendar, graphs (also from formulas), complex solutions; Save… the graph as PNG, SVG or CSV.
- **dkde-tasks:** sampler, services, startup, users, GPU and process actions.
- **dkde-pdf:** printing, ink and text boxes, typing into form fields, page thumbnails, two pages side by side, rotation, night mode, full screen and presentations, recent documents and reopening where you left off, OCR of scanned pages (needs ocrmypdf), JPEG 2000 and JBIG2 images.
- **dkde-view:** parity with Eye of GNOME, Loupe, gThumb and Gwenview.
- **dkde-edit:** parity with gedit, GNOME Text Editor and Kate.
- **dkde-term:** Konsole-style panes, pictures (Kitty graphics), right-to-left text.
- **Panel and Start menu:** Flatpak, Snap and AppImage apps with their icons.
- **dkde-help:** browse by topic, section, folder or letter; tables in columns; now on dkman 0.5.0 (compressed pages decoded in process, man-db-compatible page choice).
- **Theming:** the accent colour reaches GTK widgets that themes hard-code.

### Changed
- The Files right-click menu is compact and scrolls only when it is taller than the window.
- Archives no longer need `zip`, `unzip`, `tar`, `7z` or `unrar`: libarchive does it.
- Build: one build file per program; `dkde-files` links libarchive.
- Dependencies: dkman 0.5.0 (md-zig 0.6.0, gtroff-zig 0.5.0, regex-zig 0.1.0), pdf-zig 0.2.2, DKTermCore 0.1.1.

### Fixed
- A popup menu taller than its window was not shown on X11 (a blank box appeared); menus now fit or scroll.
- The time zone page showed the wrong zone on systems without `/etc/timezone`; UTC is offered.
- dkde-tasks crashed when sorting reversed on equal values; its menus had a doubled scroll bar.
- dkde-edit printed two GTK criticals every time its window closed.
- The greeter cancels a failed session start and no longer leaks its state at exit.
- A damaged image is refused instead of crashing (zigimg).
- Online calendars follow only safe redirects and drop orphaned caches.

### Needs
- Build: `libarchive-dev` (and `libarchive13` at run time). See README and `packaging/PACKAGING.md`.
- Not yet verified on musl with dinit (dkrescue). See `docs/alpha-test-plan.md` for what has and has not been exercised.

## 0.1.1 and earlier
See the git tags (`v0.0.2` to `v0.1.1`) and `git log`.
