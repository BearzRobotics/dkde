#!/bin/sh
# SPDX-License-Identifier: GPL-2.0-or-later
# DKDE-024: every installed program answers --help and --version with exit 0,
# and rejects an unknown option with exit 2, without a display or session bus.
#
#   tests/cli-contract.sh [BINDIR]      (default: zig-out/bin)
set -u

root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
bindir=${1:-$root/zig-out/bin}
status=0
version=$(sed -n 's/^ *\.version = "\(.*\)",.*/\1/p' "$root/build.zig.zon" | head -1)
work=$(mktemp -d) || exit 1
trap 'rm -rf "$work"' EXIT
mkdir -m 700 "$work/home" "$work/run"

# Every program the build installs; dkde-xcomp is a build of its own, checked
# when it is there.
for app in panel term files settings calc edit view tasks snip snap setup greeter pointer charmap clock calendar color idle pdf parted hex notify polkit polkit-ui help pdfcheck store stream osk compositor wm; do
    [ -x "$bindir/dkde-$app" ] || { echo "FAIL dkde-$app: not in $bindir" >&2; status=1; }
done

for prog in "$bindir"/dkde-*; do
    case $prog in *.exe) continue ;; esac   # Windows builds cannot run here
    name=$(basename "$prog")
    # No display, no bus, nothing of the user's: a program that wrongly went on
    # to start would find only empty folders. stdin closed so nothing waits.
    run() { env -i PATH=/usr/bin:/bin HOME="$work/home" XDG_RUNTIME_DIR="$work/run" DBUS_SESSION_BUS_ADDRESS=unix:path=/nonexistent timeout 10 "$prog" "$@" </dev/null; }

    out=$(run --version 2>/dev/null); rc=$?
    case $out in
        "$name "*)
            [ $rc -eq 0 ] || { echo "FAIL $name --version: exit $rc" >&2; status=1; }
            # A build from before the version changed is a stale one.
            case $name in
                dkde-seatd | dkde-session | dkde-greeter-session | dkde-greeter-start) ;;
                *) case $out in
                    *"$version"*) ;;
                    *) echo "FAIL $name --version: '$out' is not version $version" >&2; status=1 ;;
                   esac ;;
            esac ;;
        *) echo "FAIL $name --version: unexpected output '$out'" >&2; status=1 ;;
    esac

    help=$(run --help 2>/dev/null) || { echo "FAIL $name --help: nonzero exit" >&2; status=1; }
    [ -n "$help" ] || { echo "FAIL $name --help: says nothing" >&2; status=1; }

    # dkde-seatd forwards its options to seatd, so it cannot judge them.
    [ "$name" = dkde-seatd ] && continue
    run --no-such-option >/dev/null 2>&1; rc=$?
    [ $rc -eq 2 ] || { echo "FAIL $name --no-such-option: exit $rc, expected 2" >&2; status=1; }
done
[ $status -eq 0 ] && echo "ok   all programs in $bindir follow the command-line contract"
exit $status
