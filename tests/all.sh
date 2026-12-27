#!/bin/sh
# SPDX-License-Identifier: GPL-2.0-or-later
# Everything that checks dkde, in one run. Exit 1 if any check fails; a check
# that cannot be run here says why and is not counted as passed.
#
#   tests/all.sh [--quick]      --quick leaves out the fresh install and the
#                               lesson answers, the slow ones
#
# XCB_PREFIX=DIR gives dkde-xcomp the xcb libraries when they are not installed
# system-wide.
set -u

root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$root" || exit 1
quick=
[ "${1:-}" = --quick ] && quick=yes
failed=
skipped=

check() {
    name=$1
    shift
    echo "== $name"
    "$@"
    case $? in
        0) ;;
        77) skipped="$skipped
  $name: see the reason above" ;;
        *) failed="$failed
  $name" ;;
    esac
}

skip() {
    echo "== $1: SKIPPED, $2"
    skipped="$skipped
  $1: $2"
}

check "build" zig build
check "tests" zig build test
check "every test file is run" python3 -I tests/test-reach.py
check "windows calendar (cross-compiled)" zig build wincal
check "session scripts" sh tests/session-scripts.sh
check "dkde-run profiles" sh tests/dkde-run-profiles.sh
check "dkde-theme" sh tests/dkde-theme.sh
check "dkde-remote" sh tests/dkde-remote.sh
check "build.dksh" sh tests/build-dksh.sh
check "config defaults" python3 -I scripts/check-config-defaults.py
check "compositor protocols and sandboxes" python3 -I tests/protocols.py
check "window manager on Xvfb" python3 -I tests/wm-live.py
check "window programs start and draw" python3 -I tests/gui-smoke.py
check "own dialogs open and close" python3 -I tests/dialogs-x11.py
check "dkde-session --inline" python3 -I tests/inline-session.py
check "terminal session saved and restored" python3 -I tests/term-session.py
check "dkde-osk type on X11" python3 -I tests/osk-type.py

# The compositor again with the socket tests look through, in a folder of its
# own so that zig-out/bin stays as a release is built.
check "build with the test socket" zig build -Dapp=compositor -Dtest-ipc --prefix zig-out/test-ipc
check "compositor test socket" python3 -B tests/compositor-ipc.py zig-out/test-ipc/bin
check "compositor robustness" python3 -B tests/compositor-robust.py zig-out/test-ipc/bin

# The login screen against a stand-in greetd; 77 says it cannot be run here.
echo "== login screen"
python3 -I tests/greeter.py
case $? in
    0) ;;
    77) skipped="$skipped
  login screen: see the reason above" ;;
    *) failed="$failed
  login screen" ;;
esac

# The PDF viewer's page helper shuts itself in: with Landlock, a file outside
# the fonts cannot be opened afterwards, and (seccomp, any kernel) no socket of
# any kind can be made. 77 says this kernel has no Landlock.
echo "== pdf page helper sandbox"
sandbox_home=$(mktemp -d)
env -i PATH=/usr/bin:/bin HOME="$sandbox_home" zig-out/bin/dkde-pdf --check-sandbox
case $? in
    0) ;;
    77) skipped="$skipped
  pdf page helper sandbox: no Landlock in this kernel" ;;
    *) failed="$failed
  pdf page helper sandbox" ;;
esac

# dkde-xcomp is a build of its own, which "zig build" here does not compile.
xcb=${XCB_PREFIX:-}
if [ -n "$xcb" ] || pkg-config --exists xcb-composite xcb-damage xcb-xfixes 2>/dev/null; then
    check "dkde-xcomp" sh -c 'cd src/xcomp && zig build ${1:+-Dxcb-prefix="$1"} && zig build test ${1:+-Dxcb-prefix="$1"}' sh "$xcb"
else
    skip "dkde-xcomp" "the xcb development files are not installed (or set XCB_PREFIX)"
fi

if [ -n "$quick" ]; then
    skip "command-line contract on a fresh install" "--quick"
    skip "lesson answers" "--quick"
else
    prefix=$(mktemp -d) || exit 1
    trap 'rm -rf "$prefix"' EXIT
    check "install into an empty folder" zig build --prefix "$prefix"
    check "command-line contract" sh tests/cli-contract.sh "$prefix/bin"
    check "documentation covers every program" python3 -I tests/doc-coverage.py "$prefix/bin"
    if python3 -c 'import sympy, mpmath' 2>/dev/null; then
        check "lesson answers" python3 tools/calc-compare/verify_lessons.py
    else
        skip "lesson answers" "Python's sympy and mpmath are not installed"
    fi
fi

skip "per-app build and install (tests/build-isolation.sh)" "it builds from a clean cache with the network; run it by hand"
skip "graphical start-up (tests/runtime-independence.sh)" "run it in a Wayland session of its own"

echo
[ -z "$skipped" ] || echo "Skipped:$skipped"
if [ -n "$failed" ]; then
    echo "FAILED:$failed"
    exit 1
fi
echo "Everything that was run passed."
