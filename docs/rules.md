# Rules that are easy to break

DKDE's cross-cutting rules, gathered from code comments and the bug audit. Read the section for what you are changing. Each rule names the code that shows why. The comments there stay the detailed version.

Setup, build commands and style are in [CONTRIBUTING.md](../CONTRIBUTING.md). General Zig standards are in [ai/AGENTS.md](../ai/AGENTS.md).

When a rule and the code disagree, one of them is wrong: fix it, don't work around it.

## The user's files

- **Never overwrite a file you could not read or parse.** "Could not read" is not "empty". A config with a syntax error is reported, defaults are used, and every save fails until it is fixed. (`common/config.zig`)
- **Replace files in one step**, with `common.fsio`: a temporary file renamed over the target. A symlink stays a symlink, and the file keeps its permissions. Don't write your own. (`fsio.writeFileAtomic`, `saveDocument`)
- **Don't flush to disk while a person waits** for settings or remembered state: `fsio.tryWrite`. A power cut may cost the last change but never leaves half a file.
- **Keep what you don't understand.** Unknown config keys, comments and order survive a save. An editor must not drop fields it doesn't show. (`common/tomltext.zig`, `common/events.zig`)
- **Saving one thing keeps the others.** Config writes are read, change, write under a lock, so two programs don't lose each other's changes. State shared by two running copies is merged. (`common/state.zig`, `calc/statemerge.zig`)
- **Write only when something changed**, and never write defaults just because something was viewed.
- **Keep backups; never replace an earlier one.** (`common/migrate.zig`)
- **Never edit the system's copy** of a desktop or autostart file: write the user's override. (`common/autostart.zig`, `tasks/startup.zig`)
- **A result goes back to the thing that asked.** A dialog or background job acts on the document or item it was started for, not on whatever is selected when it finishes.
- **If a save or copy failed, say so and keep the original.** A move that failed part way must not delete its source. A read that failed must not leave zeros or half a file ready to be saved. (`files/ops.zig`, `hex/disk.zig`, `hex/main.zig`)
- **Enter must never destroy anything.** In a question about deleting or overwriting, Enter does what Cancel does. (`common/dialogs.zig`)

## Outside input

Files, network replies, D-Bus messages, window titles, drive labels and anything typed or pasted are all untrusted.

- **Bound everything:** size, count, nesting depth, recursion and time. A parser must refuse hostile input, not run out of stack or memory. (`hex/hexpat/`, `calc/eval.zig`)
- **Check that it is an ordinary file** before reading a path someone else chose. A pipe or device may never answer or never end. (`edit/editor.zig`, `tasks/services.zig`, `common/appimage.zig`)
- **Make text valid UTF-8 before GLib, GTK or Pango.** Invalid text can give a null value and a crash. (`common/notify.zig`)
- **Show it as plain text**, never as markup. (`polkit/proto.zig`, `notify/main.zig`)
- **In shared folders such as `/tmp`, don't follow links**, and read only plain files. As root, never read from or write into a folder someone else controls. (`settings/developerpage.zig`, `cli.zig`)
- **Never cut something short in silence.** If a limit is hit, report it. This matters most when the result may be saved again. (`common/feeds.zig`, `calendar/win.zig`)
- **Never run a program's file to learn about it.** (`common/appimage.zig`)
- **Open only web and mail links** from a document without asking. (`pdf/session.zig`)
- **Pasted text must not run before the user agrees.** A paste that would run at once, or holds `sudo` or control characters, asks first. (`term/safety.zig`)
- **A value saved into a line-based file must not add lines of its own.** A folder name with a line break could add commands to a saved session. (`term/session.zig`)

## Commands and administrator rights

- **No shell text built from values.** Pass an argument list, or give a fixed script its values as `$1`, `$2` or on standard input. Never `system()`. The one exception is dkde-parted, which shell-quotes values into its script, so its quoting is security-relevant. (`settings/users.zig`, `tasks/*.zig`, `parted/`)
- **Options end before names.** A file or URI must never be read as an option. (`cli.zig`)
- **Secrets never go on a command line, in the environment or on disk.** Use standard input. (`common/elevate.zig`, `settings/netpage.zig`, `polkit/main.zig`)
- **Never log a secret**, including a private calendar link (log the host only) or a token. (`common/feeds.zig`, `common/goa.zig`)
- **Wipe passwords with `std.crypto.secureZero`**, which the compiler cannot remove. A plain `@memset` before a free can be removed. Don't let a buffer holding one grow and leave a copy behind. (`greeter/greetd.zig`)
- **A request carrying a token follows no redirect.** (`common/feeds.zig`)
- **Show the exact command before running it as administrator**, and never run it twice. (`setup/main.zig`, `common/elevate.zig`)
- **Check before a change that can lock the user out**, and if the check could not run, don't treat that as a pass. (`tasks/securityedit.zig`)

## Lock screen, login and sandboxes

- **Cover every screen before reporting "locked"**, including screens plugged in later. A lock program that dies leaves the screen locked. (`compositor/src/main.zig`)
- **While locked, only real keyboards and pointers act.** Nothing else gets keys, and no menu or drag keeps its grab.
- **If locking fails, tell the user**, and keep the message on screen. (`common/screenlock.zig`)
- **The password answers only a hidden prompt.** (`greeter/greetd.zig`)
- **Every new compositor protocol needs a decision:** may a sandboxed program use it? If it can see the screen, type, click, manage other windows or outputs, lock, or draw over things, add it to `privileged`; otherwise to `ordinary`. `tests/protocols.py` fails on one that is in neither. (`compositor/src/protect.zig`)

- **The compositor's test socket is only in `-Dtest-ipc` builds**, only looks, and tells nothing while locked. A test waits on it for what it needs instead of sleeping. (`compositor/src/testipc.zig`)

## Never freeze the window

- **Anything that can hang gets a time limit or leaves the window's thread:** network, D-Bus, sound and network tools, network drives, slow disks. (`settings/window.zig`, `common/feeds.zig`, `view/loader.zig`)
- **A time limit must cover a slow trickle**, not only silence.
- **Use `common.background` for work that can take a while.** The thread gets copies of what it needs and touches nothing else; `finish` runs on the window's thread and, when the job was abandoned, only frees it. Quick work still looks immediate. (`common/background.zig`, `calc/evaljob.zig`)
- **The calculator's window thread may only calculate with a short time limit** (`eval.window_time_ms`); a debug warning says when something breaks that. (`calc/eval.zig`)
- **Timers don't count time asleep.** For anything tied to the clock, wake now and then and compare with the wall clock. (`panel/reminders.zig`)
- **Handle the clock going backwards**, and times in another time zone.
- **Don't poll for things that may never happen.** No battery, no battery timer. (`panel/powerwatch.zig`)
- **Reap child processes, and give them only what they need.** A child must not inherit the terminal's master side. (`term/pty.zig`)

Not all code meets this yet: see "Fixed only in part" in the [changelog](../CHANGELOG.md).

## Widgets and lifetimes

- **After destroying a widget, don't touch what it owned**, in a `defer` either. Take what you need first. (`panel/startmenu.zig`, `charmap/main.zig`)
- **Closing and rebuilding call you back.** Destroying a window or emptying a list can run focus and selection handlers while you are in the middle of it. (`panel/startmenu.zig`, `files/window.zig`)
- **Late replies must find nothing to harm.** Cancel timers, watches and requests, or check the owner is still there. (`files/search.zig`, `settings/hwpages.zig`)
- **Don't free per-tab or per-popover data in a destroy signal** (see CONTRIBUTING.md).
- **A borrowed slice needs a longer-lived owner.** Say so in its doc comment. Don't change an arena after copying its state. (`hex/view.zig`, `common/feeds.zig`)
- **Check what you pass as `anytype` callback data.** Passing `&pointer` where the pointer was meant compiles and then crashes. This crashed the Help viewer's tab shortcuts.

## Windows and layout

- **Every window must shrink to half a screen**, so it can be snapped. Long names, wide rows and large grids scroll or shorten instead of widening the window. (`calendar/main.zig`, `hex/view.zig`, `files/window.zig`)
- **No window opens bigger than the screen.** (`calendar/main.zig`)
- **Typing in a text field keeps its normal editing keys**, and a terminal keeps the keyboard. (`files/window.zig`, `term/window.zig`)
- **Set fonts up before GTK starts.** (`calendar/main.zig`, `charmap/main.zig`)
- **Link gtk4-layer-shell before libwayland.** (`panel/build.zig`)

## Where DKDE runs

- **New features target dkde-compositor and dkde-wm.** Keep what works under labwc working.
- **Visual effects are off by default.**
- **Assume no particular init system, libc or distribution.** An optional tool or service that is missing hides its feature. Don't start a daemon just to ask whether it is there. (`common/goa.zig`)
- **Scripts that dkde installs are dksh (`#!/usr/bin/dksh`):** check with `dksh -n`, and test them with stand-in programs, as `tests/session-scripts.sh` and `tests/dkde-run-profiles.sh` do. Names in dksh 0.14 are grouped (`text.split`, `list.push`, `file.read`); `dksh -c 'help text'` lists them. Text that is handed to `sh -c` (the compositor's `--app` line, the X11 session body) stays sh. The build, test and init scripts (`packaging/build.sh`, `tests/*.sh`, `data/sysvinit/*`) stay `#!/bin/sh`: POSIX only, checked with `dash -n`.
- **Installers never overwrite a config file that exists.**
- **Library bugs are fixed in the library's own project**, not by editing the fetched copy here.
- **No new calculator function without a reference calculator** to check its answers against.

## Tests

- **A test must be able to fail.** Break the code once and watch it go red. Don't work out the expected answer with the code under test.
- **A new test file must be imported** in a program's `test {}` list, or its tests never run. (`tests/test-reach.py`)
- **`zig build test` does not prove the programs compile.** Run `zig build` too, or `tests/all.sh`.
- **After changing `src/calendar` or `src/common`, run `zig build wincal`.** The Windows calendar builds the shared code without GLib.
- **Tests never touch the real desktop:** no real notifications, `sudo`, session bus or user files. Point program names at stand-ins. (`common/elevate.zig`, `common/screenlock.zig`)
- **Even `dkde-calc 1+1` opens a window.** Run programs under a throwaway HOME in a private compositor. For text output use `dkde-calc eval`.
- **Partition code is tested only on image files**, never on a real or loop device. (`parted/selftest.zig`)
- **Say what was not tried.** A build that compiles is not a feature that works.
