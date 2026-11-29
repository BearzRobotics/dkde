#!/bin/sh
# SPDX-License-Identifier: GPL-2.0-or-later
# Checks of the session scripts that need no display: which runtime folders
# they accept, and that the login screen never starts labwc bare.
#
#   tests/session-scripts.sh
set -u
root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
T=$(mktemp -d) || exit 1
trap 'rm -rf "$T"' EXIT
status=0
fail() { echo "FAIL $*" >&2; status=1; }

for script in dkde-session dkde-greeter-session; do
    sed -n '/^private_dir() {$/,/^}$/p' "$root/scripts/$script" > "$T/$script.func"
    [ -s "$T/$script.func" ] || { fail "$script: no private_dir"; continue; }
    (
        . "$T/$script.func"
        d="$T/$script"; mkdir "$d"
        private_dir "$d/new" && [ -d "$d/new" ] || fail "$script: a free name is made and used"
        mkdir -m 777 "$d/open"
        private_dir "$d/open" || fail "$script: one's own folder is closed and used"
        case $(ls -ld "$d/open") in drwx------*) ;; *) fail "$script: its own folder was left open" ;; esac
        ln -s "$d/new" "$d/link"
        private_dir "$d/link" && fail "$script: a link was accepted, even to a good folder"
        ln -s "$d/nowhere" "$d/dangling"
        private_dir "$d/dangling" && fail "$script: a dangling link was accepted"
        [ -e "$d/nowhere" ] && fail "$script: something was made through a link"
        : > "$d/file"
        private_dir "$d/file" && fail "$script: a file was accepted"
        # A folder of somebody else's (root's, for anyone but root).
        [ "$(id -u)" = 0 ] || { private_dir /usr && fail "$script: another user's folder was accepted"; }
        exit "$status"
    ) || status=1
done
cmp -s "$T/dkde-session.func" "$T/dkde-greeter-session.func" || fail "the two scripts' private_dir differ"
grep -E '^[^#]*\blabwc -s ' "$root/scripts/dkde-greeter-session" && fail "the login screen starts labwc without its configuration"
for f in rc.xml menu.xml; do [ -f "$root/data/labwc-greeter/$f" ] || fail "data/labwc-greeter/$f is missing"; done
[ "$status" -eq 0 ] && echo "ok   session scripts"
exit "$status"
