#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""The compositor looked at through its test socket (src/compositor/src/testipc.zig).

A real program is started in a headless compositor, and the test waits for
what happens instead of sleeping. Then the screen is locked, and the socket
must tell nothing. A release build is checked to have no socket at all.

    tests/compositor-ipc.py TEST_BINDIR [BINDIR]

TEST_BINDIR holds a compositor built with -Dtest-ipc; BINDIR (default
zig-out/bin) the release-like one and the programs. Exit status: 0 or 1.
"""
import glob
import json
import os
import socket
import subprocess
import sys
import tempfile
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from protocols import Client as Wayland, Failed, string  # noqa: E402

ROOT = Path(__file__).resolve().parent.parent
APP = "dkde-calc"


def require(condition, what):
    if not condition:
        raise Failed(what)


class Socket:
    def __init__(self, path):
        self.socket = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.socket.connect(path)
        self.socket.settimeout(60)
        self.reader = self.socket.makefile("rb")
        self.number = 0

    def ask(self, **request):
        self.number += 1
        self.socket.sendall((json.dumps(dict(id=self.number, **request)) + "\n").encode())
        line = self.reader.readline()
        require(line, f"the socket closed without answering {request}")
        reply = json.loads(line)
        require(reply.get("id") == self.number, f"an answer to something else: {reply}")
        return reply

    def get(self, what):
        reply = self.ask(get=what)
        require("ok" in reply, f"get {what}: {reply}")
        return reply["ok"]


class Compositor:
    def __init__(self, program, work):
        (work / "run").mkdir(parents=True, mode=0o700)
        self.run = work / "run"
        self.env = {"PATH": "/usr/bin:/bin", "HOME": str(work), "XDG_CONFIG_HOME": str(work / "config"),
                    "XDG_STATE_HOME": str(work / "state"), "XDG_CACHE_HOME": str(work / "cache"),
                    "XDG_DATA_HOME": str(work / "data"), "XDG_RUNTIME_DIR": str(self.run),
                    "WLR_BACKENDS": "headless", "WLR_LIBINPUT_NO_DEVICES": "1", "WLR_RENDERER": "pixman",
                    "LIBSEAT_BACKEND": "noop", "DKDE_NO_AUTOSTART": "1", "DKDE_NO_XWAYLAND": "1",
                    "GSK_RENDERER": "cairo", "GDK_DEBUG": "no-portals", "DKDE_DATA_DIR": str(ROOT / "data"),
                    "LANG": "C.UTF-8"}
        self.log = work / "compositor.log"
        with open(self.log, "w") as out:
            self.process = subprocess.Popen([str(program)], env=self.env, stdout=out, stderr=out)
        self.children = []
        deadline = time.monotonic() + 20
        while True:
            displays = [p for p in glob.glob(f"{self.run}/wayland-*") if not p.endswith(".lock")]
            if displays:
                try:
                    Wayland(displays[0]).socket.close()
                    break
                except OSError:
                    pass
            if self.process.poll() is not None or time.monotonic() >= deadline:
                # The caller never gets this object to stop: a compositor that is still starting must not stay behind.
                self.stop()
                raise Failed("the compositor did not start:\n" + self.log.read_text()[-2000:])
            time.sleep(0.05)
        self.display = displays[0]

    def start(self, program):
        env = dict(self.env, WAYLAND_DISPLAY=os.path.basename(self.display), GDK_BACKEND="wayland")
        child = subprocess.Popen([str(program)], env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        self.children.append(child)
        return child

    def test_socket(self):
        found = glob.glob(f"{self.run}/dkde-compositor-test.*.sock")
        return found[0] if found else None

    def stop(self):
        for child in self.children + [self.process]:
            child.terminate()
            try:
                child.wait(10)
            except subprocess.TimeoutExpired:
                child.kill()


def looking(compositor, programs):
    path = compositor.test_socket()
    require(path, "no test socket: is this compositor built with -Dtest-ipc?")
    require(os.stat(path).st_mode & 0o777 == 0o600, "the socket is open to others")
    s = Socket(path)
    outputs = s.get("outputs")
    require(len(outputs) == 1 and outputs[0]["width"] > 0, f"outputs: {outputs}")
    require(s.get("windows") == [], "a window before anything started")
    require(s.get("state")["locked"] is False, "locked at the start")

    before = time.monotonic()
    reply = s.ask(wait="window", app_id="no.such.program", timeout_ms=300)
    require(reply.get("error") == "timed out" and time.monotonic() - before >= 0.29, f"a wait for nothing: {reply}")
    print("ok   test socket: screens, state, and a wait that times out")

    compositor.start(programs / "dkde-calc")
    reply = s.ask(wait="window", app_id=APP, timeout_ms=40000)
    require(reply.get("ok") is True, f"the calculator's window never came: {reply}")
    require(s.ask(wait="settled", timeout_ms=10000).get("ok") is True, "never settled")
    windows = s.get("windows")
    require(len(windows) == 1, f"windows: {windows}")
    window = windows[0]
    require(window["app_id"] == APP and window["focused"] and window["width"] > 0 and window["height"] > 0,
            f"the new window: {window}")
    screen = outputs[0]
    require(window["x"] >= screen["x"] and window["x"] + window["width"] <= screen["x"] + screen["width"],
            f"the window is off the screen: {window}")
    print("ok   test socket: waited for a real window, which is focused and on the screen")

    for bad in ('nonsense', '{"id":9,"get":"passwords"}', '{"id":9}', '{"id":9,"wait":"window"}'):
        s.socket.sendall((bad + "\n").encode())
        require("error" in json.loads(s.reader.readline()), f"{bad} was not refused")
    other = Socket(path)
    try:
        other.socket.sendall(b"x" * 9000)
        cut = other.reader.readline() == b""
    except (BrokenPipeError, ConnectionResetError):
        cut = True  # closed with some of it unread
    require(cut, "an endless line was not cut off")
    require(s.get("state")["locked"] is False, "the socket stopped answering")
    print("ok   test socket: nonsense is refused, and an endless line dropped")

    # Lock the screen as a lock program does, and leave it locked.
    locker = Wayland(compositor.display)
    name, _ = locker.globals["ext_session_lock_manager_v1"]
    manager = locker.bind(name, "ext_session_lock_manager_v1", 1)
    locker.request(manager, 1, locker.new_id().to_bytes(4, sys.byteorder))
    locker.roundtrip()
    require(not locker.error, f"could not lock: {locker.error}")
    for request in ({"get": "windows"}, {"get": "outputs"}, {"wait": "window", "app_id": APP}, {"wait": "settled"}):
        reply = s.ask(**request)
        require(reply.get("error") == "the screen is locked", f"{request} while locked answered {reply}")
    require(s.get("state") == {"locked": True}, "state says more than that it is locked")
    print("ok   test socket: tells nothing while the screen is locked")


def main(test_bin, programs):
    for program in (test_bin / "dkde-compositor", programs / "dkde-compositor", programs / "dkde-calc"):
        if not os.access(program, os.X_OK):
            print(f"FAIL test socket: {program} is not built")
            return 1
    with tempfile.TemporaryDirectory(prefix="dkde-ipc-") as work:
        running = None
        try:
            running = Compositor(test_bin / "dkde-compositor", Path(work, "test"))
            looking(running, programs)
            running.stop()
            require(running.test_socket() is None, "the socket was left behind")
            running = Compositor(programs / "dkde-compositor", Path(work, "release"))
            time.sleep(0.3)
            require(running.test_socket() is None and "test socket" not in running.log.read_text(),
                    "a compositor built without -Dtest-ipc has the test socket")
            print("ok   test socket: an ordinary build has none")
            return 0
        except (Failed, OSError, ValueError) as why:
            print(f"FAIL test socket: {why}")
            return 1
        finally:
            if running:
                running.stop()


if __name__ == "__main__":
    if len(sys.argv) < 2:
        sys.exit(__doc__)
    sys.exit(main(Path(sys.argv[1]).resolve(), Path(sys.argv[2] if len(sys.argv) > 2 else ROOT / "zig-out/bin").resolve()))
