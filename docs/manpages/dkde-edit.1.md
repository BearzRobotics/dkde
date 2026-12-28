% DKDE-EDIT(1) Version 0.3.9-rc31 | DKDE Manual
% DKDE contributors
% 2026-12-13

# NAME
dkde-edit - text editor (notepad, source code, tabs, find and replace, encodings)

# SYNOPSIS
dkde-edit [-h | --help] [-V | --version]

dkde-edit [--] [FILE...]

# DESCRIPTION
dkde-edit is a text editor. It starts as simple as Notepad and offers what gedit, GNOME Text Editor and Kate do when it is wanted. Each FILE opens in a tab; without an operand the tabs of the last session come back (see **restore-session**).

Files keep their format: text in UTF-8, UTF-16 (with a byte-order mark), Windows-1252 or ISO-8859-1, with Unix, Windows or classic Mac line endings, is saved back the same way unless it is changed in the status bar. The status bar's encoding menu has two lists: **Save as** keeps the text and writes it in that encoding; **Read again as** opens the file again in that encoding (for text that shows the wrong letters; unsaved changes must be saved or discarded first, and UTF-8 is refused for a file that is not valid UTF-8). A file with mixed line endings is saved with the style of its first line end. Saving keeps the file's permissions, writes through a symbolic link to its target (also one that leads nowhere yet: the file it names is made), and puts the new text on disk before the old file is replaced. A file whose folder you may not write to, but that you may write, is rewritten in place, with a copy of the new text kept beside it as *name*.dkde-saving until that has worked; if a save fails, the message says where such a copy is. A tab takes the new name of a Save As only when the file has been written. A file that is read-only, or that you may not change, is not replaced: dkde-edit offers Save As or **Save as Administrator** (your password, through sudo). When another program changes an open file, a bar above the text offers to reload it (the file is then read again and its encoding detected again); when it deletes the file, the bar offers to keep your text (**Save** writes it again), and a file that appears meanwhile is not replaced without asking. A file larger than 64 MB is asked about before it is read; one on a network share that does not answer is reported after a few seconds instead of freezing the window (saving to such a share is refused the same way, and the text stays in the tab), and a tab on such a share is kept for the next start.

When GtkSourceView 5 is installed (the library gedit and GNOME Text Editor use) the editor also shows line numbers, syntax colours for some 180 languages, matching brackets, the current line, a right margin, spaces and tabs, and an overview map, and it indents automatically, completes words from the text and prints with colours. With libspelling it checks spelling as you type (Tools > Check Spelling). Without them it is a plain editor.

Find (**Ctrl+F**) and Find and Replace (**Ctrl+H**) highlight every match and count them, optionally matching case, whole words or a regular expression (replacements may use \\1; **Replace All** also replaces empty matches, so a pattern **^** with the replacement **> ** quotes every line; a replacement with an invalid escape such as **C:\\dir** is refused; **Whole words** need a word edge only where the text itself ends in a letter, digit or underscore, so **foo(** can be found as a whole word). **Ctrl+Shift+F** searches every file in a folder (with grep: its **-E** pattern syntax is POSIX extended, not the Perl-style one of Find, so a pattern can mean something else in the two; the search text is passed whole even if it starts with **--**). **Ctrl+I** or **Ctrl+L** goes to a line ("120" or "120:8").

Line commands: duplicate (**Ctrl+Shift+D**), delete (**Ctrl+Shift+K**), move up or down (**Alt+Up**, **Alt+Down**), comment or uncomment (**Ctrl+/**), indent (**Ctrl+]**, **Ctrl+[**), join (**Ctrl+J**), sort, and change case. **Ctrl+Alt+Up** and **Ctrl+Alt+Down** add cursors above and below, and **Alt+click** adds one anywhere; typing, deleting and pasting then happen at every cursor until **Escape**.

Writing helpers: typing **(**, **[**, **{**, a quote or a backtick types its partner too and leaves the cursor between them; typing the closing one in front of it steps over it, Backspace between a pair removes both, and with text selected a typed bracket or quote wraps it. Thin lines show each indent step, a line above the text names the function, type or Markdown section the first visible line is in, and the matching bracket is highlighted (**Ctrl+Shift+\\** jumps to it). The **Edit > Transform Selection** menu converts the selection (or the whole text) to or from Base64, URL coding, string escapes and HTML entities, changes the indentation between tabs and spaces, and trims trailing spaces, reverses lines or removes duplicate lines. **Edit > Compare** shows what changed against the file on disk, or against another tab, as a diff in a new tab.

**Find in Files** has a second row: type a replacement and press **Replace in Files…** to see every change as a diff first. Nothing is written until you press Replace; a file that has changed on disk since the search, or that is open with unsaved changes, or that is read-only, is left alone and counted in the message. Files that are not UTF-8 or too large are not changed, and the review says how many. Open files that were written are reloaded.

**Code folding**: **View > Fold at Cursor** hides the more-indented lines under a line (for Markdown, the section under a heading) and leaves a small box that opens it again when clicked; the cursor moving into hidden text opens it. **Bookmarks** (**Search** menu) mark lines to step between. **Snippets**: the built-in ones (fn, if, for, while, test, main, todo, lorem, shebang) work in files with a language set; write your own in **~/.config/dkde/edit-snippets.txt** as blocks headed **[trigger]**, with **${1:default}** or **$1** for places to fill in, **$0** for where the cursor ends and **$$** for a dollar sign. A **macro** records the keys typed and the menu commands used (Tools > Record Macro), plays them again (Play Macro), or plays them down the rest of the file, stopping when a round gets no nearer to the end. **View > Markdown Preview** shows the rendered text beside a Markdown file (headings, lists, quotes, code, bold, italic, links; not tables). **Git**: the branch shows in the status bar and bars in the margin mark lines added, changed or removed compared with the copy git has staged (the index), when the file is in a git repository (git must be installed; **View > Git Changes in the Margin** turns it off).

**.editorconfig** files are read for each file (from its folder upward, until one says **root = true**): **indent_style**, **indent_size**, **tab_width**, **end_of_line**, **trim_trailing_whitespace** and **insert_final_newline** apply to that tab; the line ending, trimming and final newline are applied when the file is saved. Choosing a width or tabs/spaces by hand in the status bar wins for that tab.

Language servers are optional. For a language with a key `lsp-LANGUAGE` in the `[edit]` group of **edit.toml**(5), for
example `lsp-zig = "zls"` (LANGUAGE is the GtkSourceView language id), the editor starts that program when such a file
is opened and shows its errors and warnings as wavy underlines with a count in the status bar. Nothing is started unless
a key is set.

**F9** shows a folder tree beside the text. View > Split View shows the file twice. **Ctrl+`** shows a terminal below the text (the same terminal as dkde-term), started in the folder of the open file. **Ctrl+PageUp** and **Ctrl+PageDown** switch tabs. Files can be dropped on the window to open them, and File > Open Recent lists the ones opened lately; each opens where its cursor was left.

Unsaved text is kept in a draft every few seconds, so after a crash it comes back on the next start. Several editors can run at once. Each keeps its own session, and a new one takes over only those of editors that have ended: all their unsaved text, and the files of the one that wrote last.

Search terms: text editor, notepad, gedit, Kate, code editor, syntax highlighting, find and replace, regular expression, multiple cursors, split view, encoding, line endings, CRLF, recover unsaved text, draft.

# CONVENTIONS
Bold represents literal commands, options, and keywords.
Italic or uppercase placeholders represent values supplied by the user.
[item] means optional; item... means repeatable; a | b means alternatives.
-- ends option processing (see OPERANDS).
Keys such as Ctrl+F are the defaults and are not configurable.

# OPTIONS
**-h**, **--help**
: Print help to standard output and exit with status 0.

**-V**, **--version**
: Print the version to standard output and exit with status 0.

There are no other options; the appearance and behaviour are set in **edit.toml**(5), and many of them from the menus. The strings **--color=never** and **--exclude-dir=** that appear in the source are arguments the editor passes to **grep** for Find in Files, not options of dkde-edit. Any argument starting with **-** that is not a toolkit option of GLib or GTK (**--gtk-\***, **--gdk-\***, **--gapplication-\***, **--g-fatal-\***) ends the run with status 2.

# OPERANDS
FILE...
: Files to open, one tab each, in the order given. A relative name is relative to the current directory of the command. Only files on this computer or on a mounted share can be opened ("Only files on this computer or on a mounted share can be opened."). What happens for a name that does not exist is not verified. Without operands the tabs of the last session return (see **restore-session** in **edit.toml**(5)); how restored tabs combine with FILE operands is not verified. **--** ends the options: everything after it is a file name even if it starts with a dash (**dkde-edit -- -notes.txt**), and **--** itself is not opened as a file. **./-name** also works.

# KEYBOARD
| Keys | Action |
|---|---|
| Ctrl+N or Ctrl+T, Ctrl+O | new tab, open |
| Ctrl+S, Ctrl+Shift+S, Ctrl+Alt+S | save, save as, save all |
| Ctrl+P, Ctrl+W, Ctrl+Q | print, close tab, quit |
| Ctrl+Z, Ctrl+Shift+Z or Ctrl+Y | undo, redo |
| Ctrl+F, Ctrl+H | find, find and replace |
| F3 or Ctrl+G, Ctrl+Shift+G | next match, previous match |
| Ctrl+Shift+F | find in files |
| Ctrl+I or Ctrl+L | go to line ("120" or "120:8"; the column is the one the status bar shows, a tab counting as far as the next tab stop) |
| Ctrl+Shift+D, Ctrl+Shift+K | duplicate line, delete line |
| Alt+Up, Alt+Down | move line up, down |
| Ctrl+/ | comment or uncomment |
| Ctrl+], Ctrl+[ | indent, unindent |
| Ctrl+J | join lines |
| Ctrl+Alt+Up, Ctrl+Alt+Down, Alt+click | add a cursor; Escape ends |
| Ctrl+D | select the next occurrence of the selected text (or the word at the cursor), wrapping around |
| Ctrl+Shift+L | select all occurrences: opens Find and Replace with the word in it, every match marked |
| Ctrl+Shift+O | go to symbol (function, type, heading or section of the file) |
| Ctrl+Shift+P | command palette: every menu command, found by typing a few of its letters |
| Ctrl+Shift+\\ | go to the matching bracket |
| Ctrl+Shift+T | reopen the last closed tab |
| Ctrl+F2, F2, Shift+F2 | toggle a bookmark on the line, next, previous bookmark |
| Ctrl+Shift+[, Ctrl+Shift+] | fold, unfold the block at the cursor |
| Tab | after a snippet word (fn, if, for, ...): expand it; Tab again moves to the next place to fill in |
| Ctrl+Alt+R, Ctrl+Alt+P | start and stop recording a macro, play it |
| Ctrl+Shift+; | insert the date and time |
| F12, Ctrl+Alt+K, F8 | language server: go to definition, documentation at the cursor, next problem |
| F9 | file (folder) panel |
| Ctrl+` | terminal panel |
| Ctrl++ or Ctrl+=, Ctrl+-, Ctrl+0 | zoom in, out, normal |
| Ctrl+PageDown, Ctrl+PageUp (also with Alt) | next, previous tab |

# DRAFTS, SESSIONS AND RECOVERY
```text
  edit text --(1.5 s after a change)--> edit-drafts/<id>   (unsaved text)
                                        edit-sessions/<id>.session (tab list)
  editor ends or crashes -> lock on <id>.lock is released by the kernel
  next start: sessions with no lock holder are taken over (oldest first)
```
Unsaved text is written to a draft 1.5 seconds after a change, and the list of tabs with each cursor position is written with it. After a crash the next editor started takes over the sessions of editors that are no longer running; an editor that is still running is never touched. Saving the file or discarding the changes removes the draft. Only text that changed is written again. If a draft cannot be written (the disk is full) the editor says so, and the tab is not listed as having one. A tab keeps the encoding and line ending chosen in the status bar through a restart. A draft larger than 512 MiB, or a session file larger than 16 MiB, is not restored: it is left where it is and the log names it.

# DESTRUCTIVE OPERATIONS
* **Save** replaces the file on disk with the text in the editor, in its original encoding and line endings, keeping its permissions and writing through a symbolic link to its target. There is no backup file; the previous contents are gone once it is saved (use undo before saving, or version control).
* **Save as Administrator** writes the file with root rights through sudo (**cat >** to the target) after asking for your password. It overwrites a file you could not otherwise change. The text is first written beside the file as *name*.dkde-*XXXXXX* and copied over it only when it is all there; if the copy fails, the message says where the complete text is.
* **Replace All** in Find and Replace, and Sort and change-case commands, change the open text only; they are saved only when you save.
* Closing with unsaved changes asks "Save your changes?" (Cancel, Discard, Save All). Discard drops the text and its draft.

# EXIT STATUS
Status	Meaning
0	Normal exit, and **--help** and **--version**.
2	An option was not recognised (message on standard error).
other	Status of GApplication when it could not start, for example no display.

A failure to create the window is logged ("cannot create the window: ...") and the program ends without a window. Failing to open or save one file is reported in a dialog and does not end the program.

# ENVIRONMENT
DKDE_EDIT_PLAIN
: When set to anything, GtkSourceView is not used even if it is installed: a plain editor without syntax colours and line numbers.

XDG_CONFIG_HOME, XDG_STATE_HOME, XDG_DATA_DIRS, HOME
: Locations of the files below.

DKDE_DATA_DIR
: Read the system defaults from this folder instead of the data directories.

DKDE_LOG, DKDE_LOG_FILE
: Log level (debug, info, warn, error; default warn) and an extra log file ("auto" is $XDG_STATE_HOME/dkde/PROGRAM.log). G_MESSAGES_DEBUG=all shows GLib's own debug messages.

DKDE_DEBUG_MINWIDTH
: Developer switch for window layout tests; not for normal use.

# FILES
~/.config/dkde/edit.toml
: Editor settings (see **edit.toml**(5)); the menus and the status bar write to it. The window size is not stored in it (see **[window-memory]** in **dkde.toml**(5)).

~/.local/state/dkde/edit-sessions/
: Each running editor's open tabs (ID.session) and its lock (ID.lock).

~/.local/state/dkde/edit-drafts/
: Unsaved text of tabs, one file per draft.

~/.local/state/dkde/window-edit
: The size the window was last closed at.

~/.local/state/dkde/edit-places
: Where the cursor was in each file, newest first, at most 1000 files.

$XDG_DATA_DIRS/dkde/style.css
: The stylesheet shared by every DKDE program. Anything in it can be overridden in ~/.config/dkde/style.css.

~/.config/dkde/dkde.toml
: Shared appearance (dark mode, accent colour, font).

~/.config/dkde/term.toml
: Profile of the terminal panel; see **term.toml**(5).

# FIND IN FILES
**Ctrl+Shift+F** runs **grep -rnIZ --color=never** in the chosen folder with **-i** (unless Match Case), **-w** (whole words) and **-E** (regular expression) or **-F** (plain text). Binary files are skipped (**-I**) and the folders .git, .hg, .svn, node_modules, .zig-cache, zig-out, zig-pkg, __pycache__, target and .cache are excluded. grep must be installed; otherwise the panel says "grep could not be started."

# EXAMPLES
Start the editor with the tabs (and unsaved text) of the last session, or with one empty tab when there is none:

```sh
dkde-edit
```

Open files, one tab each, in the order given. Relative names are relative to the folder the command is run in:

```sh
dkde-edit notes.txt src/main.zig
```

A name with spaces must be quoted for your shell; it reaches the editor as one operand:

```sh
dkde-edit "$HOME/Documents/Meeting notes.txt"
```

A file whose name starts with a dash would look like an option and end the run with status 2. Put **--** before it, or give it a path instead:

```sh
dkde-edit -- -draft.txt
```

or

```sh
dkde-edit ./-draft.txt
```

Check the version in a script, and use the exit status:

```sh
dkde-edit --version
dkde-edit --no-such-option; echo "status $?"
```

The second command prints a message on standard error and the status is 2. A normal close of the window returns 0.

Make the editor suit source code: set these keys in *~/.config/dkde/edit.toml* (see **edit.toml**(5)). Only the keys you list change; the menus and status bar write to the same file, so close or reload other editors before editing it by hand:

```toml
[edit]
font = "Monospace 12"
tab-width = 2
insert-spaces = true
right-margin = true
right-margin-column = 100
line-numbers = true
overview-map = true
file-panel = true
```

Open a file in an already running editor's window instead of a new window (needs a session bus, see LIMITATIONS):

```toml
[edit]
open-in-tabs = true
```

Start with no restored tabs, only the files you name. With **restore-session = false** unsaved text still comes back after a crash:

```toml
[edit]
restore-session = false
```

Run a plain editor without syntax colours, for example to compare behaviour or on a slow machine. **DKDE_EDIT_PLAIN** set to any value turns GtkSourceView off for that run:

```sh
DKDE_EDIT_PLAIN=1 dkde-edit notes.txt
```

Find a word in every file of a project: open any file of it, press **Ctrl+Shift+F**, choose the folder and type the text. The editor runs **grep** for you (see FIND IN FILES).

**Warning:** Save replaces the file with no backup, and **Save as Administrator** overwrites a file you could not otherwise change, through sudo. Read DESTRUCTIVE OPERATIONS before using either on important files.

# DIAGNOSTICS
"Cannot open the file: It is not a text file."
: The file contains zero bytes and is not UTF-16. Open it in dkde-hex(1).

"Cannot open the file: It could not be read as text in that encoding."
: Conversion failed (the file is not valid in the encoding chosen with Read again as).

"Cannot open the file: It is larger than 512 MB."
: Larger files are refused; up to that size, files over 64 MB are asked about first.

"Cannot open the file: The place does not answer."
: A network share did not answer within four seconds.

"Cannot save in this encoding"
: The text holds characters the file's encoding cannot store; choose Save as UTF-8 or Cancel.

"Cannot save the file"
: Read-only file or folder: choose Save As or Save as Administrator. Other reasons are named: the disk is full, the file is in use or a mount point.

# SECURITY
Files are never interpreted as shell text. Git integration runs **git** in the folder of an opened file, only to read the staged copy and the branch name, with the repository's file-system monitor, filters and diff drivers kept from running. A language server named in **edit.toml**(5) is started when a file of its language is opened; it reads the project, and many servers run the project's build scripts or plugins, so set one only if you trust the folders you open. Save as Administrator passes your password to sudo's standard input only. The terminal panel runs your shell as you.

# LIMITATIONS
* Local files only (or shares mounted into the filesystem).
* Several editors may run; only with **open-in-tabs = true** and a session bus does a second start hand its files to the first. Without a session bus every start is its own window.
* Syntax colours, line numbers, overview map and the other extras need GtkSourceView 5; spell checking needs libspelling.

# SEE ALSO
**edit.toml**(5), **term.toml**(5), dkde-files(1), dkde-hex(1), dkde-help(1)

# VERSION
Describes dkde-edit from DKDE 0.3.9-rc31 plus unreleased work. Licence GPL-2.0-or-later. Project: https://github.com/BearzRobotics/dkde
