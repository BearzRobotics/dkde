#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""Every protocol the compositor offers has a decision about sandboxed programs.

Starts dkde-compositor headless and asks it what it offers: wlroots adds
protocols that no line of dkde names, so searching the source would miss them.
Each must be in one of the two lists in src/compositor/src/protect.zig. Then a
sandboxed connection is made (wp-security-context, as Flatpak does) and must be
offered the ordinary ones only, and be refused a blocked one it asks for anyway.

    tests/protocols.py [BINDIR]     (default zig-out/bin)

It speaks the Wayland wire protocol itself, so it needs nothing but Python.
Exit status: 0 passed, 1 failed.
"""
import glob
import os
import re
import socket
import struct
import subprocess
import sys
import tempfile
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
LISTS = ROOT / "src/compositor/src/protect.zig"
MANAGER = "wp_security_context_manager_v1"


class Failed(Exception):
    pass


def decisions():
    text = LISTS.read_text()
    found = {}
    for name in ("privileged", "ordinary"):
        body = re.search(rf"\bconst {name} = \[_\]\[\]const u8\{{(.*?)\n\}};", text, re.S)
        if not body:
            raise Failed(f"no list called {name} in {LISTS}")
        found[name] = set(re.findall(r'^\s*"([A-Za-z0-9_]+)",', body.group(1), re.M))
        if not found[name]:
            raise Failed(f"the list {name} was read as empty")
    return found["privileged"], found["ordinary"]


def string(text):
    data = text.encode() + b"\0"
    return struct.pack("=I", len(data)) + data + b"\0" * (-len(data) % 4)


class Client:
    """Just enough of a Wayland client: the registry, binding and round trips."""

    def __init__(self, path):
        self.socket = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.socket.connect(path)
        self.socket.settimeout(10)
        self.pending = b""
        self.last_id = 1
        self.globals = {}
        self.error = None
        self.registry = self.new_id()
        self.request(1, 1, struct.pack("=I", self.registry))  # wl_display.get_registry
        self.roundtrip()

    def new_id(self):
        self.last_id += 1
        return self.last_id

    batch = None

    def begin_batch(self):
        """Holds back requests until the next `roundtrip`, which sends them in one write. The compositor then
        reads them in one go, so nothing it does on a timer (a frame) can come between them: a test of "not yet,
        before the next frame" does not depend on how fast this process runs."""
        self.batch = bytearray()

    def send_batch(self):
        if self.batch is not None:
            held, self.batch = bytes(self.batch), None
            self.socket.sendall(held)

    def request(self, target, opcode, arguments=b"", fds=()):
        message = struct.pack("=II", target, (8 + len(arguments)) << 16 | opcode) + arguments
        if self.batch is not None and not fds:
            self.batch += message
            return
        if fds:
            socket.send_fds(self.socket, [message], list(fds))
        else:
            self.socket.sendall(message)

    def roundtrip(self):
        """Reads events until the compositor has answered everything sent so far."""
        done = self.new_id()
        try:
            self.request(1, 0, struct.pack("=I", done))  # wl_display.sync
            self.send_batch()
        except (BrokenPipeError, ConnectionResetError):
            pass  # an earlier request already got us put out; the error saying why is still to be read
        while True:
            while len(self.pending) >= 8:
                target, word = struct.unpack_from("=II", self.pending)
                size, opcode = word >> 16, word & 0xffff
                if len(self.pending) < size:
                    break
                body, self.pending = self.pending[8:size], self.pending[size:]
                if target == self.registry and opcode == 0:
                    name, length = struct.unpack_from("=II", body)
                    interface = body[8:8 + length - 1].decode()
                    self.globals[interface] = (name, struct.unpack("=I", body[-4:])[0])
                elif target == 1 and opcode == 0:  # wl_display.error
                    length = struct.unpack_from("=I", body, 8)[0]
                    self.error = body[12:12 + length - 1].decode(errors="replace")
                    return
                elif target == done:
                    return
            data = self.socket.recv(4096)
            if not data:
                raise Failed("the compositor closed the connection without saying why")
            self.pending += data

    def bind(self, name, interface, version):
        bound = self.new_id()
        self.request(self.registry, 0, struct.pack("=I", name) + string(interface) + struct.pack("=II", version, bound))
        return bound


def sandboxed_socket(client, folder):
    """Asks for a socket whose connections the compositor treats as a sandbox's."""
    path = str(folder / "sandbox.sock")
    listener = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    listener.bind(path)
    listener.listen(4)
    read_end, write_end = os.pipe()  # the sandbox lasts while the write end is open
    manager = client.bind(client.globals[MANAGER][0], MANAGER, 1)
    context = client.new_id()
    client.request(manager, 1, struct.pack("=I", context), fds=(listener.fileno(), read_end))
    client.request(context, 1, string("dkde.test"))  # set_sandbox_engine
    client.request(context, 4)  # commit
    client.roundtrip()
    if client.error:
        raise Failed(f"no sandboxed socket: {client.error}")
    return path, (listener, read_end, write_end)


def check(compositor_socket, folder):
    privileged, ordinary = decisions()
    both = privileged & ordinary
    if both:
        raise Failed(f"in both lists: {', '.join(sorted(both))}")
    client = Client(compositor_socket)
    offered = set(client.globals)
    undecided = offered - privileged - ordinary
    if undecided:
        raise Failed("no decision yet whether a sandboxed program may use: " + ", ".join(sorted(undecided)) +
                     f"\n     Add each to privileged or ordinary in {LISTS.relative_to(ROOT)} (docs/rules.md says how to choose).")
    print(f"ok   protocols: all {len(offered)} offered have a decision")

    path, keep = sandboxed_socket(client, folder)
    sandbox = Client(path)
    seen = set(sandbox.globals)
    if seen & privileged:
        raise Failed("a sandboxed program is offered: " + ", ".join(sorted(seen & privileged)))
    if seen != offered & ordinary:
        raise Failed("a sandboxed program is not offered: " + ", ".join(sorted((offered & ordinary) - seen)))
    print(f"ok   protocols: a sandboxed program is offered the {len(seen)} ordinary ones only")

    # Guessing the number of a hidden one must not get it either.
    blocked = "zwlr_screencopy_manager_v1"
    sandbox.bind(client.globals[blocked][0], blocked, 1)
    sandbox.roundtrip()
    if not sandbox.error:
        raise Failed(f"a sandboxed program bound {blocked} by its number")
    print("ok   protocols: a sandboxed program cannot bind a hidden one by its number")

    # Listed as ordinary because wlroots itself keeps all but Xwayland out.
    if "xwayland_shell_v1" in offered:
        other = Client(compositor_socket)
        other.bind(other.globals["xwayland_shell_v1"][0], "xwayland_shell_v1", 1)
        other.roundtrip()
        if not other.error:
            raise Failed("a program that is not Xwayland bound xwayland_shell_v1: it must be privileged")
        print("ok   protocols: only Xwayland may bind xwayland_shell_v1")
    return list(keep)


def main(bindir):
    compositor = bindir / "dkde-compositor"
    if not os.access(compositor, os.X_OK):
        print(f"FAIL protocols: {compositor} is not built")
        return 1
    with tempfile.TemporaryDirectory(prefix="dkde-protocols-") as work:
        work = Path(work)
        (work / "run").mkdir(mode=0o700)
        env = {"PATH": "/usr/bin:/bin", "HOME": str(work), "XDG_CONFIG_HOME": str(work),
               "XDG_RUNTIME_DIR": str(work / "run"), "WLR_BACKENDS": "headless", "WLR_LIBINPUT_NO_DEVICES": "1",
               "WLR_RENDERER": "pixman", "LIBSEAT_BACKEND": "noop", "DKDE_NO_AUTOSTART": "1"}
        with open(work / "compositor.log", "w") as log:
            process = subprocess.Popen([str(compositor)], env=env, stdout=log, stderr=log)
        try:
            deadline = time.monotonic() + 20
            while True:
                sockets = [p for p in glob.glob(f"{work}/run/wayland-*") if not p.endswith(".lock")]
                if sockets:
                    try:
                        Client(sockets[0]).socket.close()
                        break
                    except OSError:
                        pass
                if process.poll() is not None or time.monotonic() > deadline:
                    raise Failed("the compositor did not start:\n" + (work / "compositor.log").read_text()[-2000:])
                time.sleep(0.1)
            check(sockets[0], work)
            return 0
        except (Failed, OSError) as why:
            print(f"FAIL protocols: {why}")
            return 1
        finally:
            process.terminate()
            try:
                process.wait(10)
            except subprocess.TimeoutExpired:
                process.kill()


if __name__ == "__main__":
    sys.exit(main(Path(sys.argv[1] if len(sys.argv) > 1 else ROOT / "zig-out/bin").resolve()))
