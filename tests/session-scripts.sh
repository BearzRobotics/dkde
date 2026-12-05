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
    sed -n '/^private_dir() {$/,/^}$/p' "$root/scripts/$script" > "$T/$script.func"
    [ -s "$T/$script.func" ] || { fail "$script: no private_dir"; continue; }
    (
        . "$T/$script.func"
        d="$T/$script"; mkdir "$d"
        private_dir "$d/new" && [ -d "$d/new" ] || fail "$script: a free name is made and used"
        mkdir -m 777 "$d/open"
        private_dir "$d/open" || fail "$script: one's own folder is closed and used"
        case $(ls -ld "$d/open") in drwx------*) ;; *) fail "$script: its own folder was left open" ;; esac
        ln -s "$d/new" "$d/link"
        private_dir "$d/link" && fail "$script: a link was accepted, even to a good folder"
        ln -s "$d/nowhere" "$d/dangling"
        private_dir "$d/dangling" && fail "$script: a dangling link was accepted"
        [ -e "$d/nowhere" ] && fail "$script: something was made through a link"
        : > "$d/file"
        private_dir "$d/file" && fail "$script: a file was accepted"
        # A folder of somebody else's (root's, for anyone but root).
        [ "$(id -u)" = 0 ] || { private_dir /usr && fail "$script: another user's folder was accepted"; }
        exit "$status"
    ) || status=1
done
cmp -s "$T/dkde-session.func" "$T/dkde-greeter-session.func" || fail "the two scripts' private_dir differ"
grep -E '^[^#]*\blabwc -s ' "$root/scripts/dkde-greeter-session" && fail "the login screen starts labwc without its configuration"
for f in rc.xml menu.xml; do [ -f "$root/data/labwc-greeter/$f" ] || fail "data/labwc-greeter/$f is missing"; done
# The X11 session, run with stand-ins: every program the script starts must learn
# who the session is (the panel is a sibling of the window manager, not its child).
for script in dkde-session dkde-greeter-session dkde-greeter-start; do
    sh -n "$root/scripts/$script" || fail "$script does not parse"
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
chmod +x "$T/x11/bin/"*
# A session of its own: on leaving, the script ends everything in its session.
setsid -w env -i PATH="$T/x11/bin:/usr/bin:/bin" HOME="$T/x11/home" XDG_RUNTIME_DIR="$T/x11/run" \
    DBUS_SESSION_BUS_ADDRESS=unix:path=/nonexistent DISPLAY=:99 timeout 60 sh "$T/x11/bin/dkde-session" --x11 > "$T/x11/out" 2>&1
seen=$(cat "$T/x11/seen" 2>/dev/null)
[ "$seen" = "dkde-wm alive" ] || fail "the X11 session told the panel: '${seen:-nothing, it never started}'"
for p in dkde-idle dkde-polkit dkde-xcomp; do
    seen=$(cat "$T/x11/seen-$p" 2>/dev/null)
    [ "$seen" = "dkde-wm alive" ] || fail "the X11 session told $p: '${seen:-nothing, it never started}'"
done

# Signing in again keeps the log of the session before. DKDE_SESSION_LOG=1 makes
# the script log wherever its output goes.
run_session() {
    rm -f "$T/x11/seen"
    setsid -w env -i PATH="$T/x11/bin:/usr/bin:/bin" HOME="$T/x11/home" XDG_RUNTIME_DIR="$T/x11/run" \
        DBUS_SESSION_BUS_ADDRESS=unix:path=/nonexistent DKDE_SESSION_LOG=1 "$@" timeout 60 sh "$T/x11/bin/dkde-session" --x11 > "$T/x11/out" 2>&1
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
printf '#!/bin/sh\nDISPLAY=:99 exec sh "$@"\n' > "$T/x11/bin/startx"
chmod +x "$T/x11/bin/startx"
echo "what the crashed session said" > "$logs/session.log"
run_session
grep -q "what the crashed session said" "$logs/session.previous.log" 2>/dev/null || fail "startx: the previous session's log was pushed out"
[ "$(grep -c "^dkde-session: .*groups:" "$logs/session.log")" = 2 ] || fail "startx: the log does not hold both runs"

# The greeter's: the same, in a /tmp where a name may be someone else's.
sed -n '/^log_is_ours() /,/^fi$/p' "$root/scripts/dkde-greeter-session" > "$T/greeter-log.sh"
[ -s "$T/greeter-log.sh" ] || fail "dkde-greeter-session: no logging part"
keep_greeter_log() {
    ( greeter_log="$T/g/now.log"; previous_log="$T/g/previous.log"; GREETD_SOCK=x; . "$T/greeter-log.sh"; echo "new start" )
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
mkdir -p "$stage/etc/greetd" "$stage/etc/pam.d" "$stage/etc/dinit.d"
echo "my own greetd" > "$stage/etc/greetd/config.toml"
echo "my own dbus" > "$stage/etc/dinit.d/dbus"
echo "x" > "$stage/etc/pam.d/common-auth"
(cd "$root" && DKDE_FUNCTIONS_ONLY=1 DESTDIR="$stage" INIT=dinit PAM_DIR=/nonexistent \
    sh -c '. ./packaging/build.sh; install_extras' packaging/build.sh) > "$T/install.log" 2>&1 ||
    fail "install_extras failed: $(tail -3 "$T/install.log")"
[ "$(cat "$stage/etc/greetd/config.toml")" = "my own greetd" ] || fail "the greetd configuration was overwritten"
[ "$(cat "$stage/etc/dinit.d/dbus")" = "my own dbus" ] || fail "the dbus service was overwritten"
[ -s "$stage/etc/greetd/config.toml.dkde-new" ] && [ -s "$stage/etc/dinit.d/dbus.dkde-new" ] || fail "the new versions were not put beside"
grep -q common-auth "$stage/etc/pam.d/greetd" || fail "the Debian PAM form was not chosen"
# The seatd services name dkde-seatd where the chosen prefix installs it.
for init in dinit:etc/dinit.d/seatd sysvinit:etc/rc.d/rc.seatd; do
    where="$T/prefix-${init%%:*}"
    mkdir -p "$where/etc/pam.d"
    echo x > "$where/etc/pam.d/system-auth"
    (cd "$root" && DKDE_FUNCTIONS_ONLY=1 DESTDIR="$where" PREFIX=/opt/dkde INIT="${init%%:*}" PAM_DIR=/nonexistent \
        sh -c '. ./packaging/build.sh; install_extras' packaging/build.sh) > "$T/prefix.log" 2>&1 ||
        fail "install_extras with another prefix failed: $(tail -3 "$T/prefix.log")"
    grep -q /opt/dkde/bin/dkde-seatd "$where/${init#*:}" && ! grep -q /usr/bin/dkde-seatd "$where/${init#*:}" ||
        fail "the ${init%%:*} seatd service does not name the installed dkde-seatd"
done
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

[ "$status" -eq 0 ] && echo "ok   session scripts"
exit "$status"
