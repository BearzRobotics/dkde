#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""dkde-osk type on X11: the keys reach a window as real keys, with Control and Shift held.

    tests/osk-type.py [BINDIR]

Starts Xvfb on a display of its own with `xev` in it (WAYLAND_DISPLAY is removed from the environment, so a
live session is never typed into), types ctrl+shift+9 and Return, and reads what xev saw. The Wayland side is
checked by tests/term-session.py. Skipped, and said so, when Xvfb, xev or xdotool is missing.
Exit status: 0 passed, 1 failed, 77 skipped.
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


def main():
    bindir = Path(sys.argv[1] if len(sys.argv) > 1 else ROOT / "zig-out" / "bin").resolve()
    for tool in ("Xvfb", "xev", "xdotool"):
        if not shutil.which(tool):
            print(f"     osk-type: {tool} is not installed, nothing checked, SKIPPED")
            return 77
    osk = bindir / "dkde-osk"
    if not osk.exists():
        print(f"osk-type: {osk} is missing (zig build -Dapp=osk)")
        return 1
    problems = []
    with tempfile.TemporaryDirectory(prefix="dkde-osk-type-") as tmp:
        # Nothing of the person's own: a throwaway HOME, runtime folder and no session bus, and no Wayland.
        env = {k: v for k, v in os.environ.items()
               if k not in ("WAYLAND_DISPLAY", "WAYLAND_SOCKET", "DBUS_SESSION_BUS_ADDRESS", "DISPLAY")}
        for name, sub in (("HOME", "home"), ("XDG_CONFIG_HOME", "cfg"), ("XDG_STATE_HOME", "state"),
                          ("XDG_CACHE_HOME", "cache"), ("XDG_DATA_HOME", "data")):
            env[name] = str(Path(tmp) / sub)
            Path(env[name]).mkdir(parents=True, exist_ok=True)
        env["XDG_RUNTIME_DIR"] = str(Path(tmp) / "run")
        Path(env["XDG_RUNTIME_DIR"]).mkdir(mode=0o700)
        log = Path(tmp) / "xev"
        # Xvfb picks a free display number itself and says it once it is ready: a fixed number could be
        # a live X session of the person's, which would then be typed into.
        rfd, wfd = os.pipe()
        xvfb = subprocess.Popen(["Xvfb", "-displayfd", str(wfd), "-screen", "0", "800x600x24"], stdout=subprocess.DEVNULL,
                                stderr=subprocess.DEVNULL, pass_fds=(wfd,))
        os.close(wfd)
        with os.fdopen(rfd) as pipe:
            number = pipe.readline().strip()
        if not number:
            xvfb.kill()
            xvfb.wait()
            print("FAIL osk-type: Xvfb did not start")
            return 1
        env["DISPLAY"] = ":" + number
        xev = None
        try:
            xev = subprocess.Popen(["xev", "-geometry", "300x300+0+0", "-event", "keyboard"], env=env,
                                   stdout=open(log, "w"), stderr=subprocess.STDOUT)
            time.sleep(1)
            subprocess.run(["xdotool", "mousemove", "50", "50"], env=env, check=True)  # no window manager: the key goes to the window under the pointer
            time.sleep(1)
            done = subprocess.run([str(osk), "type", "ctrl+shift+9", "Return"], env=env, timeout=30)
            if done.returncode != 0:
                problems.append(f"type exited {done.returncode}")
            bad = subprocess.run([str(osk), "type", "nokey"], env=env, timeout=30, capture_output=True)
            if bad.returncode != 2:
                problems.append(f"an unknown key exited {bad.returncode}, not 2")
            time.sleep(1)
        finally:
            if xev:
                xev.kill()
            xvfb.kill()
            xvfb.wait()
        seen = log.read_text(errors="replace") if log.exists() else ""
    presses = [line for line in seen.splitlines() if "keysym" in line]
    text = "\n".join(presses)
    for need in ("Control_L", "Shift_L", "parenleft", "Return"):
        if need not in text:
            problems.append(f"xev saw no {need}")
    # The 9 key (keycode 18) must be pressed with Control (0x4) and Shift (0x1) held: state 0x5 on its KeyPress.
    blocks = seen.split("KeyPress event")[1:]
    if not any(re.search(r"state 0x5, keycode 18 ", b.split("KeyRelease event")[0]) for b in blocks):
        problems.append("the key did not arrive with Control and Shift held")
    if problems:
        print("FAIL osk-type")
        for p in problems:
            print("   ", p)
        print(seen[-1500:])
        return 1
    print("ok   osk-type")
    return 0


sys.exit(main())
