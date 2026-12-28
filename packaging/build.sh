#!/bin/sh
# SPDX-License-Identifier: GPL-2.0-or-later
# Build and install dkde from the release tarball (or a checkout), for a
# package or an image. Works offline: it uses the Zig dependencies in
# ./zig-pkg, which the release tarball carries.
#
#   packaging/build.sh                         # build only (into zig-out/stage/)
#   DESTDIR=/tmp/pkg packaging/build.sh install
#
# Settings (environment variables):
#   PREFIX     install prefix                      (default /usr)
#   DESTDIR    staging root for packaging          (default empty)
#   ZIG        the Zig 0.17.1 compiler             (default zig)
#   MODE       safe | small | fast                 (default safe)
#   CPU        Zig CPU target. "baseline" runs on any x86-64 and is right for
#              an image that must boot on old machines. "native" tunes for the
#              build machine and may not run elsewhere.        (default baseline)
#   TARGET     Zig target triple, only for cross builds, e.g. x86_64-linux-musl
#   FLAGS      extra zig build options, e.g. "-Doptimize=ReleaseSafe"
#   PAM_FORM   system (Slackware, LFS, dkrescue-style system-auth) | debian | auto
#              (default auto: by which of system-auth and common-auth /etc/pam.d has)
#   INIT       dinit | systemd | sysvinit | none   which service files to install (default dinit)
#   GREETD_USER  the account greetd runs the greeter as           (default _greetd)
#   COMPOSITOR yes | no   build and install dkde-compositor (wlroots)   (default yes)
#   WM         yes | no   build and install dkde-wm (X11, XCB)          (default yes)
#   XCOMP      yes | no   build and install dkde-xcomp (X11 compositing manager, EGL/GLES2)  (default: same as WM)
#   WLROOTS    wlroots version for the compositor: 0.19 or 0.20  (default: whichever pkg-config finds)
#   XCB_RANDR_PREFIX  folder with include/ and lib/ of libxcb-randr, if not system-wide
#   XCB_PREFIX        folder with include/ and lib/ of libxcb-composite, -damage and -xfixes, if not system-wide
#
# See packaging/PACKAGING.md for the dependencies and what is installed.
set -eu

here=$(cd "$(dirname "$0")" && pwd)
src=$(cd "$here/.." && pwd)
# A relative DESTDIR means a folder under where the script was run from. It is
# made absolute before the folder changes: the build takes only an absolute one.
case "${DESTDIR:-}" in
'' | /*) ;;
*) DESTDIR=$PWD/$DESTDIR ;;
esac
cd "$src"

PREFIX=${PREFIX:-/usr}
DESTDIR=${DESTDIR:-}
ZIG=${ZIG:-zig}
MODE=${MODE:-safe}
CPU=${CPU:-baseline}
TARGET=${TARGET:-}
FLAGS=${FLAGS:-}
# auto: by which of system-auth and common-auth the system has.
PAM_FORM=${PAM_FORM:-auto}
INIT=${INIT:-dinit}
GREETD_USER=${GREETD_USER:-_greetd}
# Where the session gets its seat: seatd, or logind (elogind or systemd). auto picks logind when elogind is
# installed. On a logind system greetd must not depend on seatd, and seatd must not run beside elogind: two
# programs then fight over the virtual terminal.
SEAT=${SEAT:-auto}
if [ "$SEAT" = auto ]; then
    SEAT=seatd
    for e in /usr/lib/elogind/elogind /usr/libexec/elogind /lib/elogind/elogind /usr/lib/systemd/systemd-logind; do
        [ ! -x "$e" ] || SEAT=logind
    done
fi
COMPOSITOR=${COMPOSITOR:-yes}
WM=${WM:-yes}
XCOMP=${XCOMP:-$WM}
WLROOTS=${WLROOTS:-}
XCB_RANDR_PREFIX=${XCB_RANDR_PREFIX:-}
XCB_PREFIX=${XCB_PREFIX:-}

# zig build install adds DESTDIR itself, so it must be in the environment.
export DESTDIR

say() { printf 'dkde: %s\n' "$*"; }
die() { printf 'dkde: %s\n' "$*" >&2; exit 1; }

check() {
    command -v "$ZIG" >/dev/null 2>&1 || die "Zig not found (set ZIG=/path/to/zig); dkde needs Zig 0.17.1 exactly."
    v=$("$ZIG" version)
    [ "$v" = "0.17.1" ] || die "Zig $v found, but dkde needs exactly 0.17.1."
    command -v pkg-config >/dev/null 2>&1 || die "pkg-config is required."
    missing=""
    for m in gtk4 gtk4-layer-shell-0 wayland-client libarchive fontconfig x11 xtst xkbcommon; do
        pkg-config --exists "$m" 2>/dev/null || missing="$missing $m"
    done
    # dkde-pdf signs and verifies with OpenSSL 3.5 or later (pdf-zig's pdf_openssl module).
    pkg-config --atleast-version=3.5 openssl 2>/dev/null || missing="$missing openssl>=3.5"
    [ -z "$missing" ] || die "missing development files for:$missing (see packaging/PACKAGING.md)"
    if [ "$COMPOSITOR" = yes ]; then
        if [ -z "$WLROOTS" ]; then
            for v in 0.19 0.20; do pkg-config --exists "wlroots-$v" 2>/dev/null && WLROOTS=$v; done
        fi
        [ -n "$WLROOTS" ] || die "dkde-compositor needs wlroots 0.19 or 0.20 development files (or COMPOSITOR=no)."
        command -v wayland-scanner >/dev/null 2>&1 || die "dkde-compositor needs wayland-scanner (or COMPOSITOR=no)."
        missing=""
        for m in "wlroots-$WLROOTS" wayland-server xkbcommon pixman-1 libinput glesv2 egl pangocairo cairo; do
            pkg-config --exists "$m" 2>/dev/null || missing="$missing $m"
        done
        [ -z "$missing" ] || die "dkde-compositor: missing development files for:$missing (or COMPOSITOR=no)"
    fi
    # The panel, idle, snip, color, snap and settings use these on X11, with or without dkde-wm.
    missing=""
    pkg-config --exists xcb 2>/dev/null || missing="$missing xcb"
    [ -n "$XCB_RANDR_PREFIX" ] || pkg-config --exists xcb-randr 2>/dev/null || missing="$missing xcb-randr"
    [ -z "$missing" ] || die "missing development files for:$missing (XCB_RANDR_PREFIX=DIR for a private libxcb-randr)"
    if [ "$WM" = yes ]; then
        missing=""
        for m in xkbcommon pangocairo cairo xcb-shape xcb-xfixes xcb-xinput; do
            pkg-config --exists "$m" 2>/dev/null || missing="$missing $m"
        done
        [ -z "$missing" ] || die "dkde-wm: missing development files for:$missing (or WM=no)"
    fi
    if [ "$XCOMP" = yes ]; then
        missing=""
        for m in xcb egl glesv2; do
            pkg-config --exists "$m" 2>/dev/null || missing="$missing $m"
        done
        if [ -z "$XCB_PREFIX" ]; then
            for m in xcb-composite xcb-damage xcb-xfixes; do
                pkg-config --exists "$m" 2>/dev/null || missing="$missing $m"
            done
        fi
        [ -z "$missing" ] || die "dkde-xcomp: missing development files for:$missing (or XCOMP=no; XCB_PREFIX=DIR for private libxcb-composite, -damage and -xfixes)"
    fi
    [ -d zig-pkg ] || die "no zig-pkg/ directory: use the release tarball, or run 'zig build --fetch' once with a network."
}

# The words of FLAGS that dkde-xcomp's build takes: it is a package of its own
# and stops at an option of the main build (-Dapp, -Dtest-ipc, ...).
xcomp_flags() {
    for word in $FLAGS; do
        case $word in
        -Doptimize=* | -Dstrip=* | -Dcpu=* | -Dtarget=*) printf '%s\n' "$word" ;;
        -D*) ;;
        *) printf '%s\n' "$word" ;;
        esac
    done
}

# Builds, and installs into $DESTDIR$PREFIX.
zig_install() {
    compositor=false wm=false
    [ "$COMPOSITOR" = yes ] && compositor=true
    [ "$WM" = yes ] && wm=true
    # --system: never touch the network, read dependencies from zig-pkg/.
    # This one build covers every program, with dkde-compositor and dkde-wm.
    # shellcheck disable=SC2086
    "$ZIG" build --release="$MODE" -Dcpu="$CPU" ${TARGET:+-Dtarget="$TARGET"} \
        -Dcompositor="$compositor" -Dwm="$wm" ${WLROOTS:+-Dwlroots="$WLROOTS"} \
        ${XCB_RANDR_PREFIX:+-Dxcb-randr-prefix="$XCB_RANDR_PREFIX"} \
        --system zig-pkg --prefix "$PREFIX" $FLAGS install
    # The X11 compositing manager is a separate Zig package; it shares the same
    # vendored dependencies and installs into the same prefix.
    if [ "$XCOMP" = yes ]; then
        say "building dkde-xcomp"
        # shellcheck disable=SC2086
        (cd src/xcomp && "$ZIG" build --release="$MODE" -Dcpu="$CPU" ${TARGET:+-Dtarget="$TARGET"} \
            ${XCB_PREFIX:+-Dxcb-prefix="$XCB_PREFIX"} \
            --system "$src/zig-pkg" --prefix "$PREFIX" $(xcomp_flags) install)
    fi
}

build() {
    check
    say "building (mode $MODE, cpu $CPU${TARGET:+, target $TARGET}${WLROOTS:+, wlroots $WLROOTS})"
    # New folders get mode 755 whatever the umask of the caller.
    umask 022
    zig_install
    fix_modes
    fix_exec_paths
}

# The session entries and the "show in folder" D-Bus service start dkde programs by bare name, which
# needs $PREFIX/bin in the PATH of the login manager and of D-Bus; name the installed program instead.
fix_exec_paths() {
    bin=$PREFIX/bin
    share=$DESTDIR$PREFIX/share
    fix_exec "$share/wayland-sessions/dkde.desktop" "s|wayland dkde-session\$|wayland $bin/dkde-session|"
    fix_exec "$share/wayland-sessions/dkde-labwc.desktop" "s|labwc dkde-session\$|labwc $bin/dkde-session|"
    fix_exec "$share/xsessions/dkde-x11.desktop" "s|^Exec=dkde-session |Exec=$bin/dkde-session |"
    fix_exec "$share/dbus-1/services/dkde-files.FileManager1.service" "s|^Exec=/usr/bin/env dkde-files |Exec=$bin/dkde-files |"
}

# Applies the sed expression $2 to the file $1 (when it was installed), keeping the file's mode.
fix_exec() {
    [ -f "$1" ] || return 0
    edited=$(mktemp) || die "cannot make a temporary file"
    sed -e "$2" "$1" > "$edited" && cat "$edited" > "$1"
    rm -f "$edited"
}

# The files take their modes from the build folder: they are made owner-writable and not writable by
# group or others (a package built under umask 002 would ship group-writable programs and init scripts).
# Only the files dkde installed: $PREFIX holds everyone else's too. A second install into an empty
# folder gives the list of them.
fix_modes() {
    modes=$(mktemp -d)
    trap 'rm -rf "$modes"' EXIT
    (
        DESTDIR=$modes
        export DESTDIR
        zig_install >/dev/null
    )
    installed=$(cd "$DESTDIR$PREFIX" && pwd)
    (cd "$modes$PREFIX" && find . -type f -exec sh -c 'cd "$1" && shift && chmod u+rwX,go+rX,go-w "$@"' sh "$installed" {} +)
    rm -rf "$modes"
    trap - EXIT
}

# Puts the file $1 at $2 with mode $3. A file already there that differs is the
# system's or the user's own and stays: ours goes beside it as $2.dkde-new.
install_config() {
    if { [ -e "$2" ] || [ -L "$2" ]; } && ! cmp -s "$1" "$2"; then
        install -m "$3" "$1" "$2.dkde-new"
        say "kept your $2; the new version is $2.dkde-new"
    else
        install -m "$3" "$1" "$2"
    fi
}

# Which of the two ways PAM files are written here, from the staged tree or the
# system. A wrong guess leaves a login screen that cannot sign anyone in.
choose_pam_form() {
    case "$PAM_FORM" in
    system | debian) return 0 ;;
    auto) ;;
    *) die "unknown PAM_FORM=$PAM_FORM (system or debian)" ;;
    esac
    for dir in "$DESTDIR/etc/pam.d" "${PAM_DIR:-/etc/pam.d}"; do
        if [ -f "$dir/common-auth" ]; then PAM_FORM=debian; return 0; fi
        if [ -f "$dir/system-auth" ]; then PAM_FORM=system; return 0; fi
    done
    die "found neither system-auth nor common-auth in /etc/pam.d: set PAM_FORM=system or PAM_FORM=debian"
}

install_extras() {
    choose_pam_form
    say "installing session files into ${DESTDIR:-/}"
    etc="$DESTDIR/etc"
    made=$(mktemp -d) || die "cannot make a temporary folder"
    # greetd: the greeter session, and the PAM service it logs in through.
    install -d "$etc/greetd" "$etc/pam.d"
    sed -e "s|_greetd|$GREETD_USER|" -e "s|^command = \"dkde-greeter-session\"|command = \"$PREFIX/bin/dkde-greeter-session\"|" data/greetd/config.toml > "$made/config.toml"
    install_config "$made/config.toml" "$etc/greetd/config.toml" 644
    if [ "$PAM_FORM" = debian ]; then
        cat > "$made/greetd.pam" <<'PAM'
auth     include  common-auth
account  include  common-account
password include  common-password
session  include  common-session
PAM
    else
        cat > "$made/greetd.pam" <<'PAM'
auth       include    system-auth
account    include    system-account
password   include    system-password
session    include    system-session
PAM
    fi
    # The guest session (dkde-guest(8)): inert until greeter.toml turns it on.
    { printf 'auth     [success=done default=ignore]  pam_exec.so quiet %s/bin/dkde-guest auth\n' "$PREFIX"
      cat "$made/greetd.pam"
      printf 'session  required  pam_exec.so quiet %s/bin/dkde-guest session\n' "$PREFIX"; } > "$made/greetd.pam.new"
    mv "$made/greetd.pam.new" "$made/greetd.pam"
    install_config "$made/greetd.pam" "$etc/pam.d/greetd" 644
    # The greeter remembers the last session here (writable by the greeter's account).
    install -d -m 755 "$DESTDIR/var/cache/dkde-greeter"
    chown "$GREETD_USER" "$DESTDIR/var/cache/dkde-greeter" 2>/dev/null || true
    # The greeter's own folder for each account's last session and layout (R5-BLD-009): made here, mode 0700 and the
    # greeter's, so the greeter never falls back to keeping them in the world-writable `users` folder below.
    install -d -m 700 "$DESTDIR/var/cache/dkde-greeter/state"
    chown "$GREETD_USER" "$DESTDIR/var/cache/dkde-greeter/state" 2>/dev/null || true
    # Each account's panel leaves a scaled copy of its wallpaper and picture here for the login screen
    # (common/greetersync.zig). Anyone may add a file; sticky, so only its owner may remove or replace it.
    install -d -m 1777 "$DESTDIR/var/cache/dkde-greeter/users"
    chmod 1777 "$DESTDIR/var/cache/dkde-greeter/users" 2>/dev/null || true
    # The seatd service files name dkde-seatd where this build installs it.
    sed "s|/usr/bin/dkde-seatd|$PREFIX/bin/dkde-seatd|g" data/dinit.d/seatd > "$made/seatd.dinit"
    sed "s|/usr/bin/dkde-seatd|$PREFIX/bin/dkde-seatd|g" data/sysvinit/seatd > "$made/seatd.sysv"
    case "$INIT" in
    dinit)
        # The packaged services live in /lib/dinit.d; /etc/dinit.d is left to the administrator's own and wins.
        install -d "$DESTDIR/lib/dinit.d"
        for f in data/dinit.d/*; do
            name=$(basename "$f")
            [ "$name" != seatd ] || f=$made/seatd.dinit
            if [ "$SEAT" = logind ]; then
                [ "$name" != seatd ] || continue
                if [ "$name" = greetd ]; then
                    grep -v '^depends-on *= *seatd$' "$f" > "$made/greetd.dinit"
                    f=$made/greetd.dinit
                fi
            fi
            install_config "$f" "$DESTDIR/lib/dinit.d/$name" 644
        done
        ;;
    systemd)
        # The distribution's own unit stays (the new one goes beside it), and ExecStart names the greetd that this
        # system has: GREETD_BIN, else the one on PATH, else /usr/sbin/greetd.
        greetd_bin=${GREETD_BIN:-$(command -v greetd 2>/dev/null || true)}
        [ -n "$greetd_bin" ] || greetd_bin=/usr/sbin/greetd
        sed "s|^ExecStart=.*|ExecStart=$greetd_bin|" data/systemd/greetd.service > "$made/greetd.service"
        install -d "$DESTDIR/usr/lib/systemd/system"
        install_config "$made/greetd.service" "$DESTDIR/usr/lib/systemd/system/greetd.service" 644
        ;;
    sysvinit)
        install -d "$etc/rc.d"
        install_config data/sysvinit/greetd "$etc/rc.d/rc.greetd" 755
        [ "$SEAT" = logind ] || install_config "$made/seatd.sysv" "$etc/rc.d/rc.seatd" 755
        ;;
    none) ;;
    *) rm -rf "$made"; die "unknown INIT=$INIT" ;;
    esac
    rm -rf "$made"
    # The user config template is written by dkde-setup on first login, not here.
}

# The tests load the functions above without running anything.
if [ -n "${DKDE_FUNCTIONS_ONLY:-}" ]; then
    # shellcheck disable=SC2317
    return 0 2>/dev/null || exit 0
fi

case "${1:-build}" in
check) check ;;
# "zig build" always installs what it builds, so building only means installing
# into a folder of our own: nothing outside the source tree is written, whatever
# DESTDIR and PREFIX are.
build) DESTDIR="$src/zig-out/stage"; build; say "built into $DESTDIR (nothing installed)" ;;
install) build; install_extras ;;
*) die "usage: $0 [check|build|install]" ;;
esac
say "done"
