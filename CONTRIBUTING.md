# Contributing to dkde

Thanks for looking. dkde is a small project with a written design, so the main
rule is: read [ai/DKDE-SPEC.md](ai/DKDE-SPEC.md) first, and change it in the same pull request
as the code when the code changes the design.

Before changing code, also read [docs/rules.md](docs/rules.md): the rules that are easy to break
(the user's files, outside input, administrator rights, the lock screen, tests).

## The rules (see ai/DKDE-SPEC.md)

- **Spec first.** No new dependency, Wayland protocol or config key without
  updating `ai/DKDE-SPEC.md` in the same change. If the spec turns out to be wrong,
  fix the spec, then the code.
- **New features target `dkde-compositor` and `dkde-wm` only.** labwc is the
  backup compositor and is being phased out: keep what already works with it
  working, but add nothing new for it. Support is removed only after the new
  compositor has had real use.
- **One topic per pull request.** Small and reviewable beats large.
- **Tests ship with the logic they test.** Parsing, config handling, labwc
  `rc.xml` editing and similar pure logic need unit tests.
- **Keep dependencies out.** dkde links GTK 4, GLib and little else. Optional
  features drive command-line tools (`wpa_cli`, `wlr-randr`, ...) and hide
  themselves when the tool is missing; please follow that pattern.
- **No init-system, libc or distribution assumptions.** It must work on musl
  and glibc, and under dinit, systemd and SysV init.

## Building and testing

```
zig build               # everything, with the compositor and window manager; needs Zig 0.17.1 and the README's libraries (Debug build)
zig build --release=small   # what to install: far smaller and faster
zig build test          # unit tests
tests/all.sh            # every check: tests, scripts, config defaults, dkde-xcomp,
                        # a fresh install and the lesson answers
tests/test-reach.py     # no file's tests are left out (add a new one to its program's `test {}` list)
tests/session-scripts.sh # the session scripts: runtime folders, kept logs, no bare labwc on the login screen
tests/protocols.py      # every protocol the compositor offers is allowed to sandboxes or blocked
tests/compositor-ipc.py DIR/bin  # the compositor through its test socket (build with -Dtest-ipc --prefix DIR)
tests/greeter.py        # the whole login screen against a stand-in greetd, in a sandbox (bwrap, wtype)
zig build -Dapp=term    # one program (or -Dapp=term,edit; each has src/<name>/build.zig)
zig fmt src build.zig   # formatting is mandatory
```

Smoke test a program without a person: `DKDE_EXIT_AFTER_MS=2000 zig-out/bin/dkde-<name>`
opens it, closes its windows after two seconds and exits. A Debug build prints a leak
report if anything was not freed, so the output should be empty. (Per-tab and per-popover
data must be owned by the window, not freed by a widget's destroy signal: GTK does not
destroy notebook tab labels or popovers with the window.)

The README's "Try it without logging out" section shows how to run the
desktop in a window under an existing Wayland session, which is the normal
development loop. `dkde-pointer` can move, click and scroll the pointer in
that nested session, for testing hover and click behaviour.

## Style

- `zig fmt`, and the official Zig naming style: `TitleCase` types,
  `camelCase` functions, `snake_case` variables and fields.
- Every allocation has an owner and a matching free; debug builds use the
  `DebugAllocator`, and leaks are bugs.
- Errors propagate as Zig error unions and are shown to the user only at the
  UI boundary.
- Strings shown to users go through `common.tr`.
- Match the code around you: comment density, naming, idiom.

## Logging and bug reports

Programs log through `common.log`. For a bug report, run the program with

```
DKDE_LOG=debug DKDE_LOG_FILE=auto dkde-<program>
```

and attach `~/.local/state/dkde/dkde-<program>.log`. Include your distribution,
libc, init system and labwc version. Screenshots help a lot.

## Licence

By contributing you agree that your work is released under the GNU General Public License,
version 2 or later (see [LICENSE](LICENSE)). Start each new source file with
`SPDX-License-Identifier: GPL-2.0-or-later` in a comment (after the `#!` line in a script).
Code you copy in must have a license compatible with GPL-2.0-or-later; keep its copyright
and license notices, and do not put our header in its place.
