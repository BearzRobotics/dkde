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
    mkdir -p "$dir/etc/pam.d" "$dir/etc/greetd" "$dir/lib/dinit.d" "$dir/usr/lib/systemd/system"
    [ -f "$dir/etc/pam.d/common-auth" ] || [ -f "$dir/etc/pam.d/system-auth" ] || echo x > "$dir/etc/pam.d/${PAMFILE:-system-auth}"
    echo "my own greetd" > "$dir/etc/greetd/config.toml"
    echo "my own dbus" > "$dir/lib/dinit.d/dbus"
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
    # Two implementations that both stop before installing anything are equal too: say so. The seeded
    # greetd config is "my own", so a run that got as far as installing leaves the new one beside it.
    case $name in
    "an unknown PAM form") ;;
    *) [ -f "$T/sh/etc/greetd/config.toml.dkde-new" ] && [ -f "$T/dksh/etc/greetd/config.toml.dkde-new" ] ||
        fail "$name: nothing was installed ($(tail -1 "$T/sh.log"))" ;;
    esac
}

compare "dinit, system PAM"
PAMFILE=common-auth compare "dinit, Debian PAM"
compare "dinit under another prefix" PREFIX=/opt/dkde
compare "sysvinit under another prefix" PREFIX=/opt/dkde INIT=sysvinit
compare "systemd with a given greetd" INIT=systemd GREETD_BIN=/opt/fake/greetd
compare "another greeter account" GREETD_USER=greeter INIT=none
compare "an unknown init" INIT=bogus
compare "an unknown PAM form" PAM_FORM=bogus

# Modes are changed on the files dkde installed and nothing else: the prefix (/usr) holds everyone's
# files. Stand-ins for zig and pkg-config; the whole script runs, from a copy of packaging/.
mkdir -p "$T/bin" "$T/src/packaging" "$T/src/zig-pkg" "$T/src/src/xcomp"
cp "$root/packaging/build.sh" "$root/packaging/build.dksh" "$T/src/packaging/"
cat > "$T/bin/zig" <<'ZIG'
#!/bin/sh
[ "$1" = version ] && { echo 0.17.1; exit 0; }
case $PWD in */src/xcomp) for a; do case $a in -Dapp=*) echo "invalid option -Dapp" >&2; exit 1 ;; esac; done ;; esac
while [ $# -gt 0 ]; do [ "$1" = --prefix ] && prefix=$2; shift; done
mkdir -p "$DESTDIR$prefix/bin"
echo built > "$DESTDIR$prefix/bin/dkde-standin"
chmod 775 "$DESTDIR$prefix/bin/dkde-standin"
ZIG
printf '#!/bin/sh\nexit 0\n' > "$T/bin/pkg-config"
cp "$T/bin/pkg-config" "$T/bin/wayland-scanner"
chmod 755 "$T/bin"/*
for impl in sh dksh; do
    rm -rf "$T/usr" "$T/src/zig-out"
    mkdir -p "$T/usr/bin"
    echo secret > "$T/usr/bin/other"; chmod 660 "$T/usr/bin/other"
    PATH="$T/bin:$PATH" PREFIX="$T/usr" $impl "$T/src/packaging/build.$([ $impl = sh ] && echo sh || echo dksh)" build \
        > "$T/modes.log" 2>&1 || fail "$impl: build with stand-ins: $(tail -3 "$T/modes.log")"
    [ "$(stat -c %a "$T/usr/bin/other")" = 660 ] || fail "$impl: a file dkde did not install had its mode changed"
    [ "$(stat -c %a "$T/src/zig-out/stage$T/usr/bin/dkde-standin")" = 755 ] || fail "$impl: an installed file kept a group-writable mode"
done

# The session entries and the D-Bus service name the installed programs, under any prefix, alike in both.
for impl in sh dksh; do
    rm -rf "$T/x$impl"
    for pair in wayland-sessions/dkde.desktop wayland-sessions/dkde-labwc.desktop xsessions/dkde-x11.desktop dbus-1/services/dkde-files.FileManager1.service; do
        mkdir -p "$T/x$impl/opt/dkde/share/$(dirname "$pair")"
        cp "$root/data/$(basename "$pair")" "$T/x$impl/opt/dkde/share/$pair"
    done
    case $impl in
    sh) (cd "$root" && env DKDE_FUNCTIONS_ONLY=1 DESTDIR="$T/xsh" PREFIX=/opt/dkde sh -c '. ./packaging/build.sh; fix_exec_paths' packaging/build.sh) ;;
    dksh) (cd "$root" && env DKDE_FUNCTIONS_ONLY=1 DESTDIR="$T/xdksh" PREFIX=/opt/dkde dksh -c 'source ./packaging/build.dksh
fixExecPaths()') ;;
    esac > "$T/exec-$impl.log" 2>&1 || fail "$impl: fixing the Exec lines: $(tail -2 "$T/exec-$impl.log")"
done
diff -r "$T/xsh" "$T/xdksh" > /dev/null 2>&1 || fail "the Exec lines differ between build.sh and build.dksh"
for want in 'wayland-sessions/dkde.desktop:Exec=env DKDE_SESSION_TYPE=wayland /opt/dkde/bin/dkde-session' \
    'wayland-sessions/dkde-labwc.desktop:Exec=env DKDE_SESSION_TYPE=wayland DKDE_COMPOSITOR=labwc /opt/dkde/bin/dkde-session' \
    'xsessions/dkde-x11.desktop:Exec=/opt/dkde/bin/dkde-session --x11' \
    'dbus-1/services/dkde-files.FileManager1.service:Exec=/opt/dkde/bin/dkde-files --service'; do
    grep -qxF "${want#*:}" "$T/xsh/opt/dkde/share/${want%%:*}" || fail "${want%%:*} does not say: ${want#*:}"
done

# A relative DESTDIR is a folder under the caller's, for the main build and for dkde-xcomp.
cp -R "$root/data" "$T/src/data"
for impl in sh dksh; do
    rm -rf "$T/caller" "$T/src/pkg" "$T/src/src/xcomp/pkg"
    mkdir -p "$T/caller"
    (cd "$T/caller" && PATH="$T/bin:$PATH" FLAGS="-Dapp=calc -Dstrip=false" DESTDIR=pkg PREFIX=/usr INIT=none PAM_FORM=system XCOMP=yes \
        $impl "$T/src/packaging/build.$impl" install) > "$T/rel.log" 2>&1 || fail "$impl: install into a relative DESTDIR: $(tail -3 "$T/rel.log")"
    [ -f "$T/caller/pkg/usr/bin/dkde-standin" ] || fail "$impl: a relative DESTDIR is not under the caller's folder"
    [ ! -e "$T/src/pkg" ] && [ ! -e "$T/src/src/xcomp/pkg" ] || fail "$impl: a relative DESTDIR made a folder in the sources"
done

# libxcb-randr is needed without dkde-wm too: the check says so instead of the build failing later.
printf '#!/bin/sh\ncase $2 in xcb-randr) exit 1 ;; esac\n' > "$T/bin/pkg-config"
for impl in sh dksh; do
    PATH="$T/bin:$PATH" WM=no $impl "$T/src/packaging/build.$impl" check > "$T/check.log" 2>&1 &&
        fail "$impl: check passed with WM=no and no xcb-randr"
    grep -q xcb-randr "$T/check.log" || fail "$impl: check did not name xcb-randr: $(tail -2 "$T/check.log")"
done

[ "$status" -eq 0 ] && echo "ok   build.dksh stages what build.sh stages"
exit "$status"
