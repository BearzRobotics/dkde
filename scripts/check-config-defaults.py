#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""Lists config keys the code reads that no file in data/*.toml lists, so the
shipped defaults stay complete (SPEC.md 6.1). Run from anywhere; exit 1 if any
are missing. Finds `"group", "key"` pairs (for a group no data file has, only
where a getter reads them), so keys built at run time and the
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
    ("apk", "del"),         # apk's own sub-commands, in the store's command lines
    ("apk", "query"),
    ("edit", "revert"),     # two of the Services page's actions
    ("files", "info"),      # a log level
    ("hex", "fraction"),    # two words the calculator converts to
    ("menu", "removed"),    # kept in the state folder, not in a config file
    ("session", "power"),   # two of the login screen's top-bar indicators
    ("session", "keyboard"),  # two of the login screen's top-bar indicators
    ("power", "clock"),     # two more of them
    ("theme", "name"),      # theme.toml's own keys, not a setting of greeter.toml's [theme]
    ("theme", "description"),
    # Groups no file in data/ has, on purpose.
    ("developer", "debug-areas"),
    ("developer", "glib-debug"),        # developer.toml, written by the For developers page
    ("developer", "log-files"),
    ("developer", "log-level"),
    ("display", "primary"),             # a choice of this machine's screens, saved by the Display page
    ("security", "unlock-minutes"),     # documented in dkde.toml(5) as not listed
    ("windows", "snap-layout-choices"), # compositor.toml
    ("view", "freedom"),                # store.toml, written by the Software drop-down; no default copy is installed
}

GETTER = (r'\bget(?:Bool|BoolOrText|Int|IntOrText|Float|String|IntList|StringList)\(\s*(?:[\w.]+,\s*)?'
          r'"([a-z][a-z0-9-]*)",\s*"([a-z][a-z0-9-]*)"')

missing = collections.defaultdict(set)
for f in glob.glob(os.path.join(root, "src", "**", "*.zig"), recursive=True):
    if f.endswith(("common/config.zig", "common/migrate.zig", "common/tomltext.zig")):
        continue  # their tests use made-up keys
    for g, k in re.findall(r'"([a-z]+)",\s*"([a-z][a-z0-9-]*)"', open(f).read()):
        if g in groups and k not in have[g] and (g, k) not in NOT_SETTINGS:
            missing[g].add(k)
    # A whole new group. Any two strings look like a pair, so here only the getters' calls count.
    for g, k in re.findall(GETTER, open(f).read()):
        if g not in groups and (g, k) not in NOT_SETTINGS:
            missing[g].add(k)
# compositor.toml has no shipped copy by design (it is read as one file, never merged; see compositor.toml(5)), so
# its keys are checked against the manual instead: every key config.zig reads must have a row there.
code = open(os.path.join(root, "src", "compositor", "src", "config.zig")).read()
man = open(os.path.join(root, "docs", "manpages", "compositor.toml.5.md")).read()
documented = set(re.findall(r"^\|\s*([a-z][a-z0-9_-]*)(?: [A-Z]+)?\s*\|", man, re.M))
read_keys = set(re.findall(r'\b\w+\.(?:get|getFloat|getString|getInt|getBool|getArray)\("([a-z][a-z0-9_-]*)"\)', code))
groups_in_code = {"windows", "workspaces", "input", "keys", "effects", "corners", "gestures", "rules", "window-memory", "enabled"}
# config.zig also reads these from dkde.toml, whose keys the check above covers.
groups_in_code |= {"cursor-size", "cursor-theme", "theme", "reduce-motion"}
for k in sorted(read_keys - documented - groups_in_code):
    missing["compositor.toml (manual)"].add(k)
for g in sorted(missing):
    print(f"[{g}] missing: {', '.join(sorted(missing[g]))}")
sys.exit(1 if missing else 0)
