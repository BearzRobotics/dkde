#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""dkde-wm on a scratch X server: tab groups, and what a window asks for before it is mapped.

Starts Xvfb and dkde-wm, and speaks the X protocol itself, so it needs nothing
but Python. Keys are typed with the XTEST extension.

    tests/wm-live.py [BINDIR]     (default zig-out/bin)

Exit status: 0 passed (or Xvfb is not installed, which is said), 1 failed.
"""
import os
import shutil
import socket
import struct
import subprocess
import sys
import tempfile
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent


class Failed(Exception):
    pass


def require(condition, what):
    if not condition:
        raise Failed(what)


class X:
    def __init__(self, path):
        self.socket = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.socket.connect(path)
        self.socket.settimeout(10)
        self.socket.sendall(struct.pack("<BxHHHHxx", 0x6c, 11, 0, 0, 0))
        status, length = struct.unpack("<B5xH", self.read(8))
        data = self.read(length * 4)
        require(status == 1, "the X server refused the connection")
        self.next_id = struct.unpack_from("<I", data, 4)[0]
        vendor = struct.unpack_from("<H", data, 16)[0]
        screen = 32 + (vendor + 3) // 4 * 4 + 8 * data[21]
        self.root = struct.unpack_from("<I", data, screen)[0]
        self.first_key, self.last_key = data[26], data[27]

    def read(self, count):
        data = b""
        while len(data) < count:
            more = self.socket.recv(count - len(data))
            require(more, "the X server went away")
            data += more
        return data

    def send(self, opcode, detail, body=b""):
        body += b"\0" * (-len(body) % 4)
        self.socket.sendall(struct.pack("<BBH", opcode, detail, 1 + len(body) // 4) + body)

    def reply(self):
        while True:
            head = self.read(32)
            if head[0] == 0:
                raise Failed(f"X error {head[1]} for request {head[10]}")
            if head[0] == 1:
                return head + self.read(4 * struct.unpack_from("<I", head, 4)[0])

    def atom(self, name):
        self.send(16, 0, struct.pack("<Hxx", len(name)) + name.encode())
        return struct.unpack_from("<I", self.reply(), 8)[0]

    def window(self, x=0, y=0, width=300, height=200):
        self.next_id += 1
        made = self.next_id
        self.send(1, 0, struct.pack("<IIhhHHHHII", made, self.root, x, y, width, height, 0, 1, 0, 0))
        return made

    def map(self, window):
        self.send(8, 0, struct.pack("<I", window))

    def destroy(self, window):
        self.send(4, 0, struct.pack("<I", window))

    def set(self, window, name, kind, values):
        self.send(18, 0, struct.pack("<IIIB3xI", window, self.atom(name), kind, 32, len(values))
                  + struct.pack(f"<{len(values)}I", *values))

    def get(self, window, name):
        self.send(20, 0, struct.pack("<IIIII", window, self.atom(name), 0, 0, 64))
        answer = self.reply()
        count = struct.unpack_from("<I", answer, 16)[0]
        return list(struct.unpack_from(f"<{count}I", answer, 32)) if answer[1] == 32 else []

    def place(self, window):
        """Where the window is on the screen, and how big."""
        self.send(40, 0, struct.pack("<IIhh", window, self.root, 0, 0))
        x, y = struct.unpack_from("<hh", self.reply(), 12)
        self.send(14, 0, struct.pack("<I", window))
        width, height = struct.unpack_from("<HH", self.reply(), 16)
        return x, y, width, height

    def ask_root(self, window, name, *data):
        event = struct.pack("<BBHII5I", 33, 32, 0, window, self.atom(name), *(list(data) + [0] * 5)[:5])
        self.send(25, 0, struct.pack("<II", self.root, 0x180000) + event)

    def keys(self, *keysyms):
        """Presses the keys in order and lets them go in reverse."""
        self.send(101, 0, struct.pack("<BBxx", self.first_key, self.last_key - self.first_key + 1))
        answer = self.reply()
        per = answer[1]
        table = struct.unpack_from(f"<{(len(answer) - 32) // 4}I", answer, 32)
        codes = [next(self.first_key + i // per for i in range(0, len(table), per) if table[i] == sym)
                 for sym in keysyms]
        self.send(98, 0, struct.pack("<Hxx", 5) + b"XTEST")
        xtest = self.reply()[9]
        for kind, order in ((2, codes), (3, codes[::-1])):
            for code in order:
                self.send(xtest, 2, struct.pack("<BBxxII8xhh7xB", kind, code, 0, 0, 0, 0, 0))


def until(what, condition):
    end = time.monotonic() + 5
    while not condition():
        require(time.monotonic() < end, what)
        time.sleep(0.05)


def asks_before_mapping(x):
    """R3-X11-005."""
    window = x.window()
    x.set(window, "_NET_WM_DESKTOP", 6, [2])  # CARDINAL
    x.set(window, "_NET_WM_STATE", 4, [x.atom("_NET_WM_STATE_BELOW")])  # ATOM
    x.map(window)
    until("the window was never managed", lambda: x.get(window, "WM_STATE"))
    time.sleep(0.2)
    require(x.get(window, "_NET_WM_DESKTOP") == [2], f"desktop: {x.get(window, '_NET_WM_DESKTOP')}")
    require(x.atom("_NET_WM_STATE_BELOW") in x.get(window, "_NET_WM_STATE"), "not kept below")
    x.destroy(window)
    sticky = x.window()
    x.set(sticky, "_NET_WM_STATE", 4, [x.atom("_NET_WM_STATE_STICKY")])
    x.map(sticky)
    until("the sticky window was never managed", lambda: x.get(sticky, "WM_STATE"))
    time.sleep(0.2)
    require(x.get(sticky, "_NET_WM_DESKTOP") == [0xffffffff], "not on every desktop")
    x.destroy(sticky)
    print("ok   wm: desktop, sticky and below asked for before mapping are kept")


def tabs(x):
    """R3-X11-002, 003 and 004."""
    active = lambda: x.get(x.root, "_NET_ACTIVE_WINDOW")[:1]
    under = x.window(100, 100, 300, 200)
    x.map(under)
    until("first window not focused", lambda: active() == [under])
    over = x.window(500, 300, 250, 150)
    x.map(over)
    until("second window not focused", lambda: active() == [over])
    time.sleep(0.2)
    x.keys(0xffeb, 0x67)  # Super+G
    time.sleep(0.4)
    require(active() == [over], "grouping moved the focus")
    x.ask_root(under, "_NET_ACTIVE_WINDOW", 2)
    until("a background tab could not be brought forward", lambda: active() == [under])
    print("ok   wm: a background tab comes forward when activated")

    x.ask_root(under, "_NET_WM_DESKTOP", 1, 2)
    until("the other tab was left behind", lambda: x.get(over, "_NET_WM_DESKTOP") == [1])
    x.ask_root(x.root, "_NET_CURRENT_DESKTOP", 1)
    x.ask_root(over, "_NET_ACTIVE_WINDOW", 2)
    until("the other tab is shown nowhere", lambda: active() == [over])
    print("ok   wm: the tabs of a group move between desktops together")

    x.send(12, 0, struct.pack("<IHxxiiII", over, 15, 320, 240, 400, 300))  # ConfigureWindow
    time.sleep(0.3)
    shown = x.place(over)
    x.destroy(over)
    until("the next tab did not take over", lambda: active() == [under])
    time.sleep(0.3)
    require(x.place(under) == shown, f"the next tab is at {x.place(under)}, not where the group was, {shown}")
    x.destroy(under)
    print("ok   wm: closing the shown tab leaves the next one in its place")


def tiling(x):
    """Tiling layouts and the keys that move windows between tiles."""
    active = lambda: x.get(x.root, "_NET_ACTIVE_WINDOW")[:1]
    wins = []
    for i in range(3):
        w = x.window(50 + 30 * i, 50 + 30 * i, 300, 200)
        x.map(w)
        until("a window was not focused", lambda w=w: active() == [w])
        wins.append(w)
    time.sleep(0.2)
    super_, shift, t, ret = 0xffeb, 0xffe1, 0x74, 0xff0d

    def spots():
        return [x.place(w) for w in wins]

    x.keys(super_, t)  # Super+T: tile
    time.sleep(0.5)
    a, b, c = spots()
    require(a[0] < b[0] and b[0] == c[0] and b[1] < c[1], f"master and stack not as expected: {a} {b} {c}")
    print("ok   wm: Super+T tiles as a master and a stack")

    x.keys(super_, shift, t)  # columns
    time.sleep(0.5)
    a, b, c = spots()
    require(a[0] < b[0] < c[0] and a[1] == b[1] == c[1], f"not three columns: {a} {b} {c}")
    x.keys(super_, shift, t)  # rows
    time.sleep(0.5)
    a, b, c = spots()
    require(a[1] < b[1] < c[1] and a[0] == b[0] == c[0], f"not three rows: {a} {b} {c}")
    print("ok   wm: Super+Shift+T cycles to columns and rows")

    x.keys(super_, shift, ret)  # the focused (last) window becomes the master
    time.sleep(0.5)
    a, b, c = spots()
    require(c[1] < b[1] < a[1] or c[1] < a[1], f"the focused window did not become the master: {a} {b} {c}")
    require(c[1] == min(a[1], b[1], c[1]), "the master is not on top")
    print("ok   wm: Super+Shift+Return makes the focused window the master")

    x.keys(super_, 0x6a)  # Super+J: focus down
    time.sleep(0.4)
    require(active() != [wins[2]], "Super+J did not move the focus")
    for w in wins:
        x.destroy(w)
    time.sleep(0.3)
    print("ok   wm: Super+J moves focus to the tile below")


def main(bindir):
    wm = bindir / "dkde-wm"
    if not os.access(wm, os.X_OK):
        print(f"FAIL wm: {wm} is not built")
        return 1
    if not shutil.which("Xvfb"):
        print("     wm: Xvfb is not installed, nothing checked, SKIPPED")
        return 77
    with tempfile.TemporaryDirectory(prefix="dkde-wm-") as work:
        work = Path(work)
        (work / "compositor.toml").write_text("[effects]\ngroups = true\n")
        read_end, write_end = os.pipe()
        server = subprocess.Popen(["Xvfb", "-displayfd", str(write_end), "-nolisten", "tcp",
                                   "-screen", "0", "1280x720x24"], pass_fds=[write_end],
                                  stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        os.close(write_end)
        manager = None
        try:
            number = os.read(read_end, 16).decode().strip()
            require(number, "Xvfb did not start")
            env = {"PATH": "/usr/bin:/bin", "HOME": str(work), "XDG_CONFIG_HOME": str(work),
                   "XDG_STATE_HOME": str(work), "XDG_RUNTIME_DIR": str(work), "DISPLAY": f":{number}",
                   "DKDE_COMPOSITOR_CONFIG": str(work / "compositor.toml"), "DKDE_NO_AUTOSTART": "1"}
            with open(work / "wm.log", "w") as log:
                manager = subprocess.Popen([str(wm)], env=env, stdout=log, stderr=log)
            x = X(f"/tmp/.X11-unix/X{number}")
            until("dkde-wm did not start:\n" + (work / "wm.log").read_text(),
                  lambda: x.get(x.root, "_NET_SUPPORTING_WM_CHECK"))
            asks_before_mapping(x)
            tabs(x)
            tiling(x)
            require(manager.poll() is None, "dkde-wm ended")
            return 0
        except (Failed, OSError, StopIteration) as why:
            print(f"FAIL wm: {why!r}")
            print((work / "wm.log").read_text()[-1500:])
            return 1
        finally:
            for process in (manager, server):
                if process:
                    process.terminate()
                    try:
                        process.wait(10)
                    except subprocess.TimeoutExpired:
                        process.kill()


if __name__ == "__main__":
    sys.exit(main(Path(sys.argv[1] if len(sys.argv) > 1 else ROOT / "zig-out/bin").resolve()))
