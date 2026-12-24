#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""Documentation coverage (ai/DOCUMENTATION.md, "Maintenance and verification").

For every program the build installs (and every program script):

  * a manual page exists under docs/manpages/ (section 1, or 8 for the
    login-manager helpers);
  * the page has the sections every command page needs;
  * every option the program's --help lists appears in its page;
  * --help names the manual page ("man dkde-NAME");
  * --help is short enough for a narrow terminal (no line over 80 columns)
    and uses no escape sequences.

It also checks that the section 5 pages for the configuration files exist, and
that links of the form name(N) in SEE ALSO point at pages that exist (or at
system pages, which are not checked).

    tests/doc-coverage.py [BINDIR]      (default: zig-out/bin; needs a full `zig build`)

Programs run with no display, no session bus and an empty HOME, as
tests/cli-contract.sh does. Exit status 1 when anything is missing.
"""
import os
import re
import subprocess
import sys
import tempfile

root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
bindir = sys.argv[1] if len(sys.argv) > 1 else os.path.join(root, "zig-out", "bin")
mandir = os.path.join(root, "docs", "manpages")

# Not manual-page material: the PDF page helpers are run by dkde-pdf only, and
# the unnamed hash files are build leftovers.
INTERNAL = {"pdfpage-cairo", "pdfpage-z2d"}
# Section 8 pages: administration helpers the login manager starts.
SECTION8 = {"dkde-greeter-session", "dkde-greeter-start", "dkde-seatd", "dkde-guest"}
REQUIRED_SECTIONS = ["NAME", "SYNOPSIS", "DESCRIPTION", "OPTIONS", "EXIT STATUS", "FILES",
                     "EXAMPLES", "SEE ALSO"]
CONFIG_PAGES = ["dkde.toml", "panel.toml", "term.toml", "compositor.toml", "greeter.toml",
                "files.toml", "edit.toml", "hex.toml", "view.toml", "calc.toml", "calendar.toml", "snip.toml", "help.toml"]

failures = []


def fail(msg):
    failures.append(msg)
    print("FAIL " + msg, file=sys.stderr)


def page_path(name):
    sec = "8" if name in SECTION8 else "1"
    return os.path.join(mandir, "%s.%s.md" % (name, sec))


def run_help(prog, home, run):
    env = {"PATH": "/usr/bin:/bin", "HOME": home, "XDG_RUNTIME_DIR": run,
           "DBUS_SESSION_BUS_ADDRESS": "unix:path=/nonexistent"}
    r = subprocess.run([prog, "--help"], capture_output=True, text=True, timeout=10, env=env,
                       stdin=subprocess.DEVNULL)
    return r.returncode, r.stdout


with tempfile.TemporaryDirectory() as work:
    home = os.path.join(work, "home")
    run = os.path.join(work, "run")
    os.mkdir(home, 0o700)
    os.mkdir(run, 0o700)
    names = sorted(n for n in os.listdir(bindir)
                   if n.startswith(("dkde-", "rosquin-")) and n not in INTERNAL)
    for exe in names:
        # rosquin-calendar.exe is the Windows build, run (and documented) as rosquin-calendar.
        name = exe[:-4] if exe.endswith(".exe") else exe
        prog = os.path.join(bindir, exe)
        page = page_path(name)
        if not os.path.exists(page):
            fail("%s: no manual page (%s)" % (name, os.path.relpath(page, root)))
            continue
        text = open(page, encoding="utf-8").read()
        for sec in REQUIRED_SECTIONS:
            if not re.search(r"^# %s\b" % re.escape(sec), text, re.M):
                fail("%s: page lacks '# %s'" % (name, sec))
        if exe.endswith(".exe"):
            continue  # a Windows program: the page's presence is all that can be checked here
        # dkde-seatd forwards its options to seatd and cannot say much of its own.
        code, out = run_help(prog, home, run)
        if code != 0 or not out.strip():
            fail("%s: --help exit %d or empty" % (name, code))
            continue
        if "man " + name not in out:
            fail("%s: --help does not name the manual page ('man %s')" % (name, name))
        for ln in out.splitlines():
            if len(ln) > 80:
                fail("%s: --help line over 80 columns: %r" % (name, ln[:60] + "..."))
                break
        if "\x1b" in out:
            fail("%s: --help contains escape sequences" % name)
        # Every long option --help shows must be in the page.
        # (Definition lines only: "  -x, --long VALUE  text". An option in an example is not one.)
        for opt in sorted(set(re.findall(r"^[ \t]{1,8}(?:-\w,?[ \t]+)?(--[a-z][a-z0-9-]+)", out, re.M))):
            if opt not in text:
                fail("%s: --help lists %s, the page does not" % (name, opt))

for cfg in CONFIG_PAGES:
    if not os.path.exists(os.path.join(mandir, cfg + ".5.md")):
        fail("no configuration page %s.5.md" % cfg)

# Cross references.
have = {f[:-3] for f in os.listdir(mandir) if f.endswith(".md")}  # name.N
for f in sorted(os.listdir(mandir)):
    if not f.endswith(".md") or f == "template.md":
        continue
    text = open(os.path.join(mandir, f), encoding="utf-8").read()
    for ref, sec in re.findall(r"\b((?:dkde|rosquin)[-\w.]*|(?:dkde|panel|term|compositor|greeter|files|edit|hex|view|calc|calendar)\.toml)\((\d)\)", text):
        if "%s.%s" % (ref, sec) not in have:
            fail("%s: refers to %s(%s), which is not in docs/manpages" % (f, ref, sec))

if failures:
    print("%d documentation problem(s)" % len(failures), file=sys.stderr)
    sys.exit(1)
print("ok   documentation covers every program in %s" % bindir)
