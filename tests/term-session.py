#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""dkde-term keeps and brings back its session, in a private headless session (as tests/gui-smoke.py does).

Checked, each with a throwaway HOME and runtime folder and a private labwc on the headless backend:
  1. SIGTERM writes the session before the program ends (windows, tabs and panes).
  2. The tabs come back at the next start, one shell each.
  3. When the last shell ends, the tab is still in the saved session ("Reopen last tabs" after `exit`).
  4. A file with two windows opens two windows; an older file without `W` lines still opens.
  5. A file with more tabs than the cap (32 in a window) opens only the cap.
  6. A tab split into three panes starts three shells; when one shell ends only its pane closes and the saved
     session then has two panes.
  7. The keys a person presses, typed with `dkde-osk type`: split right, split down, new tab, detach (bound in the
     test's term.toml), close the pane. The shells and the saved session are counted after each.
  8. A profile whose program does not exist: the program ends (no empty window) without a leak report.

    tests/term-session.py [BINDIR]        (default zig-out/bin)

Exit status: 0 passed (or labwc or dbus-run-session is missing, which is said), 1 failed.
"""
import os
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent

SCRIPT = """#!/bin/sh
export PATH="{bindir}:$PATH"
export SHELL=/bin/sh
STATE="$XDG_STATE_HOME/dkde/term-session"
OUT="{out}"
mkdir -p "$XDG_STATE_HOME/dkde"
cd "{work}"

# Starts the terminal, waits for its shells, counts them, ends it with SIGTERM.
run() {{
    dkde-term 2>>"{work}/err" &
    APP=$!
    sleep {settle}
    echo "$1 shells=$(pgrep -P $APP | wc -l)" >> "$OUT"
    ps --ppid $APP -o pid,stat,args >> "{work}/children-$1" 2>/dev/null
    if [ "$2" = kill-one ]; then
        # One pane's shell ends: that pane closes, the others stay (the close-a-pane path, with its take-over).
        pkill -KILL -n -P $APP
        sleep 3
        echo "$1 shells-after=$(pgrep -P $APP | wc -l)" >> "$OUT"
        if kill -0 $APP 2>/dev/null; then echo "$1 alive=yes" >> "$OUT"; else echo "$1 alive=no" >> "$OUT"; fi
        kill -TERM $APP 2>/dev/null
    elif [ "$2" = kill-shells ]; then
        pkill -KILL -P $APP
        sleep 2
        if kill -0 $APP 2>/dev/null; then echo "$1 alive-after-shells-ended=yes" >> "$OUT"; else echo "$1 alive-after-shells-ended=no" >> "$OUT"; fi
        kill -TERM $APP 2>/dev/null
    else
        kill -TERM $APP 2>/dev/null
    fi
    n=0
    while kill -0 $APP 2>/dev/null && [ $n -lt 10 ]; do sleep 1; n=$((n+1)); done
    if kill -0 $APP 2>/dev/null; then echo "$1 ended=no" >> "$OUT"; kill -KILL $APP; else echo "$1 ended=yes" >> "$OUT"; fi
}}

rm -f "$STATE"
run first
cp "$STATE" "{work}/saved-after-term" 2>/dev/null
run second kill-shells
cp "$STATE" "{work}/saved-after-exit" 2>/dev/null

printf 'W\\t\\nT\\tdksh\\ta\\nV\\tdksh\\t/\\nW\\t\\nT\\tdksh\\tb\\nV\\tdksh\\t/\\nT\\tdksh\\tc\\nV\\tdksh\\t/\\n' > "$STATE"
run twowindows
printf 'T\\tdksh\\told\\nV\\tdksh\\t/\\n' > "$STATE"
run oldfile
python3 -c "
print('W\\t')
for i in range(40): print('T\\tdksh\\tt%d\\nV\\tdksh\\t/' % i)" > "$STATE"
run toomany
# One tab split into three panes (left | top over bottom): all three start, and closing one leaves two.
printf 'W\\t\\nT\\tdksh\\tsplit\\nS\\th\\t500\\nV\\tdksh\\t/\\nS\\tv\\t500\\nV\\tdksh\\t/\\nV\\tdksh\\t/\\n' > "$STATE"
run splits
printf 'W\\t\\nT\\tdksh\\tsplit\\nS\\th\\t500\\nV\\tdksh\\t/\\nS\\tv\\t500\\nV\\tdksh\\t/\\nV\\tdksh\\t/\\n' > "$STATE"
run closepane kill-one
cp "$STATE" "{work}/saved-after-closepane" 2>/dev/null
# A profile whose program does not exist: no tab can open, so the program says so and ends, and leaks nothing.
cp "$XDG_CONFIG_HOME/dkde/term.toml" "{work}/term-good.toml"
cp "{work}/term-bad.toml" "$XDG_CONFIG_HOME/dkde/term.toml"
run badcommand
cp "{work}/term-good.toml" "$XDG_CONFIG_HOME/dkde/term.toml"

# The keys a person presses (through a virtual keyboard): split twice, open a tab, detach it, close its pane.
printf '[terminal]\\nrestore-session = true\\n[shortcuts]\\ndetach-tab = "<Control><Shift>d"\\n' > "$XDG_CONFIG_HOME/dkde/term.toml"
rm -f "$STATE"
dkde-term 2>>"{work}/err" &
APP=$!
sleep {settle}
VK="dkde-osk type"
count() {{ echo "keys $1=$(pgrep -P $APP | wc -l)" >> "$OUT"; }}
count start
$VK ctrl+shift+9 >> "{work}/vkeys.log" 2>&1; sleep 2; count split-right
$VK ctrl+shift+0 >> "{work}/vkeys.log" 2>&1; sleep 2; count split-down
$VK ctrl+shift+t >> "{work}/vkeys.log" 2>&1; sleep 2; count new-tab
$VK ctrl+shift+d >> "{work}/vkeys.log" 2>&1; sleep 3; count detach
$VK ctrl+shift+w >> "{work}/vkeys.log" 2>&1; sleep 3; count close-pane
kill -TERM $APP
sleep 1
cp "$STATE" "{work}/saved-keys-detached"
n=0; while kill -0 $APP 2>/dev/null && [ $n -lt 10 ]; do sleep 1; n=$((n+1)); done
if kill -0 $APP 2>/dev/null; then echo "keys ended=no" >> "$OUT"; kill -KILL $APP; else echo "keys ended=yes" >> "$OUT"; fi
cp "{work}/term-good.toml" "$XDG_CONFIG_HOME/dkde/term.toml"
kill $LABWC_PID
"""


def run(bindir):
    with tempfile.TemporaryDirectory(prefix="dkde-term-session-", ignore_cleanup_errors=True) as tmp:
        tmp = Path(tmp)
        os.chmod(tmp, 0o700)
        home, work = tmp / "home", tmp / "home" / "work"
        for d in ("cfg/dkde", "cache", "state", "data", "rc", "work"):
            (home / d).mkdir(parents=True, exist_ok=True)
        (home / "rc" / "rc.xml").write_text("<labwc_config/>\n")
        (home / "cfg" / "dkde" / "term.toml").write_text("[terminal]\nrestore-session = true\n")
        (work / "term-bad.toml").write_text('[terminal]\ndefault-profile = "bad"\n["profile:bad"]\ncommand = "/nonexistent/program"\n')
        out = tmp / "out"
        script = tmp / "run.sh"
        script.write_text(SCRIPT.format(bindir=bindir, out=out, work=work, settle=6, root=ROOT))
        script.chmod(0o755)
        env = {
            "PATH": os.environ["PATH"], "HOME": str(home), "XDG_DATA_HOME": str(home / "data"),
            "XDG_CONFIG_HOME": str(home / "cfg"), "XDG_CONFIG_DIRS": str(home / "empty"),
            "XDG_CACHE_HOME": str(home / "cache"), "XDG_STATE_HOME": str(home / "state"),
            "XDG_RUNTIME_DIR": str(tmp), "DKDE_DATA_DIR": str(ROOT / "data"), "DKDE_NO_AUTOSTART": "1",
            "WLR_BACKENDS": "headless", "WLR_LIBINPUT_NO_DEVICES": "1", "WLR_RENDERER": "pixman",
            "GDK_BACKEND": "wayland", "GDK_DEBUG": "no-portals",
            # No gvfs daemon and fuse mount in the throwaway runtime folder (a dead mount cannot be deleted).
            "GIO_USE_VFS": "local", "GIO_USE_VOLUME_MONITOR": "unix", "GSK_RENDERER": "cairo", "LANG": "C.UTF-8",
        }
        proc = subprocess.Popen(["dbus-run-session", "--", "labwc", "-C", str(home / "rc"), "-s", str(script)],
                                env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True)
        try:
            proc.wait(300)
        except subprocess.TimeoutExpired:
            pass
        finally:
            try:
                os.killpg(proc.pid, 9)
            except ProcessLookupError:
                pass
            proc.wait()
        facts = dict(line.rsplit("=", 1) if "=" in line else (line, "") for line in
                     (out.read_text().splitlines() if out.exists() else []))
        saved1 = (work / "saved-after-term").read_text() if (work / "saved-after-term").exists() else ""
        saved2 = (work / "saved-after-exit").read_text() if (work / "saved-after-exit").exists() else ""
        keys = (work / "saved-keys-detached").read_text() if (work / "saved-keys-detached").exists() else ""
        for letter, name in (("W", "windows"), ("T", "tabs"), ("V", "panes")):
            facts[f"keys-file {name}"] = str(sum(1 for line in keys.splitlines() if line.startswith(letter + "\t")))
        closed = (work / "saved-after-closepane").read_text() if (work / "saved-after-closepane").exists() else ""
        facts["closed-file-panes"] = str(closed.count("\nV\t") + closed.startswith("V\t"))
        err = (work / "err").read_text(errors="replace") if (work / "err").exists() else ""
        if os.environ.get("TERM_SESSION_VERBOSE") and (work / "children-badcommand").exists(): print("children:", (work / "children-badcommand").read_text())
        return facts, saved1, saved2, err


def main():
    bindir = Path(sys.argv[1] if len(sys.argv) > 1 else ROOT / "zig-out" / "bin").resolve()
    for tool in ("labwc", "dbus-run-session"):
        if not shutil.which(tool):
            print(f"     term-session: {tool} is not installed, nothing checked, SKIPPED")
            return 77
    if not (bindir / "dkde-term").exists():
        print(f"term-session: {bindir}/dkde-term is missing (zig build -Dapp=term)")
        return 1
    if not (bindir / "dkde-osk").exists():
        print(f"term-session: {bindir}/dkde-osk is missing (zig build -Dapp=term,osk); it types the keys")
        return 1
    facts, saved1, saved2, err = run(bindir)
    if os.environ.get("TERM_SESSION_VERBOSE"):
        print("facts:", facts, "\nafter SIGTERM:", repr(saved1), "\nafter the shells ended:", repr(saved2), "\nstderr:", err[:3000])
    problems = []

    def want(key, value):
        got = facts.get(key)
        if got != value:
            problems.append(f"{key}: wanted {value}, got {got}")

    want("first ended", "yes")
    if not saved1.startswith("W\t\nT\t"):
        problems.append(f"SIGTERM did not save the session (file: {saved1!r})")
    elif "\nV\t" not in saved1:
        problems.append(f"the saved session has no pane (file: {saved1!r})")
    want("second shells", "1")
    want("second alive-after-shells-ended", "no")
    if "\nT\t" not in saved2 and not saved2.startswith("W\t\nT\t"):
        problems.append(f"the tab was lost when its shell ended (file: {saved2!r})")
    want("twowindows shells", "3")
    want("oldfile shells", "1")
    want("toomany shells", "32")
    want("splits shells", "3")
    want("closepane shells", "3")
    want("closepane shells-after", "2")
    want("closepane alive", "yes")
    want("closed-file-panes", "2")
    want("keys start", "1")
    want("keys split-right", "2")
    want("keys split-down", "3")
    want("keys new-tab", "4")
    want("keys detach", "4")
    want("keys close-pane", "3")
    want("keys ended", "yes")
    want("keys-file windows", "1")
    want("keys-file tabs", "1")
    want("keys-file panes", "3")
    want("badcommand shells", "0")
    want("badcommand ended", "yes")
    for line in err.splitlines():
        if "panic" in line.lower() or "DebugAllocator" in line or "Gtk-CRITICAL" in line or "GLib-CRITICAL" in line:
            problems.append("output: " + line.strip()[:160])
    if problems:
        print("FAIL term-session")
        for p in problems:
            print("   ", p)
        print("    facts:", facts)
        return 1
    print("ok   term-session")
    return 0


sys.exit(main())
