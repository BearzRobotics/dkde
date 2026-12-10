#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""Translation tools for DKDE.

    tools/i18n.py extract            make po/dkde.pot from every tr("...") in src/
    tools/i18n.py update [LANG...]   merge the template into po/LANG.po (all of them by default)
    tools/i18n.py compile [LANG...]  make data/locale/LANG/LC_MESSAGES/dkde.mo from po/LANG.po
    tools/i18n.py check [LANG...]    say how much of each language is translated

A translator copies po/dkde.pot to po/<lang>.po (de, pt_BR, ja ...), fills in the
msgstr lines (Poedit or any text editor will do) and runs `compile`. The catalogs
are ordinary GNU .mo files, and the programs read them from locale/<lang>/LC_MESSAGES/dkde.mo
in their data folder (src/common/i18n.zig). Nothing here needs gettext installed,
except `update`, which uses msgmerge.
"""
import re
import shutil
import struct
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
PO = ROOT / "po"
POT = PO / "dkde.pot"
LOCALE = ROOT / "data" / "locale"

# tr("text"), common.tr("text"), core.i18n.tr("text"): a plain string literal as the only argument.
CALL = re.compile(r'(?<![A-Za-z0-9_])(?:[A-Za-z_][A-Za-z0-9_]*\.)*tr\(\s*"((?:[^"\\\n]|\\.)*)"\s*\)')
ESCAPES = {"n": "\n", "t": "\t", "r": "\r", '"': '"', "\\": "\\", "'": "'", "0": "\0"}


def unescape(text):
    """Zig string escapes to the characters they stand for."""
    out = []
    i = 0
    while i < len(text):
        ch = text[i]
        if ch != "\\":
            out.append(ch)
            i += 1
            continue
        nxt = text[i + 1]
        if nxt == "u" and text[i + 2] == "{":
            end = text.index("}", i)
            out.append(chr(int(text[i + 3:end], 16)))
            i = end + 1
        elif nxt == "x":
            out.append(chr(int(text[i + 2:i + 4], 16)))
            i += 4
        else:
            out.append(ESCAPES[nxt])
            i += 2
    return "".join(out)


def quote(text):
    return '"' + text.replace("\\", "\\\\").replace('"', '\\"').replace("\n", "\\n").replace("\t", "\\t") + '"'


# trn("one", "many", n)
PLURAL = re.compile(r'(?<![A-Za-z0-9_])(?:[A-Za-z_][A-Za-z0-9_]*\.)*trn\(\s*"((?:[^"\\\n]|\\.)*)"\s*,\s*"((?:[^"\\\n]|\\.)*)"\s*,')


def extract():
    found = {}  # msgid -> list of "file:line"
    for path in sorted((ROOT / "src").rglob("*.zig")):
        if ".zig-cache" in path.parts or "zig-pkg" in path.parts or ".claude" in path.parts:
            continue
        for number, line in enumerate(path.read_text(encoding="utf-8").splitlines(), 1):
            for match in CALL.finditer(line):
                msgid = unescape(match.group(1))
                if msgid:
                    found.setdefault(msgid, []).append(f"{path.relative_to(ROOT)}:{number}")
            for match in PLURAL.finditer(line):
                # As the catalog stores it: both English forms, with a zero between.
                msgid = unescape(match.group(1)) + "\0" + unescape(match.group(2))
                found.setdefault(msgid, []).append(f"{path.relative_to(ROOT)}:{number}")
    PO.mkdir(exist_ok=True)
    with open(POT, "w", encoding="utf-8") as out:
        out.write('# Translation template for DKDE.\n# Copy to po/<language>.po and translate the msgstr lines.\n#\n')
        out.write('msgid ""\nmsgstr ""\n"Project-Id-Version: dkde\\n"\n"MIME-Version: 1.0\\n"\n')
        out.write('"Content-Type: text/plain; charset=UTF-8\\n"\n"Content-Transfer-Encoding: 8bit\\n"\n\n')
        for msgid in sorted(found):
            refs = found[msgid]
            out.write("#: " + " ".join(refs[:4]) + ("" if len(refs) <= 4 else " ...") + "\n")
            if "\0" in msgid:
                one, many = msgid.split("\0")
                out.write(f'msgid {quote(one)}\nmsgid_plural {quote(many)}\nmsgstr[0] ""\nmsgstr[1] ""\n\n')
            else:
                out.write(f"msgid {quote(msgid)}\nmsgstr \"\"\n\n")
    print(f"{POT.relative_to(ROOT)}: {len(found)} strings")


def read_po(path):
    """(msgid, msgstr) pairs of a .po file; fuzzy entries are left out. The header has msgid ''.
    A plural entry's id is "one\\0many" and its string every form with zeros between, as in .mo."""
    entries = []
    entry = {}  # "id", "plural", or a form number -> text
    fuzzy = False
    target = None

    def finish():
        forms = sorted(k for k in entry if isinstance(k, int))
        if "id" in entry and forms and not fuzzy:
            msgid = entry["id"] + ("\0" + entry["plural"] if "plural" in entry else "")
            strings = [entry[k] for k in forms]
            # One missing form: the whole entry counts as untranslated.
            entries.append((msgid, "\0".join(strings) if all(strings) else ""))
        elif "id" in entry and not fuzzy and not forms and entry["id"] == "":
            entries.append(("", ""))

    for raw in path.read_text(encoding="utf-8").splitlines():
        line = raw.strip()
        if line.startswith("#,") and "fuzzy" in line:
            if "id" in entry and any(isinstance(k, int) for k in entry):
                finish()
                entry, target = {}, None
                fuzzy = False
            fuzzy = True
            continue
        if line.startswith("#"):
            continue
        if line.startswith("msgctxt"):
            target = None
            continue
        keyword = re.match(r'(msgid_plural|msgid|msgstr\[(\d+)\]|msgstr)\s+(".*")$', line)
        if keyword:
            word, number, text = keyword.groups()
            if word == "msgid":
                if any(isinstance(k, int) for k in entry):
                    finish()
                    entry, fuzzy = {}, False
                target = "id"
            elif word == "msgid_plural":
                target = "plural"
            else:
                target = int(number or 0)
            entry[target] = unescape(text[1:-1])
        elif line.startswith('"') and target is not None:
            entry[target] += unescape(line[1:-1])
    finish()
    return entries


def write_mo(entries, path):
    entries = sorted(((i.encode(), s.encode()) for i, s in entries if s or not i), key=lambda e: e[0])
    n = len(entries)
    header = 28
    orig_table = header
    trans_table = header + n * 8
    pos = trans_table + n * 8
    originals, translations, blob = [], [], bytearray()
    for msgid, _ in entries:
        originals.append((len(msgid), pos + len(blob)))
        blob += msgid + b"\0"
    for _, msgstr in entries:
        translations.append((len(msgstr), pos + len(blob)))
        blob += msgstr + b"\0"
    data = struct.pack("<7I", 0x950412DE, 0, n, orig_table, trans_table, 0, 0)
    for length, offset in originals + translations:
        data += struct.pack("<2I", length, offset)
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(data + bytes(blob))


def languages(names):
    if names:
        return names
    return sorted(p.stem for p in PO.glob("*.po"))


def compile_(names):
    for lang in languages(names):
        source = PO / f"{lang}.po"
        entries = read_po(source)
        target = LOCALE / lang / "LC_MESSAGES" / "dkde.mo"
        write_mo(entries, target)
        done = sum(1 for i, s in entries if i and s)
        print(f"{target.relative_to(ROOT)}: {done} strings")


def update(names):
    if not shutil.which("msgmerge"):
        sys.exit("update needs msgmerge (gettext); or copy the new strings from po/dkde.pot by hand")
    for lang in languages(names):
        subprocess.run(["msgmerge", "--update", "--backup=none", "--quiet", str(PO / f"{lang}.po"), str(POT)], check=True)
        print(f"po/{lang}.po updated")


def check(names):
    total = len([i for i, _ in read_po(POT) if i])
    for lang in languages(names):
        done = sum(1 for i, s in read_po(PO / f"{lang}.po") if i and s)
        print(f"{lang}: {done}/{total} ({100 * done // max(total, 1)}%)")


def main(argv):
    if not argv or argv[0] not in ("extract", "update", "compile", "check"):
        print(__doc__)
        return 2
    {"extract": lambda a: extract(), "update": update, "compile": compile_, "check": check}[argv[0]](argv[1:])
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
