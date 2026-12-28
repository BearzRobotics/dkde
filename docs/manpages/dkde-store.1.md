% dkde-store(1) Version 0.3.9-rc32 | DKDE Manual
% DKDE contributors
% 2026-12-18

# NAME
dkde-store - Software: find, install, update and remove apps (app store, package manager front end for apk, apt and Flatpak; firmware updates through fwupd)

# SYNOPSIS
dkde-store [-h | --help] [-V | --version]

dkde-store

# DESCRIPTION
dkde-store, called **Software** in the menu, is the graphical app store of DKDE. Use it to look for a program by category or by name, read what it is, and install, update or remove it without a terminal. It takes no operands and no options other than **--help** and **--version**.

It does not install anything itself. Each source of apps is a *provider* that names the commands to run:

- **System packages (apk)**: used when the `apk` program is installed (FenrirOS, Alpine and similar). The default source.
- **System packages (apt)**: used when `apt-get`, `apt-cache` and `dpkg-query` are installed (Debian, Ubuntu and similar).
- **Flathub (Flatpak)**: used when the `flatpak` program is installed.

A provider whose tool is not installed is skipped. If none is installed the window says "No package manager found. Software needs apk, apt or Flatpak." and the list is empty. An app that exists in both sources shows "Also available from: ..." with a **Show in ...** button; when a name is shared, apk is listed before Flatpak.

The window has three parts: on the left the **sidebar** (Home, All apps, the categories, then Installed and Updates, the last two with a count); in the middle a **search box** above the **app list** (icon, name, one-line summary and a badge: "Installed", "Update" or the source); and on the right a page. **Home** shows how many updates wait (with **Show** and **Update all**), a highlighted app, "Featured apps" (those of Firefox, Thunderbird, LibreOffice, GIMP, Inkscape, VLC, Blender, Kdenlive and OBS Studio that a source has) and a button for each category. While the lists are first read it shows a spinner. The list is filled 150 rows at a time, more as you scroll to the end. The status line under it says how many apps are listed and, if reading failed in part, "Could not read the whole list: REASON".

Searching: type words; every word must occur (any case) in the app's name, summary or ID. The list is sorted by name, ignoring case; during a search, what you typed comes first (the exact name, then names that start with it, then names that contain it).

**Show libraries and tools** (check box at the bottom): by default only things people start (apps) are listed; with the box ticked libraries, command-line tools and add-on packages are listed too. How "app" is decided is described under APK; for Flatpak every application is an app.

The **Output** button at the bottom shows what the package commands printed: each command line ("$ apk ...") and its output, including why it failed. Long output keeps its first and last 12000 bytes.

An app's page has its icon, name, developer (when known) and summary; then the buttons: **Install**, or **Open**, **Update** (when one waits) and **Remove** for an installed app. **Open** starts the app's desktop entry and is there only when one is found. When both sources offer the app, a pair of buttons (**System**, **Flathub**) switches between them. Below are a screenshot (Flathub apps), version, size, license and source, "About" with the description, and **Website**.

**Install**, **Update** and **Update all** start at once; **Remove** first asks "Remove NAME?" (a package manager removes what depends on a package, so one click must not do it), and the administrator password is asked for next where needed. A bar at the bottom says what is being done until it ends. Only one change runs at a time. A change that runs without root (Flatpak, or apk when already root) has a **Cancel** button, which interrupts the tool; a change run through sudo cannot be cancelled. When it ends the lists are read again and the app stays shown with the result. A failure opens an error dialog ("Could not install NAME" and so on) with the tool's own last message.

Closing the window during a change hides it and sends a notification; the program stays until the change has ended, says how it ended, and exits.

Administrator rights: **apk changes need root**, so Install, Remove and Update all for apk ask for your password in a dialog of their own (shared with the other DKDE tools) and run the command through sudo. If sudo's rules want no password for the command, none is asked. The password goes only to sudo; three wrong tries stop it. Cancelling the dialog is not an error ("(cancelled)" appears in Output). **Flatpak changes run without sudo**: flatpak itself asks polkit, which DKDE's polkit agent answers (see dkde-polkit(1)).

Reading the lists never needs root and never changes the system.

# CONVENTIONS
Bold represents literal commands, options, and keywords.
Uppercase placeholders represent values supplied by the user.
[item] means optional.

# OPTIONS
-h, --help
: Print help to standard output and exit with status 0.

-V, --version
: Print "dkde-store VERSION" to standard output and exit with status 0.

Any other option is rejected: `dkde-store: unknown option 'X'` and `Try 'dkde-store --help'.` on standard error, status 2. GTK options such as `--gtk-debug` are tolerated. There are no operands.

# APK
The commands run for the list (all without root, run one after another in the background; an optional one that fails is not shown as a problem):

```text
apk --no-cache [--repository R]... --available query --format json \
    --fields name,version,description,url,license,installed-size,provides,depends '*'
apk query --format json --fields name,version '*'          (what is installed)
apk --no-cache [--repository R]... list --upgradable        (optional)
curl -fsSL --max-time 20 URL/catalog.json                   (optional; or: cat PATH/catalog.json)
curl -fsSL --max-time 20 URL/licenses.json.sig              (optional)
curl -fsSL --max-time 20 URL/licenses.json                  (optional)
```

Changes: `apk -U [--repository R]... add -- ID` (install), `apk del -- ID`, `apk -U [--repository R]... upgrade [-- ID]` (update), run as root. `-U` refreshes the package index first, so that an update is not judged against an old one.

Repositories: with none named in store.toml, apk's own list (/etc/apk/repositories) is used, and the catalogs are looked for beside each repository (lines with `#` comments and an `@tag` prefix are handled; only an address ending in `Packages.adb` can have a catalog).

**Free and non-free software.** A repository can publish `licenses.json` and `licenses.json.sig` beside `catalog.json`: one row per package with `license` (an SPDX expression), `status` (**free**, **nonfree** or **unknown**) and a `reason`. The file counts only when its signature (the base64 of an RSA SHA-256 signature, made with the key apk checks `Packages.adb` with) matches a key in */etc/apk/keys*; otherwise it is ignored and nothing is badged. dkde does not decide what is free: it shows the repository's verdict. A non-free package gets a **Not free software** badge in the list (the reason is its tooltip) and the reason on its page; **unknown** means not reviewed yet and is never shown as non-free. The drop-down under the list chooses *Free and non-free*, *Only free software* or *Hide non-free software* and is remembered in store.toml (`[view] freedom = "all" | "free_only" | "hide_nonfree"`). A package page also has **About the licence**: in plain words what each licence in the package's licence expression permits, requires and forbids (for the common licences; a custom licence says its terms are the package's own), with a link to the full text. A summary, not legal advice.

**What is an app.** apk's index does not say. A repository can publish a *catalog*, `catalog.json` beside `Packages.adb`: a JSON array of objects with `package`, and optionally `name`, `summary`, `categories` (freedesktop.org categories of the desktop entry) and `icon`. When the catalogs of all repositories were read, the apps are exactly the packages they list, with their names, summaries, categories and icons. If only some could be read, packages listed by a catalog and those that look like apps are shown. Without any catalog a guess is made: not a name ending in -dev, -devel, -doc, -static, -lang, -libs, -openrc, -dinit, -dbg, -pyc, -common, -data or a completion package; not starting with "lib"; provides a command (`cmd:`) and depends on a GUI library (GTK, libadwaita, Qt 5/6 Widgets or Gui, SDL2/3, X11, Wayland client). The guess misses apps that bundle their toolkit and admits some tools, so with no catalog the list can be noisy; tick Show libraries and tools to see the rest. A package that is installed but offered by no repository is listed (as not an app). **Signature.** A repository can publish `catalog.json.sig` beside it: the base64 of an RSA SHA-256 signature of the file, made with a key whose public half is in /etc/apk/keys (the same as for `licenses.json.sig`). A catalog whose signature does not match is ignored, and the list falls back to guessing for it. A catalog with no signature is used (a note is logged), unless store.toml has `require-signed-catalog = true` under `[apk]`, which refuses it. The catalog only decides names, summaries, categories, icons and what counts as an app; apk checks the packages themselves against its own signed index.

Categories without a catalog are guessed from words in the name and summary; with one, from the first catalog category that maps (Network, WebBrowser, Email to Internet; Office; Graphics; AudioVideo, Audio, Video to Audio and video; Game; Development; System, Settings; Utility); otherwise Utilities or Other.

# APT
The reads (without root; they use the lists apt already has, so run `apt update`, or **Update all**, to refresh them):

```text
apt-cache dumpavail                         (cut to one line a package by awk)
dpkg-query -W                               (what is installed)
apt-get -s --with-new-pkgs upgrade          (what has an update; -s changes nothing)
zcat /var/lib/swcatalog/yaml/*.yml.gz       (optional: which packages are apps)
```

Changes run as root with `DEBIAN_FRONTEND=noninteractive`, keep your changed configuration files and wait up to two minutes for another package program. Install and update pass `--no-remove`, so they never take a package away; **Update all** runs `apt-get update` first. **Remove** first simulates the removal and the question names the packages that would go (the first 20, then how many more). The **Updates** view lists every package with an update, libraries too.

# FIRMWARE
When `fwupdmgr` is installed the sidebar has **Firmware**: the devices fwupd can update and the updates their makers publish to the Linux Vendor Firmware Service. **Check for new firmware** runs `fwupdmgr refresh --force`; otherwise the page shows what was last fetched. **Update firmware** asks first, then runs `fwupdmgr update ID --assume-yes --no-reboot-check`; polkit authorises it. It cannot be cancelled. **Do not turn the computer off while it runs.** When the device needs a restart the bar at the bottom says so; Software never restarts the computer itself. Devices that no maker covers are not updated this way.

# FLATPAK
The reads (run with LC_ALL=C so sizes can be parsed):

```text
flatpak remote-ls --app --columns=application,name,description,version,installed-size REMOTE
flatpak list --app --columns=application,name,version
flatpak remote-ls --updates --app --columns=application REMOTE   (optional)
```

Changes: `flatpak install -y -- REMOTE ID`, `flatpak uninstall -y -- ID`, `flatpak update -y [-- ID]`. REMOTE is the first entry of `[flatpak] repositories` in store.toml, default `flathub`. Only one remote is read.

Descriptions, developers, licenses, websites, categories, screenshot addresses and icons of Flathub apps come from Flatpak's appstream data (/var/lib/flatpak/appstream/REMOTE/ARCH/active), read in the background after the list appears. On the first load, if that folder is missing, the store runs `flatpak update --appstream` once (polkit may ask for authorisation), then reads the lists again.

**Screenshots.** Showing the page of a Flathub app that has one fetches it with curl from https://dl.flathub.org/ (no other address is accepted, at most 5 MB) and keeps it in ~/.cache/dkde/store/shots/. This tells Flathub's server which apps you look at. Nothing else is contacted by dkde-store itself except the apk catalog.

# DATA FLOW
```text
 sidebar view + search words + "Show libraries and tools"
                  |
 apk / flatpak  --+--> reading commands (no root) --> parsed list --> app list
                                                                        |
 Install / Remove / Update all --> provider command -- apk: sudo (password dialog)
                                                    -- flatpak: polkit (agent)
                                                    --> Output pane --> lists read again
```

The lists are read once when the window opens and again after every change; a change or request made while a read is running causes one more read afterwards. There is no refresh button. The lists are read with `--no-cache`, which does not write apk's stored index; installing and updating refresh it (`-U`). Flatpak's own commands update their metadata when flatpak chooses.

# EXIT STATUS
0
: Normal exit, and after **--help** or **--version**.

2
: Unknown option.

Other non-zero
: The application framework could not start (for example no display). A failed install or removal is not an exit status: it is shown in the window.

# ENVIRONMENT
DKDE_STORE_SAMPLE
: When set to anything, show a made-up list of sample apps instead of reading any package manager (to look at the window; install buttons then run the real provider commands for those fake IDs, so do not click them).

DKDE_STORE_SEARCH
: Test aid: start with this text in the search box.

DKDE_STORE_SELECT
: Test aid: after the first list, select the first listed app whose ID contains this text.

DKDE_STORE_ACTION
: Test aid, with DKDE_STORE_SELECT: also press that app's Install/Remove button (this really installs or removes: use only in a throwaway system).

DKDE_STORE_FIRMWARE
: Test aid: open the Firmware page.

DKDE_STORE_FIRMWARE_UPDATE
: Test aid: ask about the first firmware update, as its button does.

DKDE_STORE_OUTPUT
: Test aid: when set, start maximised with the Output pane open.

DKDE_LOG, DKDE_LOG_FILE
: Logging as for every DKDE program; DKDE_LOG=debug shows each command and its error text (see dkde-help(1)).

PATH
: `sh`, `mv`, `rm`, `apk`, `apt-get`, `apt-cache`, `dpkg-query`, `awk`, `zcat`, `fwupdmgr`, `flatpak`, `curl`, `cat`, `sudo` and `env` are looked up in PATH.

# FILES
~/.config/dkde/store.toml
: Optional. Repositories to use instead of the system's, per source; and `[view] freedom`, which the program writes when you change the free/non-free drop-down. No default copy is installed.

~/.config/dkde/dkde.toml
: Shared appearance (dark mode, accent colour, font); see dkde.toml(5).

/etc/apk/repositories
: apk's own repository list, read for the catalog locations when store.toml names none.

/var/lib/flatpak/appstream/
: Flatpak's appstream data (descriptions, icons, screenshot addresses).

~/.cache/dkde/store/shots/
: Fetched screenshots. Safe to delete.

$XDG_DATA_DIRS/dkde/style.css
: The stylesheet shared by every DKDE program. Anything in it can be overridden in ~/.config/dkde/style.css.

# CONFIGURATION
store.toml is read each time the lists are read and each time a change is made, so an edit takes effect at the next read (after the next install or removal, or on reopening the window). A missing or unreadable file means "the system's own".

```toml
[apk]
repositories = ["http://host:8080/x86_64/Packages.adb"]

[flatpak]
repositories = ["flathub"]
```

| Key | Type | Default | Meaning |
|---|---|---|---|
| apk.repositories | array of strings | empty: /etc/apk/repositories | Repository index addresses passed to apk as `--repository ADDRESS` for reading and for add and upgrade. A value ending in Packages.adb also names where catalog.json is looked for. |
| apk.require-signed-catalog | boolean | false | Ignore a `catalog.json` that has no `catalog.json.sig` signed by a key in /etc/apk/keys (a wrong signature is always ignored). |
| flatpak.repositories | array of strings | `["flathub"]` | Only the first entry is used: the Flatpak remote to list and install from. |

Unknown tables and keys are ignored. The value types are not otherwise validated by the store; apk and flatpak reject an address they do not understand and the message is shown under "Could not read the whole list".

# EXAMPLES
Open the store:

    dkde-store

Use your own apk repository (for example a local mirror) before opening the store:

    mkdir -p ~/.config/dkde
    printf '[apk]\nrepositories = ["http://192.168.1.10:8080/x86_64/Packages.adb"]\n' >> ~/.config/dkde/store.toml

(The line appends to an existing file; edit the file by hand if it already has an `[apk]` table.)

Look at the window without a package manager, in a safe way:

    DKDE_STORE_SAMPLE=1 dkde-store

Find out why an install failed: click **Output** at the bottom of the window, or start with `DKDE_LOG=debug dkde-store` and read the log.

# DIAGNOSTICS
No package manager found. Software needs apk, apt or Flatpak.
: No apk, apt or flatpak is on PATH. Install one, or use your distribution's own software tool.

Could not read the whole list: REASON
: A reading command failed (not the optional ones). REASON is the tool's last message line: a repository that cannot be reached, a bad index, a missing signature. The list shows what could be read. Check with the same command in a terminal (see Output).

Could not install NAME / Could not remove NAME / Could not update all updates
: The change failed; the dialog holds the tool's message. Common causes: wrong sudo password (three tries), no network, a dependency conflict, the app is in use. Nothing is retried automatically; fix the cause and press the button again. A partial apk transaction is apk's to roll back; check Output.

the apk catalog is not what was expected / the package list is not what was expected
: Logged as a warning (DKDE_LOG=warn); the JSON could not be read. The affected list stays empty.

# SECURITY CONSIDERATIONS
Only the apk package-changing commands run as root, through sudo, and only when you press a button; the package name comes from the repository's list and is passed as one argument (never through a shell). A catalog from a repository is only used for names, summaries, categories and icons. store.toml is a per-user file: it chooses the repository that a root `apk add` is told to use, so keep it writable only by you (apk still checks package signatures with its own keys). Flatpak changes are authorised by polkit, not by this program. Descriptions and names displayed come from repositories and are untrusted text.

# CONCURRENCY AND ATOMICITY
One change at a time; the install buttons are disabled during it. Closing the window while a read is running stops the commands it started; closing during a change hides the window until the change has ended (see DESCRIPTION). Running two stores at once, or a store beside `apk` in a terminal, is allowed, but apk's own database lock may make one of them fail with a message in Output.

# COMPATIBILITY
Linux with GTK 4 on Wayland or X11. apk 3 (the JSON query format) is required for the apk provider; the interface was developed with apk-tools 3.0.11 (per docs/appstore.md). Flatpak: any version with `remote-ls --columns`. apt needs apt-get, apt-cache and dpkg-query. Other package systems (pacman, dnf) are not supported: a provider for them would need adding to the program.

# LIMITATIONS
- No ratings, reviews or per-app permissions; no Snap or AppImage support. One screenshot, for Flathub apps only.
- Flatpak: only one remote is read; no long descriptions until appstream data is downloaded; categories are guessed.
- apk: no catalog means a guessed, possibly noisy list; no changing of repository keys.
- No progress percentage. If one source fails or is cancelled, the later sources are not updated.
- The lists are not refreshed while idle.

# TROUBLESHOOTING
The list is empty
: Check the status line and Output. Run `apk --available query --format json '*'` or `flatpak remote-ls --app` in a terminal. Check store.toml.

Flatpak apps have no icons or descriptions
: Appstream data was not fetched. Run `flatpak update --appstream` and reopen Software.

Install asks for a password every time
: This is sudo's setting; password is not stored.

# SEE ALSO
dkde-settings(1), dkde-tasks(1), dkde-polkit(1), dkde-help(1)

# AUTHOR
DKDE contributors.

# COPYRIGHT
Copyright DKDE contributors. SPDX-License-Identifier: GPL-2.0-or-later

# AVAILABILITY
Source code: https://github.com/BearzRobotics/dkde

Releases: https://github.com/BearzRobotics/dkde/releases

Issue tracker: https://github.com/BearzRobotics/dkde/issues

# VERSION
This manual describes dkde-store as of DKDE 0.3.9-rc32 (with later unreleased changes). The design notes are in docs/appstore.md in the source tree.
