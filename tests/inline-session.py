#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""`dkde-session --inline`: the whole desktop drawn inside a terminal, with no seat.

A private session (throwaway HOME and XDG folders, short private runtime folder, its own session bus) is started
on a pseudo-terminal that says it can draw kitty graphics from shared memory and is 1280x720 pixels. Passes when
the session streams pictures of that size with real content (the panel and wallpaper, not a blank), a key sent
through the terminal reaches the compositor (the Super key opens the Start menu, so the picture changes), Ctrl+Q
ends the session with status 0, and nothing of it is left running or in /dev/shm. Also checks the refusals: a
terminal that reports no picture size (exit 1, says why) and --inline with --x11 (exit 2).

    tests/inline-session.py [BINDIR]        (default zig-out/bin, then what is installed)

Exit status: 0 passed, 77 skipped (a program it needs is missing, which is said), 1 failed.
Nothing of the person's own is touched: no real HOME, bus, keyring or seat.
"""
import base64
import fcntl
import os
import pty
import re
import select
import shutil
import signal
import struct
import sys
import tempfile
import termios
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SCRIPT = ROOT / "scripts" / "dkde-session"
bindir = Path(sys.argv[1]) if len(sys.argv) > 1 else ROOT / "zig-out" / "bin"
SYSTEM_PATH = "/usr/local/bin:/usr/bin:/bin"
PATH = f"{bindir}:{SYSTEM_PATH}"


def which(name):
    return shutil.which(name, path=PATH)


for need in ("dkde-compositor", "dkde-stream", "dkde-panel", "dbus-run-session", "dksh"):
    if which(need) is None:
        print(f"inline-session: SKIPPED, {need} is not installed")
        sys.exit(77)

fails = []


def fail(message):
    fails.append(message)
    print("FAIL", message)


work = Path(tempfile.mkdtemp(prefix="dkde-inline-"))
runtime = Path(tempfile.mkdtemp(prefix="dki-", dir="/tmp"))   # short: socket paths are limited
runtime.chmod(0o700)
for d in ("home", "cfg", "state", "data"):
    (work / d).mkdir()


def session_env():
    return {
        "PATH": PATH, "HOME": str(work / "home"), "XDG_CONFIG_HOME": str(work / "cfg"),
        "XDG_STATE_HOME": str(work / "state"), "XDG_DATA_HOME": str(work / "data"),
        "XDG_RUNTIME_DIR": str(runtime), "TERM": "xterm-kitty",
    }


def start(args, rows=45, cols=160, xpix=1280, ypix=720, extra=None):
    pid, fd = pty.fork()
    if pid == 0:
        os.execve(str(SCRIPT), [str(SCRIPT)] + args, {**session_env(), **(extra or {})})
    fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack("HHHH", rows, cols, xpix, ypix))
    return pid, fd


class Term:
    """Reads what the session writes to the terminal and answers the graphics query like kitty does."""

    def __init__(self, fd):
        self.fd, self.buf, self.text = fd, b"", b""
        self.frames, self.latest, self.answered = 0, None, False

    def pump(self, seconds):
        end = time.time() + seconds
        while time.time() < end:
            r, _, _ = select.select([self.fd], [], [], 0.1)
            if not r:
                continue
            try:
                data = os.read(self.fd, 65536)
            except OSError:
                return False
            if not data:
                return False
            self.text += data
            self.buf += data
            if b"a=q" in self.buf and not self.answered:
                self.answered = True
                os.write(self.fd, b"\x1b_Gi=31;OK\x1b\\")
            for m in re.finditer(rb"a=T,f=32,t=s,s=(\d+),v=(\d+),[^;]*;([^\x1b]+)\x1b", self.buf):
                self.frames += 1
                name = base64.b64decode(m.group(3)).decode().lstrip("/")
                try:
                    self.latest = (int(m.group(1)), int(m.group(2)), (Path("/dev/shm") / name).read_bytes())
                except OSError:
                    pass
            self.buf = self.buf[-4000:] if self.frames == 0 else b""
        return True

    def waitfor(self, seconds, condition):
        end = time.time() + seconds
        while time.time() < end and not condition():
            if not self.pump(0.5):
                break
        return condition()


def colours(picture):
    w, h, raw = picture
    return len({raw[i:i + 3] for i in range(0, len(raw), 4 * 53)})


def reap(pid, seconds):
    end = time.time() + seconds
    while time.time() < end:
        done, status = os.waitpid(pid, os.WNOHANG)
        if done:
            return os.waitstatus_to_exitcode(status)
        time.sleep(0.1)
    return None


def leftovers():
    """Processes of this test: those whose environment names its private runtime folder."""
    found = []
    needle = f"XDG_RUNTIME_DIR={runtime}\0".encode()
    for entry in Path("/proc").iterdir():
        if not entry.name.isdigit() or int(entry.name) == os.getpid():
            continue
        try:
            if needle in (entry / "environ").read_bytes():
                found.append(int(entry.name))
        except OSError:
            pass
    return found


try:
    # 1. The refusals.
    pid, fd = start(["--inline"], xpix=0, ypix=0)
    t = Term(fd)
    t.pump(3)
    status = reap(pid, 20)
    if status != 1 or b"does not report its picture area" not in t.text:
        fail(f"a terminal with no picture size: status {status}, said {t.text[-200:]!r}")
    os.close(fd)

    # (Not `--x11 --inline`: that would start a real X server.)
    pid, fd = start(["--inline"], extra={"DKDE_SESSION_TYPE": "x11"})
    t = Term(fd)
    t.pump(2)
    status = reap(pid, 10)
    if status != 2 or b"--inline is for the Wayland session" not in t.text:
        fail(f"--inline on X11: status {status}, said {t.text[-200:]!r}")
    if status is None:
        os.kill(pid, signal.SIGKILL)
        os.waitpid(pid, 0)
    os.close(fd)

    # 2. The session.
    shm_before = {p.name for p in Path("/dev/shm").glob("dkde-stream-*")}
    pid, fd = start(["--inline"])
    t = Term(fd)
    if not t.waitfor(60, lambda: t.frames >= 1 and t.latest is not None):
        fail("no picture within 60 s; the terminal showed " + repr(t.text[-300:]))
    else:
        w, h, _ = t.latest
        if (w, h) != (1280, 720):
            fail(f"the picture is {w}x{h}, not 1280x720")
        # The panel and wallpaper are drawn some seconds after the compositor is up.
        t.waitfor(40, lambda: t.latest is not None and colours(t.latest) > 8)
        before = colours(t.latest) if t.latest else 0
        if before <= 8:
            fail(f"the picture is blank ({before} colours)")
        # Super (a tap, in the kitty keyboard protocol) opens the Start menu: the picture must change.
        first = t.latest[2] if t.latest else b""
        frames = t.frames
        os.write(fd, b"\x1b[57444;9u\x1b[57444;1:3u")
        t.waitfor(15, lambda: t.frames > frames and t.latest is not None and t.latest[2] != first)
        if not (t.latest and t.latest[2] != first):
            fail("a key sent through the terminal changed nothing on the screen")
        # Ctrl+Q leaves.
        os.write(fd, b"\x1b[113;5u")
        t.pump(1)
        status = reap(pid, 30)
        if status is None:
            fail("Ctrl+Q did not end the session")
            os.killpg(pid, signal.SIGKILL)
            os.waitpid(pid, 0)
        elif status != 0:
            fail(f"the session ended with status {status}")
    os.close(fd)
    # The terminal is given back: the leave codes came out (alternate screen off).
    if b"\x1b[?1049l" not in t.text:
        fail("the terminal was not restored (no alternate-screen-off)")
    # Everything it started is gone shortly after.
    end = time.time() + 15
    while time.time() < end and leftovers():
        time.sleep(0.5)
    left = leftovers()
    if left:
        fail(f"still running after the session ended: {left}")
        for p in left:
            try:
                os.kill(p, signal.SIGKILL)
            except OSError:
                pass
    shm = sorted({p.name for p in Path("/dev/shm").glob("dkde-stream-*")} - shm_before)
    if shm:
        fail(f"pictures left in /dev/shm: {shm}")
finally:
    for p in leftovers():
        try:
            os.kill(p, signal.SIGKILL)
        except OSError:
            pass
    shutil.rmtree(work, ignore_errors=True)
    shutil.rmtree(runtime, ignore_errors=True)

if fails:
    print(f"inline-session: {len(fails)} failed")
    sys.exit(1)
print("ok   dkde-session --inline")
