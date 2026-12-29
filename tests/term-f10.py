#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""F10 reaches the program in dkde-term, and in the terminal panels of dkde-edit and dkde-files (issue #1).

    tests/term-f10.py [BINDIR]

GTK gives every window an F10 shortcut that opens its menu bar. dkde-term hides its bar, so GTK used to
move the focus into the title bar instead and the terminal got no key from F10 on. This starts Xvfb on a
display of its own (WAYLAND_DISPLAY is removed, so a live session is never typed into), runs a small
raw-mode reader as the terminal's command, types F10, `a`, Escape and `b`, and checks the bytes the
reader received. Skipped, and said so, when Xvfb or xdotool is missing.
Exit status: 0 passed, 1 failed, 77 skipped.
"""
import os
import shutil
import subprocess
import sys
import tempfile
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent

# Raw mode, then every byte read is written to the file named by argv[1] as soon as it arrives.
READER = r"""
import os, sys, termios, tty
tty.setraw(0)
out = open(sys.argv[1], "wb", buffering=0)
out.write(b"ready\n")
while True:
    data = os.read(0, 64)
    if not data:
        break
    out.write(data)
"""


def main():
    bindir = Path(sys.argv[1] if len(sys.argv) > 1 else ROOT / "zig-out" / "bin").resolve()
    for tool in ("Xvfb", "xdotool"):
        if not shutil.which(tool):
            print(f"     term-f10: {tool} is not installed, nothing checked, SKIPPED")
            return 77
    term = bindir / "dkde-term"
    if not term.exists():
        print(f"term-f10: {term} is missing (zig build -Dapp=term)")
        return 1
    with tempfile.TemporaryDirectory(prefix="dkde-term-f10-") as tmp:
        env = {k: v for k, v in os.environ.items()
               if k not in ("WAYLAND_DISPLAY", "WAYLAND_SOCKET", "DBUS_SESSION_BUS_ADDRESS", "DISPLAY")}
        for name, sub in (("HOME", "home"), ("XDG_CONFIG_HOME", "cfg"), ("XDG_STATE_HOME", "state"),
                          ("XDG_CACHE_HOME", "cache"), ("XDG_DATA_HOME", "data")):
            env[name] = str(Path(tmp) / sub)
            Path(env[name]).mkdir(parents=True, exist_ok=True)
        env["XDG_RUNTIME_DIR"] = str(Path(tmp) / "run")
        Path(env["XDG_RUNTIME_DIR"]).mkdir(mode=0o700)
        env["GDK_BACKEND"] = "x11"
        env["SHELL"] = "/bin/sh"
        env["NO_AT_BRIDGE"] = "1"
        env["DBUS_SESSION_BUS_ADDRESS"] = "disabled:"  # no autolaunched bus, so no portal or gvfs mounts appear
        env["GIO_USE_VFS"] = "local"  # no gvfs daemon and fuse mount in the throwaway runtime folder
        env["GIO_USE_VOLUME_MONITOR"] = "unix"
        reader = Path(tmp) / "reader.py"
        reader.write_text(READER)
        got = Path(tmp) / "got"
        # Xvfb picks a free display number itself: a fixed one could be a live X session.
        rfd, wfd = os.pipe()
        xvfb = subprocess.Popen(["Xvfb", "-displayfd", str(wfd), "-screen", "0", "800x600x24"],
                                stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, pass_fds=(wfd,))
        os.close(wfd)
        with os.fdopen(rfd) as pipe:
            number = pipe.readline().strip()
        if not number:
            xvfb.kill()
            xvfb.wait()
            print("FAIL term-f10: Xvfb did not start")
            return 1
        env["DISPLAY"] = ":" + number
        want = b"\x1b[21~a\x1bb"
        # (name, program, its arguments, key that opens its terminal panel or None)
        cases = [
            ("dkde-term", "dkde-term", ["-e", sys.executable, "-I", str(reader), str(got)], None),
            ("dkde-edit panel", "dkde-edit", [], "ctrl+grave"),
            ("dkde-files panel", "dkde-files", [], "F4"),
        ]
        failures = []
        try:
            for name, prog, args, open_key in cases:
                exe = bindir / prog
                if not exe.exists():
                    print(f"     term-f10: {exe} is missing, {name} not checked, SKIPPED")
                    continue
                got.unlink(missing_ok=True)
                proc = subprocess.Popen([str(exe), *args], env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
                try:
                    time.sleep(3 if open_key else 1)
                    # No window manager: the key goes to the window under the pointer.
                    subprocess.run(["xdotool", "mousemove", "100", "100"], env=env, check=True)
                    time.sleep(0.5)
                    if open_key:
                        subprocess.run(["xdotool", "key", open_key], env=env, check=True)
                        time.sleep(2)
                        subprocess.run(["xdotool", "type", "--delay", "40", f"{sys.executable} -I {reader} {got}"], env=env, check=True)
                        subprocess.run(["xdotool", "key", "Return"], env=env, check=True)
                    deadline = time.time() + 20
                    while time.time() < deadline and not (got.exists() and b"ready" in got.read_bytes()):
                        time.sleep(0.2)
                    if not got.exists():
                        failures.append(f"{name}: the terminal never ran the reader")
                        continue
                    time.sleep(1)
                    for key in ("F10", "a", "Escape", "b"):
                        subprocess.run(["xdotool", "key", key], env=env, check=True)
                        time.sleep(0.4)
                    time.sleep(1)
                    seen = got.read_bytes().split(b"ready\n", 1)[-1]
                    if seen != want:
                        failures.append(f"{name}: the program should have received {want!r} and received {seen!r}")
                finally:
                    proc.kill()
                    proc.wait()
        finally:
            xvfb.kill()
            xvfb.wait()
    if failures:
        print("FAIL term-f10")
        for f in failures:
            print("   ", f)
        return 1
    print("ok   term-f10")
    return 0


sys.exit(main())
