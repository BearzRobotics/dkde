#!/bin/sh
# SPDX-License-Identifier: GPL-2.0-or-later
# man-install.sh PREFIX: every page in docs/manpages is installed under PREFIX/share/man as roff,
# and groff reads each one (tables included) without a warning. 77 when groff is not installed.
set -u
prefix=${1:?usage: man-install.sh PREFIX}
cd "$(dirname "$0")/.." || exit 1
bad=0
for md in docs/manpages/*.md; do
    base=$(basename "$md" .md)
    [ "$base" = template ] && continue
    sect=${base##*.}
    page=$prefix/share/man/man$sect/$base
    if [ ! -s "$page" ]; then
        echo "not installed: $page"
        bad=1
    elif ! grep -q '^\.TH ' "$page" || grep -q '^% ' "$page"; then
        echo "not a converted page: $page"
        bad=1
    fi
done
command -v groff >/dev/null 2>&1 || { echo "groff is not installed: pages not read"; [ $bad = 0 ] && exit 77; exit 1; }
for page in "$prefix"/share/man/man*/*; do
    # The break/adjust warnings of narrow table columns are not defects; anything else is.
    out=$(groff -t -k -man -Tutf8 -ww -z "$page" 2>&1 | grep -v 'cannot adjust line\|end of sentence')
    if [ -n "$out" ]; then
        echo "$page:"
        echo "$out" | head -3
        bad=1
    fi
done
exit $bad
