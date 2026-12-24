#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""The login screen, run whole against a stand-in for greetd.

What greetd would start is started (dkde-greeter-session: the compositor in its
kiosk mode, then dkde-greeter). The password is typed as a person would, and the
command the greeter asks for is then run the way greetd runs it.

All of it happens in a sandbox (bwrap) with its own account list, session list
and /tmp, and no network. Nothing of this computer's login is read or touched.

    tests/greeter.py [BINDIR]       (default zig-out/bin)

Exit status: 0 passed, 1 failed, 77 cannot be run here (it says why).
"""
import glob
import json
import os
import shutil
import signal
import socket
import struct
import subprocess
import sys
import tempfile
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SESSION_DIRS = ["/usr/share/wayland-sessions", "/usr/local/share/wayland-sessions",
                "/usr/share/xsessions", "/usr/local/share/xsessions"]
USER = "greettest"
# Quotes, a backslash, spaces and a letter outside ASCII must all arrive as typed.
PASSWORD = 'pa ss"wo\\rd é'
WRONG = "not-the-password"
PROGRAMS = ["dkde-greeter", "dkde-greeter-session", "dkde-greeter-start", "dkde-compositor"]
CANNOT = 77


def cannot(why):
    print(f"SKIP greeter: {why}")
    sys.exit(CANNOT)


def outside(bindir):
    """Checks what is needed, then runs this file again inside the sandbox."""
    for tool in ("bwrap", "wtype", "dbus-run-session"):
        if not shutil.which(tool):
            cannot(f"{tool} is not installed")
    for program in PROGRAMS:
        if not os.access(bindir / program, os.X_OK):
            print(f"FAIL greeter: {bindir / program} is not built")
            return 1
    if not 1000 <= os.getuid() < 60000:
        cannot("run it as an ordinary user (the login screen lists user ids 1000 and up)")
    if not any(os.path.isdir(d) for d in SESSION_DIRS[:2]):
        cannot("there is no wayland-sessions folder to put a stand-in over")
    probe = subprocess.run(["bwrap", "--ro-bind", "/", "/", "true"], capture_output=True)
    if probe.returncode != 0:
        cannot("bwrap cannot make a sandbox here")

    with tempfile.TemporaryDirectory(prefix="dkde-greeter-test-") as work:
        passwd = Path(work, "passwd")
        passwd.write_text(f"root:x:0:0:root:/root:/bin/sh\n"
                          f"{USER}:x:{os.getuid()}:{os.getgid()}::/tmp/t/home:/bin/sh\n")
        sessions = Path(work, "sessions")
        sessions.mkdir()
        # Variables, an option and a quoted word: the shapes that a wrongly joined command loses.
        sessions.joinpath("dkde-test.desktop").write_text(
            "[Desktop Entry]\nName=Test session\n"
            "Exec=env DKDE_TEST_VALUE=kept dkde-test-session --flag 'two words'\n")
        binds = ["--ro-bind", str(passwd), "/etc/passwd"]
        wayland = next(d for d in SESSION_DIRS[:2] if os.path.isdir(d))
        for folder in SESSION_DIRS:
            if folder == wayland:
                binds += ["--ro-bind", str(sessions), folder]
            elif os.path.isdir(folder):
                binds += ["--tmpfs", folder]
        # The sources are mounted again after /tmp is emptied, in case they are in it.
        code = Path(work, "code")
        code.mkdir()
        shutil.copy(__file__, code / "greeter.py")
        command = ["bwrap", "--ro-bind", "/", "/", "--dev", "/dev", "--proc", "/proc",
                   "--unshare-pid", "--unshare-net", "--die-with-parent", *binds,
                   "--tmpfs", "/tmp", "--ro-bind", str(code), "/tmp/code"]
        if str(bindir).startswith("/tmp/"):
            command += ["--ro-bind", str(bindir), str(bindir)]
        command += ["--", sys.executable, "-I", "/tmp/code/greeter.py", "--inside", str(bindir)]
        try:
            return subprocess.run(command, env={"PATH": "/usr/bin:/bin"}, timeout=180).returncode
        except subprocess.TimeoutExpired:
            print("FAIL greeter: still running after 180 s")
            return 1


class Failed(Exception):
    pass


class Greetd:
    """The login service's side of the conversation (greetd-ipc(7))."""

    def __init__(self, path):
        self.listener = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.listener.bind(path)
        self.listener.listen(4)
        self.connection = None

    def accept(self, wait):
        self.listener.settimeout(wait)
        try:
            self.connection, _ = self.listener.accept()
        except TimeoutError:
            return False
        self.connection.settimeout(15)
        return True

    def read(self, count):
        data = b""
        while len(data) < count:
            part = self.connection.recv(count - len(data))
            if not part:
                raise Failed("the greeter hung up in the middle of the conversation")
            data += part
        return data

    def receive(self, kind):
        try:
            length = struct.unpack("=I", self.read(4))[0]
            if length > 1 << 20:
                raise Failed(f"a message of {length} bytes")
            message = json.loads(self.read(length))
        except TimeoutError:
            raise Failed(f"no {kind} message came") from None
        if message.get("type") != kind:
            # The type only: the message may hold the password.
            raise Failed(f"expected {kind}, got {message.get('type')}")
        return message

    def send(self, message):
        data = json.dumps(message).encode()
        self.connection.sendall(struct.pack("=I", len(data)) + data)


def require(condition, what):
    if not condition:
        raise Failed(what)


def type_password(display_env, text):
    # Clearing first: a try the window was not ready for leaves half a password behind.
    subprocess.run(["wtype", "-M", "ctrl", "-k", "a", "-m", "ctrl", "-s", "100", text, "-s", "100", "-k", "Return"],
                   env=display_env, check=True, capture_output=True, timeout=20)


def sign_in_up_to_password(greetd, runtime, env, greeter, text):
    """Types until the greeter asks greetd to sign in: the sign that its window is up."""
    deadline = time.monotonic() + 60
    while time.monotonic() < deadline:
        require(greeter.poll() is None, f"the login screen ended by itself (status {greeter.returncode})")
        displays = [p for p in glob.glob(f"{runtime}/wayland-*") if not p.endswith(".lock")]
        if displays:
            display_env = dict(env, WAYLAND_DISPLAY=os.path.basename(displays[0]))
            try:
                type_password(display_env, text)
            except subprocess.CalledProcessError:
                pass  # the compositor is not taking connections yet
            if greetd.accept(2):
                break
        else:
            time.sleep(0.2)
    else:
        raise Failed("typing a password and pressing Enter never reached greetd")
    require(greetd.receive("create_session").get("username") == USER, "the wrong account was asked for")
    greetd.send({"type": "auth_message", "auth_message_type": "secret", "auth_message": "Password: "})
    answer = greetd.receive("post_auth_message_response").get("response")
    require(answer == text, "the password did not arrive as it was typed")


def run_as_greetd_does(start, work):
    """greetd 0.10.3 joins `cmd` with spaces and gives `exec <that>` to a shell."""
    record = work / "started.json"
    stand_in = work / "session-bin" / "dkde-test-session"
    env = {"PATH": f"{stand_in.parent}:/usr/bin:/bin", "RECORD": str(record)}
    for item in start.get("env", []):
        name, _, value = item.partition("=")
        env[name] = value
    result = subprocess.run(["/bin/sh", "-c", "exec " + " ".join(start["cmd"])], env=env,
                            capture_output=True, text=True, timeout=20)
    require(record.exists(), f"the command the greeter asked for does not start the session "
                             f"(status {result.returncode}): {start['cmd']}")
    got = json.loads(record.read_text())
    require(got["args"] == ["--flag", "two words"], f"the session got the arguments {got['args']}")
    require(got["value"] == "kept", "the session entry's variable was lost")
    require(got["type"] == "wayland", "the session was not told it is a Wayland one")
    require(got["log"] == "1", "the session was not told to keep its log")


def inside(bindir):
    work = Path("/tmp/t")
    runtime = work / "run"
    for folder in (work / "home", runtime, work / "session-bin", work / "config"):
        folder.mkdir(parents=True)
    runtime.chmod(0o700)
    stand_in = work / "session-bin" / "dkde-test-session"
    stand_in.write_text(f"#!{sys.executable} -I\nimport json, os, sys\n"
                        "json.dump({'args': sys.argv[1:], 'value': os.environ.get('DKDE_TEST_VALUE'),\n"
                        "           'type': os.environ.get('DKDE_SESSION_TYPE'), 'log': os.environ.get('DKDE_SESSION_LOG')},\n"
                        "          open(os.environ['RECORD'], 'w'))\n")
    stand_in.chmod(0o755)
    greetd = Greetd(str(work / "greetd.sock"))
    env = {
        # The greeter offers only sessions whose program it can find.
        "PATH": f"{bindir}:{stand_in.parent}:/usr/bin:/bin",
        "HOME": str(work / "home"), "XDG_CONFIG_HOME": str(work / "config"),
        "XDG_RUNTIME_DIR": str(runtime), "GREETD_SOCK": str(work / "greetd.sock"),
        "DKDE_DATA_DIR": str(ROOT / "data") if (ROOT / "data").is_dir() else "",
        "WLR_BACKENDS": "headless", "WLR_LIBINPUT_NO_DEVICES": "1", "WLR_RENDERER": "pixman",
        "LIBSEAT_BACKEND": "noop", "GSK_RENDERER": "cairo", "GDK_DEBUG": "no-portals",
        "DKDE_NO_XWAYLAND": "1", "LANG": "C.UTF-8",
    }
    output = work / "output"
    with open(output, "w") as out:
        greeter = subprocess.Popen(["dbus-run-session", "--", str(bindir / "dkde-greeter-session")],
                                   env=env, stdout=out, stderr=out, start_new_session=True)
    log = Path(f"/tmp/dkde-greeter-{os.getuid()}.log")
    try:
        # Before anything is typed the login service hears nothing.
        require(not greetd.accept(4), "greetd was contacted before anyone signed in")

        sign_in_up_to_password(greetd, runtime, env, greeter, WRONG)
        greetd.send({"type": "error", "error_type": "auth_error", "description": "pam_authenticate: AUTH_ERR"})
        greetd.receive("cancel_session")
        print("ok   greeter: a refused password is let go, and the screen stays")

        sign_in_up_to_password(greetd, runtime, env, greeter, PASSWORD)
        greetd.send({"type": "success"})
        greetd.receive("start_session")
        greetd.send({"type": "error", "error_type": "error", "description": "no such program"})
        greetd.receive("cancel_session")
        print("ok   greeter: a session that cannot start is let go, and the screen stays")

        sign_in_up_to_password(greetd, runtime, env, greeter, PASSWORD)
        greetd.send({"type": "success"})
        start = greetd.receive("start_session")
        run_as_greetd_does(start, work)
        print("ok   greeter: signs in, and what it asks greetd to start does start")
        greetd.send({"type": "success"})
        try:
            status = greeter.wait(timeout=30)
        except subprocess.TimeoutExpired:
            raise Failed("the login screen did not end after the session started") from None
        require(status == 0, f"the login screen ended with status {status}")

        said = output.read_text(errors="replace") + (log.read_text(errors="replace") if log.exists() else "")
        require(log.exists(), "the login screen kept no log")
        require(PASSWORD not in said and WRONG not in said, "a password is in the log")
        # Debug builds report leaks as they exit.
        require("leaked" not in said and "panic" not in said, "the log reports a leak or a panic")
        print("ok   greeter: ends cleanly, with no password in its log")
        return 0
    except Failed as why:
        print(f"FAIL greeter: {why}")
        said = output.read_text(errors="replace") + (log.read_text(errors="replace") if log.exists() else "")
        for line in said.replace(PASSWORD, "(password)").replace(WRONG, "(password)").splitlines()[-30:]:
            print(f"     | {line}")
        return 1
    finally:
        # Everything the session started (its private bus, at-spi) shares the process group: end it all, also after
        # a clean exit, or a bus and an accessibility service stay behind for every run.
        try:
            os.killpg(greeter.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        if greeter.poll() is None:
            greeter.wait()


if __name__ == "__main__":
    if len(sys.argv) == 3 and sys.argv[1] == "--inside":
        sys.exit(inside(Path(sys.argv[2])))
    sys.exit(outside(Path(sys.argv[1] if len(sys.argv) > 1 else ROOT / "zig-out/bin").resolve()))
