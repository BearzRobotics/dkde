#!/bin/sh
# SPDX-License-Identifier: GPL-2.0-or-later
# dkde-run launch profiles, with a stand-in compositor so no display is needed:
# the order of the arguments, quoting, the environment, the folder, the exit
# status, and the mistakes it must refuse.
#
#   tests/dkde-run-profiles.sh
set -u
root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
T=$(mktemp -d) || exit 1
trap 'rm -rf "$T"' EXIT
chmod 700 "$T"
status=0
fail() { echo "FAIL $*" >&2; status=1; }

mkdir -p "$T/bin" "$T/cfg/dkde/run" "$T/work"
cat > "$T/bin/dkde-compositor" <<'F'
#!/bin/sh
DKDE_SESSION_PID=$$ sh -c "$2"
F
cat > "$T/bin/showargs" <<'F'
#!/bin/sh
echo "cwd=$(pwd) FOO=${FOO-unset} n=$#"
for a in "$@"; do echo "arg[$a]"; done
exit 7
F
chmod +x "$T/bin/"*
cat > "$T/cfg/dkde/run/demo.toml" <<F
description = "Demo \\"quoted\\""   # comment
command = "showargs"
args = [
  "--one",   # first
  'two words',
  "it's \\\\ here",
]
cwd = "$T/work"
[env]
FOO = "a b'c"
F
printf 'command = "showargs"\nbogus = "x"\n' > "$T/cfg/dkde/run/bad.toml"
printf 'description = "none"\n' > "$T/cfg/dkde/run/nocmd.toml"

run() { PATH="$T/bin:$PATH" XDG_CONFIG_HOME="$T/cfg" XDG_RUNTIME_DIR="$T" WAYLAND_DISPLAY=x DKDE_DATA_DIR= dksh "$root/scripts/dkde-run" "$@"; }

out=$(run -p demo typed1 "typed 2" 2>&1); rc=$?
[ $rc -eq 7 ] || fail "profile: the program's exit status (got $rc)"
want="cwd=$T/work FOO=a b'c n=5
arg[--one]
arg[two words]
arg[it's \\ here]
arg[typed1]
arg[typed 2]"
[ "$out" = "$want" ] || fail "profile: arguments, quoting, environment or folder: $out"
run --list-profiles | grep -q '^demo  *Demo "quoted"$' || fail "--list-profiles: the description"
for p in bad nocmd nope ../x; do
    run -p "$p" >/dev/null 2>&1; [ $? -eq 2 ] || fail "profile $p: exit 2"
done
run -p bad 2>&1 | grep -q 'line 2' || fail "bad profile: the line is named"
run showargs plain >/dev/null 2>&1; [ $? -eq 7 ] || fail "plain program still runs"
# A line with no "=" is reported (it once ended the script with a trace and status 1).
printf 'command = "showargs"\njust some words\n' > "$T/cfg/dkde/run/noeq.toml"
out=$(run -p noeq 2>&1); rc=$?
[ $rc -eq 2 ] || fail "profile without =: exit 2 (got $rc)"
printf '%s' "$out" | grep -q 'expected key = value' || fail "profile without =: the message: $out"
run --profile= >/dev/null 2>&1; [ $? -eq 2 ] || fail "--profile= needs a name: exit 2"
# A program named by a relative path is found from where dkde-run was started, not from the profile's folder.
mkdir -p "$T/start/sub"
cp "$T/bin/showargs" "$T/start/sub/prog"
printf 'command = "sub/prog"\ncwd = "%s"\n' "$T/work" > "$T/cfg/dkde/run/rel.toml"
out=$(cd "$T/start" && run -p rel 2>&1); rc=$?
[ $rc -eq 7 ] || fail "relative program with a profile folder: exit 7 (got $rc: $out)"
printf '%s' "$out" | grep -q "^cwd=$T/work " || fail "relative program: the profile's folder was not entered: $out"
[ $status -eq 0 ] && echo "dkde-run profiles: ok"
exit $status
