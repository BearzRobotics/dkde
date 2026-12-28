#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""Every window program starts in a private headless session, draws something, stays running and says nothing wrong.

Per program: a throwaway HOME and runtime folder, a private labwc on the headless backend under its own session bus,
the program started in it, a screenshot taken with grim as soon as the screen is no longer blank, then the program
is asked to end. Passes when it was still running, the screen showed real content (many colours, not a blank
or an error box) and its output has no panic, leak report or GLib/GTK critical. Nothing of the person's own is touched:
no real HOME, keyring, audio, bus or power commands (DKDE_NO_AUTOSTART is set).

    tests/gui-smoke.py [BINDIR] [PROGRAM ...]       (default zig-out/bin, every program in APPS)

Exit status: 0 passed (or labwc, grim or dbus-run-session is missing, which is said), 1 failed.
"""
import os
import re
import shutil
import subprocess
import sys
import tempfile
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent

# program -> (arguments, extra environment). Programs that need a file are given one made here.
APPS = {
    "dkde-edit": (["{work}/t.zig"], {}),
    "dkde-files": (["{work}"], {}),
    "dkde-calc": ([], {}),
    "dkde-calendar": ([], {}),
    "dkde-settings": ([], {}),
    "dkde-store": ([], {"DKDE_STORE_SAMPLE": "1"}),
    "dkde-hex": (["{work}/t.zig"], {}),
    "dkde-view": (["{work}/p.ppm"], {}),
    "dkde-charmap": ([], {}),
    "dkde-color": ([], {}),
    "dkde-clock": ([], {}),
    "dkde-help": ([], {}),
    "dkde-tasks": ([], {}),
    "dkde-term": ([], {}),
}
BAD = re.compile(r"panic|leaked|segmentation|CRITICAL|Gtk-ERROR|assertion .* failed|thread \d+ panic", re.I)
WAIT = 90


def colours(ppm):
    """How many distinct colours a P6 picture has among a sample of its pixels."""
    m = re.match(rb"P6\s+(\d+)\s+(\d+)\s+(\d+)\s", ppm)
    if not m:
        return 0
    start = m.end()
    seen = set()
    data = ppm[start:]
    for i in range(0, len(data) - 2, 3 * 7):
        seen.add(data[i:i + 3])
        if len(seen) > 200:
            break
    return len(seen)


def run_one(bindir, name, args, extra):
    problems = []
    with tempfile.TemporaryDirectory(prefix="dkde-smoke-", ignore_cleanup_errors=True) as tmp:
        tmp = Path(tmp)
        os.chmod(tmp, 0o700)
        home, work = tmp / "home", tmp / "home" / "work"
        for d in ("cfg", "cache", "state", "data", "rc", "work"):
            (home / d).mkdir(parents=True, exist_ok=True)
        (home / "rc" / "rc.xml").write_text("<labwc_config/>\n")
        (work / "t.zig").write_text('const std = @import("std");\npub fn main() void {\n    call();\n}\n')
        (work / "p.ppm").write_bytes(b"P6\n8 8\n255\n" + bytes((i * 7) % 256 for i in range(8 * 8 * 3)))
        argv = [a.format(work=work) for a in args]
        shot = tmp / "shot.ppm"
        app_err = tmp / "app.err"
        result = tmp / "result"
        script = tmp / "run.sh"
        script.write_text(f"""#!/bin/sh
export PATH="{bindir}:$PATH"
cd "{work}"
{' '.join(f'{k}={v}' for k, v in extra.items())} {name} {' '.join(argv)} 2>"{app_err}" &
APP=$!
n=0
while [ $n -lt {WAIT} ]; do
    sleep 1; n=$((n+1))
    kill -0 $APP 2>/dev/null || break
    grim -t ppm "{shot}" 2>/dev/null || continue
    # Wait until something other than the empty desktop is drawn (a window is many more colours than the wallpaper).
    python3 -c "
import sys,re
d=open('{shot}','rb').read()
m=re.match(rb'P6\\s+(\\d+)\\s+(\\d+)\\s+(\\d+)\\s',d)
b=d[m.end():] if m else b''
s={{b[i:i+3] for i in range(0,len(b)-2,21)}}
sys.exit(0 if len(s)>30 else 1)" && break
done
sleep 2
grim -t ppm "{shot}" 2>/dev/null
if kill -0 $APP 2>/dev/null; then echo alive > "{result}"; kill $APP 2>/dev/null; else echo dead > "{result}"; fi
sleep 1
kill $LABWC_PID
""")
        script.chmod(0o755)
        env = {
            "PATH": os.environ["PATH"], "HOME": str(home), "XDG_DATA_HOME": str(home / "data"),
            "XDG_CONFIG_HOME": str(home / "cfg"), "XDG_CONFIG_DIRS": str(home / "empty"),
            "XDG_CACHE_HOME": str(home / "cache"), "XDG_STATE_HOME": str(home / "state"),
            "XDG_RUNTIME_DIR": str(tmp), "DKDE_DATA_DIR": str(ROOT / "data"), "DKDE_NO_AUTOSTART": "1",
            "DKDE_LOG": "debug", "WLR_BACKENDS": "headless", "WLR_LIBINPUT_NO_DEVICES": "1",
            "WLR_RENDERER": "pixman", "GDK_BACKEND": "wayland", "GDK_DEBUG": "no-portals",
            "GSK_RENDERER": "cairo", "LANG": "C.UTF-8",
        }
        # The session bus and everything started under it end with the process group.
        proc = subprocess.Popen(["dbus-run-session", "--", "labwc", "-C", str(home / "rc"), "-s", str(script)],
                                env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True)
        try:
            proc.wait(WAIT + 60)
        except subprocess.TimeoutExpired:
            problems.append("the session did not end")
        finally:
            try:
                os.killpg(proc.pid, 9)
            except ProcessLookupError:
                pass
            proc.wait()
        state = result.read_text().strip() if result.exists() else "never started"
        if state != "alive":
            problems.append(f"the program was {state} at the end")
        n = colours(shot.read_bytes()) if shot.exists() else 0
        if n < 30:
            problems.append(f"the screen showed only {n} colours (nothing drawn)")
        said = app_err.read_text(errors="replace") if app_err.exists() else ""
        for line in said.splitlines():
            if BAD.search(line):
                problems.append("output: " + line.strip()[:160])
                break
    return problems


def main(bindir, only):
    for tool in ("labwc", "grim", "dbus-run-session"):
        if not shutil.which(tool):
            print(f"     gui-smoke: {tool} is not installed, nothing checked, SKIPPED")
            return 77
    failed = 0
    for name in sorted(only - set(APPS)):
        print(f"FAIL gui-smoke: {name} is not one of the programs checked ({', '.join(APPS)})")
        failed += 1
    for name, (args, extra) in APPS.items():
        if only and name not in only:
            continue
        if not os.access(bindir / name, os.X_OK):
            print(f"FAIL gui-smoke: {name} is not built")
            failed += 1
            continue
        start = time.monotonic()
        problems = run_one(bindir, name, args, extra)
        if problems:
            failed += 1
            print(f"FAIL gui-smoke: {name}: " + "; ".join(problems))
        else:
            print(f"ok   gui-smoke: {name} starts, draws and stays up ({time.monotonic() - start:.0f}s)")
    return 1 if failed else 0


if __name__ == "__main__":
    args = sys.argv[1:]
    bindir = Path(args[0]).resolve() if args and "/" in args[0] else ROOT / "zig-out/bin"
    names = [a for a in args if not "/" in a]
    sys.exit(main(bindir, set(names)))
