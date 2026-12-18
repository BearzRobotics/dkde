#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""Lists config keys the code reads that no file in data/*.toml lists, so the
shipped defaults stay complete (SPEC.md 6.1). Run from anywhere; exit 1 if any
are missing. Finds `"group", "key"` pairs, so keys built at run time and the
[profile:*] groups (see term_profile_template in src/common/config.zig) are
not covered."""
import collections, glob, os, re, sys

root = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..")
have, groups = collections.defaultdict(set), set()
for f in glob.glob(os.path.join(root, "data", "*.toml")):
    g = None
    for line in open(f):
        m = re.match(r"\[(.+)\]", line.strip())
        if m:
            g = m.group(1); groups.add(g); continue
        m = re.match(r"#?\s*([a-z][a-z0-9-]*)\s*=", line)
        if m and g:
            have[g].add(m.group(1))

# Pairs of strings that look like a group and a key and are not.
NOT_SETTINGS = {
    ("edit", "revert"),     # two of the Services page's actions
    ("files", "info"),      # a log level
    ("hex", "fraction"),    # two words the calculator converts to
    ("menu", "removed"),    # kept in the state folder, not in a config file
    ("session", "power"),   # two of the login screen's top-bar indicators
    ("theme", "name"),      # theme.toml's own keys, not a setting of greeter.toml's [theme]
    ("theme", "description"),
}

missing = collections.defaultdict(set)
for f in glob.glob(os.path.join(root, "src", "**", "*.zig"), recursive=True):
    if f.endswith(("common/config.zig", "common/migrate.zig", "common/tomltext.zig")):
        continue  # their tests use made-up keys
    for g, k in re.findall(r'"([a-z]+)",\s*"([a-z][a-z0-9-]*)"', open(f).read()):
        if g in groups and k not in have[g] and (g, k) not in NOT_SETTINGS:
            missing[g].add(k)
for g in sorted(missing):
    print(f"[{g}] missing: {', '.join(sorted(missing[g]))}")
sys.exit(1 if missing else 0)
