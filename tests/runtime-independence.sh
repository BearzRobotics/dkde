#!/bin/sh
# SPDX-License-Identifier: GPL-2.0-or-later
# DKDE-020, DKDE-022, DKDE-070: each graphical program starts and keeps running
# with the panel stopped, no session D-Bus and no other DKDE program on PATH.
#
#   tests/runtime-independence.sh [BINDIR [APP...]]
#
# Needs a Wayland display (WAYLAND_DISPLAY) with the usual XDG_RUNTIME_DIR.
# A program passes if it is still running after SECONDS (default 4), stops on
# SIGTERM without crashing, and its output shows no panic, leak or CRITICAL.
# A program that is not built is a failure. The ones that cannot be run this way
# are listed with the reason.
set -u

root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
bindir=${1:-$root/zig-out/bin}
[ "$#" -gt 0 ] && shift
apps=${*:-calc calendar charmap clock color edit files help hex parted pdf settings snip store tasks term view}
not_run="greeter:needs greetd's socket
panel:needs a compositor with layer-shell, and starts the programs set to start at sign-in
pointer:a test tool with no window
polkit-ui:is started by the polkit agent for a request
snap:needs the compositor's window list"
wait_s=${SECONDS_TO_RUN:-4}
data=$root/data

if [ -z "${WAYLAND_DISPLAY:-}" ]; then
    echo "SKIP: no WAYLAND_DISPLAY; cannot start graphical programs" >&2
    exit 77
fi

runtime=${XDG_RUNTIME_DIR:-}
case $WAYLAND_DISPLAY in
    /*) socket=$WAYLAND_DISPLAY ;;
    *) socket=$runtime/$WAYLAND_DISPLAY ;;
esac

work=$(mktemp -d)
pid=
# An interrupt or the end of the run stops the program that is still running, then clears the folder.
trap '[ -z "$pid" ] || kill -KILL "$pid" 2>/dev/null; rm -rf "$work"' EXIT
trap 'exit 130' INT TERM
status=0
ran=0

# The system's programs without any dkde ones, which may be installed there.
system=$work/system
mkdir -p "$system"
for dir in /usr/bin /bin; do
    for tool in "$dir"/*; do
        name=${tool##*/}
        case $name in dkde-*) continue ;; esac
        # (-L too: a link that leads nowhere is there all the same.)
        [ -e "$system/$name" ] || [ -L "$system/$name" ] || ln -s "$tool" "$system/$name"
    done
done

if [ "$#" -eq 0 ]; then
    printf '%s\n' "$not_run" | while IFS=: read -r app why; do echo "SKIP $app: $why"; done
fi

for app in $apps; do
    prog=$bindir/dkde-$app
    [ -x "$prog" ] || { echo "FAIL $app: $prog is not built"; status=1; continue; }
    ran=$((ran + 1))

    # PATH holds only this program, so nothing can start a sibling.
    only=$work/path-$app
    mkdir -p "$only" "$work/home-$app"
    # A runtime folder of its own, with only the Wayland socket in it: with the
    # real one, GLib finds the session bus there whatever the address says.
    mkdir -m 700 "$work/run-$app"
    ln -s "$socket" "$work/run-$app/wayland-test"
    ln -sf "$prog" "$only/dkde-$app"

    log=$work/$app.log
    # Private HOME/XDG dirs so a failure cannot touch the real configuration.
    env -u DISPLAY \
        DKDE_STORE_SAMPLE=1 \
        DBUS_SESSION_BUS_ADDRESS=unix:path=/nonexistent DBUS_SYSTEM_BUS_ADDRESS=unix:path=/nonexistent \
        XDG_RUNTIME_DIR="$work/run-$app" WAYLAND_DISPLAY=wayland-test \
        PATH="$only:$system" HOME="$work/home-$app" \
        XDG_CONFIG_HOME="$work/home-$app/config" XDG_STATE_HOME="$work/home-$app/state" \
        XDG_CACHE_HOME="$work/home-$app/cache" XDG_DATA_HOME="$work/home-$app/data" \
        DKDE_DATA_DIR="$data" \
        "$only/dkde-$app" >"$log" 2>&1 </dev/null &
    pid=$!
    sleep "$wait_s"
    if kill -0 "$pid" 2>/dev/null; then
        kill -TERM "$pid" 2>/dev/null
        # A program that ignores SIGTERM (a stuck dialog) is given ten seconds, then killed: that is a failure.
        n=0
        while kill -0 "$pid" 2>/dev/null && [ "$n" -lt 100 ]; do sleep 0.1; n=$((n + 1)); done
        if kill -0 "$pid" 2>/dev/null; then kill -KILL "$pid" 2>/dev/null; fi
        wait "$pid" 2>/dev/null; rc=$?
        [ "$n" -lt 100 ] || rc=hang
        case $rc in
            0|143)
                if grep -E 'panic|Segmentation fault|SafeAllocator|CRITICAL|leaked' "$log" >/dev/null; then
                    echo "FAIL $app: ran, but its output shows a fault"
                    grep -E -m5 'panic|Segmentation fault|SafeAllocator|CRITICAL|leaked' "$log" | sed 's/^/       /'
                    status=1
                else
                    echo "ok   $app"
                fi ;;
            hang) echo "FAIL $app: still running ten seconds after SIGTERM"; status=1 ;;
            *) echo "FAIL $app: running, but exit $rc after SIGTERM"; status=1 ;;
        esac
    else
        wait "$pid" 2>/dev/null; rc=$?
        echo "FAIL $app: exited with $rc within ${wait_s}s"
        sed 's/^/       /' "$log" | tail -n 5
        status=1
    fi
    pid=
done
[ "$ran" -gt 0 ] || { echo "FAIL: nothing was run"; status=1; }
exit $status
