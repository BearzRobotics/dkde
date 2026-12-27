#!/bin/sh
# SPDX-License-Identifier: GPL-2.0-or-later
# Makes the release source tarball: the committed source plus the Zig
# dependencies (zig-pkg/), so it builds with no network.
#
#   scripts/make-source-tarball.sh [version]      -> dist/dkde-v<version>.tar.gz
#
# The version defaults to the one in build.zig.zon. Run it from a clean
# checkout of the commit being released.
set -eu

root=$(cd "$(dirname "$0")/.." && pwd)
cd "$root"

version=${1:-$(sed -n 's/.*\.version = "\(.*\)".*/\1/p' build.zig.zon | head -n 1)}
name="dkde-v$version"
zig=${ZIG:-zig}
out="$root/dist"

if [ -n "$(git status --porcelain --untracked-files=no)" ]; then
    echo "make-source-tarball: the working tree has uncommitted changes; they would not be in the tarball." >&2
    exit 1
fi

stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
mkdir -p "$out"

# Through a file, not a pipe: sh does not see a failure on the left of a pipe.
git archive --format=tar --prefix="$name/" -o "$stage/source.tar" HEAD
tar -x -C "$stage" -f "$stage/source.tar"
rm "$stage/source.tar"

# The dependencies are fetched afresh into the staged copy, from the committed
# manifests only. The checkout's own zig-pkg/ is never copied: it keeps every
# package ever fetched, and may lack one that a new pin needs. --fetch=all
# takes the lazy dependencies too, which an offline build cannot get later.
# src/xcomp is a build of its own; packaging/build.sh gives it the same folder.
echo "fetching the Zig dependencies..."
# A cache of its own: an old entry in the user's global Zig cache can make a fetch report a hash
# mismatch for a package that is fine.
export ZIG_GLOBAL_CACHE_DIR="$stage/zig-global-cache"
# Zig fetches a git dependency (zigimg, uucode) with its own client, which can be slow or have the connection closed
# ("HttpConnectionClosing"); what it already fetched is kept, so asking again goes on from there.
fetch_all() {
    n=1
    while [ "$n" -le 6 ]; do
        (cd "$1" && "$zig" build --fetch=all) && return 0
        echo "make-source-tarball: the fetch failed (try $n of 6)" >&2
        n=$((n + 1))
        sleep 5
    done
    echo "make-source-tarball: the Zig dependencies could not be fetched" >&2
    return 1
}
fetch_all "$stage/$name" || exit 1
fetch_all "$stage/$name/src/xcomp" || exit 1
if [ -d "$stage/$name/src/xcomp/zig-pkg" ]; then
    cp -a "$stage/$name/src/xcomp/zig-pkg/." "$stage/$name/zig-pkg/"
fi
# Only the sources and zig-pkg/ belong in the tarball.
rm -rf "$stage/$name/src/xcomp/zig-pkg" "$stage/$name/.zig-cache" "$stage/$name/src/xcomp/.zig-cache"

# Reproducible-ish: fixed owner and sorted names.
tar --owner=0 --group=0 --numeric-owner --sort=name -C "$stage" -cf "$stage/$name.tar" "$name"
gzip -9n < "$stage/$name.tar" > "$out/$name.tar.gz"
(cd "$out" && sha256sum "$name.tar.gz" > "$name.tar.gz.sha256")

echo "wrote $out/$name.tar.gz"
cat "$out/$name.tar.gz.sha256"
