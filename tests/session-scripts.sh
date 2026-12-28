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
    sed -n '/^fn privateDir(dir) {$/,/^}$/p' "$root/scripts/$script" > "$T/$script.func"
    [ -s "$T/$script.func" ] || { fail "$script: no privateDir"; continue; }
    d="$T/$script"; mkdir "$d"
    {
        cat "$T/$script.func"
        cat <<'HARNESS'
var failed = 0
fn check(ok, message) {
	if (!ok) {
		printErr("FAIL ${env.SCRIPT}: ${message}\n")
		failed += 1
	}
}
const d = env.TESTDIR
check(privateDir("${d}/new") && isDir("${d}/new"), "a free name is made and used")
mkdir -m 777 ${d}/open
check(privateDir("${d}/open"), "one's own folder is closed and used")
check(text.startsWith(capture(ls -ld ${d}/open).out, "drwx------"), "its own folder was left open")
ln -s ${d}/new ${d}/link
check(!privateDir("${d}/link"), "a link was accepted, even to a good folder")
ln -s ${d}/nowhere ${d}/dangling
check(!privateDir("${d}/dangling"), "a dangling link was accepted")
check(!exists("${d}/nowhere"), "something was made through a link")
file.write("${d}/file", "")
check(!privateDir("${d}/file"), "a file was accepted")
# A folder of somebody else's (root's, for anyone but root).
if (sys.uid() != 0) { check(!privateDir("/usr"), "another user's folder was accepted") }
exit(failed == 0 ? 0 : 1)
HARNESS
    } > "$T/$script.harness.dksh"
    SCRIPT="$script" TESTDIR="$d" dksh "$T/$script.harness.dksh" || status=1
done
cmp -s "$T/dkde-session.func" "$T/dkde-greeter-session.func" || fail "the two scripts' privateDir differ"
grep -E '^[^#]*\blabwc -s ' "$root/scripts/dkde-greeter-session" && fail "the login screen starts labwc without its configuration"
for f in rc.xml menu.xml; do [ -f "$root/data/labwc-greeter/$f" ] || fail "data/labwc-greeter/$f is missing"; done
# The X11 session, run with stand-ins: every program the script starts must learn
# who the session is (the panel is a sibling of the window manager, not its child).
for script in dkde-session dkde-greeter-session dkde-greeter-start; do
    dksh -n "$root/scripts/$script" || fail "$script does not parse"
done
mkdir -p "$T/x11/bin" "$T/x11/home" "$T/x11/run"
chmod 700 "$T/x11/run"
cp "$root/scripts/dkde-session" "$T/x11/bin/"
printf '#!/bin/sh\nsleep 3\n' > "$T/x11/bin/dkde-wm"
cat > "$T/x11/bin/dkde-panel" <<PANEL
#!/bin/sh
[ -e "$T/x11/seen" ] || {
    if [ -n "\$DKDE_SESSION_PID" ] && kill -0 "\$DKDE_SESSION_PID"; then pid=alive; else pid=missing; fi
    echo "\${DKDE_SESSION_COMPOSITOR:-unset} \$pid" > "$T/x11/seen"
}
sleep 1
PANEL
printf '#!/bin/sh\n' > "$T/x11/bin/pkexec"
printf '#!/bin/sh\n' > "$T/x11/bin/dkde-setup"
# The other programs the script starts record what they were told too.
for p in dkde-idle dkde-polkit dkde-xcomp; do
    cat > "$T/x11/bin/$p" <<STUB
#!/bin/sh
[ -e "$T/x11/seen-$p" ] || {
    if [ -n "\$DKDE_SESSION_PID" ] && kill -0 "\$DKDE_SESSION_PID"; then pid=alive; else pid=missing; fi
    echo "\${DKDE_SESSION_COMPOSITOR:-unset} \$pid" > "$T/x11/seen-$p"
}
STUB
done
# Stand-ins for the sound daemons: the private runtime folder has no audio socket, so the script
# would otherwise start this machine's own beside the ones that are running.
printf '#!/bin/sh\n: > "%s/x11/seen-pipewire"\n' "$T" > "$T/x11/bin/pipewire"
printf '#!/bin/sh\n' > "$T/x11/bin/wireplumber"
printf '#!/bin/sh\n' > "$T/x11/bin/pipewire-pulse"
chmod +x "$T/x11/bin/"*
# A session of its own: on leaving, the script ends everything in its session.
setsid -w env -i PATH="$T/x11/bin:/usr/bin:/bin" HOME="$T/x11/home" XDG_RUNTIME_DIR="$T/x11/run" \
    DBUS_SESSION_BUS_ADDRESS=unix:path=/nonexistent DISPLAY=:99 timeout 60 dksh "$T/x11/bin/dkde-session" --x11 > "$T/x11/out" 2>&1
seen=$(cat "$T/x11/seen" 2>/dev/null)
[ "$seen" = "dkde-wm alive" ] || fail "the X11 session told the panel: '${seen:-nothing, it never started}'"
[ -e "$T/x11/seen-pipewire" ] || fail "the X11 session did not start the sound server (the stand-in)"
for p in dkde-idle dkde-polkit dkde-xcomp; do
    seen=$(cat "$T/x11/seen-$p" 2>/dev/null)
    [ "$seen" = "dkde-wm alive" ] || fail "the X11 session told $p: '${seen:-nothing, it never started}'"
done

# --inline is for Wayland: refused when type=x11 comes only from session.conf, not just the environment.
mkdir -p "$T/x11/home/.config/dkde"
echo "type=x11" > "$T/x11/home/.config/dkde/session.conf"
env -i PATH="$T/x11/bin:/usr/bin:/bin" HOME="$T/x11/home" XDG_RUNTIME_DIR="$T/x11/run" \
    dksh "$T/x11/bin/dkde-session" --inline > "$T/x11/inline.out" 2>&1
[ $? -eq 2 ] || fail "--inline with type=x11 in session.conf was not refused with status 2"
grep -q "not X11" "$T/x11/inline.out" || fail "--inline with type=x11 in session.conf gave no reason"
rm -f "$T/x11/home/.config/dkde/session.conf"

# Signing in again keeps the log of the session before. DKDE_SESSION_LOG=1 makes
# the script log wherever its output goes.
run_session() {
    rm -f "$T/x11/seen"
    setsid -w env -i PATH="$T/x11/bin:/usr/bin:/bin" HOME="$T/x11/home" XDG_RUNTIME_DIR="$T/x11/run" \
        DBUS_SESSION_BUS_ADDRESS=unix:path=/nonexistent DKDE_SESSION_LOG=1 "$@" timeout 60 dksh "$T/x11/bin/dkde-session" --x11 > "$T/x11/out" 2>&1
}
logs="$T/x11/home/.local/state/dkde"
rm -rf "$logs"; mkdir -p "$logs"
echo "what the crashed session said" > "$logs/session.log"
run_session DISPLAY=:99
grep -q "what the crashed session said" "$logs/session.previous.log" 2>/dev/null || fail "the previous session's log was not kept"
grep -q "what the crashed session said" "$logs/session.log" && fail "the new session's log kept the old lines"
grep -q "^dkde-session: " "$logs/session.log" || fail "the new session did not log"
# From a console, startx runs the script a second time: that must not push the
# crashed session's log out.
printf '#!/bin/sh\nDISPLAY=:99 exec dksh "$@"\n' > "$T/x11/bin/startx"
chmod +x "$T/x11/bin/startx"
echo "what the crashed session said" > "$logs/session.log"
run_session
grep -q "what the crashed session said" "$logs/session.previous.log" 2>/dev/null || fail "startx: the previous session's log was pushed out"
[ "$(grep -c "^dkde-session: .*groups:" "$logs/session.log")" = 2 ] || fail "startx: the log does not hold both runs"

# The greeter's: the same, in a /tmp where a name may be someone else's.
{
    sed -n '/^fn logIsOurs(name) {$/,/^}$/p;/^fn rotateLog(current, previous) {$/,/^}$/p' "$root/scripts/dkde-greeter-session"
    cat <<'HARNESS'
if (rotateLog(env.CURRENT, env.PREVIOUS)) { file.append(env.CURRENT, "new start\n") }
HARNESS
} > "$T/greeter-log.dksh"
grep -q '^fn rotateLog' "$T/greeter-log.dksh" || fail "dkde-greeter-session: no logging part"
keep_greeter_log() {
    CURRENT="$T/g/now.log" PREVIOUS="$T/g/previous.log" dksh "$T/greeter-log.dksh"
}
mkdir -p "$T/g"
echo "old start" > "$T/g/now.log"
keep_greeter_log
grep -q "old start" "$T/g/previous.log" && grep -q "new start" "$T/g/now.log" || fail "the greeter's previous log was not kept"
rm -f "$T/g/previous.log"; mkdir "$T/g/elsewhere"; ln -s "$T/g/elsewhere" "$T/g/previous.log"
keep_greeter_log
[ -z "$(ls "$T/g/elsewhere")" ] || fail "the greeter moved its log through a link"
rm -f "$T/g/now.log" "$T/g/previous.log"; echo secret > "$T/g/target"; ln -s "$T/g/target" "$T/g/now.log"
keep_greeter_log > /dev/null
[ "$(cat "$T/g/target")" = secret ] && [ ! -e "$T/g/previous.log" ] || fail "the greeter wrote or moved through a link"

# The installer never overwrites a configuration file that is already there,
# and picks the PAM form by what the system has.
stage="$T/stage"
mkdir -p "$stage/etc/greetd" "$stage/etc/pam.d" "$stage/lib/dinit.d"
echo "my own greetd" > "$stage/etc/greetd/config.toml"
echo "my own dbus" > "$stage/lib/dinit.d/dbus"
echo "x" > "$stage/etc/pam.d/common-auth"
(cd "$root" && DKDE_FUNCTIONS_ONLY=1 DESTDIR="$stage" INIT=dinit PAM_DIR=/nonexistent \
    sh -c '. ./packaging/build.sh; install_extras' packaging/build.sh) > "$T/install.log" 2>&1 ||
    fail "install_extras failed: $(tail -3 "$T/install.log")"
[ "$(cat "$stage/etc/greetd/config.toml")" = "my own greetd" ] || fail "the greetd configuration was overwritten"
[ "$(cat "$stage/lib/dinit.d/dbus")" = "my own dbus" ] || fail "the dbus service was overwritten"
[ -s "$stage/etc/greetd/config.toml.dkde-new" ] && [ -s "$stage/lib/dinit.d/dbus.dkde-new" ] || fail "the new versions were not put beside"
grep -q common-auth "$stage/etc/pam.d/greetd" || fail "the Debian PAM form was not chosen"
# The seatd services name dkde-seatd where the chosen prefix installs it.
for init in dinit:lib/dinit.d/seatd sysvinit:etc/rc.d/rc.seatd; do
    where="$T/prefix-${init%%:*}"
    mkdir -p "$where/etc/pam.d"
    echo x > "$where/etc/pam.d/system-auth"
    (cd "$root" && DKDE_FUNCTIONS_ONLY=1 DESTDIR="$where" PREFIX=/opt/dkde SEAT=seatd INIT="${init%%:*}" PAM_DIR=/nonexistent \
        sh -c '. ./packaging/build.sh; install_extras' packaging/build.sh) > "$T/prefix.log" 2>&1 ||
        fail "install_extras with another prefix failed: $(tail -3 "$T/prefix.log")"
    grep -q /opt/dkde/bin/dkde-seatd "$where/${init#*:}" && ! grep -q /usr/bin/dkde-seatd "$where/${init#*:}" ||
        fail "the ${init%%:*} seatd service does not name the installed dkde-seatd"
done
# SEAT=logind: greetd does not depend on seatd, and no seatd service is installed.
lg="$T/prefix-logind"
mkdir -p "$lg/etc/pam.d"
echo x > "$lg/etc/pam.d/system-auth"
(cd "$root" && DKDE_FUNCTIONS_ONLY=1 DESTDIR="$lg" PREFIX=/usr SEAT=logind INIT=dinit PAM_DIR=/nonexistent \
    sh -c '. ./packaging/build.sh; install_extras' packaging/build.sh) > "$T/logind.log" 2>&1 ||
    fail "install_extras with SEAT=logind failed: $(tail -3 "$T/logind.log")"
[ -s "$lg/lib/dinit.d/greetd" ] && ! grep -q '^depends-on.*seatd' "$lg/lib/dinit.d/greetd" || fail "greetd still depends on seatd under SEAT=logind"
[ ! -e "$lg/lib/dinit.d/seatd" ] || fail "the seatd service was installed under SEAT=logind"
# The systemd unit: a unit the distribution ships is kept, and ExecStart names the greetd given.
sd="$T/stage-systemd"
mkdir -p "$sd/etc/pam.d" "$sd/usr/lib/systemd/system"
echo x > "$sd/etc/pam.d/system-auth"
echo "[Service]
ExecStart=/usr/bin/greetd" > "$sd/usr/lib/systemd/system/greetd.service"
(cd "$root" && DKDE_FUNCTIONS_ONLY=1 DESTDIR="$sd" INIT=systemd GREETD_BIN=/opt/fake/greetd PAM_DIR=/nonexistent \
    sh -c '. ./packaging/build.sh; install_extras' packaging/build.sh) > "$T/systemd.log" 2>&1 ||
    fail "install_extras with systemd failed: $(tail -3 "$T/systemd.log")"
grep -q '^ExecStart=/usr/bin/greetd$' "$sd/usr/lib/systemd/system/greetd.service" || fail "the distribution's greetd.service was overwritten"
grep -q '^ExecStart=/opt/fake/greetd$' "$sd/usr/lib/systemd/system/greetd.service.dkde-new" || fail "the new unit does not name the greetd that was given"
mkdir -p "$T/stage2/etc"
if (cd "$root" && DKDE_FUNCTIONS_ONLY=1 DESTDIR="$T/stage2" PAM_DIR=/nonexistent \
    sh -c '. ./packaging/build.sh; install_extras' packaging/build.sh) > "$T/install2.log" 2>&1; then
    fail "an unknown kind of PAM setup was guessed at"
fi

# A relative DESTDIR is a folder under where build.sh was run from, and reaches the build as an
# absolute path. A stand-in Zig only notes what it was given.
mkdir -p "$T/rel/bin"
cat > "$T/rel/bin/zig" <<'ZIG'
#!/bin/sh
[ "$1" = version ] && { echo 0.17.1; exit 0; }
printf '%s\n' "${DESTDIR:-}" >> "$ZIG_SAW"
mkdir -p "$DESTDIR$PREFIX"
ZIG
chmod 755 "$T/rel/bin/zig"
(cd "$T/rel" && DESTDIR=pkg PREFIX=/usr ZIG="$T/rel/bin/zig" ZIG_SAW="$T/rel/saw" INIT=none PAM_FORM=system \
    COMPOSITOR=no WM=no XCOMP=no sh "$root/packaging/build.sh" install) > "$T/rel/log" 2>&1 ||
    fail "build.sh with a relative DESTDIR failed: $(tail -3 "$T/rel/log")"
[ "$(head -1 "$T/rel/saw")" = "$(cd "$T/rel" && pwd)/pkg" ] || fail "a relative DESTDIR reached the build as $(head -1 "$T/rel/saw")"
[ -s "$T/rel/pkg/etc/pam.d/greetd" ] || fail "a relative DESTDIR did not get the session files"

# Without logind or elogind and with no seatd socket, the Wayland session stops and says why
# (DKDE_SEATS_DIR points the check away from a logind this machine may have).
if true; then
    mkdir -p "$T/seat/bin" "$T/seat/home" "$T/seat/run"
    chmod 700 "$T/seat/run"
    cp "$root/scripts/dkde-session" "$T/seat/bin/"
    printf '#!/bin/sh\ntouch "%s"\n' "$T/seat/compositor-ran" > "$T/seat/bin/dkde-compositor"
    printf '#!/bin/sh\n' > "$T/seat/bin/dkde-setup"
    chmod +x "$T/seat/bin/"*
    env -i PATH="$T/seat/bin:$PATH" HOME="$T/seat/home" XDG_RUNTIME_DIR="$T/seat/run" SEATD_SOCK="$T/seat/none.sock" DKDE_SEATS_DIR="$T/seat/no-seats" \
        DBUS_SESSION_BUS_ADDRESS=unix:path=/nonexistent timeout 60 dksh "$T/seat/bin/dkde-session" > "$T/seat/out" 2>&1
    [ $? -eq 1 ] || fail "a session with no usable seat did not exit with status 1"
    # With no terminal the session's words go to its log file.
    cat "$T/seat/out" "$T/seat/home/.local/state/dkde/session.log" 2>/dev/null | grep -q "does not exist, so seatd is not running" || fail "the missing seatd was not explained"
    [ ! -e "$T/seat/compositor-ran" ] || fail "the compositor was started without a seat"
fi

# What the compositor starts detached (polkit, pipewire, in sessions of their own) is ended with the session.
mkdir -p "$T/left/bin" "$T/left/home" "$T/left/run"
chmod 700 "$T/left/run"
cp "$root/scripts/dkde-session" "$T/left/bin/"
printf '#!/bin/sh\nsetsid sh -c '"'"'echo $$ > "%s/child.pid"; exec sleep 300'"'"' </dev/null >/dev/null 2>&1 &\nsleep 1\n' "$T/left" > "$T/left/bin/dkde-compositor"
printf '#!/bin/sh\n' > "$T/left/bin/dkde-setup"
chmod +x "$T/left/bin/"*
env -i PATH="$T/left/bin:$PATH" HOME="$T/left/home" XDG_RUNTIME_DIR="$T/left/run" DKDE_SEATS_DIR="$T" \
    DBUS_SESSION_BUS_ADDRESS=unix:path=/nonexistent timeout 60 dksh "$T/left/bin/dkde-session" > "$T/left/out" 2>&1
sleep 1
child=$(cat "$T/left/child.pid" 2>/dev/null)
[ -n "$child" ] || fail "the stub compositor did not start its detached child"
if kill -0 "$child" 2>/dev/null; then
    kill "$child" 2>/dev/null
    fail "a program the compositor started detached outlived the session"
fi

# A greeter that is missing (status 127) must still end its compositor (labwc --exit here), or the login screen stays black.
mkdir -p "$T/gs/bin"
printf '#!/bin/sh\necho "$@" > "%s/gs/labwc-args"\n' "$T" > "$T/gs/bin/labwc"
chmod +x "$T/gs/bin/labwc"
# Only the stub labwc, dksh and timeout are on the path: no dkde-greeter, even where one is installed.
ln -s "$(command -v dksh)" "$T/gs/bin/dksh"
ln -s "$(command -v timeout)" "$T/gs/bin/timeout"
env -i PATH="$T/gs/bin" HOME="$T/gs" timeout 30 dksh "$root/scripts/dkde-greeter-start" >"$T/gs/out" 2>&1
[ "$(cat "$T/gs/labwc-args" 2>/dev/null)" = "--exit" ] || fail "a missing dkde-greeter did not end the compositor: $(cat "$T/gs/out")"

# The greeter's log: the one before is kept, the new one is made by renaming a fresh file over the name (a link
# planted there is replaced, never written through), and nothing is left behind.
{
    sed -n '/^fn logIsOurs(name) {$/,/^}$/p;/^fn rotateLog(current, previous) {$/,/^}$/p' "$root/scripts/dkde-greeter-session"
    cat <<'HARNESS'
const d = env.TESTDIR
var failed = 0
fn check(ok, message) {
	if (!ok) {
		printErr("FAIL greeter log: ${message}\n")
		failed += 1
	}
}
file.write("${d}/log", "old messages\n")
check(rotateLog("${d}/log", "${d}/previous"), "rotating a plain log failed")
check(file.read("${d}/previous") == "old messages\n", "the log before was not kept")
check(file.read("${d}/log") == "", "the new log is not empty")
check(text.startsWith(capture(ls -l ${d}/log).out, "-rw-------"), "the new log is not private to its owner")
check(len(glob("${d}/log.*")) == 0, "a temporary file was left behind")
ln -s ${d}/target ${d}/linked
check(!rotateLog("${d}/linked", "${d}/previous2"), "a link was taken as the log")
check(!exists("${d}/target"), "something was made through a link")
exit(failed == 0 ? 0 : 1)
HARNESS
} > "$T/log.harness.dksh"
mkdir "$T/logt"
TESTDIR="$T/logt" dksh "$T/log.harness.dksh" || fail "the greeter's log rotation"

# dkde-reload gives the panel a limited time and says so when it does not answer.
grep -q 'timeout 10 dkde-panel msg reload' "$root/scripts/dkde-reload" || fail "dkde-reload does not put a limit on the panel"
grep -q 'reply.status == 124' "$root/scripts/dkde-reload" || fail "dkde-reload does not say that the panel did not answer"

# dkde-guest: the guest session is off until greeter.toml turns it on, and the PAM check refuses anything but the
# login service, the named account, and an ordinary account whose only groups are its own and the listed ones.
G="$root/scripts/dkde-guest"
# Stand-ins for the account tools, so the accounts are the same on every machine. Each refusal below changes
# one thing from a case that is accepted, so it can only be refused for that.
mkdir -p "$T/gu/bin"
cat > "$T/gu/bin/getent" <<'GETENT'
#!/bin/sh
case "$2" in
guest) echo "guest:x:1500:1500:Guest:/home/guest:/bin/sh" ;;
other) echo "other:x:1501:1501:Guest:/home/other:/bin/sh" ;;
system) echo "system:x:999:999:Guest:/home/system:/bin/sh" ;;
elsewhere) echo "elsewhere:x:1502:1502:Guest:/srv/elsewhere:/bin/sh" ;;
person) echo "person:x:1504:1504:A. Person:/home/person:/bin/sh" ;;
grouped) echo "grouped:x:1503:1503:Guest:/home/grouped:/bin/sh" ;;
*) exit 2 ;;
esac
GETENT
printf '#!/bin/sh\n[ "$2" = grouped ] && { echo "grouped wheel"; exit 0; }\necho "$2"\n' > "$T/gu/bin/id"
chmod +x "$T/gu/bin/getent" "$T/gu/bin/id"
guest() { env PATH="$T/gu/bin:$PATH" DKDE_GUEST_CONFIG="$T/gu/$1.toml" PAM_SERVICE="$2" PAM_USER="$3" dksh "$G" auth >/dev/null 2>&1; }
toml() { printf '[guest]\nenabled = %s\nname = "%s"\n%s\n' "$2" "$3" "${4:-}" > "$T/gu/$1.toml"; }
toml on true guest
toml off false guest
toml none true nosuchguest
toml bad true ../x
toml system true system
toml elsewhere true elsewhere
toml grouped true grouped
toml person true person
toml listed "true # on" grouped 'groups = ["wheel"]'
# As root the script takes no configuration but the system's, so nothing here would be tested.
if [ "$(id -u)" -ne 0 ]; then
    guest on greetd guest || fail "guest: auth refused the guest account"
    guest listed greetd grouped || fail "guest: auth refused an account whose groups are listed"
    guest off greetd guest && fail "guest: auth accepted while turned off"
    guest on login guest && fail "guest: auth accepted another service"
    guest on "" guest && fail "guest: auth accepted no service"
    guest on greetd other && fail "guest: auth accepted another account"
    guest none greetd nosuchguest && fail "guest: auth accepted an account that does not exist"
    guest bad greetd ../x && fail "guest: auth accepted a name that is not a plain name"
    guest system greetd system && fail "guest: auth accepted a system account"
    guest elsewhere greetd elsewhere && fail "guest: auth accepted a home outside /home"
    guest grouped greetd grouped && fail "guest: auth accepted an account in groups greeter.toml does not list"
    guest person greetd person && fail "guest: auth accepted a real person's account (not made by dkde-guest setup)"
    env PATH="$T/gu/bin:$PATH" DKDE_GUEST_CONFIG="$T/gu/none.toml" dksh "$G" status >/dev/null 2>&1 && fail "guest: status ready with no account"
else
    echo "skip guest sign-in checks: run as root"
fi
# Only as an ordinary user: as root, setup would make the account on this machine.
if [ "$(id -u)" -ne 0 ]; then
    dksh "$G" setup >/dev/null 2>&1 && fail "guest: setup ran without root"
else
    echo "skip guest setup: run as root it would make a real account"
fi

# dkde-run never removes its runtime folder while something is mounted in it: rm would delete what the mount shows.
sed -n '/^fn mountedUnder(dir, mounts) {$/,/^}$/p' "$root/scripts/dkde-run" > "$T/mounted.dksh"
mkdir -p "$T/run dir/gvfs"
spaced=$(readlink -f "$T/run dir" | sed 's/ /\\040/g')
printf 'x %s/gvfs fuse rw 0 0\n' "$spaced" > "$T/mounts.in"
printf 'x %s-other/gvfs fuse rw 0 0\n' "$spaced" > "$T/mounts.out"
cat >> "$T/mounted.dksh" <<'HARNESS'
exit(mountedUnder(env.D, env.TABLE) ? 0 : 1)
HARNESS
D="$T/run dir" TABLE="$T/mounts.in" dksh "$T/mounted.dksh" || fail "dkde-run did not see a mount in its runtime folder"
D="$T/run dir" TABLE="$T/mounts.out" dksh "$T/mounted.dksh" && fail "dkde-run saw a mount of another folder"
[ -s "$root/scripts/dkde-run" ] && grep -q 'mountedUnder(madeRuntime' "$root/scripts/dkde-run" || fail "dkde-run does not check for mounts"

# Settings > Language & region and hand-edited locale.conf: quotes around a value are not part of it.
sed -n '/^fn localeValue(raw) {$/,/^}$/p' "$root/scripts/dkde-session" > "$T/locale.dksh"
cat >> "$T/locale.dksh" <<'HARNESS'
for (pair in [["de_DE.UTF-8", "de_DE.UTF-8"], ["\"de_DE.UTF-8\" ", "de_DE.UTF-8"], ["'C'", "C"], ["\"", "\""], ["", ""]]) {
	if (localeValue(pair[0]) != pair[1]) { printErr("localeValue(${pair[0]})\n"); exit(1) }
}
HARNESS
dksh "$T/locale.dksh" || fail "dkde-session keeps the quotes of a locale.conf value"

# dkde-guest reads greeter.toml as TOML: comments on table lines, single quotes, lists over several lines.
{
    printf 'fn blank(name) { return env[name] == null || env[name] == "" }\nconst configFile = env.CONF\n'
    sed -n '/^# A TOML line without its comment/,/^# A name that can only be a plain account name/p' "$G"
    cat <<'HARNESS'
const s = settings()
print("${s.enabled} ${s.name} ${s.size} ${text.join(s.groups, ",")}\n")
HARNESS
} > "$T/toml.dksh"
printf "[guest] # the guest\nenabled = true # on\nname = 'visitor'\nhome-size = \"1G\" # ]\ngroups = [\n  'audio', # sound [\n  \"video\",\n]\n[other] # not ours\nenabled = false\n" > "$T/toml.toml"
got=$(CONF="$T/toml.toml" DKDE_GUEST_CONFIG= dksh "$T/toml.dksh" 2>&1)
[ "$got" = "true visitor 1G audio,video" ] || fail "guest: greeter.toml was read as: $got"

[ "$status" -eq 0 ] && echo "ok   session scripts"
exit "$status"
