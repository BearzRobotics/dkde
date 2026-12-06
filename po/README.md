# Translating DKDE

DKDE shows its text in the language chosen in **Settings → Language & region**
(it writes `LANG` and `LANGUAGE` in `/etc/locale.conf`; log in again to apply it).
A program that finds no translation shows English.

## For a translator

1. Copy the template: `cp po/dkde.pot po/de.po` (use the language code: `de`, `fr`,
   `pt_BR`, `ja`, `zh_CN` ...).
2. Fill in the `msgstr` lines with Poedit, Weblate or a text editor. Keep keyboard
   accelerators (`_Open` has an underscore before the key letter) and `%` / `{}`
   placeholders, and the `\n` line breaks, as they are.
3. Make the catalog: `tools/i18n.py compile de`. It writes
   `data/locale/de/LC_MESSAGES/dkde.mo`, which `zig build` installs to
   `share/dkde/locale/`.
4. Try it: `LANGUAGE=de DKDE_DATA_DIR=$PWD/data zig-out/bin/dkde-pdf`.

Check progress with `tools/i18n.py check`. No program needs gettext installed.

## For a developer

* Every string a person reads goes through `tr("...")` (`common.tr` in most files). A
  string built at run time (`bufPrint` with numbers) cannot be translated as a whole:
  put the fixed words in `tr` and format around them.
* After adding or changing strings: `tools/i18n.py extract` (rewrites `po/dkde.pot`),
  then `tools/i18n.py update` (merges it into every `po/*.po`, needs `msgmerge`).
* The loader is `src/common/i18n.zig`: GNU `.mo` files, found like the rest of the
  program's data (`locale/<lang>/LC_MESSAGES/dkde.mo`). It does not use libc's
  gettext, because musl has none. Plural forms are not supported yet.
