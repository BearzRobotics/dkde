# dkde-term audit roadmap

Source: the read-through audit of `src/term/` (rc30). This was written before the fixes; the status line at the end of each phase says what was done (phases 1-6), and the test counts quoted there are the counts of that day (src/term now has more).
Findings marked **(unverified)** were reasoned from the code, not reproduced: write the failing test or
reproduction first, and drop the item if it does not fail.

Each item is meant to be one small commit, with a regression test where the logic can be tested without GTK
(`ai/AGENTS.md` 11, 14). Docs (`docs/manpages/dkde-term.1.md`, `term.toml.5.md`) change in the same commit as the
behaviour. Run `zig build test-term -Dapp=term` and `zig build -Dapp=term` after every item (the test build does not compile code only the program uses); `zig build test` needs the network for lazy
dependencies, so run it where they are fetched.

Size: S under an hour, M a few hours, L a day or more.

## Decisions (taken: the recommendations below were accepted)

| # | Question | Recommendation |
|---|----------|----------------|
| D1 | When the last tab's shell exits, should the session still be saved? | Save the tabs as they were before the exit, so "Reopen last tabs" works after `exit`. Only an explicit "close window" with tabs open should replace the session. |
| D2 | Several windows: save all of them or only the last? | Save all (a `W` line per window in the file; old files still parse as one window). |
| D3 | Should pictures (sixel, iTerm2, Kitty) be switchable? | Yes: `images = true` per profile, default on. |
| D4 | Memory budget for pictures | One shared budget per process (default 256 MB) instead of 128 MB per pane. |
| D5 | Hardcoded Ctrl+Shift+C/V and `extra_keys`: keep as non-rebindable fallbacks, or make them ordinary actions? | Make them ordinary actions with the same defaults, so `""` unbinds them. |

## Phase 1: lost data and wrong behaviour users hit now

**Status: done in the working tree (not committed).** `zig build test-term -Dapp=term` passes (64 tests),
`zig build -Dapp=term` builds, and the new `tests/term-session.py` (added to `tests/all.sh`) passes in a headless
session. Verified there: SIGTERM saves, tabs restore, the last tab survives its shell ending, two windows restore,
an older file restores, 40 tabs open only 32, and no leak report at exit.

**Not verified interactively** (no way to inject pointer input headlessly here): double/triple-click selection,
drag autoscroll, and the wheel in `less`. The pure parts have unit tests (`altScrollKeys`, the gesture test, the
start-directory chooser); try the three by hand before release.

Notes on how the items were done:
- 1.1/1.2: `session.onWindowClose` decides what a closing window writes; the file has a `W` line per window.
  Limitation: if several tabs end one after another, the session keeps the last tab (written just before it went),
  plus whatever the 3 s debounce saved.
- 1.3: SIGTERM/SIGHUP save, close the windows the ordinary way, then quit.
- 1.5/1.7 use libghostty-vt's `SelectionGesture` (the same code Ghostty uses), so word, line and autoscroll
  behaviour is upstream's. The old hand-written anchor code is gone.
- 1.9: names starting with `-` are rejected where the list is read. No `--` is added before the name, because
  `distrobox enter -- NAME` would run NAME as a command.
- `@fieldParentPtr` in `TerminalView.fromHandler` now needs `@alignCast`: the gesture's 16-byte timestamp raised the
  view's alignment. A test-only build did not catch it; always run `zig build -Dapp=term` too.

| ID | Item | Where | Approach | Test | Size |
|----|------|-------|----------|------|------|
| 1.1 | Session wiped when the last shell exits (D1) | `window.zig` `closeTab`, `finish`, `saveSession` | Snapshot the session when the window is asked to close and before any tab is removed; do not rewrite it from an empty window. | Pure function that decides whether to write, given tab count and a "closing because empty" flag. | M |
| 1.2 | Only the last window is saved (D2) | `saveSession`, `session.zig` | Collect every window's tree at the last close; add a window marker to the format. | `session.parse` round-trip with two windows and with an old single-window file. | M |
| 1.3 | Session lost on SIGTERM, SIGHUP or logout | `main.zig` | `g_unix_signal_add` for SIGTERM and SIGHUP that saves the session, then quits the application. Also save after tab or split changes (debounced) so a crash loses little. | Manual: `kill -TERM`, check the file. Unit test for the debounce decision. | M |
| 1.4 | Cap on a restored session | `restoreSession`, `session.parse` | Limit tabs (e.g. 32) and panes per tab (e.g. 16) and tree depth; drop the rest with a log line. | Parse a generated file with 10 000 `V` lines; assert the cap. | S |
| 1.5 | Double-click selects one cell; triple selects a raw row | `view.zig` `onPressed` | Word selection (use libghostty-vt's word-boundary selection if it has one; else a small classifier with a configurable word-character set); triple-click follows soft wraps. | Unit test of the word classifier and of the wrapped-line range. | M |
| 1.6 | No wheel scrolling on the alternate screen | `view.zig` `onScroll` | When the alternate screen is active, mouse reporting is off and mode 1007 is on, send Up/Down (respecting application-cursor mode) per notch. Check libghostty-vt first: it may already expose the mode. | Pure function from (modes, steps) to bytes. | S |
| 1.7 | No autoscroll while dragging a selection | `view.zig` `onMotion` | Timer (~30 ms) while the pointer is above or below the area during a drag; scroll the viewport and extend the selection; stop on release or leave. | Decision function from pointer y to scroll delta. | M |
| 1.8 | A missing `profile.directory` kills the tab | `Pty.spawn` call in `view.zig` | Check the directory exists (and expand `~`); fall back to home and log it. | Test the chooser function with a missing path. | S |
| 1.9 | Reject container names starting with `-` (no `--`: see the notes) | `window.zig` `onMenuItem`, `session.containerNames` | Both: argv `tool enter -- name`, and the parser refuses a leading `-`. | Extend `container names` test. | S |

## Phase 2: memory safety and lifetimes

**Status: done in the working tree.** 65 term tests pass; `zig build -Dapp=term,files,edit` builds;
`tests/term-session.py` has a new scenario (a profile whose program does not exist) that fails on the old code
with DebugAllocator leak reports and passes now.

- 2.1 fixed by reading, **not reproduced**: `embed.Panel` now remembers its close idle and `destroy` removes it. A
  reproduction needs a host window closed in the same main-loop turn as the shell exit; try it in `dkde-files`.
- 2.2 **was not a bug.** The audit guessed GTK frees a window's tabs before its views; it is the other way round: a
  trial `shutdown()` from the window's destroy handler crashed because the views were already freed. Reverted, with a
  comment saying so. What stays: `shutdown()` now points the view's callbacks at no-ops, so a view that is shut down
  can never call a closed pane or tab.
- 2.3 view creation: the view owns its profile even when it fails; the child now starts before any widget is made,
  so a failed start has nothing of GTK to take apart; `newTab` discards a tab that never got into the window (its
  widgets, and with them the shell). `newDefaultTab` returns its error, and `activate` no longer leaves an empty
  window when the first tab cannot start: it says why and ends.
- 2.4 `moveTab` ends a tab it cannot place; `addTab` does its only fallible step first; `detachTab` closes its empty
  window; `splitPane` discards a pane it cannot list; `listContainers` no longer leaks its job.
- 2.5 `winsize` saturates (tested). 2.6 the save dialog clears its tab on every answer.

| ID | Item | Where | Approach | Test | Size |
|----|------|-------|----------|------|------|
| 2.1 | `embed.Panel` idle can run after the host is gone **(unverified)** | `embed.zig` `onExited`, `closeIdle`, `destroy` | Keep the idle's source id in the panel and remove it in `destroy`; clear `self.view` when the view's widget is destroyed. | Reproduce in `dkde-files` or `dkde-edit`: close the window in the same main-loop turn as the shell exit. | S |
| 2.2 | Tabs freed before their views are torn down **(unverified)** | `window.zig` `onDestroy`, `view.zig` callbacks | Give the view a `detach()` that clears `callbacks` (or points them at a no-op) and call it for every pane before `freeTab`. Safer than relying on GTK's teardown order. | Assertion build: a callback after detach must not touch the tab. | M |
| 2.3 | Failure paths in `TerminalView.create` leak | `view.zig` `create`, callers in `window.zig` and `embed.zig` | Make the view own the profile from the first line (errdefer frees it); add errdefers for fonts, layout, stream, pictures and the GTK widgets. | Spawn a profile with a command that does not exist, under `std.testing.allocator` where GTK-free, and under valgrind otherwise. | M |
| 2.4 | Smaller leaks | `moveTab`/`addTab`, `newTab`, `listContainers`, `detachTab` | Put the tab back (or shut it down) when `addTab` fails; free `job` on every early return; close the empty window when a detach fails. | Review plus `std.testing.FailingAllocator` where practical. | S |
| 2.5 | `winsize` u16 overflow | `pty.zig` | Use saturating multiply (`*|`) for the pixel size. | Unit test with cols 1000, cell_w 100. | S |
| 2.6 | Stale `save_tab` after a cancelled Save dialog | `window.zig` `onSaveChosen` | Clear it on every path, including cancel. | Review. | S |

## Phase 3: security and privacy hardening

| ID | Item | Where | Approach | Test | Size |
|----|------|-------|----------|------|------|
| 3.1 | OSC 52 notice rate limit hides a second overwrite | `view.zig` `onClipboardWrite` | Always notify when the text changed since the last notice (or rate-limit by content, not by time); keep the `osc52-notice` off switch. | Pure function from (last notice, now, text hash) to "notify". | S |
| 3.2 | Notification titles can be spoofed through OSC 2 | `safety.notificationTitle`, `view.zig` | Do not use the program-set title as the identity: use the profile name and a fixed prefix ("Terminal: ...") and show the program's title only as body text. Correct the comment either way. | Extend `a notification names the pane` test. | S |
| 3.3 | Pictures cannot be turned off (D3) | `profile.zig`, `view.zig`, `imgproto.Filter` | `images` key per profile and in Settings; when off, skip `Filter` decoding and refuse Kitty transmissions (do not install the PNG decoder for that view). Document in `term.toml.5.md`. | Filter test: with images off, a sixel passes through unchanged or is dropped, as decided. | M |
| 3.4 | Pasted secrets stay in memory | `view.zig` `pasteNow`, `onPasteText` | `secureZero` the working copy and the GLib text before freeing. | Review. | S |
| 3.5 | gdk-pixbuf decodes WebP, BMP and GIF from untrusted output on the UI thread | `images.decodeInline` | Short term: only PNG and JPEG by default, others behind `images-extra-formats`. Longer term: decode in a short-lived helper process. Record the decision in `docs/decisions/`. | `inlineFormat` test updated. | M (S for the short term) |

## Phase 3 status

Done in the working tree: 67 term tests pass, `zig build -Dapp=term,settings` builds.
- 3.1 clipboard notice: `clipboardNoticeDue` also fires when the text differs from the last notice's (hash).
- 3.2 titles: `Terminal – “pane”`; the program's own title is the body's first line. Note the pane name is itself
  program-set (OSC 2), hence the fixed prefix.
- 3.3 `images` per profile (also in Settings): `Filter.enabled` passes everything through undecoded, and the Kitty
  store limit is 0 (libghostty's "off"). Test: raw Kitty passes through the filter untouched.
- 3.4 paste: the working copy, GLib's text and the pty outbox are zeroed. Not covered: copies inside GTK's clipboard.
- 3.5 short term only: PNG and JPEG unless `images-extra-formats`. The helper-process decode is not done; it is
  still open (the PNG path has a size check first; JPEG is gdk-pixbuf too). No `docs/decisions/` note was written:
  say if you want one.
- Not tested at runtime: the Settings toggle and a real notification daemon.

## Phase 4: resources and performance

**Status: done in the working tree** (72 term tests pass, binary builds, `tests/term-session.py` passes), except 4.6.

Baseline, taken before any change (headless labwc, pixman, `dd` of a file into a pane; script not kept in the repo):

| | before | after 4.3-4.7 |
|---|---|---|
| 10 000 lines (49 KB) | 0.04 s | 0.04 s |
| 100 MB of text | 5.26 s (19 MB/s) | 5.40 s |
| idle wakeups per second | 0.3 | 0.2 |
| idle CPU, 20 s | 0-1 ticks | 1 tick |
| resident memory | 80 MB | 80 MB |

The output path was not changed by these items, so no change was expected there. What was *not* measured: paste
throughput (needs injected input), search time on a million lines, picture memory with many panes, the drop-down
on a second monitor. Those are checked by reading and by unit tests of the pure parts only.

- 4.1 `pictureShare`: the 256 MB budget is divided among panes with pictures on (8 MB minimum each, so many
  panes can pass the budget); idle surfaces are freed past 48 MB. Not measured with real pictures.
- 4.2 GtkSearchEntry already waits 150 ms before `search-changed`, so no extra debounce was added. The search now
  reads at most the newest 50 000 rows and the count says so. Not done: searching in chunks from an idle callback
  (a search of 50 000 rows can still stall the window for a moment).
- 4.3 `profile.scrollbackLines`, used by the window and the panel. 4.5 hover: one row lookup, and nothing when
  the pointer stays in the same cell with the same text.
- 4.4 the pty outbox waits on the fd (`G_IO_OUT`) instead of a 10 ms timer and drains by a head index.
- 4.6 **not done, on purpose**: a baseline of 19 MB/s with no measured problem does not justify rewriting
  `paintRow`. Revisit if a profile shows it.
- 4.7 library found with `dlopen`, then the usual folders; the full argv is kept (refused above 255); the height
  follows the monitor the surface is mapped on.

Measure first, as `ai/AGENTS.md` 6 requires: record a baseline (scroll a 10 000-line file, `cat` a 100 MB file, idle wakeups with `powertop` or `perf`) before changing anything, and after each item.

| ID | Item | Where | Approach | Size |
|----|------|-------|----------|------|
| 4.1 | Picture memory multiplied per pane (D4) | `view.zig` (`kitty_image_storage_limit`), `images.Cache` | Process-wide budget; one cairo surface per image only while it is on screen; free the surface of scrolled-off images. | M |
| 4.2 | Search blocks the UI and can use gigabytes | `finder.zig`, `view.zig` `searchSet` | Debounce keystrokes (~150 ms); search the visible part first, then the rest in chunks from an idle callback, or cap the text searched (with a visible "searched the last N lines" note); cap `scrollback-lines` at what Settings offers. | L |
| 4.3 | `scrollback-lines` unbounded | `window.zig:769`, `embed.zig:112` | Clamp to 0..1 000 000 in one shared function. | S |
| 4.4 | Pty output polls every 10 ms and caps throughput | `pty.zig` `send`, `flushTick` | `g_unix_fd_add` with `G_IO_OUT` while data is queued; drain with an offset (ring or head index) instead of `replaceRange`. | M |
| 4.5 | Hover scans every column | `view.zig` `urlAt`, `osc8At`, `updateHover` | Resolve the row's pin once and walk cells from it; skip the work when the pointer stayed in the same cell. | S |
| 4.6 | One Pango layout per cell | `view.zig` `paintRow` | Batch runs of cells with the same style into one layout (monospace, so the column math stays); keep per-cell drawing for wide and RTL cells. Only after a baseline shows it matters. | L |
| 4.7 | Drop-down robustness | `dropdown.zig` | Find gtk4-layer-shell through `dlopen` or the loader path instead of a fixed list; pass the full argv; size from the monitor under the pointer or the focused window. | M |

## Phase 5: features and polish

| ID | Item | Where | Approach | Size |
|----|------|-------|----------|------|
| 5.1 | Shortcuts: one table (D5) | `window.zig` `actions`, `extra_keys`; `view.zig` `handleShortcut` | Move the hardcoded and legacy keys into `actions`, honour `""`; list the Ctrl+PageUp/Down, Ctrl+0 and Ctrl+-/+ conflicts in `term.toml.5.md` and add a "pass these keys to the program" option. | M |
| 5.2 | Untranslated and wrong text | `window.zig` `onExited`, `dialogs.choose` callers | `tr()` the button labels; build the exit notice from the real shortcut and `tr()`. Add the new strings to `po/`. | S |
| 5.3 | Undercurl, dotted, double and coloured underlines; blink | `view.zig` `decorations`, `paintRow` | Draw each style; SGR 58 colour; blink on the existing blink timer (respecting Reduce motion). | M |
| 5.4 | Block cursor glyph | `view.zig` `drawCursor` | Use the cell's own font and width. | S |
| 5.5 | More than 32 links per row | `urls.at` | Take the span count from the line length, or find the one under the byte without a fixed array. | S |
| 5.6 | Cosmetic | `window.zig:1825-1827` | Remove the duplicate `setWideHandle` and fix the comment; run `zig fmt`. | S |

## Phase 5 status

Done in the working tree (75 term tests pass, binary builds; `zig build -Dwlroots=0.20` and `zig build test` pass for
the whole project).
- 5.1 Hardcoded copy/paste/prompt/page/Shift+Insert keys are actions in the table (`keys_in_window` keeps them in
  the view only for the embedded panel). Extra legacy keys end when the action is rebound. The "pass these keys to
  the program" option is the existing `""` value; the manual lists the conflicts. Not tested at runtime (needs key
  injection); the logic is GTK-bound.
- 5.2 Buttons and the exit notice go through `tr()`; the notice reads the real shortcut. `po/dkde.pot` was **not**
  regenerated: `tools/i18n.py extract` also adds hundreds of strings from other programs that were already missing
  (about 2 700 lines of diff), which is its own change. Run it when you want that.
- 5.3 curly/dotted/dashed/double underlines and SGR 58 colour; blink. Not seen on screen (no `grim`).
- 5.4 block cursor over wide characters, bold/italic font. 5.5 `urls.at` has no limit (tested). 5.6 `zig fmt` clean.
- Found on the way: tests written inside the `TerminalView` struct are never run by Zig. Two (`rescanDelay` and the new
  curly test) are now at file level. Any other `test` inside a struct has the same problem; `grep -n "^    test"`
  found none left in `src/term`.

## Phase 6 status

Done in the working tree (82 term tests, `tests/term-session.py` passes).
- 6.1 `src/term/arrange.zig` holds the GTK-free decisions: tab reorder and move-left/right slots, tab cycling, the
  focus target by rectangles, which pane takes over after a close, and whether the session is written. `window.zig`
  calls them; 7 tests. Not extracted: the pane-tree shape itself (it lives in GTK paned widgets; `session.zig`
  already covers the saved tree).
- 6.2 done: `tests/term-session.py` presses real keys. `dkde-osk type CHORD...` (new; uses the on-screen keyboard's
  own virtual keyboard code, no window shown) types into the private labwc, and the scenario splits right, splits
  down, opens a tab, detaches it (the test binds `detach-tab` in its own term.toml) and closes the pane, counting
  shells after each key and the windows, tabs and panes in the saved session. Also a three-pane split restored
  from a file with one pane's shell ended. Found while writing it: the first chord after the keymap was lost, so
  `type` now waits 0.3 s after sending the keymap.
- 6.3 the GPA leak report (already on in this build) is checked by every scenario: a failed first tab, closing a
  pane, shells ending, SIGTERM. Not covered: the embedded panel in Files and Edit, and the 2.1 race. No valgrind.
- 6.4 `arrange.zig` is in the test list in `main.zig`.

## Phase 6: tests (alongside every phase, not after)

- **6.1** Pull the pure decisions out of `window.zig` into GTK-free code with tests: session-write policy, pane-tree shape and next-active choice after a close, tab reorder indexes (`moveTab` arithmetic), focus-direction choice from rectangles.
- **6.2** Add a headless GUI test beside `tests/gui-smoke.py`: start `dkde-term`, split, close a pane, detach a tab, exit the shell, restart and check the restored session. This is the only way to cover 2.1, 2.2 and 1.1.
- **6.3** Add a leak and use-after-free pass (valgrind, or a build with the GPA's leak check) for: failed spawn, close during exit, and embed panel teardown.
- **6.4** Keep the term tests in `zig build test-term`; add the new files to the list at the bottom of `main.zig`.

## Suggested order

1. Phase 2.1 and 2.2 first if they reproduce (a crash outranks everything), then 1.1 to 1.4 (data loss).
2. 1.5 to 1.9 (visible bugs), with 5.2 and 5.6 as quick wins in the same pass.
3. Phase 3.
4. Phase 4 after taking the baseline; 4.3 and 4.5 can go earlier since they are small.
5. Phase 5.

Each phase ends with: `zig build test-term -Dapp=term` passing, `zig fmt --check src/term`, docs updated, and a line in `CHANGELOG.md`. Do not push, tag or publish without being asked.
