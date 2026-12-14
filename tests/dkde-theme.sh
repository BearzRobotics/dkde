#!/bin/sh
# dkde-theme: the scaffold is a valid theme, check finds what is wrong, list and try work, and the
# key lists in the script are the ones in src/common/theme.zig.
set -u
cd "$(dirname "$0")/.." || exit 1
fail() { echo "FAIL dkde-theme: $*" >&2; exit 1; }
command -v dksh >/dev/null 2>&1 || { echo "skip dkde-theme: dksh is not installed"; exit 0; }
T=$(mktemp -d "${TMPDIR:-/tmp}/dkde-theme-test.XXXXXX") || exit 1
trap 'rm -rf "$T"' EXIT
S=scripts/dkde-theme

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
sed -i -e 's/^# \(accent\|dark\|font\|monospace-font\|icon-theme\|ui-icon-theme\|color-scheme\) = /\1 = /' \
	-e 's/^# \(bg\|fg\|surface\) = ""[ ]*#.*/\1 = "#112233"/' "$T/On/theme.toml"
dksh "$S" check "$T/On" >/dev/null 2>&1 || fail "keys switched on do not check"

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

echo "ok   dkde-theme"
