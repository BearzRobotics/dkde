# dkde-store: the app store (design, started 2026-12-02)

A native store for FenrirOS. apk is the default source; Flatpak (Flathub) is the second.
No Snap (FenrirOS does not ship it: it needs AppArmor and systemd). AppImage is a
"download and it appears in the menu" case that already works (`common/appimage.zig`), not a backend.
Discover (KDE) was considered and passed over: the owner wants our own.

## What it is

One GTK4 program, `dkde-store`, in the same style as dkde-settings and dkde-tasks (Zig, zig-gobject).

- Home: categories (Internet, Office, Graphics, Audio/Video, Games, Development, System, Utilities),
  a search box, "Installed", "Updates".
- An app page: name, icon, summary, description, screenshots (Flatpak only at first), size,
  license, homepage, source (apk or Flatpak), Install / Remove / Open.
- When one app exists in both sources, apk is preselected and the other is offered ("Also on Flathub").
- Updates: apk upgrades and Flatpak updates listed together; "Update all".

## Providers (backends)

A source of apps is a `Provider` (src/store/backend.zig): data and functions, no windows.
It says which commands read its package list and how to read what they print (`steps`), what to do once
they have all run (`finish`), and which command installs, removes or upgrades (`change`, with whether it
needs root). The store runs the commands, so it can keep the window alive, ask for the password
(`common.elevate`, the same dialog and the same "why it failed" messages as the other dkde tools) and show
the reason. A provider whose tool is not installed is skipped at run time, so apk and Flatpak are both
optional. **A port to another system** (apt, pacman, dnf) writes one file like `src/store/apk.zig` and adds
it to `providers` in `src/store/main.zig`; the window does not change. Settings per provider go in
`~/.config/dkde/store.toml`, in a group named after the provider (`[apk] repositories = [...]`).

### apk (default)

- Reads need no root. Everything the repositories offer comes from one call,
  `apk --no-cache [--repository URL]... --available query --format json --fields name,version,description,url,license,installed-size,provides,depends '*'`
  (apk-tools 3.0.11; about 0.2 s and 740 KB for 3,260 packages from the local repository). Installed: `apk query --format json --fields name,version '*'`.
  Upgradable: `apk list --upgradable`.
- Repositories: `[apk] repositories = ["http://host:8080/x86_64/Packages.adb"]`. Empty: the system's own
  (`/etc/apk/repositories`). Nothing is built into an image; see "Repository" below.
- Which packages are apps: apk's index has no file lists (verified: `contents` is empty for available
  packages), so metadata alone cannot tell. The repository publishes a **catalog**,
  `catalog.json`, beside `Packages.adb` (the store fetches it with curl for an http(s) repository, or
  reads the file): a JSON array of `{"package", "name", "summary", "categories": [...], "icon"}`, one entry
  per package that ships a desktop entry (categories are the entry's freedesktop.org categories). With it the list is
  exactly the apps, with proper names, summaries and categories. Without it `looksLikeApp` guesses (a
  command provided and a GTK, Qt, SDL, X11 or Wayland library needed) and the list is noisy (dbus, ffmpeg
  and gcr appear); "Show libraries and tools" lists the rest either way.
  **Request for the repository builder (dkbuild):** generate this file from the desktop entries in the built packages
  and publish it next to `Packages.adb` in every repository (and the repository ISO), and sign it as `licenses.json` is:
  `catalog.json.sig`, the base64 of an RSA SHA-256 signature with the key in `/etc/apk/keys`. The store ignores a catalog
  whose signature is wrong, and with `require-signed-catalog = true` in store.toml also one with none.
- Writing: `apk add|del|upgrade` run through `common.elevate` (sudo with the dkde password dialog). No
  separate root helper: apk checks its own arguments, and the package names come from the repository's list.
  The repositories of store.toml are passed on the command line, so an install uses the same ones the list did.

### apt (added 2026-12-20)

`src/store/apt.zig`. Apps are told from the distribution's DEP-11 files; names, summaries, categories and stock
icons come from them. Install and update never remove (`--no-remove`); Remove lists what goes before asking.
Checked: reads against a real Ubuntu 26.04 system, the commands only as simulations; **no real install or removal yet.**

## Firmware (added 2026-12-20)

`src/store/firmware.zig`, a page shown when `fwupdmgr` is installed. Checked with real device lists and a stand-in
`fwupdmgr` for the update; **no real firmware has been flashed from it.**

### Flatpak

- Reads `flatpak remote-ls --app --columns=application,name,description,version,installed-size REMOTE`
  (3,558 apps from Flathub in 1.5 s), `flatpak list --app` and `flatpak remote-ls --updates`; tab-separated,
  no libflatpak. Remote: `[flatpak] repositories = ["flathub"]` (default flathub). Without the AppStream data
  cached the description column is empty; the category is a guess from name and summary. Screenshots and
  long descriptions (Flathub's appstream.xml.gz is 11 MB) are not used yet.
- Install, remove and update run without sudo: flatpak asks polkit itself, dkde's polkit agent answers.
- The icon is the application ID, which the theme has once the app is installed.

## Errors

Everything goes through `common.proc` so the failure text is the tool's own last line
(`lastErrorDetail`, `explain`), shown in the page, never a bare "failed". Cancelling the polkit
dialog is not an error. Logs under `DKDE_LOG=debug` show the full command and stderr.

## Offline and the repository disc

FenrirOS's repo ISO is the offline source. With no network and no disc mounted the store says so and
offers "Choose a repository…" (a folder or a mounted disc), rather than showing an empty list.

## Plan, in order

1. Done: the window, categories, search, the provider interface.
2. Done: the apk provider (read, install, remove, upgrade command), the catalog, repositories in store.toml.
   Checked with a fake `apk` replaying the real index; **not yet with a real install or removal.**
3. Done: Update all (Updates view; one command per source, stops at a failure), icons (catalog `icon` or
   the app ID, a generic one when the theme has none).
4. Done: Flatpak provider (CLI). Checked with fakes only; not with a real install.
   Done 2026-12-18: Flathub appstream (descriptions, screenshots), the System/Flathub switch, Home page. Next: progress percentage.
5. Packaging: desktop entry, icon, man page (`docs/manpages/dkde-store.1.md`), CLI contract test, Start menu
   entry, `desktop-dkde` dependency; dkbuild recipe and catalog generation (dkbuild session).

## Open questions for the owner

- Name in the menu: "Software" or "App Store"?
- (Decided: only when the remote exists.) Is the Flathub entry on by default in the store, or only when the remote is present? (Proposed: only when present.)
- Should the store hide libraries and tools by default (proposed yes)?
