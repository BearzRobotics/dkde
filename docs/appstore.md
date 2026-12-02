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

## Backends

A backend is a Zig interface: `search`, `list(category)`, `details(id)`, `installed`, `updates`,
`install(id)`, `remove(id)`, each reporting progress and an error text (see below).

### apk (default)

- Reading: `apk query --format json --fields name,version,description,url,license,installed-size,tags <spec>`
  (apk-tools 3.0.11). Verified on the test machine for the installed database; **to verify**: the same for
  available packages (`--available`, or after `apk update`) with the repo disc mounted, and the time for the
  whole index (the installed query for everything is about 110 KB of JSON).
- Names, icons and categories: apk has no AppStream data. Sources, in order: the package's own
  `/usr/share/metainfo/*.metainfo.xml` and `.desktop` (for installed ones, through `appstreamcli`), and a
  **catalog generated at build time**: dkbuild runs `appstreamcli` over each package's files and ships
  `fenriros-catalog` (an AppStream collection XML for the repo, in `/usr/share/swcatalog/xml/`).
  This needs a request to the dkbuild session; until it exists, not-yet-installed apps are listed
  with name, summary and a generic icon.
- Which packages are apps: those that ship a `.desktop` file with `Type=Application` and no `NoDisplay`.
  The catalog carries that; libraries and tools stay out of the store (a "Show everything" switch lists all).
- Writing: `apk add` / `apk del` / `apk upgrade` as root. Not through sudo: a small root helper,
  `dkde-store-helper`, run by polkit (`pkexec`), action `org.dkde.store.apk` (auth_admin_keep), taking only
  verbs `add|del|upgrade|update` and package names matched against `^[a-z0-9][a-z0-9._+-]*$`. No shell,
  no free arguments. This is the same pattern as dkde-polkit's other helpers.

### Flatpak

- Prefer libflatpak through C bindings (`flatpak-devel` is packaged) over parsing `flatpak` output: it gives
  AppStream data (screenshots, descriptions, icons) from Flathub's appstream and progress callbacks.
  Fallback if bindings are a problem: `flatpak remote-ls`, `flatpak info`, `flatpak install -y --noninteractive`.
- System installs go through polkit (flatpak's own `org.freedesktop.Flatpak.app-install`); no helper needed.
- Remotes: Flathub is configured on FenrirOS (`/etc/flatpak/remotes.d/flathub.flatpakrepo`).

## Errors

Everything goes through `common.proc` so the failure text is the tool's own last line
(`lastErrorDetail`, `explain`), shown in the page, never a bare "failed". Cancelling the polkit
dialog is not an error. Logs under `DKDE_LOG=debug` show the full command and stderr.

## Offline and the repository disc

FenrirOS's repo ISO is the offline source. With no network and no disc mounted the store says so and
offers "Choose a repository…" (a folder or a mounted disc), rather than showing an empty list.

## Plan, in order

1. `src/store/` skeleton: window, category list, search, backend interface, an in-memory fake backend and
   tests. (Builds and runs; nothing installed.)
2. apk backend, read side (installed first, available once the catalog and repo access are checked).
3. `dkde-store-helper` + polkit policy + install/remove with progress.
4. Flatpak backend (libflatpak), updates view, "Also on Flathub".
5. Packaging: desktop entry, icon, man page (`docs/manpages/dkde-store.1.md`), CLI contract test, Start menu
   entry, `desktop-dkde` dependency; dkbuild recipe and catalog generation (dkbuild session).

## Open questions for the owner

- Name in the menu: "Software" or "App Store"?
- Is the Flathub entry on by default in the store, or only when the remote is present? (Proposed: only when present.)
- Should the store hide libraries and tools by default (proposed yes)?
