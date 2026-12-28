% DKDE-CHARMAP(1) Version 0.3.9-rc32 | DKDE Manual
% dkde
% 2026

# NAME
dkde-charmap - character map: browse, search and copy Unicode characters, symbols and private-use glyphs (special characters, emoji, accents)

# SYNOPSIS
dkde-charmap [-h | --help] [-V | --version]

dkde-charmap

# DESCRIPTION
dkde-charmap is the place to find a character that is not on the keyboard: an accented letter, a Greek or mathematical symbol, an arrow, a currency sign, a box-drawing character, an emoji, and so on. It lists every assigned Unicode character block by block, finds characters by name, by the character itself or by code point, lets you collect several characters in a text field and copies that text to the clipboard for pasting into any program.

It takes no operands and no options other than **--help** and **--version**; any operand is ignored. Each launch opens its own window.

Typical steps: choose a block in the block drop-down (for example **Greek and Coptic**) or type words in the search box; click the characters wanted (each is added to the text field at the bottom and to the **Recent** row); press **Copy** (or Enter in the text field); paste in the other program.

```text
 +----------------------------------------------------------------------+
 | [Search by name, character or code (U+00E9)] [Block v] [Font v] [+]  |
 | +------------------------------------------------------------------+ |
 | |  grid of up to 256 characters (a page)                           | |
 | +------------------------------------------------------------------+ |
 |                     [Previous]  1-256 of 1000 (page 1 of 4)  [Next]  |
 | Recent: a row of the 16 newest picked characters                     |
 | [ text collected here ...............................] [Clear] [Copy]|
 |  preview   U+00E9  LATIN SMALL LETTER E WITH ACUTE  UTF-8: C3 A9     |
 +----------------------------------------------------------------------+
```

# CONVENTIONS
Bold represents literal commands, options, and keywords.
Italic or uppercase placeholders represent values supplied by the user.
[item] means optional; item... means repeatable; a | b means alternatives.
-- ends option processing: everything after it is an operand, never an option.

# OPTIONS
-h, --help
: Print help to standard output and exit with status 0.

-V, --version
: Print the program name and version to standard output and exit with status 0.

Any other option is rejected with **dkde-charmap: unknown option '--x'** on standard error and status 2.

# OPERANDS
None. Operands given are ignored.

# USING THE WINDOW
**Block drop-down.** Lists the Unicode blocks (ranges such as Basic Latin, Latin-1 Supplement, Greek and Coptic, Mathematical Operators, Emoticons). Choosing a block clears the search. A block with more than 256 characters is shown a page at a time with **Previous** and **Next**, and the label says which characters of how many are shown. Controls, surrogates and private-use code points are not listed in normal blocks.

**Search box.** Searching replaces the block's list with the matches; clear the box to return to the block. A query can be:

| Query | Finds |
|---|---|
| **greek alpha** | Characters whose Unicode name contains all of the words, in any order, as parts of words (**ALPHA** also matches **ALPHABET**). Case is ignored for ASCII letters. |
| **é** | The character itself (exactly one character typed or pasted), if it is assigned; names are searched as well, so a single letter such as **e** also lists every name containing it. |
| **U+00E9**, **u+e9**, **0xE9** | The character with that code point (1 to 6 hexadecimal digits). With these prefixes only the code point is looked up, not the names. |
| **e9** | A bare hexadecimal number of up to 6 digits is looked up as a code point **and** the same text is searched in names, so **ace** gives U+0ACE (if assigned) and every name containing "ACE". |

At most 1000 results are shown. A message **No matches** is shown if nothing is found. The names are the official Unicode names (upper case); the program has the name of every named character of its built-in table (about 40000) and the CJK, Hangul and similar runs named by pattern (for example **CJK UNIFIED IDEOGRAPH-4E00**).

**Hover and click.** Hovering over a character shows a large preview and, below, its code point (**U+00E9**), its name and its UTF-8 bytes in hexadecimal (**C3 A9**); the name is also the tooltip. Clicking appends the character to the text field at the cursor position and puts it first in the **Recent** row (16 characters; no duplicates). Combining marks are drawn on a dotted circle so that they can be seen. The text field is an ordinary editable entry: you can type in it and correct it.

**Copy and Clear.** **Copy** or **Enter** in the text field puts the field's whole text on the clipboard as UTF-8 text. **Clear** empties the field. On Wayland the clipboard contents can disappear when the program closes unless a clipboard manager keeps them, so paste before closing (not verified for every setup).

**Font drop-down.** **Default font** or any installed font family (searchable). It changes the font in which the grid, the Recent row and the preview are drawn, so you can see which characters a font provides; characters the font lacks are drawn from another font by the toolkit. The family is applied by name to the display only; the copied text carries no font information.

**Private Use Area blocks.** The Private Use Area and the two Supplementary Private Use Area blocks have no assigned characters; what appears there depends on the font. When one of those blocks is chosen the grid lists exactly the characters the chosen font defines and shows the names the font gives them (read from its glyph-name table; **Private use character** if it gives none). A message says **This font has no characters here. Pick a font made for the Private Use Area.** if the font has none. **Rosquin Glyphs** (the font of the Rosquin calendar) is built into the program and is available without installing it.

**The + button.** Adds a font file (**.ttf** or **.otf**) for this program without installing it for the system. It appears in the font list at once, and the file's path is remembered for later runs. A file that is not a usable font gives **That file could not be used as a font.**; a font already in the list gives **That font is already in the list.** If the file is later moved or deleted it quietly disappears from the list.

# EXIT STATUS
| Status | Meaning |
|---|---|
| 0 | Normal exit; also **--help** and **--version** |
| 2 | An unknown option |

Failures such as a missing display are reported by the toolkit with its own non-zero status.

# ENVIRONMENT
XDG_STATE_HOME
: Base of the folder holding the remembered choices (default **~/.local/state**).

XDG_CACHE_HOME
: Base of the folder where the built-in glyph font is written (default **~/.cache**).

DKDE_LOG, DKDE_LOG_FILE
: Logging level (**debug**, **info**, **warn**, **error**; default **warn**) and an extra log file.

DKDE_EXIT_AFTER_MS
: Test aid: quit normally after this many milliseconds.

# FILES
**$XDG_STATE_HOME/dkde/charmap-block.state**, **charmap-font.state**, **charmap-recent.state**, **charmap-fonts.state**
: The remembered block name, the font family (empty for the default), the recent characters (as hexadecimal code points, newest first) and the font files added with the + button. Each is a small key file with the group **[charmap]**; one file per item so that saving one does not touch the others. They are written when the choice changes. A missing or damaged file means defaults (**Basic Latin** block, default font, no Recent). They are safe to delete; deleting **charmap-fonts.state** forgets added fonts.

**$XDG_CACHE_HOME/dkde/RosquinGlyphs.ttf**
: A copy of the built-in Rosquin Glyphs font written at every start so that fontconfig can use it in this process. It is not installed for other programs and may be deleted; it is rewritten at the next start.

**$XDG_DATA_DIRS/dkde/style.css**
: The stylesheet shared by every DKDE program. Anything in it can be overridden in **~/.config/dkde/style.css**.

**~/.config/dkde/dkde.toml**
: Shared appearance (dark mode, accent colour, font); see dkde.toml(5). dkde-charmap has no settings of its own.

# EXAMPLES
Find the euro sign: type **euro** in the search box, click the character, press **Copy**, then paste.

Find a character by its code point: type **U+2192** (an arrow, **RIGHTWARDS ARROW**).

Look at what a font provides in its private-use area: choose the font in the font drop-down (or add its file with **+**), then choose the block **Private Use Area**.

Reset everything remembered (the program must not be running):
```text
rm -f ~/.local/state/dkde/charmap-*.state
```

# DIAGNOSTICS
**No matches**
: The query matched no name or code point. Try fewer words or the code point.

**This font has no characters here. Pick a font made for the Private Use Area.**
: The chosen font defines nothing in that private-use block.

**That file could not be used as a font.** / **That font is already in the list.**
: See the + button.

# SECURITY CONSIDERATIONS
The program reads only the files it is given through the + dialog and its own state files. A font file chosen with + is loaded by fontconfig and FreeType in the process and by the name reader of the program (**glyph names** of the file are parsed); open only font files you trust. Characters are copied as plain text. The family name goes into the program's style rules only after quote, backslash and control characters have been removed.

# COMPATIBILITY
Wayland and X11. The character database is built into the program from the Unicode Character Database (names and blocks); it is generated by **scripts/gen-charmap-data.py** and shows the version of Unicode that was current at the time; the exact version is not recorded in the program (not verified). Code points above U+10FFFF do not exist.

# LIMITATIONS
- Only names are searched, not the keywords or annotations of other tools; there is no search by synonym ("check mark" finds only names containing those words).
- No composition of sequences (emoji with skin-tone modifiers or flags are individual code points; they can be collected one after another).
- No code-point to font fallback control.
- Search results are limited to 1000 and are not ordered by relevance (code point order after exact matches).

# SEE ALSO
dkde-edit(1), dkde-calendar(1), dkde-help(1), dkde.toml(5)

# AUTHOR
DKDE project contributors.

# COPYRIGHT
Copyright the DKDE contributors. SPDX-License-Identifier: GPL-2.0-or-later.

# AVAILABILITY
Source code and releases: https://github.com/BearzRobotics/dkde

Issue tracker: https://github.com/BearzRobotics/dkde/issues

# VERSION
This manual describes dkde-charmap 0.3.9-rc32.
