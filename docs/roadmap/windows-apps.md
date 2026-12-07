# Windows versions of the apps

Wanted by the owner (2026-12-06), in this order: **PDF viewer, calculator, hex editor.**
The calendar is done (`zig build wincal`, `src/calendar/win.zig`, attached to the releases as
`rosquin-calendar.exe`). Not for Windows: terminal, file manager, settings, task manager and
the rest of the desktop (they are tied to Linux); text editor (would need a text widget
written from scratch).

## The pattern (from the calendar)

* One executable per app, 64-bit Windows, no GTK, no runtime, no data files (fonts, defaults
  and icons built in with `addAnonymousImport`), `ReleaseSafe`, `subsystem = .windows`.
* The rules and the engine are the shared Zig code; only the front end is new: Win32 + GDI
  drawn by hand, in `src/<app>/win.zig`.
* An opt-in step (`zig build wincal`) that is not part of the default install, `-Dapp=` builds
  or `zig build test`. The common modules a Windows app may use are listed in
  `src/common/wincommon.zig` (pure code only, no GLib).

## Step 0 (shared): `src/winui` (done)

`src/winui/winui.zig` holds what the Windows front ends share: the Win32 and GDI declarations,
UTF-16 text (`wtext.zig`), fonts and text drawing, the clipboard, the Open and Save dialogs and
the screenshot hook. Window classes, the message loop and dialog controls stay in each app.
There is no DPI handling yet (the calendar never had any): the PDF viewer must add it.

The exes can be smoke-tested here under Wine on a private X server (`xvfb-run`). Wine is not
Windows: it lacks Segoe UI and some symbol fonts.

## 1. PDF viewer (`dkde-pdf` -> `rosquin`-style standalone `dkde-pdf.exe`)

* Engine: pdf-zig compiles for `x86_64-windows-gnu` unchanged; its `pdftext` example runs
  under Wine (2026-12-06).
* **Drawing is the open question.** `src/pdfrender/render.zig` draws with cairo (paths,
  clipping, dashes, gradients, tiling patterns, images, blend modes, fallback-font text), so it
  does not build for Windows as it is. Not yet decided how pages are drawn there.
* Also Linux-only: `isolate.zig` (the sandboxed page helper) and the `dlopen` in `codecs.zig`.
* Front end: page view with smooth scroll and zoom, thumbnails/outline, text selection and
  search, highlight/underline/strike-out and saving them, open/save dialogs, HiDPI.
* Leave out at first: digital signatures UI, forms, printing (add after the basics).
* Fonts: PDFs that do not embed fonts need fallback fonts; on Windows the system fonts are
  available, so the renderer's font lookup needs a Windows path (not Linux directories).

## 2. Calculator (`src/calc`, 31k lines)

* Engine is mostly pure (7 of 45 files touch GTK/GLib); split those out first.
* Front end: the entry and result display with the stacked-fraction typesetting, history,
  unit/currency pages, graphing, lessons. Draw the typeset math with GDI.
* Currency rates need Windows networking (WinHTTP) or ship a rates file; decide when there.
* The rule in memory still holds: only functions another calculator (qalc) already has.

## 3. Hex editor (`src/hex`, 7.6k lines)

* 6 of 14 files touch GTK; the buffer, search and structure (`docs/hex-structure.md`) code is
  the part to share.
* Front end: the editing grid (hex + text columns), cursor and selection, undo, search,
  structure view, big files by memory-mapped reading (CreateFileMapping).

## Checks

Each app: builds with the opt-in step, unit tests for the shared parts still pass, the exe
is checked as `PE32+ ... x86-64`, and a real Windows try by the owner or the uncle (nothing
here can run Windows programs; say so in the release notes, as for the calendar).
