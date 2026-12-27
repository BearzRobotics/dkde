#!/bin/sh
# dkde-theme: the scaffold is a valid theme, check finds what is wrong, list and try work, and the
# key lists in the script are the ones in src/common/theme.zig.
set -u
cd "$(dirname "$0")/.." || exit 1
fail() { echo "FAIL dkde-theme: $*" >&2; exit 1; }
command -v dksh >/dev/null 2>&1 || { echo "skip dkde-theme: dksh is not installed"; exit 77; }
T=$(mktemp -d "${TMPDIR:-/tmp}/dkde-theme-test.XXXXXX") || exit 1
trap 'rm -rf "$T"' EXIT
S=scripts/dkde-theme
# An install runs dkde-reload styles: it must not signal the programs of the session this test runs in.
DBUS_SESSION_BUS_ADDRESS=unix:path=/nonexistent; export DBUS_SESSION_BUS_ADDRESS

dksh "$S" new Fenrir "$T" >/dev/null || fail "new"
for f in theme.toml style.css Makefile README.md wallpapers/README icons/README fonts/README; do
	[ -f "$T/Fenrir/$f" ] || fail "new did not make $f"
done
grep -q '^name = "Fenrir"' "$T/Fenrir/theme.toml" || fail "the name is not in theme.toml"
grep -q '@NAME@' "$T/Fenrir"/* 2>/dev/null && fail "a placeholder was left in the scaffold"
dksh "$S" check "$T/Fenrir" >/dev/null 2>&1 || fail "the empty theme does not check"
dksh "$S" new Fenrir "$T" >/dev/null 2>&1 && fail "new overwrote a folder"
dksh "$S" new ../x "$T" >/dev/null 2>&1; [ $? -eq 2 ] || fail "a bad name is status 2"
dksh "$S" new .hidden "$T" >/dev/null 2>&1; [ $? -eq 2 ] || fail "a name with a leading dot is status 2"

# Every key the scaffold comments out is a key the checker accepts, when switched on.
cp -r "$T/Fenrir" "$T/On"
sed -i -e 's/^# \(accent\|dark\|font\|monospace-font\|icon-theme\|ui-icon-theme\|cursor-theme\|color-scheme\) = /\1 = /' \
	-e 's/^# \(bg\|fg\|surface\) = ""[ ]*#.*/\1 = "#112233"/' "$T/On/theme.toml"
dksh "$S" check "$T/On" >/dev/null 2>&1 || fail "keys switched on do not check"

# A comment after a table's name is a comment; colours outside the colour tables are checked too.
mkdir "$T/Comment"
printf '[theme] # names\nname = "Comment"\n[appearance] # look\naccent = "#112233"\n' > "$T/Comment/theme.toml"
dksh "$S" check "$T/Comment" >/dev/null 2>&1 || fail "a comment after a table name is refused"
for bad in 'appearance accent' 'wallpaper color' 'terminal color-background' 'terminal color-3'; do
	set -- $bad
	printf '[theme]\nname = "Comment"\n[%s]\n%s = "red; }"\n' "$1" "$2" > "$T/Comment/theme.toml"
	dksh "$S" check "$T/Comment" >/dev/null 2>&1 && fail "[$1] $2: a value that is not a colour was accepted"
done
printf '[theme]\nname = "Comment"\n[terminal]\ncolor-scheme = "Some_Scheme"\n' > "$T/Comment/theme.toml"
dksh "$S" check "$T/Comment" >/dev/null 2>&1 || fail "a colour scheme name is taken for a colour"

# check finds mistakes.
mkdir "$T/Bad"
cat > "$T/Bad/theme.toml" <<'TOML'
[theme]
name = "Bad"
[colors]
bg = "red; } window { background: black"
nonsense = "#fff"
[wallpaper]
image = "missing.png"
[nothere]
a = "b"
TOML
out=$(dksh "$S" check "$T/Bad" 2>&1); [ $? -eq 1 ] || fail "check passed a bad theme"
for want in "is not a colour" "has no key nonsense" "does not exist" "unknown group"; do
	echo "$out" | grep -q "$want" || fail "check did not report: $want"
done
mkdir "$T/Empty"
dksh "$S" check "$T/Empty" >/dev/null 2>&1; [ $? -eq 1 ] || fail "a folder without theme.toml checks"

# A lone "[" is a mistake to report, not a crash (a negative length once ended check with a trace).
mkdir "$T/Lone"
printf '[theme]\nname = "Lone"\n[\n' > "$T/Lone/theme.toml"
out=$(dksh "$S" check "$T/Lone" 2>&1); [ $? -eq 1 ] || fail "a lone [ is a problem, status 1"
echo "$out" | grep -q "unknown group" || fail "a lone [ is reported as an unknown group: $out"

# A colour in [greeter-colors] is not a file name.
mkdir "$T/Greet"
printf '[theme]\nname = "Greet"\n[greeter-colors]\nbackground = "#1d2638"\n' > "$T/Greet/theme.toml"
dksh "$S" check "$T/Greet" >/dev/null 2>&1 || fail "[greeter-colors] background = a colour checks"

# Themes kept as links (a dotfiles repository) are themes: the programs follow links, so check does.
mkdir "$T/Real" "$T/Linked"
printf '[theme]\nname = "Real"\n' > "$T/Real/theme.toml"
ln -s ../Real/theme.toml "$T/Linked/theme.toml"
dksh "$S" check "$T/Linked" >/dev/null 2>&1 || fail "a theme.toml that is a link checks"

# list sees a theme on DKDE_THEME_PATH, once.
list=$(DKDE_THEME_PATH="$T:$T" XDG_DATA_HOME="$T/none" XDG_DATA_DIRS="$T/none" dksh "$S" list 2>/dev/null)
[ "$(echo "$list" | grep -c '^Fenrir	')" -eq 1 ] || fail "list does not show the theme exactly once: $list"

# try sets the environment of the command.
got=$(dksh "$S" try "$T/Fenrir" sh -c 'echo "$DKDE_THEME $DKDE_THEME_PATH"')
[ "$got" = "Fenrir $T" ] || fail "try: got '$got'"
dksh "$S" try "$T/Empty" true >/dev/null 2>&1; [ $? -eq 1 ] || fail "try ran with no theme.toml"

# The key lists agree with the Zig code.
zig_list() { # name of the array in theme.zig -> its keys, one per line
	awk -v n="$1" '$0 ~ "pub const " n " = " {on=1} on {print} on && /};/ {exit}' src/common/theme.zig \
		| grep -o '"[^"]*"' | tr -d '"' | grep -v "^$1$" | sort
}
sh_list() { # group name in the script -> its keys
	awk -v g="\"$1\":" '$1 == g {print}' "$S" | grep -o '"[^"]*"' | tr -d '"' | tail -n +2 | sort
}
[ -n "$(zig_list terminal_keys)" ] && [ -n "$(sh_list terminal)" ] || fail "the key lists could not be read (the test is broken)"
for pair in appearance:appearance_keys wallpaper:wallpaper_keys greeter:greeter_keys greeter-colors:greeter_color_keys terminal:terminal_keys; do
	g=${pair%%:*}; z=${pair##*:}
	[ "$(sh_list "$g")" = "$(zig_list "$z")" ] || fail "the keys of [$g] in the script and in theme.zig ($z) differ"
done
[ "$(grep '^const colorKeys' "$S" | grep -o '"[^"]*"' | tr -d '"' | sort)" = "$(zig_list color_keys)" ] || fail "colorKeys differ from color_keys"

# The worksheet lists every colour a theme can set, with the colours the sources really use.
dksh "$S" palette "$T/p.svg" >/dev/null || fail "palette"
dksh "$S" palette "$T/p.svg" >/dev/null 2>&1; [ $? -eq 1 ] || fail "palette overwrote a file"
dksh "$S" palette "$T/p.txt" >/dev/null 2>&1; [ $? -eq 2 ] || fail "palette took a .txt name"
dksh "$S" palette "$T/no/such/p.svg" >/dev/null 2>&1; [ $? -eq 1 ] || fail "palette into a missing folder is status 1"
(cd "$T" && dksh "$OLDPWD/$S" palette >/dev/null) && [ -s "$T/dkde-palette.svg" ] || fail "palette without a name"
if command -v python3 >/dev/null 2>&1; then
	python3 -I -c 'import sys, xml.dom.minidom; xml.dom.minidom.parse(sys.argv[1])' "$T/p.svg" || fail "the worksheet is not XML"
fi
has() { grep -q "id=\"$1\"" "$T/p.svg" || fail "the worksheet has no $1"; }
has fill-colors-light-accent
for k in $(zig_list color_keys); do has "fill-colors-light-$k"; has "hex-colors-light-$k"; has "fill-colors-dark-$k"; done
for k in $(zig_list greeter_color_keys); do has "fill-greeter-colors-$k"; has "hex-greeter-colors-$k"; done
for k in $(zig_list terminal_keys); do [ "$k" = color-scheme ] || has "fill-terminal-$k"; done
has fill-wallpaper-color
# Each dkde_ colour of the stylesheet is the light "Now" value (primary is one too).
sed -n 's/^@define-color dkde_\([a-z_]*\) \(#[0-9a-f]*\);.*/\1 \2/p' data/style.css | while read -r name value; do
	key=$(echo "$name" | tr _ -)
	grep -q "id=\"now-colors-light-$key\".*fill=\"$value\"" "$T/p.svg" || fail "the light $key in the worksheet is not $value"
done || exit 1
sed -n '/^const dark_surfaces/,/^;/s/.*@define-color dkde_\([a-z_]*\) \(#[0-9a-f]*\);.*/\1 \2/p' src/common/style.zig | while read -r name value; do
	key=$(echo "$name" | tr _ -)
	grep -q "id=\"now-colors-dark-$key\".*fill=\"$value\"" "$T/p.svg" || fail "the dark $key in the worksheet is not $value"
done || exit 1
# The login screen's values, as written under each swatch.
sed -n 's/.*\.key = "\([a-z-]*\)", \.css = .*\.default = "\([^"]*\)".*/\1|\2/p' src/greeter/theme.zig | while IFS='|' read -r key value; do
	grep -qF "[\"$key\", " "$S" && grep -F "[\"$key\", " "$S" | grep -qF "\"$value\"]" || fail "the login $key in the worksheet is not $value"
done || exit 1

# pack and install: a round trip for both archive kinds, and what is refused.
H="$T/home"; mkdir -p "$H"
( cd "$T" && HOME="$H" XDG_DATA_HOME="$H/data" dksh "$OLDPWD/$S" pack Fenrir Fenrir.tar.gz >/dev/null && HOME="$H" XDG_DATA_HOME="$H/data" dksh "$OLDPWD/$S" pack Fenrir Fenrir.zip >/dev/null ) 2>/dev/null || fail "pack"
[ -f "$T/Fenrir.tar.gz" ] || fail "pack made no .tar.gz"
HOME="$H" XDG_DATA_HOME="$H/data" dksh "$S" install "$T/Fenrir.tar.gz" >/dev/null 2>&1 || fail "install of a .tar.gz"
[ -f "$H/data/dkde/themes/Fenrir/theme.toml" ] || fail "install put nothing in the user folder"
HOME="$H" XDG_DATA_HOME="$H/data" dksh "$S" install "$T/Fenrir.tar.gz" >/dev/null 2>&1 && fail "install replaced a theme without --force"
HOME="$H" XDG_DATA_HOME="$H/data" dksh "$S" install --force "$T/Fenrir.tar.gz" >/dev/null 2>&1 || fail "install --force"
if command -v unzip >/dev/null 2>&1 && [ -f "$T/Fenrir.zip" ]; then
	rm -rf "$H/data"
	HOME="$H" XDG_DATA_HOME="$H/data" dksh "$S" install "$T/Fenrir.zip" >/dev/null 2>&1 || fail "install of a .zip"
fi
mkdir "$T/evil" && echo x > "$T/evil/x" && ( cd "$T/evil" && tar -czf ../bad.tar.gz --transform 's,^x,../escape,' x )
HOME="$H" XDG_DATA_HOME="$H/data" dksh "$S" install "$T/bad.tar.gz" >/dev/null 2>&1 && fail "install took an archive that climbs out of its folder"
mkdir -p "$T/sl/Sym" && cp "$T/Fenrir/theme.toml" "$T/sl/Sym/" && ln -s /etc/passwd "$T/sl/Sym/link" && ( cd "$T/sl" && tar -czf ../sym.tar.gz Sym )
HOME="$H" XDG_DATA_HOME="$H/data" dksh "$S" install "$T/sym.tar.gz" >/dev/null 2>&1 && fail "install took an archive with a link"
# A link followed by a file written through it: refused before anything is unpacked.
mkdir -p "$T/lf/Tricky" "$T/lf/outside" && cp "$T/Fenrir/theme.toml" "$T/lf/Tricky/" && echo x > "$T/lf/Tricky/f"
( cd "$T/lf" && ln -s "$T/lf/outside" Tricky/x && tar -czf ../linkfirst.tar.gz Tricky/x Tricky/theme.toml )
HOME="$H" XDG_DATA_HOME="$H/data" dksh "$S" install "$T/linkfirst.tar.gz" >/dev/null 2>&1 && fail "install took an archive with a link member"
[ -z "$(ls "$T/lf/outside")" ] || fail "a link member was unpacked before it was refused"
if command -v zip >/dev/null 2>&1 && command -v unzip >/dev/null 2>&1; then
	( cd "$T/lf" && zip -qry ../linkfirst.zip Tricky )
	HOME="$H" XDG_DATA_HOME="$H/data" dksh "$S" install "$T/linkfirst.zip" >/dev/null 2>&1 && fail "install took a .zip with a link member"
fi

echo "ok   dkde-theme"
