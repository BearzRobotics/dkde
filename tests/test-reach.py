#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""test-reach.py: find Zig files whose tests never run.

Zig only runs a file's tests when the test build reaches the file. A file is
taken as reached when it is a test root named in a build.zig, when a `test`
block names it with @import, when core.zig or a package root publishes it, or
when a reached file's test block names it. This reads the text only; it is a
guard against forgetting a new file, not a proof.
"""
import os
import pathlib
import re
import sys

root = pathlib.Path(__file__).resolve().parent.parent
skip = {"zig-pkg", "third_party", ".zig-cache", "zig-out", "docs"}
sources = []
for folder, folders, files in os.walk(root):
    # Pruned here: the build caches hold far more than the sources do.
    folders[:] = [f for f in folders if f not in skip and not f.startswith(".")]
    sources += [pathlib.Path(folder) / f for f in files if f.endswith(".zig")]
texts = {p: p.read_text(encoding="utf-8") for p in sources}


def blocks(text):
    """The bodies of the unnamed `test { ... }` blocks."""
    for m in re.finditer(r"^test \{\n(.*?)^\}", text, re.M | re.S):
        yield m.group(1)


def imports(text, base):
    for name in re.findall(r'@import\("([^"]+\.zig)"\)', text):
        yield (base.parent / name).resolve()


reached = set()
# Test roots: files named in a build script (build.zig, or a program's own build description).
for path, text in texts.items():
    if path.name != "build.zig":
        continue
    for name in re.findall(r'"([\w./-]+\.zig)"', text):
        for base in (path.parent, root):
            candidate = (base / name).resolve()
            if candidate in texts:
                reached.add(candidate)
# The main build makes each program's root from its name: "src/" ++ name ++ "/main.zig".
program_names = set(re.findall(r'"([\w-]+)"', texts[root / "build.zig"]))
for path in texts:
    if path.name == "main.zig" and path.parent.parent == root / "src" and (path.parent.name in program_names or (path.parent / "build.zig") in texts):
        reached.add(path)
queue = list(reached)
while queue:
    path = queue.pop()
    text = texts[path]
    found = [target for block in blocks(text) for target in imports(block, path)]
    # A root that tests everything it publishes.
    if "refAllDecls(@This())" in text:
        found += imports(text, path)
    # Names brought into a test block by their constant, as in `_ = layout;`.
    names = dict(re.findall(r'^const (\w+) = @import\("([^"]+\.zig)"\);', text, re.M))
    for block in blocks(text):
        for used in re.findall(r"_ = (\w+);", block):
            if used in names:
                found.append((path.parent / names[used]).resolve())
    for target in found:
        if target in texts and target not in reached:
            reached.add(target)
            queue.append(target)

unreached = sorted(p.relative_to(root) for p, t in texts.items() if p not in reached and re.search(r'^test "', t, re.M))
for path in unreached:
    print(f"tests never run: {path}")
sys.exit(1 if unreached else 0)
