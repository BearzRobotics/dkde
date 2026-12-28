#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""Opens DKDE's own dialogs (Open, Save, Select Folder, message windows) in a private X11 session and checks them.

Per scenario: a private Xvfb, dkde-wm and one program under its own session bus with a throwaway HOME, then
xdotool clicks and keys the program into a dialog. Passes when a window with the expected title is visible, the
screenshot of it is taken, Escape closes it again, the program is still running and its output has no panic,
GTK critical or general protection fault. A popover or a page has no window title: its scenario (CHANGES) checks that the
screen changed after the clicks, and the last three; a scenario with neither a title nor CHANGES checks only the last three.

    tests/dialogs-x11.py [--keep] [--bindir DIR] [NAME ...]

Pictures go to a new folder under $TMPDIR (default /tmp). The folder is deleted when the script ends, also after
a failure; with --keep it stays and its path is printed. Needs Xvfb, xdotool, ImageMagick `import`, dbus-run-session.
Nothing of the person's own is touched: no real HOME, keyring, bus or power commands.

Mouse positions are for the 1280x800 screen and the window places dkde-wm gives these programs; if a toolbar moves
the scenario fails with "no dialog" and its picture shows where the click went.

A scenario with no title is reported "ALIVE-ONLY": it proves only that the program survived the clicks, not that a
dialog opened.

Exit status: 0 passed, 1 failed, 77 nothing could be run (a tool is missing, or every program is not built).
"""
import atexit
import os
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
BAD = re.compile(r"panic|CRITICAL|General protection|Segmentation|Gtk-ERROR|assertion .* failed", re.I)

# A popover or a page is no window of its own, so it has no title to look for: the scenario checks that the screen
# changed after the clicks (and that the program lives), which a click that hit nothing does not do.
CHANGES = "<the screen changes>"

# name: (program, [xdotool argument strings, one per step], title regular expression or None[, a file that must exist
# in the throwaway HOME afterwards])
SCENARIOS = {
    "files-delete": ("dkde-files", ["mousemove 300 201 click 1 key shift+Delete"], r"Delete permanently"),
    "edit-open": ("dkde-edit", ["key ctrl+o"], r"^Open$"),
    "edit-save-click": ("dkde-edit", ["key ctrl+shift+s", "mousemove 860 624 click 1"], None, "Untitled.txt"),
    "edit-saveas": ("dkde-edit", ["key ctrl+shift+s"], r"^Save As$"),
    "edit-print": ("dkde-edit", ["key ctrl+p"], r"^Print$"),
    "edit-print-pdf": ("dkde-edit", ["key ctrl+p", "key Return", "mousemove 892 656 click 1"], None, "document.pdf"),
    # No document is open, so Print has nothing to show: it only checks the program survives the key.
    "pdf-print": ("dkde-pdf", ["key ctrl+p"], None),
    "view-open": ("dkde-view", ["key ctrl+o"], r"^Open"),
    "pdf-open": ("dkde-pdf", ["key ctrl+o"], r"^Open"),
    "hex-open": ("dkde-hex", ["key ctrl+o"], r"^Open"),
    "calc-open": ("dkde-calc", ["key ctrl+o"], r"^Open"),
    "charmap-addfont": ("dkde-charmap", ["mousemove 680 114 click 1"], r"font"),
    "tasks-run": ("dkde-tasks", ["mousemove 402 114 click 1"], r"^Run new task$"),
    "help-folders": ("dkde-help", ["mousemove 186 196 click 1"], CHANGES),
    "parted-more": ("dkde-parted", ["mousemove 820 108 click 1"], CHANGES),
    "settings-accent": ("dkde-settings", ["mousemove 410 170 click 1", "mousemove 1104 420 click 1"], r"Accent colour"),
    "settings-appearance": ("dkde-settings", ["mousemove 410 170 click 1"], CHANGES),
}


def need(*tools):
    missing = [t for t in tools if shutil.which(t) is None]
    if missing:
        print("dialogs-x11: SKIPPED, missing: " + ", ".join(missing))
        sys.exit(77)


def run_one(name, program, steps, title, bindir, out, expect=None):
    work = Path(tempfile.mkdtemp(prefix=name + "-", dir=out))
    home = work / "home"
    (home / "Documents").mkdir(parents=True)
    rt = work / "rt"
    rt.mkdir(mode=0o700)
    (home / "a.txt").write_text("hi\n")
    (home / "notes.md").write_text("x\n")
    (home / "p.ppm").write_bytes(b"P6\n2 2\n255\n" + bytes([255, 0, 0, 0, 255, 0, 0, 0, 255, 255, 255, 0]))
    # Xvfb picks a free display number itself and says it (on the pipe) once it is ready.
    rfd, wfd = os.pipe()
    xvfb = subprocess.Popen(["Xvfb", "-displayfd", str(wfd), "-screen", "0", "1280x800x24"], stdout=subprocess.DEVNULL,
                            stderr=subprocess.DEVNULL, pass_fds=(wfd,))
    os.close(wfd)
    with os.fdopen(rfd) as pipe:
        number = pipe.readline().strip()
    if not number:
        xvfb.kill()
        xvfb.wait()
        return ["Xvfb did not start"], work
    display = ":" + number
    env = {
        "HOME": str(home), "XDG_RUNTIME_DIR": str(rt), "XDG_CONFIG_HOME": str(home / ".config"),
        "XDG_STATE_HOME": str(home / ".state"), "XDG_CACHE_HOME": str(home / ".cache"),
        "PATH": "%s:/usr/bin:/bin" % bindir, "DISPLAY": display, "GIO_USE_VFS": "local", "GDK_DEBUG": "no-portals",
        "GSK_RENDERER": "cairo", "G_MESSAGES_DEBUG": os.environ.get("G_MESSAGES_DEBUG", ""), "DKDE_SESSION_COMPOSITOR": "dkde-wm", "DKDE_NO_AUTOSTART": "1", "GTK_A11Y": "none",
    }
    app_log = work / "app.log"
    shot = work / "dialog.png"
    pre = "\n".join("sleep 2; xdotool %s;" % s for s in steps)
    changes = title == CHANGES
    if changes:
        title = None
    check = "xdotool search --onlyvisible --name '%s' >/dev/null 2>&1 && echo found > %s/found" % (title, work) if title else "true"
    gone = "xdotool search --onlyvisible --name '%s' >/dev/null 2>&1 || echo gone > %s/gone" % (title, work) if title else "true"
    script = f"""
dkde-wm >{work}/wm.log 2>&1 & WM=$!
( {os.environ.get("DKDE_TEST_WRAP", "")} {program} >{app_log} 2>&1; echo $? > {work}/exit ) & AP=$!
sleep 5
import -window root {work}/before.png
{pre}
sleep 3
{check}
import -window root {shot}
cmp -s {work}/before.png {shot} || echo changed > {work}/changed
xdotool key Escape
sleep 2
{gone}
kill -0 $AP 2>/dev/null && echo alive > {work}/alive
kill $AP $WM 2>/dev/null
sleep 1
"""
    # A group of its own, so that a timeout stops the program and dkde-wm too, not only the shell.
    runner = subprocess.Popen(["dbus-run-session", "--", "sh", "-c", script], env=env, stdout=subprocess.DEVNULL,
                              stderr=subprocess.DEVNULL, start_new_session=True)
    try:
        runner.wait(timeout=120)
    except subprocess.TimeoutExpired:
        try:
            os.killpg(runner.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        runner.wait()
    xvfb.terminate()
    xvfb.wait()
    problems = []
    if title and not (work / "found").exists():
        problems.append("no dialog titled /%s/" % title)
    if title and not (work / "gone").exists():
        problems.append("Escape did not close it")
    if changes and not (work / "changed").exists():
        problems.append("the screen did not change after the clicks (did the layout move?)")
    if not (work / "alive").exists():
        code = (work / "exit").read_text().strip() if (work / "exit").exists() else "?"
        problems.append("the program ended (exit status %s)" % code)
    if expect and not (home / expect).exists():
        problems.append("the file %s was not made" % expect)
    log = app_log.read_text(errors="replace") if app_log.exists() else ""
    for line in log.splitlines():
        if BAD.search(line):
            problems.append("log: " + line.strip()[:120])
            break
    return problems, work


def main():
    args = sys.argv[1:]
    bindir = str(ROOT / "zig-out" / "bin")
    if "--bindir" in args:
        i = args.index("--bindir")
        bindir = args[i + 1]
        del args[i:i + 2]
    keep = "--keep" in args
    names = [a for a in args if not a.startswith("--")] or list(SCENARIOS)
    need("Xvfb", "xdotool", "import", "dbus-run-session")
    out = Path(tempfile.mkdtemp(prefix="dkde-dialogs-"))
    if not keep:
        atexit.register(shutil.rmtree, out, True)
    failed = 0
    ran = 0
    alive_only = []
    for name in names:
        if name not in SCENARIOS:
            print("unknown scenario", name)
            failed += 1
            continue
        program, steps, title, *rest = SCENARIOS[name]
        expect = rest[0] if rest else None
        if not (Path(bindir) / program).exists():
            print("SKIP %-20s %s is not built" % (name, program))
            continue
        ran += 1
        problems, work = run_one(name, program, steps, title, bindir, out, expect)
        if problems:
            failed += 1
            print("FAIL %-20s %s" % (name, "; ".join(problems)))
        else:
            if title == CHANGES:
                print("ok   %-20s the screen changed (no window title to look for)" % name)
            elif title:
                print("ok   %-20s" % name)
            elif expect:
                print("ok   %-20s no title; the file %s was written" % (name, expect))
            else:
                alive_only.append(name)
                print("ALIVE-ONLY %-14s no title to check: the program survived, nothing shows a dialog opened" % name)
    if keep:
        print("pictures in", out)
    if alive_only:
        print("%d scenario(s) are alive-only, not counted as dialog checks: %s" % (len(alive_only), ", ".join(alive_only)))
    if failed:
        sys.exit(1)
    if ran == 0:
        print("dialogs-x11: SKIPPED, no scenario could run")
        sys.exit(77)
    sys.exit(0)


main()
