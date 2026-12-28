#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""Things a program or an unplugged device can do to dkde-compositor.

Each case starts its own headless compositor, plays a client that speaks the
Wayland wire protocol itself (no toolkit), and looks at the result through the
test socket.

    tests/compositor-robust.py TEST_BINDIR [CASE...]

TEST_BINDIR holds a compositor built with -Dtest-ipc. Exit status: 0 or 1.
"""
import array
import glob
import json
import os
import shutil
import socket
import struct
import subprocess
import sys
import tempfile
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from protocols import Client, Failed, string  # noqa: E402

ROOT = Path(__file__).resolve().parent.parent


def require(condition, what):
    if not condition:
        raise Failed(what)


def u32(*values):
    return b"".join(struct.pack("=I", v & 0xffffffff) for v in values)


def fixed(value):
    return struct.pack("=i", int(value * 256))


class Wayland(Client):
    """A client that keeps the events it is sent, and can show windows."""

    def __init__(self, path):
        self.events = []
        self.kinds = {}
        super().__init__(path)
        self.compositor = self.global_("wl_compositor", 4)
        self.shm = self.global_("wl_shm", 1)

    def global_(self, interface, version):
        require(interface in self.globals, f"{interface} is not offered")
        name, offered = self.globals[interface]
        return self.bind(name, interface, min(version, offered))

    def roundtrip(self):
        done = self.new_id()
        self.request(1, 0, u32(done))
        self.send_batch()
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
                elif target == 1 and opcode == 0:
                    length = struct.unpack_from("=I", body, 8)[0]
                    self.error = body[12:12 + length - 1].decode(errors="replace")
                    return
                elif target == done:
                    return
                elif target != 1:
                    self.events.append((target, opcode, body))
            # Keymaps come with a descriptor: taken and closed.
            data, fds, _, _ = socket.recv_fds(self.socket, 4096, 16)
            for fd in fds:
                os.close(fd)
            if not data:
                raise Failed("the compositor closed the connection")
            self.pending += data

    def sync(self, pause=0.05):
        time.sleep(pause)
        self.roundtrip()
        require(not self.error, f"protocol error: {self.error}")

    def seen(self, target, opcode):
        return [body for t, o, body in self.events if t == target and o == opcode]

    def make(self, factory, opcode, arguments=b""):
        """A request whose first argument is the new object."""
        made = self.new_id()
        self.request(factory, opcode, u32(made) + arguments)
        return made

    def buffer(self, width, height, pixels=None):
        stride = width * 4
        data = pixels if pixels is not None else b"\x80" * (stride * height)
        fd = os.memfd_create("test")
        os.write(fd, data)
        pool = self.new_id()
        self.request(self.shm, 0, u32(pool, len(data)), fds=(fd,))
        os.close(fd)
        buffer = self.make(pool, 0, u32(0, width, height, stride, 1))  # xrgb8888
        self.request(pool, 1)
        return buffer

    def attach(self, surface, buffer):
        self.request(surface, 1, u32(buffer, 0, 0))
        self.request(surface, 2, u32(0, 0, 100000, 100000))
        self.request(surface, 6)

    def window(self, app_id, width=300, height=200, pixels=None, parent=None):
        if not hasattr(self, "wm_base"):
            self.wm_base = self.global_("xdg_wm_base", 2)
        surface = self.make(self.compositor, 0)
        xdg = self.make(self.wm_base, 2, u32(surface))
        top = self.make(xdg, 1)
        self.request(top, 3, string(app_id))
        if parent:
            self.request(top, 1, u32(parent["top"]))
        self.request(surface, 6)
        self.sync()
        serial = self.seen(xdg, 0)[-1]
        self.request(xdg, 4, serial)
        self.attach(surface, self.buffer(width, height, pixels))
        self.sync()
        return {"surface": surface, "xdg": xdg, "top": top}


class Desktop:
    def __init__(self, program, work, config="", env=None):
        run = work / "run"
        run.mkdir(parents=True, mode=0o700)
        (work / "config/dkde").mkdir(parents=True)
        (work / "config/dkde/compositor.toml").write_text(config)
        self.env = {"PATH": "/usr/bin:/bin", "HOME": str(work), "XDG_CONFIG_HOME": str(work / "config"),
                    "XDG_STATE_HOME": str(work / "state"), "XDG_CACHE_HOME": str(work / "cache"),
                    "XDG_DATA_HOME": str(work / "data"), "XDG_RUNTIME_DIR": str(run),
                    "WLR_BACKENDS": "headless", "WLR_LIBINPUT_NO_DEVICES": "1", "WLR_RENDERER": "pixman",
                    "LIBSEAT_BACKEND": "noop", "DKDE_NO_AUTOSTART": "1", "DKDE_NO_XWAYLAND": "1",
                    "DKDE_DATA_DIR": str(ROOT / "data"), "LANG": "C.UTF-8", **(env or {})}
        self.log = work / "compositor.log"
        with open(self.log, "w") as out:
            self.process = subprocess.Popen([str(program)], env=self.env, stdout=out, stderr=out)
        try:
            self._wait_ready(run)
        except BaseException:
            # A compositor that never became ready must not outlive the case.
            self.process.kill()
            self.process.wait()
            raise

    def _wait_ready(self, run):
        deadline = time.monotonic() + 20
        while True:
            displays = [p for p in glob.glob(f"{run}/wayland-*") if not p.endswith(".lock")]
            tests = glob.glob(f"{run}/dkde-compositor-test.*.sock")
            if displays and tests:
                try:
                    Client(displays[0]).socket.close()
                    break
                except (OSError, Failed):
                    pass
            require(self.process.poll() is None and time.monotonic() < deadline,
                    "the compositor did not start:\n" + self.log.read_text()[-2000:])
            time.sleep(0.05)
        self.display = displays[0]
        self.socket = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.socket.connect(tests[0])
        self.socket.settimeout(20)
        self.reader = self.socket.makefile("rb")

    def client(self):
        return Wayland(self.display)

    def get(self, what):
        self.socket.sendall((json.dumps({"id": 1, "get": what}) + "\n").encode())
        line = self.reader.readline()
        require(line, "the compositor is gone:\n" + self.log.read_text()[-2000:])
        return json.loads(line)["ok"]

    def wait_settled(self):
        self.socket.sendall((json.dumps({"id": 2, "wait": "settled", "timeout_ms": 3000}) + "\n").encode())
        return json.loads(self.reader.readline()).get("ok") is True

    def windows(self):
        return {w["app_id"]: w for w in self.get("windows")}

    def alive(self):
        time.sleep(0.2)
        require(self.process.poll() is None,
                f"the compositor ended ({self.process.returncode}):\n" + self.log.read_text()[-2000:])

    def stop(self):
        self.process.terminate()
        try:
            self.process.wait(10)
        except subprocess.TimeoutExpired:
            self.process.kill()
            self.process.wait()
        require(self.process.returncode == 0,
                f"the compositor did not end cleanly ({self.process.returncode}):\n" + self.log.read_text()[-3000:])


CASES = []


class Skipped(Exception):
    """A case that cannot be run here (a tool is missing): reported as SKIP, never as passed."""


def case(name, config="", env=None):
    def add(function):
        CASES.append((name, config, env, function))
        return function
    return add


@case("oneshot-lock")
def oneshot_lock(desktop):
    """R3-CMP-001: a oneshot pointer lock is freed while it is being deactivated."""
    client = desktop.client()
    seat = client.global_("wl_seat", 5)
    pointers = client.global_("zwp_pointer_constraints_v1", 1)
    virtual = client.global_("zwlr_virtual_pointer_manager_v1", 1)
    hand = client.new_id()
    client.request(virtual, 0, u32(0, hand))
    client.sync()
    pointer = client.make(seat, 0)
    window = client.window("lock", 1280, 700)
    client.request(hand, 1, u32(1, 100, 100, 1280, 720))  # motion_absolute
    client.request(hand, 4)
    client.sync()
    lock = client.new_id()
    client.request(pointers, 1, u32(lock, window["surface"], pointer, 0, 1))  # lock_pointer, oneshot
    client.request(lock, 1, fixed(50) + fixed(50))  # set_cursor_position_hint
    client.request(window["surface"], 6)
    client.sync()
    require(client.seen(lock, 0), "the pointer was never locked")
    # Another window takes the keyboard: the lock is deactivated, and with it freed.
    client.window("other")
    client.request(hand, 1, u32(2, 200, 200, 1280, 720))
    client.request(hand, 4)
    client.sync()
    require(client.seen(lock, 1), "the lock was not ended")
    desktop.alive()


def lock(client, outputs):
    """Locks the screen and puts a lock surface on each of the named outputs."""
    manager = client.global_("ext_session_lock_manager_v1", 1)
    held = client.make(manager, 1)
    surfaces = []
    for output in outputs:
        surface = client.make(client.compositor, 0)
        role = client.new_id()
        client.request(held, 1, u32(role, surface, output))
        client.sync()
        configure = client.seen(role, 0)[-1]
        serial, width, height = struct.unpack("=III", configure)
        client.request(role, 1, u32(serial))
        client.attach(surface, client.buffer(width, height))
        client.sync()
        surfaces.append((role, surface))
    return held, surfaces


def bind_all(client, interface, version):
    """Every global of an interface that is offered more than once (the outputs)."""
    registry = client.new_id()
    client.request(1, 1, u32(registry))
    before = client.registry
    found = []
    client.registry = 0
    client.sync()
    client.registry = before
    for target, opcode, body in client.events:
        if target == registry and opcode == 0:
            name, length = struct.unpack_from("=II", body)
            if body[8:8 + length - 1].decode() == interface:
                found.append(client.bind(name, interface, version))
    return found


def keyboard_on(client, keyboard):
    """The surface the keyboard was last given to (None: taken away)."""
    on = None
    for target, opcode, body in client.events:
        if target == keyboard and opcode == 1:
            on = struct.unpack_from("=II", body)[1]
        elif target == keyboard and opcode == 2:
            on = None
    return on


def with_keyboard(client):
    """A virtual keyboard, so that the seat has one, and the client's view of it."""
    seat = client.global_("wl_seat", 5)
    manager = client.global_("zwp_virtual_keyboard_manager_v1", 1)
    virtual = client.new_id()
    client.request(manager, 0, u32(seat, virtual))
    client.sync()
    return seat, client.make(seat, 1)


@case("lock-surface-gone", env={"WLR_HEADLESS_OUTPUTS": "2"})
def lock_surface_gone(desktop):
    """R3-CMP-003: the lock surface with the keyboard goes away, as when its monitor is unplugged."""
    client = desktop.client()
    _, keyboard = with_keyboard(client)
    outputs = bind_all(client, "wl_output", 2)
    require(len(outputs) == 2, f"two outputs wanted: {outputs}")
    _, surfaces = lock(client, outputs)
    require(keyboard_on(client, keyboard) == surfaces[1][1], "the newest lock surface has no keyboard")
    client.request(surfaces[1][0], 0)  # destroy the role
    client.request(surfaces[1][1], 0)  # and the surface
    client.sync()
    require(keyboard_on(client, keyboard) == surfaces[0][1], "nothing gave the keyboard to the other lock surface")
    desktop.alive()


@case("huge-window", config='[windows]\nplacement = "smart"\n')
def huge_window(desktop):
    """R3-CMP-004: a window 2147483647 wide (wp_viewport) must not overflow the arithmetic on windows."""
    client = desktop.client()
    viewporter = client.global_("wp_viewporter", 1)
    huge = client.window("huge")
    viewport = client.new_id()
    client.request(viewporter, 1, u32(viewport, huge["surface"]))
    client.request(viewport, 2, u32(2147483647, 100))
    client.request(huge["surface"], 6)
    client.sync()
    client.window("next")
    desktop.alive()
    require(0 < desktop.windows()["huge"]["width"] <= 32767, f"not clamped: {desktop.windows()['huge']}")


@case("fullscreen-focus")
def fullscreen_focus(desktop):
    """R3-CMP-005: a fullscreen window must not stay on top of the window that has the keyboard."""
    client = desktop.client()
    first = client.window("video")
    client.request(first["top"], 11, u32(0))  # set_fullscreen
    client.sync()
    require(desktop.windows()["video"]["raised"], "a focused fullscreen window is not above the panels")
    client.window("ask", 200, 100, parent=first)
    windows = desktop.windows()
    require(windows["video"]["raised"] and windows["ask"]["raised"], f"its dialog is hidden: {windows}")
    other = client.window("editor")
    windows = desktop.windows()
    require(windows["editor"]["focused"] and not windows["video"]["raised"] and not windows["ask"]["raised"],
            f"the fullscreen window stayed over the focused one: {windows}")
    client.request(other["top"], 0)
    client.sync()
    require(desktop.windows()["video"]["raised"], "not raised again when it got the keyboard back")
    desktop.alive()


@case("locked-after-black", env={"WLR_HEADLESS_OUTPUTS": "2"})
def locked_after_black(desktop):
    """R3-CMP-006: `locked` is sent only once every screen has presented a locked frame."""
    client = desktop.client()
    manager = client.global_("ext_session_lock_manager_v1", 1)
    client.sync()
    # The lock request and the round trip go out in one write (see Client.begin_batch): the compositor answers
    # the round trip in the same pass that takes the lock, before any frame, however slow this process is.
    client.begin_batch()
    held = client.make(manager, 1)
    client.roundtrip()
    require(not client.seen(held, 0), "`locked` was sent before any frame was drawn")
    began = time.monotonic()
    while not client.seen(held, 0):
        require(time.monotonic() - began < 3, "`locked` never came")
        client.sync(0.02)
    require(time.monotonic() - began < 0.8, "`locked` waited for the time limit, not for the frames")
    desktop.alive()


def turn_screens(client):
    """Rotates every screen by 90 degrees, as Settings > Display does (wlr-output-management)."""
    manager = client.global_("zwlr_output_manager_v1", 1)
    client.sync()
    heads = [struct.unpack("=I", body)[0] for body in client.seen(manager, 0)]
    serial = client.seen(manager, 1)[-1]
    config = client.new_id()
    client.request(manager, 0, u32(config) + serial)
    for head in heads:
        setting = client.new_id()
        client.request(config, 0, u32(setting, head))
        client.request(setting, 3, u32(1))
    client.request(config, 2)
    client.sync(0.2)
    require(client.seen(config, 0), "the screens could not be rotated")


@case("rotated-minimize", config="[effects]\nanimations = true\n")
def rotated_minimize(desktop):
    """R3-CMP-010: on a rotated screen a minimize animation must not stay unfinished."""
    client = desktop.client()
    turn_screens(client)
    window = client.window("app")
    client.request(window["top"], 13)  # set_minimized
    client.sync()
    require(desktop.wait_settled(), "the animation never finished")
    desktop.alive()


@case("lock-inhibitor")
def lock_inhibitor(desktop):
    """R4-CMP-008: a video behind the lock must not keep the screen lit."""
    client = desktop.client()
    seat = client.global_("wl_seat", 5)
    notifier = client.global_("ext_idle_notifier_v1", 1)
    inhibit = client.global_("zwp_idle_inhibit_manager_v1", 1)
    locker = client.global_("ext_session_lock_manager_v1", 1)
    window = client.window("video")
    client.make(inhibit, 1, u32(window["surface"]))
    idle = client.make(notifier, 1, u32(200, seat))
    client.sync(0.6)
    require(not client.seen(idle, 0), "the shown window's inhibitor does not count")
    client.make(locker, 1)
    client.sync(0.6)
    require(client.seen(idle, 0), "the window behind the lock still keeps the screen from going idle")
    desktop.alive()


@case("maximized-screen-gone", env={"WLR_HEADLESS_OUTPUTS": "2"})
def maximized_screen_gone(desktop):
    """R4-CMP-003: a maximized window on a screen that goes away is brought to one that is left."""
    client = desktop.client()
    window = client.window("app")
    client.request(window["top"], 9)  # set_maximized
    client.sync()
    manager = client.global_("zwlr_output_manager_v1", 1)
    client.sync()
    heads = [struct.unpack("=I", body)[0] for body in client.seen(manager, 0)]
    serial = client.seen(manager, 1)[-1]
    at = desktop.windows()["app"]
    screens = desktop.get("outputs")
    holding = [o for o in screens if o["x"] <= at["x"] < o["x"] + o["width"]]
    require(len(screens) == 2 and holding, f"not on a screen: {at} {screens}")
    config = client.new_id()
    client.request(manager, 0, u32(config) + serial)
    names = []
    for head in heads:
        names.append(client.seen(head, 0)[-1][4:].split(b"\0")[0].decode())
    for head, name in zip(heads, names):
        if name == holding[0]["name"]:
            client.request(config, 1, u32(head))  # disable_head
        else:
            client.request(config, 0, u32(client.new_id(), head))
    client.request(config, 2)
    client.sync(0.4)
    require(client.seen(config, 0), "the screen could not be switched off")
    left = [o for o in screens if o["name"] != holding[0]["name"]][0]
    moved = desktop.windows()["app"]
    now = [o for o in desktop.get("outputs") if o["name"] == left["name"]][0]
    require(moved["maximized"] and now["x"] <= moved["x"] < now["x"] + now["width"],
            f"left off the screen: {moved} {now}")
    desktop.alive()


@case("dialog-stays-in-front")
def dialog_stays_in_front(desktop):
    """Clicking a window must not put it over its own dialog ("save before closing?") (needs grim)."""
    if not shutil.which("grim"):
        raise Skipped("grim is not installed")
    client = desktop.client()
    client.global_("wl_seat", 5)
    hand = Hand(client)
    parent = client.window("editor", 600, 400)
    # The dialog is solid red, so that what is on top can be seen.
    client.window("ask", 200, 100, b"\0\0\xff\0" * (200 * 100), parent=parent)
    ask = desktop.windows()["ask"]
    at = desktop.windows()["editor"]
    overlap = (ask["x"] < at["x"] + at["width"] and at["x"] < ask["x"] + ask["width"]
               and ask["y"] < at["y"] + at["height"] and at["y"] < ask["y"] + ask["height"])
    require(overlap, f"the dialog does not overlap its window, the test would prove nothing: {ask} {at}")
    hand.move(at["x"] + 5, at["y"] + 5)
    hand.button(True)
    hand.button(False)
    windows = desktop.windows()
    require(windows["editor"]["focused"], f"the click did not reach the window: {windows}")
    ask = windows["ask"]
    pixel = shot(desktop, (ask["x"] + ask["width"] // 2, ask["y"] + ask["height"] // 2, 1, 1))[-3:]
    require(pixel == b"\xff\0\0", f"the dialog went behind its window: {pixel}")
    desktop.alive()


class Hand:
    """A virtual pointer on a 1280 by 720 screen."""

    def __init__(self, client):
        self.client = client
        manager = client.global_("zwlr_virtual_pointer_manager_v1", 1)
        self.pointer = client.new_id()
        client.request(manager, 0, u32(0, self.pointer))
        client.sync()
        self.time = 0

    def move(self, x, y):
        self.time += 10
        self.client.request(self.pointer, 1, u32(self.time, x, y, 1280, 720))
        self.client.request(self.pointer, 4)
        self.client.sync()

    def button(self, pressed):
        self.time += 10
        self.client.request(self.pointer, 2, u32(self.time, 0x110, int(pressed)))
        self.client.request(self.pointer, 4)
        self.client.sync()


@case("drag-maximized")
def drag_maximized(desktop):
    """R3-CMP-011: a maximized window dragged by its own title bar is let out first."""
    client = desktop.client()
    seat = client.global_("wl_seat", 5)
    hand = Hand(client)
    window = client.window("app")
    client.request(window["top"], 9)  # set_maximized
    client.sync()
    require(desktop.windows()["app"]["maximized"], "not maximized")
    hand.move(100, 100)
    hand.button(True)
    client.request(window["top"], 5, u32(seat, 1))  # move
    client.sync()
    hand.move(400, 300)
    hand.button(False)
    moved = desktop.windows()["app"]
    require(not moved["maximized"], f"dragged away and still maximized: {moved}")
    desktop.alive()


def layer(client, exclusive=False, width=400, height=100, output=0):
    """A surface in the layer above the windows, centred; with `exclusive` it has the keyboard to itself."""
    shell = client.global_("zwlr_layer_shell_v1", 3)
    surface = client.make(client.compositor, 0)
    role = client.new_id()
    client.request(shell, 0, u32(role, surface, output, 2) + string("test"))  # the top layer
    client.request(role, 0, u32(width, height))
    client.request(role, 4, u32(1 if exclusive else 0))
    client.request(surface, 6)
    client.sync()
    serial = struct.unpack_from("=I", client.seen(role, 0)[-1])[0]
    client.request(role, 6, u32(serial))
    client.attach(surface, client.buffer(width, height))
    client.sync()
    return surface


@case("unlock-exclusive")
def unlock_exclusive(desktop):
    """R3-CMP-013: after unlocking, an exclusive prompt has the keyboard again."""
    client = desktop.client()
    _, keyboard = with_keyboard(client)
    prompt = layer(client, exclusive=True)
    require(keyboard_on(client, keyboard) == prompt, "the prompt never had the keyboard")
    held, _ = lock(client, [])
    began = time.monotonic()
    while not client.seen(held, 0):
        require(time.monotonic() - began < 3, "`locked` never came")
        client.sync(0.02)
    require(keyboard_on(client, keyboard) != prompt, "the lock did not take the keyboard from the prompt")
    client.request(held, 2)  # unlock_and_destroy
    client.sync()
    require(keyboard_on(client, keyboard) == prompt, "the prompt did not get the keyboard back")
    desktop.alive()


@case("layer-drag")
def layer_drag(desktop):
    """R3-CMP-014: a drag that leaves a panel or launcher still belongs to it."""
    client = desktop.client()
    seat = client.global_("wl_seat", 5)
    hand = Hand(client)
    pointer = client.make(seat, 0)
    bar = layer(client)  # in the middle of the screen
    hand.move(640, 360)
    require(client.seen(pointer, 0), "the pointer never entered")
    hand.button(True)
    left = len(client.seen(pointer, 1))
    moved = len(client.seen(pointer, 2))
    hand.move(100, 100)
    require(len(client.seen(pointer, 1)) == left, "the pointer left the surface with the button held")
    require(len(client.seen(pointer, 2)) > moved, "no motion for the drag")
    hand.button(False)
    desktop.alive()


@case("hidden-inhibitor")
def hidden_inhibitor(desktop):
    """R3-CMP-015: a minimized video must not keep the screen from locking."""
    client = desktop.client()
    seat = client.global_("wl_seat", 5)
    notifier = client.global_("ext_idle_notifier_v1", 1)
    inhibit = client.global_("zwp_idle_inhibit_manager_v1", 1)
    window = client.window("video")
    client.make(inhibit, 1, u32(window["surface"]))
    idle = client.make(notifier, 1, u32(200, seat))
    client.sync(0.6)
    require(not client.seen(idle, 0), "the shown window's inhibitor does not count")
    client.request(window["top"], 13)  # set_minimized
    client.sync(0.6)
    require(client.seen(idle, 0), "the minimized window still keeps the screen from going idle")
    desktop.alive()


@case("pointer-for-one-screen", env={"WLR_HEADLESS_OUTPUTS": "2"})
def pointer_for_one_screen(desktop):
    """R3-CMP-016: a virtual pointer made for one output moves on that output only."""
    client = desktop.client()
    seat = client.global_("wl_seat", 5)
    outputs = bind_all(client, "wl_output", 2)
    manager = client.global_("zwlr_virtual_pointer_manager_v1", 2)
    surfaces = [layer(client, width=1280, height=720, output=output) for output in outputs]
    hands = []
    for output in outputs:
        hand = client.new_id()
        client.request(manager, 2, u32(seat, output, hand))  # create_virtual_pointer_with_output
        hands.append(hand)
    client.sync()
    pointer = client.make(seat, 0)  # only now: the seat has a pointer
    for hand, surface in zip(hands, surfaces):
        client.request(hand, 1, u32(1, 75, 50, 100, 100))
        client.request(hand, 4)
        client.sync()
        entered = struct.unpack_from("=II", client.seen(pointer, 0)[-1])[1]
        require(entered == surface, "the pointer made for one screen went to another")
    desktop.alive()


def shot(desktop, box):
    """The pixels of a part of the screen, as grim sees it."""
    env = dict(desktop.env, WAYLAND_DISPLAY=os.path.basename(desktop.display))
    # The runner's PATH finds grim; the compositor's environment has a shorter one.
    grim = shutil.which("grim") or "grim"
    ppm = subprocess.run([grim, "-t", "ppm", "-g", "{},{} {}x{}".format(*box), "-"], env=env,
                         capture_output=True, timeout=20, check=True).stdout
    return ppm.split(b"\n", 3)[3]


@case("turned-buffer", config='[effects]\nanimations = true\nanimation-ms = 2000\n'
                             '[[rules]]\napp_id = "other"\nx = 900\ny = 600\n')
def turned_buffer(desktop):
    """R3-CMP-012: the composer draws a turned or flipped buffer as the scene does (needs grim).

    Known gap (R9-MSC-006, R9-MSC-009): the test socket does not report whether an animation is running, so
    that the second shot really comes from the composer is not asserted; nor is that a minimize animation
    started in rotated-minimize."""
    if not shutil.which("grim"):
        raise Skipped("grim is not installed")
    client = desktop.client()
    width, height = 120, 80
    colours = [bytes((0, 0, 255, 0)), bytes((0, 255, 0, 0)), bytes((255, 0, 0, 0)), bytes((255, 255, 255, 0))]
    pixels = b"".join(colours[(x >= width // 2) + 2 * (y >= height // 2)]
                      for y in range(height) for x in range(width))
    wrong = []
    for transform in range(1, 8):
        name = f"turned{transform}"
        window = client.window(name, width, height, pixels)
        client.request(window["surface"], 7, u32(transform))
        client.attach(window["surface"], client.buffer(width, height, pixels))
        client.sync()
        require(desktop.wait_settled(), "the window never settled")
        at = desktop.windows()[name]
        box = (at["x"], at["y"], at["width"], at["height"])
        plain = shot(desktop, box)
        seen = {plain[i:i + 3] for i in range(0, len(plain), 3)}
        require(len(seen) >= 4, f"transform {transform}: the capture does not show the window ({len(seen)} colours)")
        # Another window growing into view has the whole frame drawn by the composer. It is far away.
        other = client.window("other", 10, 10)
        composed = shot(desktop, box)
        if composed != plain:
            wrong.append(transform)
        client.request(other["top"], 0)
        client.request(other["xdg"], 0)
        client.request(other["surface"], 0)
        client.request(window["top"], 0)
        client.request(window["xdg"], 0)
        client.request(window["surface"], 0)
        client.sync()
    require(not wrong, f"composed differently from the scene for the transforms {wrong}")
    desktop.alive()


def main(bindir, wanted):
    program = bindir / "dkde-compositor"
    if not os.access(program, os.X_OK):
        print(f"FAIL compositor robustness: {program} is not built")
        return 1
    failed = 0
    skipped = 0
    # A misspelt case name must not be a run of nothing that passes.
    for name in wanted:
        if name not in {case_name for case_name, *_ in CASES}:
            print(f"FAIL compositor: no case called {name}")
            failed = 1
    for name, config, env, function in CASES:
        if wanted and name not in wanted:
            continue
        with tempfile.TemporaryDirectory(prefix="dkde-rb-") as work:
            desktop = None
            try:
                desktop = Desktop(program, Path(work), config, env)
                function(desktop)
                desktop.stop()
                print(f"ok   compositor: {name}")
            except Skipped as why:
                skipped += 1
                print(f"SKIP compositor: {name}: {why}")
            except (Failed, OSError, ValueError, IndexError, KeyError, struct.error, subprocess.SubprocessError) as why:
                failed = 1
                print(f"FAIL compositor: {name}: {why!r}")
                if desktop:
                    print(desktop.log.read_text()[-1500:])
            finally:
                if desktop and desktop.process.poll() is None:
                    desktop.process.kill()
                    desktop.process.wait()
    if skipped and not failed:
        print(f"compositor robustness: {skipped} case(s) SKIPPED, not counted as passed")
        return 77
    return failed


if __name__ == "__main__":
    if len(sys.argv) < 2:
        sys.exit(__doc__)
    sys.exit(main(Path(sys.argv[1]).resolve(), sys.argv[2:]))
