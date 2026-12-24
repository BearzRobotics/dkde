# dkde-edit: what is missing (audit of 2026-12-23)

A read of `src/edit` and `dkde-edit(1)` against Kate, gedit/GNOME Text Editor, Notepad++ and the everyday parts of VS Code. A feature is listed as missing only when the source has no trace of it.

## Already there (not to rebuild)

Tabs (reorderable), sessions and crash drafts, encodings and line endings kept, find and replace with regular expressions, Find in Files, go to line, line commands (duplicate, delete, move, join, sort, case, comment, indent), multiple cursors, split view, folder tree (F9), terminal panel, syntax colours and an overview map (GtkSourceView 5), spell check, word completion, recent files, trim on save, a banner when a file changes on disk, printing, zoom, a read-only mode.

## Status (2026-12-23)

All twelve are built. Language server support (item 12) is optional: it starts a server only for a language with an `lsp-<language-id>` key in `edit.toml`, and offers diagnostics, hover and go to definition (completion is not done). Replace in Files, compare, snippets, macros, the Markdown preview and the git gutter are covered by unit tests but only partly checked in a running window.

## Missing, most useful first

1. **Replace in Files** (Find in Files only finds). Needs a preview of every change and an undo-friendly write.
2. **Select next occurrence** (Ctrl+D) and **select all occurrences**: the quickest multi-cursor way in; the cursors exist, this only picks them.
3. **Go to matching bracket**, **auto-close brackets and quotes**, and **indent guides**.
4. **Reopen closed tab** (Ctrl+Shift+T) and **bookmarks** (toggle, next, previous, list).
5. **Outline / go to symbol** (Ctrl+Shift+O) for the file, and **command palette** (Ctrl+Shift+P) over all menu commands.
6. **EditorConfig** (`.editorconfig`: indent style and size, line ending, final newline, trim) so a project's rules apply without settings.
7. **Compare**: diff the buffer with the file on disk, or two tabs (the file manager has Compare Two Files, the editor does not).
8. **Git status in the gutter** (added, changed, removed lines) and the current branch in the status bar.
9. **Code folding.** GtkSourceView 5 has none, so this needs our own fold model; do it last of the editing features.
10. **Snippets** (a tab-triggered template per language) and **text transforms** (URL and Base64 encode and decode, escape, line-ending and case sets beyond the present ones).
11. **Macros** (record and replay keystrokes), **sticky scroll**, **Markdown preview**, **insert date and time**.
12. **Language server (LSP)**: diagnostics, completion and go to definition. A large job; only after the rest, and only as an optional setting per language.

## Not planned

Plugins and an extension marketplace (the editor stays small); a built-in debugger.
