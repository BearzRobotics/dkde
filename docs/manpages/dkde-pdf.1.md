% DKDE-PDF(1) Version 0.3.9-rc32 | DKDE Manual
% dkde
% 2026

# NAME
dkde-pdf - PDF viewer and annotator (highlight, notes, forms, stamps, page organiser, signature report, OCR) and ebook and comic reader

# SYNOPSIS
dkde-pdf [-h | --help] [-V | --version]

dkde-pdf [FILE | URI]...

dkde-pdf -- FILE...

dkde-pdf --check-sandbox

# DESCRIPTION
dkde-pdf opens PDF documents, EPUB, MOBI and AZW3 ebooks, FictionBook 2 files, DAISY books and comics (CBZ, CBT, CB7) in tabs, in a single window. Use it to read, search and print documents, to mark them up (highlight, underline, strike out, notes, drawings, text boxes, bookmarks), to fill in and flatten forms, to add stamps and watermarks, to reorder or split pages into a new file, to read a report on a document's digital signatures, and to make scanned pages searchable (OCR). It is the viewer for the file types listed in its desktop entry (**application/pdf**, EPUB, MOBI/AZW3, FictionBook, CBZ, CBR, CB7, CBT).

It is a viewer with a careful editor, not a full PDF editor. It does not create signatures, redact (black out) content, optimise or compress files, edit existing page text or pictures, or fill XFA forms. See **WHAT IS WRITTEN WHEN YOU SAVE** and **LIMITATIONS**.

Every file named on the command line opens in a tab of its own. Without operands the program starts with an empty tab and a list of recent documents. Each launch is a separate process and window (the application is not single-instance). Files dropped on the window open in tabs, and **File > Open Recent** lists documents of the supported types from the desktop's shared recent-files list.

Operands may be paths or **file://** URIs. An operand that begins with a dash is not opened. Operands are never interpreted by a shell.

# CONVENTIONS
Bold represents literal commands, options, and keywords.
Italic or uppercase placeholders represent values supplied by the user.
[item] means optional; item... means repeatable; a | b means alternatives.
-- ends option processing: everything after it is an operand, never an option.
Operands are file names or URIs and are never interpreted as shell text.
Key names such as **Ctrl+S** are those shown in the menus.

# OPTIONS
-h, --help
: Print help to standard output and exit with status 0. No window is opened.

-V, --version
: Print the program name and version to standard output and exit with status 0.

--check-sandbox
: A self-test of the page helper's confinement (see **SECURITY CONSIDERATIONS**). Applies the same restrictions the helper uses, then tries to open **/etc/passwd** and to create a socket, prints one line to standard output and exits. It opens no window, reads no document and needs no display. It is recognised only when it is the sole argument. Output format: **landlock level N; /etc/passwd cannot be opened|can be opened; sockets refused|allowed**, where N is 0 (Landlock not available or refused, files not restricted), 1 (files restricted) or 2 (files and TCP restricted). Exit status: 0 files confined and sockets refused; 1 the check failed (sockets allowed, or Landlock reports active but **/etc/passwd** could be opened); 2 internal error; 77 Landlock is unavailable on this kernel (sockets are still refused, so the helper is partly confined; 77 follows the "skipped" convention of test frameworks).

--render-helper
: Internal. Runs the program as the page-drawing helper: it reads requests on standard input, writes pixels on standard output and exits when its input ends. It is started by dkde-pdf itself, and is recognised only when it is the sole argument. Do not run it by hand: it expects a binary protocol, and its input and output are not a stable interface.

Other options are rejected: the message **dkde-pdf: unknown option '--x'** and a hint go to standard error and the exit status is 2. Options of the Glib and GTK toolkits whose names begin **--gapplication-**, **--gtk-**, **--gdk-** or **--g-fatal-** are passed to the toolkit.

The options **--redo-ocr**, **--pages**, **--output-type** and **--optimize** do not belong to dkde-pdf. They are arguments dkde-pdf passes to the external program **ocrmypdf** (see **OCR**) and cannot be given to dkde-pdf itself.

# OPERANDS
FILE | URI
: A PDF, ebook or comic to open, as a path or a **file://** URI. May be repeated; each opens in its own tab. The type is decided by the first bytes of the file, not by its name: a file starting with **PK\\003\\004** (ZIP: EPUB, DAISY, zipped FictionBook, CBZ), **BOOKMOBI** at offset 60 (MOBI, AZW3), the 7z signature (CB7), **Rar!** (CBR), a tar header (CBT) or an XML document whose root is **FictionBook** is opened as a book; anything else is opened as a PDF. Operands that are not files, are unreadable or are not documents produce an error dialog, not a status code.

# THE WINDOW
A menu bar (**File**, **Edit**, **Annotate**, **View**, **Go**), a toolbar (page number box, **Highlight**, **Underline** and **Strike out** buttons, zoom, search box), the tabs, and a status line that reports what part of a page could not be shown and what the last action did.

**File**

| Item | Shortcut | Effect |
|---|---|---|
| New Tab | Ctrl+T | An empty tab with the recent-documents list |
| Open | Ctrl+O | Choose a file to open in a tab |
| Open Recent | | Documents from the desktop's shared recent list |
| Save | Ctrl+S | Write the document back to its own file (PDFs only) |
| Save As | Ctrl+Shift+S | Write a copy under another name (PDFs only) |
| Organise Pages | | The page organiser (see **ORGANISING PAGES**) |
| Signatures | | Report on the document's digital signatures |
| Print | Ctrl+P | Print through DKDE's own print window |
| Recognise Text (OCR) | | Make scanned pages searchable (see **OCR**) |
| Reload | F5 | Read the file again; asks first when changes would be lost |
| Close Tab | Ctrl+W | Close the tab; asks when there are unsaved changes |
| Exit | Ctrl+Q | Close the window; asks about every tab with unsaved changes |

**Edit**: Undo (**Ctrl+Z**), Copy (**Ctrl+C**), Copy page text, Select all on page (**Ctrl+A**), Find (**Ctrl+F**), Find Next (**F3**), Find Previous (**Shift+F3**).

**Annotate**: Highlight (**Ctrl+H**), Underline (**Ctrl+U**), Strike out, Add note (**Ctrl+M**), Draw (freehand), Text Box, Annotation Colour, Add bookmark here (**Ctrl+D**), Stamp or Watermark, Reset Form, Flatten Form.

**View**: Zoom In (**Ctrl+Plus**), Zoom Out (**Ctrl+Minus**), Actual size (**Ctrl+0**), Fit width, Fit page, Rotate Left (**Ctrl+Left**), Rotate Right (**Ctrl+Right**), Two Pages, First Page Alone, Sidebar (**F9**), Night Mode, Full Screen (**F11**), Presentation (**Ctrl+Shift+P**), Show form fields, Next Tab (**Ctrl+Page Down**), Previous Tab (**Ctrl+Page Up**).

**Go**: First page (**Home**), Previous page (**Alt+Left**), Next page (**Alt+Right**), Last page (**End**).

**Escape** ends a drawing tool, and leaves full screen or presentation mode. In presentation mode Space, Page Down, Right, Down and Enter go to the next page; Backspace, Page Up, Left and Up go back; Home and End jump to the ends.

The sidebar (**F9**) shows the document's bookmarks (outline) and, for documents without any, page thumbnails. A document that has bookmarks opens with them showing. Rotation, zoom, fit mode and the position in the document are remembered for each file (see **FILES**).

# READING AND SEARCHING
Documents open fitted to the width of the window. The mouse wheel scrolls; zoom with the toolbar, the menu or **Ctrl+Plus**, **Ctrl+Minus**, **Ctrl+0**. Search (**Ctrl+F**, or type in the search box and press Enter) highlights every match and **F3**/**Shift+F3** move between them. Text is selected with the mouse (a double click selects a word, a triple click a line), copied with **Ctrl+C**, and **Select all on page** and **Copy page text** work on one page at a time; a selection cannot span pages. Pages that carry no text (scans) cannot be searched or selected until OCR has been run.

Links: the pointer turns into a hand over a link and a tooltip shows where it goes. A link within the file goes there. A web (**http**, **https**) or email (**mailto**) link is shown in full and opened with the desktop's handler only if you agree in a question dialog. Nothing else is opened: not **file:** or other schemes, not links to other files, not actions that run something. Addresses that contain spaces or non-ASCII characters are refused. Dragging over a link still selects its text.

An encrypted PDF asks for its password in a dialog. Only password-protected documents the underlying library can decrypt open; others show **This document uses encryption that is not supported.** The password is wiped from memory after use. Encrypted documents can be read and printed but not edited in place.

**Print** uses DKDE's own print window (any printer, or print to a PDF file, with copies, collate, page ranges, sides and colour). Pages are drawn by the page helper as pictures at up to four times the paper resolution (bounded to about 3000 pixels on a side) and placed on the paper, scaled to fit. Printing therefore does not produce a vector PDF and large pages print as bitmaps. Print settings are remembered until the program exits.

# MARKING UP A DOCUMENT
Text can be highlighted (**Ctrl+H**), underlined (**Ctrl+U**) or struck out from the toolbar buttons, the **Annotate** menu or the right-click menu (a right click on a word with nothing selected selects that word first). **Draw** lets you drag freehand on a page; **Text Box** lets you drag out a box (or click) and type; **Add note** (**Ctrl+M**) places a sticky note; **Annotation Colour** chooses the colour. A drawing tool stays on until you press **Escape**. Right-click an annotation to **Edit note** (notes) or **Delete annotation**. **Add bookmark here** (**Ctrl+D**) adds an entry to the document's outline at the current position; bookmarks you added can be removed from the sidebar. The status line says what is expected next.

**Forms.** Form fields are tinted (**View > Show form fields** toggles the tint). Click a field to fill it in: text fields open a small editor (Enter or a click elsewhere keeps the text, **Escape** drops it), check boxes and radio buttons toggle, choice fields show a menu, and a list that takes several entries offers a tick box for each. Right-click a field and choose **Reset this field** to give it its default value; **Annotate > Reset Form** does that to every fillable field as a single undoable change. **Annotate > Flatten Form** makes the filled-in values part of the page content so they can no longer be edited; signature fields, hidden fields and a few other kinds stay. Flattening is **not redaction**: the file still contains the earlier revision with the fields and values, which anyone can recover from the saved file.

Filled form fields and text boxes use Helvetica for Western European text. For other characters an installed TrueType font that covers the whole text of the field is found through fontconfig and the part used is embedded. **.otf** fonts with CFF outlines and **.ttc** collections are not used; when no font fits, the change is refused with a message. Hebrew, Arabic and Indic scripts are stored correctly but drawn without shaping or right-to-left layout, and the status line warns about it. In a list box with entries no font covers those entries show as **?**. Signature fields are not filled. XFA forms are not supported.

**Stamps and watermarks.** **Annotate > Stamp or Watermark** draws a line of text diagonally across pages, or a picture (PNG, JPEG and other common kinds, such as a logo or a scanned signature) at one of nine places, on the pages you name (for example **1-3, 5**; empty means all), with the opacity you choose, over the page or behind it (a scanned page hides what is behind it). It is written like any other edit and can be undone. A stamp is not protection (it can be taken out again) and a picture of a signature signs nothing.

# WHAT IS WRITTEN WHEN YOU SAVE
This is the central safety property of the editor: **edits are appended; nothing is rewritten.**

Every edit (annotation, bookmark, form value, stamp, flatten, reset) is made as a PDF **incremental update**: new and changed objects, a new cross-reference section and a new trailer are appended after the file's existing bytes. The document is then read again from the longer data, so what you see is exactly what a saved file would contain. The original bytes are never modified and other PDF programs show your additions as standard annotations, outline entries and field values.

```text
  file as opened            after 3 edits                 on Undo (Ctrl+Z)
 +----------------+       +----------------+            +----------------+
 | original bytes |       | original bytes |            | original bytes |
 +----------------+       +----------------+            +----------------+
                          | update 1       |  <- lengths | update 1       |
                          | update 2       |    of the   | update 2       |
                          | update 3       |    file are +----------------+
                          +----------------+    kept       (cut back to the
                                                             length before 3)
```

Undo (**Ctrl+Z**) cuts the file back to its length before the last edit. The history holds the last 50 edits; older edits become permanent while the program is running. Undo continues to work after a save (undoing past the saved version marks the document as changed again) and until the tab is closed or the file is reloaded. **Reload** and closing a tab discard unsaved changes, and ask first.

**Save** (**Ctrl+S**) writes the whole current byte stream to the file it came from by creating a temporary file in the same folder and renaming it into place, so a crash or power cut leaves either the old or the new file, and the file's permissions are kept. A symbolic link is followed and the file it points to is replaced. Before writing, the program checks that the file has not changed on disk since it was opened or last saved; if it has, saving is refused with a message and you should use **Save As** or reload. It also refuses to write a file that is open in another tab with unsaved changes. **Save As** writes the same bytes to another name. A file's size therefore only grows with each saved session; this program does not compact or optimise it (use a PDF tool for that). If the PDF was damaged and had to be repaired when opened, or is encrypted, it cannot be edited in place and the status line says so; it can still be read, printed and organised into a new file (not encrypted ones).

**Signed files.** When a document contains a signature or certification, the first edit asks for permission (**This file is signed**). What you add is placed after the signature, so programs that check signatures report that the file changed after it was signed, and a certified document may be called broken. Keep the original and save changes under another name. After you choose **Allow Changes** you must ask for the change again.

**OCR** replaces the whole document with the file OCRmyPDF produced (a complete rewrite by that program), clears the Undo history, and leaves the result unsaved until you save (see **OCR**). **Organise Pages** never changes the open file; it makes a new file (see **ORGANISING PAGES**).

# ORGANISING PAGES
**File > Organise Pages** lists the pages with a preview of the selected one. Select pages (Ctrl or Shift for several) to move up or down, rotate left or right, or delete them; add a blank page or the pages of other PDFs; then save all pages, only the selected ones, or split them into parts of a set number of pages (**name-1.pdf**, **name-2.pdf** and so on). At most 5000 pages are listed.

The result is always a **new file**, written by assembling the chosen pages into a fresh PDF (a full rewrite, not an incremental update). It cannot be written over a file the pages come from (**That file is one the pages come from**), and when splitting, nothing is written if any part's name already exists (**A file with the name of one of the parts exists already. Nothing was written**). The title, author, subject and keywords of the open file are carried over. Other document properties and metadata, page labels, attachments, accessibility structure, scripts, signatures (the appearance of a signature is copied, so the new file can look signed when it is not), links to other files, and bookmarks that do not lead to a copied page are not copied. Pages of one source placed in more than one piece lose links between the pieces, and a form field shared by them becomes two. Encrypted files cannot be used (**Encrypted files cannot be used**: the new file would not be protected).

**Leaving a page out is not redaction.** Pictures or fonts a deleted page shares with kept pages, and a form value shown on several pages, can still be in the new file. The program has no redaction feature; to remove sensitive content permanently use a dedicated redaction tool and check the result.

# SIGNATURES
**File > Signatures** shows a text report about the signatures of the open PDF; nothing is written. The program never says a signature is "valid". It reports separately: whether the signed bytes are unchanged, who signed (a claim anyone can write into a file), whether the certificate was revoked (reported as not checked: nothing is fetched from the network), and what was changed after signing. Who signed is checked only against certificates **you** place in the trust folder (see **FILES**); a certificate carried by the file itself is never trusted, and with no trust folder the signer is reported as not checked. Files larger than 512 MiB are not checked, because each signature opens and hashes the file again. The check runs on a separate thread.

# EBOOKS AND COMICS
EPUB, MOBI, AZW3, FictionBook 2 and DAISY books and comic archives (CBZ, CBT, CB7) open in a tab. CBR (RAR) comics are supported in the source tree and build configuration of this version but are **unreleased**: they are not in releases up to 0.3.9-rc32. The table of contents is at the side (**F9**). A page fills the window: the arrow keys, **Page Up**, **Page Down**, **Space** (**Shift+Space** goes back), **Enter** and the wheel turn pages, and **Ctrl+Plus**, **Ctrl+Minus** and **Ctrl+0** change the text size (or the picture size for a comic). The page box counts the pages of the current chapter; the status line names the chapter. A click on a link follows it (**Backspace** goes back) and a footnote pops up where it is called for. Text can be selected and copied and searched through the whole book (ASCII letters match in either case; at most 2000 matches). Each book opens where it was left, and **View > Night Mode** applies. A comic's page is its picture, as large as the window allows, without margins. Files larger than 512 MiB are not opened.

Limits: books cannot be marked up or printed (**Ebooks cannot be marked up yet.**). The reader's serif, sans or fixed-width font is used, not the book's own. There is no right-to-left layout and no fallback font, so Hebrew, Arabic and some other scripts show as boxes or in the wrong order. Tables are only spaced apart, SVG pictures show their description, and books protected by DRM do not open (**This book is protected (DRM), or is a kind of ebook that is not supported.**). Documents are held in memory.

# OCR
**File > Recognise Text (OCR)** finds pages that are pictures of text (fewer than 200 visible characters) and has the external program **ocrmypdf** (which runs Tesseract) put an invisible text layer on them, so they can be searched and copied. It needs the packages **ocrmypdf** and Tesseract language data to be installed; without **ocrmypdf** in the search path the program says to install the package **ocrmypdf**. Nothing else in dkde-pdf needs them.

dkde-pdf writes the document as it is now (unsaved changes included) to a private temporary folder (**dkde-ocr-XXXXXX** from the system temporary directory) and runs **ocrmypdf --redo-ocr --pages LIST --output-type pdf --optimize 0 -l LANGS -q IN OUT** with the argument vector built by the program (no shell). **--redo-ocr** keeps text a page already has and recognises the rest, **--optimize 0** leaves pictures unchanged. The languages are the one matching your locale (**LC_ALL**, **LC_MESSAGES** or **LANG**) when Tesseract has its data, plus English, otherwise English only. When it finishes the result replaces the open document as an **unsaved** change: saving keeps it, closing or reloading drops it, and Undo cannot step back over it. Encrypted documents must be saved unencrypted first. If you change the document while OCR runs, the result is refused (**The document changed while its text was being recognised**). Recognition of a large file can take minutes and uses a lot of memory and processor time in the ocrmypdf process.

# EXIT STATUS
| Status | Meaning |
|---|---|
| 0 | Normal exit (window closed), **--help**, **--version**, or **--check-sandbox** success |
| 1 | **--check-sandbox** failed; or a nonzero status from the toolkit's application run (not verified in detail) |
| 2 | An unknown option was given (message on standard error); **--check-sandbox** internal error |
| 77 | **--check-sandbox** only: Landlock unavailable |

Failure to open a document is reported in a dialog and does not change the exit status.

# ENVIRONMENT
LC_ALL, LC_MESSAGES, LANG
: Select the OCR languages (see **OCR**) and the interface language.

XDG_STATE_HOME
: Where remembered document positions are kept (default **~/.local/state**).

XDG_DATA_HOME, XDG_DATA_DIRS
: The user data folder holds the signature trust folder; the data directories hold the shared style sheet.

XDG_CONFIG_HOME
: Location of the shared appearance settings (see **FILES**).

HOME
: Used to find the user's font folders (read by the page helper) and defaults for the above.

PATH
: Searched for **ocrmypdf** and **tesseract**.

DKDE_LOG, DKDE_LOG_FILE
: Logging level (**debug**, **info**, **warn**, **error**; default **warn**) and an extra log file (**auto** means **$XDG_STATE_HOME/dkde/dkde-pdf.log**). The helper's one-time notice that Landlock is missing is logged here.

DKDE_PDF_LOG
: When set (any value) the renderer's notes about what it could not draw are logged as warnings. Useful with **DKDE_LOG_FILE** to see which features a page used.

DKDE_EXIT_AFTER_MS
: Test aid: quit normally after this many milliseconds.

DKDE_DEBUG_SEARCH
: Developer aid: run this search as soon as a document opens.

# FILES
**$XDG_STATE_HOME/dkde/pdf-places** (default **~/.local/state/dkde/pdf-places**)
: Where each document was left: one line per document, **page TAB fit TAB zoom TAB path**, most recently closed first, at most 500 documents. Written atomically. A path containing a newline is not remembered. For books the page number holds the chapter and position, and the zoom is the text size. Delete the file to forget all positions.

**$XDG_DATA_HOME/dkde/pdf-trust/** (default **~/.local/share/dkde/pdf-trust/**)
: Certificates you trust to identify signers, one or more per file, in DER or PEM form (at most 256 files of up to 1 MiB each are read). The sub-folder **time-stamps/** holds certificates trusted for time stamps. The program never adds anything to these folders.

**$XDG_DATA_DIRS/dkde/style.css**
: The stylesheet shared by every DKDE program. Anything in it can be overridden in **~/.config/dkde/style.css**. When run from a build or install tree, **PROGRAM DIRECTORY/../share/dkde** is searched first.

**~/.config/dkde/dkde.toml**
: Shared appearance (dark mode, accent colour, font); see dkde.toml(5). dkde-pdf has no settings file of its own.

**/proc/self/exe**
: Read to start the page helper.

The desktop's recent-documents list (shared with Files and other programs) is read and updated when a document opens.

# CONFIGURATION
There are no configuration keys specific to dkde-pdf. Appearance follows the shared **dkde.toml** (see dkde.toml(5)). Zoom, fit, position and Night Mode of a document are runtime state; only the position (page, fit mode, zoom) is stored in **pdf-places**.

# EXAMPLES
Open two documents in tabs:
```text
dkde-pdf report.pdf notes.epub
```

Open a file whose name begins with a dash (the **--** ends option processing):
```text
dkde-pdf -- -odd-name.pdf
```

Open by URI (spaces are written as **%20**):
```text
dkde-pdf 'file:///home/user/My%20Documents/form.pdf'
```

Check that the page helper is confined on this machine:
```text
dkde-pdf --check-sandbox; echo "status $?"
```
Example output on a kernel with Landlock ABI 4 or later: **landlock level 2; /etc/passwd cannot be opened; sockets refused**, status 0.

Make scanned pages searchable (needs the **ocrmypdf** package): open the file, choose **File > Recognise Text (OCR)**, wait for the status line to say it finished, then **Ctrl+S**, or **Ctrl+Shift+S** to keep the original and write a copy.

Keep the original and still annotate: open it, make the edits, then **Ctrl+Shift+S** and choose a new name. The original file is untouched.

Split a long file into parts of ten pages (the open file is unchanged): **File > Organise Pages**, set **Pages per part** to 10, **Split...**, choose the base name. Files **name-1.pdf**, **name-2.pdf**, ... are created.

# DIAGNOSTICS
Messages appear in dialogs or on the status line, not on standard error (except toolkit and log output).

**This is not a PDF document, or it is damaged.**
: The file is not a PDF or its structure could not be read. Try another viewer, or check the download.

**The file cannot be read.** / **The file cannot be read, or it is too large.**
: Permission problem, an unreadable path, or a book over 512 MiB.

**This document uses encryption that is not supported.**
: The security handler or algorithm is not implemented. Remove the protection with another tool if you are entitled to.

**This file cannot be edited in place (it is encrypted or was damaged); you can still read it.**
: Edits would need an incremental update, which is unsafe on such files. Use **Organise Pages** on a damaged but unencrypted file to make a clean copy.

**This file is signed**
: See **WHAT IS WRITTEN WHEN YOU SAVE**.

**The file has changed on disk since it was opened here...**
: Another program wrote the file. Use **Save As**, or reload and redo the changes.

**No installed font that can be embedded in a PDF has all of these characters.**
: Install a TrueType (**.ttf**) font that covers the text.

**Text recognition is not installed**
: Install **ocrmypdf** and Tesseract data. **OCRmyPDF could not be started.** means the program was found but could not run.

**This book is protected (DRM), or is a kind of ebook that is not supported.**
: Copy-protected books cannot be read.

A page that cannot be drawn is left blank and **page N not drawn: the page helper did not answer** is logged (the helper crashed, was killed after 30 seconds on one page, or could not be started). The rest of the program continues.

# SECURITY CONSIDERATIONS
A PDF or ebook is untrusted input: its fonts, pictures and drawing programs go through hand-written parsers and C decoders (stb, OpenJPEG, jbig2dec). dkde-pdf therefore draws pages in a **separate helper process**, the same executable started with **--render-helper**, which is given the file's bytes and nothing else.

```text
  dkde-pdf (window, document structure,        dkde-pdf --render-helper
   text, forms, signatures, OCR launcher)       (confined)
  +--------------------------------+          +--------------------------+
  | session: edits, search, forms  |  bytes   | decode fonts, pictures,  |
  |                                |--------->| draw the page            |
  | paints the pixels it receives  |<---------|                          |
  +--------------------------------+  pixels  | Landlock: only fonts and |
        | spawns (OCR only)                    | system libraries, read-  |
        v                                      | only; no new privileges; |
  ocrmypdf -> tesseract (not confined)         | seccomp: no sockets;     |
                                               | limits: 3 GiB memory,    |
                                               | 300 s CPU, 64 files, no  |
                                               | new processes; 30 s per  |
                                               | page, then killed        |
                                               +--------------------------+
```

The helper communicates over its standard input and output with a native-endian binary protocol; the reply carries the pixels and the list of things that could not be drawn. Landlock confines file access to the font folders and system library folders (**/usr/share/fonts**, **/usr/local/share/fonts**, **/usr/share/X11/fonts**, **/usr/share/fontconfig**, **/etc/fonts**, **/var/cache/fontconfig**, **/usr/lib**, **/usr/lib64**, **/lib**, **/lib64**, and the user's **.fonts**, **.local/share/fonts**, **.cache/fontconfig**, **.config/fontconfig**), read-only; where the kernel's Landlock ABI is 4 or more TCP bind and connect are also refused. A seccomp filter refuses every socket call, and io_uring (which could open sockets without them), ptrace and the calls that read another process's memory, and every way of sending a signal, with an error whatever the Landlock level, and kills the helper if it runs under a foreign system call ABI. Where Landlock is missing the helper still runs, limited by the filter and resource limits but not shut away from files, and says so once in the log; use **--check-sandbox** to see the level on a machine. A page that takes more than 30 seconds gets the helper killed (the window never freezes). Pictures are limited to 16384 pixels on a side and 128 megapixels; a page that would be larger on screen (high zoom, a large sheet, a scaled screen) is drawn with fewer pixels and enlarged.

The helper also lays out the text of a page for **Find** and for the scan for pages without text that **Recognise Text** begins with; both run on a thread of their own, a page that hangs the helper costs its 30 seconds on that thread (the window goes on), and a new search or closing the tab cancels them. The matches of the first pages found are kept, so showing them needs no layout in the window's process.

Not confined: parsing of the document structure (cross-reference tables, objects, outlines, annotations, form fields), the text layout of a page for selecting and copying (one page at a time, as it is asked for), ebooks (opening, chapters, Find), signature checking and the OCR program all run in the dkde-pdf process or, for OCR, in **ocrmypdf** and **tesseract**, which are ordinary processes with your rights. The sandbox covers page drawing and the text layout for Find and the OCR scan. A hostile PDF can still make the main process use a lot of memory or time. dkde-pdf never executes scripts or JavaScript in PDFs, never runs actions, and never opens links without asking and never opens anything but web and mail addresses.

Signing and trust: only certificates you place in the trust folder are ever trusted. A report is information, not a guarantee. Redaction is not provided: **Flatten Form**, deleting pages in the organiser and stamps do not remove data from the file and must not be used to hide secrets. Saved files keep the whole earlier history of incremental updates, so text you "deleted" by annotation or flattening may be recoverable from the file; to share a document without its revision history use **Organise Pages** to create a new file (but see its limits).

The password of an encrypted PDF is held only in memory and wiped after use. It is not stored or logged.

# PRIVACY
No network access is made by the program. Opened documents are added to the desktop's shared recent-files list and their paths and positions are recorded in **pdf-places**. Links to the web are opened only after you agree, by the desktop's handler. OCR runs locally.

# RESOURCE USAGE
The whole document is held in memory (the file's bytes plus decoded structures); each edit appends data and the undo history keeps only lengths. Rendered pages are cached as pictures per tab. The helper's address space is limited to 3 GiB. Books are copied into memory (the limit is 512 MiB per file). OCR runs a separate heavy process.

# CONCURRENCY AND ATOMICITY
Saves are atomic (temporary file plus rename). Two windows saving the same file are detected by the modification check only if the file changed between their reads; keep one editor per file. The OCR job and the signature check run in the background while the window stays responsive. Closing a tab during OCR abandons the job and cleans up its temporary folder.

# SIGNALS
The program installs no signal handlers of its own (none found in the source). A SIGTERM or SIGINT therefore takes the default action; whether unsaved changes are offered for saving was not verified, so save before sending one. The page helper is killed with SIGKILL when its owner stops it, and exits by itself when its input closes.

# COMPATIBILITY
Linux with Wayland or X11. The page helper's confinement needs Linux with seccomp (x86-64 and AArch64 filters are provided) and benefits from Landlock (kernel 5.13 or later; network restrictions need ABI 4, kernel 6.7). PDFs are read with pdf-zig 0.14.0 and drawn with pdfrender-zig 0.3.0-rc.9 (cairo); ebooks are read with ebook-zig 0.1.0-rc.9. Output PDFs use standard annotations (highlight, underline, strike-out, note, ink and free-text types), outline entries and form field values. Saved changes follow the PDF incremental-update model.

# LIMITATIONS
- Edits only in unencrypted, undamaged files; selection works on one page at a time.
- Annotating books and comics, printing them, and form filling in XFA forms are not supported.
- No redaction, no optimisation, no signing, no editing of existing page text or images.
- Complex scripts: no shaping or right-to-left layout in forms, text boxes or books.
- Print is raster, not vector.
- Undo holds 50 edits; OCR and reload cannot be undone.
- Reload and close discard unsaved work.

# TROUBLESHOOTING
The page is blank or shows boxes where pictures should be: the helper may have failed. Run **dkde-pdf --check-sandbox**, then start the program with **DKDE_LOG=debug DKDE_LOG_FILE=auto** and look in **~/.local/state/dkde/dkde-pdf.log** for **the page helper could not be started** or **page N not drawn**. The status line also says when part of a page could not be shown.

A document opens on the wrong page: delete or edit **~/.local/state/dkde/pdf-places**.

Save is refused: read the message. A changed file on disk, a file open elsewhere with unsaved changes, a read-only target or a signed document needs the action it describes.

OCR does nothing: confirm that **ocrmypdf --version** and **tesseract --list-langs** work in a terminal.

Searching finds nothing in a scanned document: the pages have no text; run OCR.

# SEE ALSO
dkde-view(1), dkde-pdfcheck(1), dkde-snip(1), dkde-help(1), dkde.toml(5), ocrmypdf(1), tesseract(1)

# AUTHOR
DKDE project contributors.

# COPYRIGHT
Copyright the DKDE contributors. SPDX-License-Identifier: GPL-2.0-or-later.

# AVAILABILITY
Source code and releases: https://github.com/BearzRobotics/dkde

Issue tracker: https://github.com/BearzRobotics/dkde/issues

# VERSION
This manual describes dkde-pdf 0.3.9-rc32 plus the unreleased changes of the working tree (CBR comics). It is updated with each release.
