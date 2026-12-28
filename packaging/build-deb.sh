#!/bin/sh
# SPDX-License-Identifier: GPL-2.0-or-later
# Builds a .deb of dkde for the Debian or Ubuntu system it runs on.
#
#   packaging/build-deb.sh            # writes dist/dkde_VERSION_ARCH.deb
#
# The package holds the programs, data and session entries only. It writes
# nothing under /etc, so the system's login manager stays; pick "dkde" in its
# session list. The settings of packaging/build.sh apply (ZIG, MODE, CPU, ...).
set -eu

src=$(cd "$(dirname "$0")/.." && pwd)
cd "$src"
die() { printf 'dkde: %s\n' "$*" >&2; exit 1; }
command -v dpkg-deb >/dev/null && command -v dpkg-shlibdeps >/dev/null ||
    die "dpkg-deb and dpkg-shlibdeps are needed (packages dpkg and dpkg-dev)."

version=$(sed -n 's/^ *\.version = "\(.*\)",$/\1/p' build.zig.zon)
[ -n "$version" ] || die "no version in build.zig.zon"
# "~" sorts before the final release: 0.3.9~rc20 is older than 0.3.9.
version=$(printf '%s' "$version" | sed 's/-/~/')
# A test package that is not a release: DEB_VERSION=0.3.9~rc24+test1 sorts above rc24 and below rc25.
[ -z "${DEB_VERSION:-}" ] || version=$DEB_VERSION
arch=$(dpkg --print-architecture)

# A file left by an earlier build must not get into the package.
rm -rf zig-out/stage
PREFIX=/usr sh packaging/build.sh build

umask 022
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
root=$work/root
mkdir -p "$root" "$work/debian" "$root/DEBIAN"
cp -a zig-out/stage/. "$root/"
chmod 755 "$root"
[ -d "$root/usr/bin" ] || die "the build installed nothing into usr/bin"
install -d "$root/usr/share/doc/dkde"
cat LICENSE NOTICE > "$root/usr/share/doc/dkde/copyright"
# Debian policy: manual pages are compressed (the pages are plain files with no links between them).
[ ! -d "$root/usr/share/man" ] || find "$root/usr/share/man" -type f -name '*.[1-9]' -exec gzip -9n {} +

# The library dependencies, from what the programs are linked against.
printf 'Source: dkde\n\nPackage: dkde\nArchitecture: %s\n' "$arch" > "$work/debian/control"
elves=$(find "$root/usr" -type f -exec sh -c '
    for f; do if [ "$(head -c 4 "$f" | od -An -c | tr -d " ")" = "177ELF" ]; then printf "%s\n" "$f"; fi; done' sh {} +)
# shellcheck disable=SC2086  # the paths are dkde's own and hold no spaces
shlibs=$(cd "$work" && dpkg-shlibdeps -O $elves)
shlibs=${shlibs#shlibs:Depends=}
[ -n "$shlibs" ] || die "dpkg-shlibdeps found no dependencies"

cat > "$root/DEBIAN/control" <<EOF
Package: dkde
Version: $version
Architecture: $arch
Maintainer: BearzRobotics <noreply@github.com>
Section: x11
Priority: optional
Installed-Size: $(du -sk "$root/usr" | cut -f1)
Depends: $shlibs, swaylock, dbus-daemon, shared-mime-info, wl-clipboard
Recommends: papirus-icon-theme, fonts-noto-core, xwayland, librsvg2-common, webp-pixbuf-loader, wireplumber, udisks2
Suggests: labwc
Homepage: https://github.com/BearzRobotics/dkde
Description: small Wayland desktop with a classic taskbar layout
 Taskbar, start menu, its own compositor and X11 window manager, and a set
 of apps (terminal, files, settings, editor, PDF viewer and more).
 .
 The installed scripts need dksh 0.14.0 or newer as /usr/bin/dksh.
EOF

# dksh has no Debian package, so it cannot be a dependency: check for it here.
cat > "$root/DEBIAN/preinst" <<'EOF'
#!/bin/sh
set -e
if [ ! -x /usr/bin/dksh ]; then
    echo "dkde: /usr/bin/dksh is missing; install dksh 0.14.0 or newer first." >&2
    exit 1
fi
EOF
chmod 755 "$root/DEBIAN/preinst"

mkdir -p dist
out=dist/dkde_${version}_$arch.deb
dpkg-deb --root-owner-group --build "$root" "$out"
printf 'dkde: wrote %s\n' "$src/$out"
