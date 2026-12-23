# Windows versions of the apps

> **Decision 2026-12-23 (owner): every dkde app built for Windows from now on uses GTK4**, the way
> reio-studio does (cross-compiled with `-Dtarget=x86_64-windows-gnu` against MSYS2 UCRT64 GTK packages,
> shipped as a zip with its DLLs; see `/stuff/git/reio-studio/docs/windows.md` and `docs/build.md`).
> The Win32/GDI "pattern" below describes the existing calendar only: `src/calendar/win.zig` and
> `src/winui` get no new features, and the PDF viewer, calculator and hex editor are to be built from
> their GTK sources, not from new `win.zig` files. The calendar's Windows build should move to the GTK
> sources too. This page's per-app notes on engines (pdf-zig, canvas, speed) still apply.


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
* Drawing (done): `render.zig` imports `canvas`, which is cairo on Linux and
  pdfrender-zig's `canvas.zig` (cairo's names, z2d for coverage) on Windows. The renderer's tests
  run against both. `zig build pdfcompare`, then `tools/pdf-compare/compare.py`, shows pages side
  by side; `zig-out/bin/pdfpage-win.exe` runs under Wine and matched the Linux z2d build byte
  for byte on the pages tried (2026-12-06).
* Speed (ReleaseSafe, 1.5x): text pages and images about as cairo, simple forms up to 3x
  slower (about 70 ms), thousands of large strokes 4x (about 600 ms). Draw pages off the
  window's thread.
* Images (done): pdfrender-zig 0.2.0 builds OpenJPEG in for Windows, from an upstream commit
  (the project calls itself unmaintained; the commit has an overflow fix that 2.5.4 lacks).
  On 250 scanned books and magazines, JPEG 2000 samples decoded under Wine were the same as
  with Linux's library; pages differ from the Linux z2d build by faint shading at most, when
  the fonts match. JBIG2 is pdf-zig's own decoder; what it cannot read is a pale box.
* Missing on Windows: the sandboxed page helper (`isolate.zig`): a damaged or hostile file is
  read by the viewer itself, now with OpenJPEG's C code too. Needed before a release.
* A release must ship OpenJPEG's BSD-2-Clause notice (and z2d's MPL-2.0) beside the exe.
* First window (done): `src/pdf/win.zig`, `zig build winpdf`. Open, scroll, zoom, fit, page
  keys, drop, per-monitor DPI, drawing on a second thread; `layout.zig` shared with dkde-pdf.
  Driven under Wine with xdotool (2026-12-06); never run on Windows. DPI changes and drag and
  drop are untried. Under Wine, text with no embedded font needs an `arial.ttf` put in the
  prefix's `windows/Fonts`.
* Text and edits (done): selection (drag, double and triple click) and copy, find,
  highlight/underline/strike-out, undo, save and save as; `session.zig` and `textsel.zig`
  shared with dkde-pdf. Driven under Wine, with a non-ASCII file name and a certified file.
* Passwords, sidebar (outline and thumbnails) and links (done): same rules for links as
  dkde-pdf (web and mail only, after a question). Driven under Wine; F3 and F9 could not be
  tried there (the test X server presses Alt with function keys): try them on Windows.
* Next: run it on real Windows; then the sandbox.
* Front end: page view with smooth scroll and zoom, thumbnails/outline, text selection and
  search, highlight/underline/strike-out and saving them, open/save dialogs, HiDPI.
* Leave out at first: digital signatures UI, forms, printing (add after the basics).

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
