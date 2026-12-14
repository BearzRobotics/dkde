#!/bin/sh
# SPDX-License-Identifier: GPL-2.0-or-later
# packaging/build.dksh installs the same files as packaging/build.sh: each
# scenario is staged by both and the two trees are compared.
#
#   tests/build-dksh.sh
set -u
root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
T=$(mktemp -d) || exit 1
trap 'rm -rf "$T"' EXIT
status=0
fail() { echo "FAIL $*" >&2; status=1; }

# stage IMPL DIR [VAR=value...]: install_extras of one implementation into DIR.
stage() {
    impl=$1; dir=$2; shift 2
    mkdir -p "$dir/etc/pam.d" "$dir/etc/greetd" "$dir/etc/dinit.d" "$dir/usr/lib/systemd/system"
    [ -f "$dir/etc/pam.d/common-auth" ] || [ -f "$dir/etc/pam.d/system-auth" ] || echo x > "$dir/etc/pam.d/${PAMFILE:-system-auth}"
    echo "my own greetd" > "$dir/etc/greetd/config.toml"
    echo "my own dbus" > "$dir/etc/dinit.d/dbus"
    printf '[Service]\nExecStart=/usr/bin/greetd\n' > "$dir/usr/lib/systemd/system/greetd.service"
    case $impl in
    sh) (cd "$root" && env DKDE_FUNCTIONS_ONLY=1 DESTDIR="$dir" PAM_DIR=/nonexistent "$@" \
            sh -c '. ./packaging/build.sh; install_extras' packaging/build.sh) ;;
    dksh) (cd "$root" && env DKDE_FUNCTIONS_ONLY=1 DESTDIR="$dir" PAM_DIR=/nonexistent "$@" \
            dksh -c 'source ./packaging/build.dksh
installExtras()') ;;
    esac
}

compare() {
    name=$1; shift
    rm -rf "$T/sh" "$T/dksh"
    stage sh "$T/sh" "$@" > "$T/sh.log" 2>&1; a=$?
    stage dksh "$T/dksh" "$@" > "$T/dksh.log" 2>&1; b=$?
    [ "$a" = "$b" ] || fail "$name: exit status $a (sh) against $b (dksh): $(tail -2 "$T/dksh.log")"
    diff -r "$T/sh" "$T/dksh" > "$T/diff.txt" 2>&1 || fail "$name: the staged trees differ: $(head -5 "$T/diff.txt")"
    sed "s|$T/sh|STAGE|g" "$T/sh.log" > "$T/a.log"; sed "s|$T/dksh|STAGE|g" "$T/dksh.log" > "$T/b.log"
    cmp -s "$T/a.log" "$T/b.log" || fail "$name: the messages differ: $(diff "$T/a.log" "$T/b.log" | head -4)"
}

compare "dinit, system PAM"
PAMFILE=common-auth compare "dinit, Debian PAM"
compare "dinit under another prefix" PREFIX=/opt/dkde
compare "sysvinit under another prefix" PREFIX=/opt/dkde INIT=sysvinit
compare "systemd with a given greetd" INIT=systemd GREETD_BIN=/opt/fake/greetd
compare "another greeter account" GREETD_USER=greeter INIT=none
compare "an unknown init" INIT=bogus
compare "an unknown PAM form" PAM_FORM=bogus

[ "$status" -eq 0 ] && echo "ok   build.dksh stages what build.sh stages"
exit "$status"
