#!/bin/sh
# dkde-remote's arguments and what it refuses, with stand-ins: no real session is touched.
set -u
cd "$(dirname "$0")/.." || exit 1
command -v dksh >/dev/null 2>&1 || { echo "SKIPPED: no dksh"; exit 77; }
tmp=$(mktemp -d) || exit 1
trap 'rm -rf "$tmp"' EXIT INT TERM
mkdir -m 700 "$tmp/run" "$tmp/bin"
fails=0
# expect STATUS TEXT ARGUMENT...
expect() {
    want=$1 text=$2
    shift 2
    out=$(env -i PATH="$tmp/bin:/usr/bin:/bin" HOME="$tmp" XDG_RUNTIME_DIR="$tmp/run" dksh scripts/dkde-remote "$@" 2>&1)
    got=$?
    if [ "$got" != "$want" ] || ! printf '%s' "$out" | grep -qF -- "$text"; then
        echo "FAIL: dkde-remote $*: status $got (want $want): $out"
        fails=$((fails + 1))
    fi
}
expect 0 "Usage: dkde-remote share" --help
expect 2 "say 'share' or 'new'"
expect 2 "unknown argument" serve
expect 2 "--size needs" new --size big
# pgrep-free session search finds only a real panel; without one there is nothing to share. A machine with a
# dkde session of this user running is left alone.
if ! pgrep -u "$(id -u)" -x dkde-panel >/dev/null 2>&1; then
    expect 1 "no dkde session" share
fi
[ $fails -eq 0 ] && echo "dkde-remote: ok"
exit $fails
