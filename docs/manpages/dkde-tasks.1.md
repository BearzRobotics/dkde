% dkde-tasks(1) Version 0.3.9-rc31 | DKDE Manual
% DKDE contributors
% 2026-12-13

# NAME
dkde-tasks - task manager: processes, performance, startup apps, users, services, security (AppArmor, SELinux) and firewall

# SYNOPSIS
dkde-tasks [-h | --help] [-V | --version]

dkde-tasks [--page PAGE] [--resource NAME]

# DESCRIPTION
dkde-tasks is the task manager (also: process viewer, system monitor, task list, kill a program, services, firewall, autostart). It is laid out like the Windows 11 one: a rail of pages on the left (the menu button above it shows or hides their names), Settings at the bottom. Everything it shows is read from /proc and /sys, or asked of the service manager; nothing is estimated. It changes the system only when you press a button, and asks for the administrator password (its own dialog, then sudo) before touching what you do not own.

Only one Task Manager runs at a time: starting it again (Ctrl+Shift+Esc in a DKDE session) brings the open one forward, on the page asked for. Set DKDE_TASKS_NEW to start another.

```text
+------+---------------------------------------------+
| rail | search (Processes page only)                |
|      +---------------------------------------------+
| Proc | command bar: Run new task, End task, View   |
| Perf +---------------------------------------------+
| Start|                                             |
| Users|   the page                                  |
| Serv.|                                             |
| Sec. |   (Security and Firewall only appear when   |
| Fire.|    AppArmor/SELinux or a firewall is found) |
|      |                                             |
| Sett.|                                             |
+------+---------------------------------------------+
```

The init system is detected from /proc/1/comm (systemd or dinit; a plain "init" is resolved by /run/systemd/system, /run/dinitctl or /etc/dinit.d). With neither, the Services page says "No service manager this page knows (systemd or dinit) runs on this system." OpenRC is not supported (not verified beyond the absence of any OpenRC code).

# CONVENTIONS
Bold represents literal commands, options, and keywords.
Uppercase placeholders represent values supplied by the user.
[item] means optional; a | b means alternatives.

# OPTIONS
-h, --help
: Print help to standard output and exit 0.

-V, --version
: Print the version to standard output and exit 0.

--page PAGE
: Open on this page: **processes**, **performance**, **startup**, **users**, **services**, **security**, **firewall** or **settings**. **--tab PAGE** is an older name for it. Give the value as a separate argument. An unknown name is ignored; naming **security** or **firewall** when the page does not exist on this machine leaves the current page. **details** is the old name of the Processes page and opens it. The form `--page=PAGE` is refused ("unknown option", exit status 2).

--resource NAME
: Open the Performance page on this resource: **cpu**, **memory**, or a device name such as **sda**, **eth0** or **card0**. It always starts a new window (it does not hand over to an open one).

Any other option: `dkde-tasks: unknown option 'X'` and `Try 'dkde-tasks --help'.` on standard error, status 2. There are no operands.

The options of the programs Task Manager runs (for example for the firewall, **systemctl** or **dinitctl**) are those tools' own and are never read from this program's command line.

# KEYS
F5
: Update the figures now.

Delete
: End the selected task (not while typing in the search box).

Ctrl+F or Ctrl+E
: Search processes (Processes page).

Ctrl+1 ... Ctrl+7
: Show the page at that place in the rail (from the top); a number beyond the last rail page shows Settings.

Ctrl+Shift+Esc
: Open or raise Task Manager. This is a desktop shortcut of the session, not of this window.

# PAGES
## Processes (--page processes)
What runs, grouped as in Windows: **Apps** (programs with a menu entry, each one row; the arrow opens its helper processes), **Background processes** (yours) and **System processes** (other users' and the kernel's). The column titles carry the totals: the whole machine's CPU and memory use, the disk throughput and the busiest GPU. View chooses the grouping: by type, as a tree of which process started which, or one flat list; and which columns show (right-clicking a column title does the same). The search in the title bar finds a process by name, command line, app, user, service or PID.

CPU is the share of the whole machine, so all processes add up to the total. Memory is the process's own (private) memory: anonymous and shared-memory pages, not the libraries it shares with others. GPU is the busiest engine's share, from the kernel's per-client figures (fdinfo); its memory is what the process holds on the GPU.

## Performance (--page performance)
CPU (with the average speed of all logical processors, the temperature, and one graph per logical processor), memory, each disk, network adapter and GPU. A GPU's utilization comes from the driver (amdgpu), from the programs using it (i915, xe, nouveau, panfrost and others), or from **nvidia-smi**; a driver that reports none of these shows a dash rather than a made-up line. Where the CPU tells no base speed (AMD), the highest speed is shown and named so. Double-clicking a graph shows the graphs alone; double-click again for the rest.

## Startup apps (--page startup)
What starts when you sign in: the freedesktop autostart entries (~/.config/autostart, /etc/xdg/autostart), which dkde-panel starts at the beginning of the session whatever the init system; your user services (systemd --user, or a dinit user instance); and the lines of the labwc autostart script (shown only: edit the script to change them). **Add** starts an app, or any command, at sign-in (a typed command runs as typed: its % signs are escaped, as the desktop entry format requires); **Remove** deletes one you added. Disabling a system entry writes a copy into ~/.config/autostart with Hidden=true, so the system's file is never changed. The last start-up times come from systemd-analyze where there is one.

## Users (--page users)
Who is signed in (loginctl) and what each user's processes use together. **Sign out** ends the user's session; signing out another user needs the administrator password.

## Details menu (Processes page)
The **Details** button beside **View** chooses how much each process shows, as radio items: **Basic** (the default: name, PID, status, CPU, memory, disk, GPU), **Standard** (adds user name and threads), **Detailed** (adds priority, CPU time, start time and command line) and **Everything** (every column: also GPU memory, swap, disk read and written, service and elevated). **View**, **Columns** still turns single columns on and off; when the columns match no level none of the radio items is selected. **View**, **One flat list** shows every process in one list. The choice is remembered. There is no separate Details page any more: **--page details** and a **start-page** of details open Processes.

## Services (--page services)
The system's services and your own, from systemd (systemctl) or dinit (dinitctl): state, how each starts, and the process running it. The list under systemd can also show **Timers** and **Sockets**. **Enable** makes one start at start-up, **Disable** not (it can still be started by hand); systemd services can also be masked, so nothing can start them. **Logs** shows what the service wrote: journalctl for systemd, the log buffer (dinitctl catlog) or the service's logfile for dinit. The row's menu adds **Dependencies…** and **Needed by…** (systemd), **Show definition…** (the unit as systemd sees it, or dinit's service file), **Edit (override)…**, **Revert to the packaged definition** (it asks first: every override of the unit is deleted, hand-written ones too) and **Reset failed state**. An override is a drop-in file next to the unit (what **systemctl edit** writes), so the package's own file is never touched; saving it reloads systemd, and saving it empty removes it. For dinit, editing changes the service file itself (a copy of the original is kept once); the new file is written beside it and moved into place, so a failure or a power cut leaves the old one whole. **Reload units** makes systemd read the unit files again (daemon-reload), **Reset failed** clears every failed state. Changing a system service needs the administrator password; with dinit, so does reading the state of system services (**Show states…**).

## Security (--page security)
Only where the kernel runs **AppArmor** or **SELinux** (the page is not in the list otherwise). **Load…** reads the state; reading the profiles and the log of refused actions needs the administrator password, as does every change. **Recent refusals** lists what the kernel and the audit log say was refused, repeats collapsed, and selecting one tells it in words: which program tried what to which file, as which profile or domain, and whether it was only logged (complain or permissive mode). **Allow…** then shows the rule or policy module that would allow it and, once you confirm, installs it. For an AppArmor child profile or hat (**parent//child**) no rule is offered: the added file is read by the parent only, so use **Edit profile…**.

AppArmor: the profiles with their mode and processes (**aa-status --json**); **Enforce**, **Complain** and **Disable** change the selected profile; **Edit profile…** shows its file, and saving checks that it parses, keeps the first original under /var/lib/dkde/backups/apparmor and reloads it; **New profile…** starts a profile for a program in complain mode (**aa-autodep**); **Allow…** adds the rule to the profile's local override file (/etc/apparmor.d/local/NAME) and reloads the profile, and says when the profile does not include that file.

SELinux: whether it enforces (**getenforce**), **Make permissive** or **Make enforcing** for the running system, **At boot…** for /etc/selinux/config (the old file is kept once), **Relabel at next boot**, and the settings (**getsebool**), which **Turn on** and **Turn off** change permanently. **Allow…** builds a policy module from the refusal with **audit2allow** (the rules are shown first) and installs it with **semodule**, under a name of its own (**dkde_**…), so allowing one thing never takes back an earlier one; **Make domain permissive** (**semanage permissive**) relaxes only that program. The **Policy modules** tab lists, removes, disables and enables modules; **Ports** lists the port labels set on this machine and adds or removes them (**semanage port**); **File labels** shows a path's label, puts the default back (**restorecon**) or gives a folder a label permanently (**semanage fcontext**). Names, paths and types are checked before anything runs and reach the tools as arguments or on standard input, never as shell text.

## Firewall (--page firewall)
Backends, in the order used when none is running: **firewalld**, **nftables**, then the fallbacks **ufw** and **iptables**; a running firewalld or ufw is used first. Nothing needs the command line. **firewalld**: the zones and what each opens (services, ports, custom rules), readable without a password; **Add rule…** adds a service from firewalld's list or a port, **Remove** takes the selected one away after asking (changes are made permanent and reloaded), and **Turn off/on** stops or starts the daemon. **ufw**: the numbered rules in plain words, the default for incoming and outgoing traffic, **Add rule…** (allow, block, reject or rate-limit; direction; TCP, UDP or either; port, list or range; source address) and **Remove**. Ports and addresses are checked before anything runs and are passed to the tool as arguments, never as shell text. **nftables** and **iptables**: every chain with its rules in plain words (allow, drop, reject, jump; ports, addresses, interfaces, connection state), **Add rule…** to a chosen chain (allow, drop or reject; TCP, UDP or either; port, list or range; source address), **Remove**, **Policy: allow** and **Policy: drop** for a base chain, and **Save for restart**, which writes the rules where the system loads them at boot (/etc/nftables.conf, or iptables' rule files, or netfilter-persistent where it is installed; a dated copy of the old file is first kept in /var/lib/dkde/backups/firewall). Chains that firewalld or ufw created are shown read-only, since their manager would put them back. The **Raw ruleset** tab shows the rules as the tool prints them. When both ufw and firewalld are on, the page warns that they can undo each other. Reading ufw and nftables and every change need the administrator password.

## What can be done to a process
From the row's menu (right-click): End task (an app ends with its helpers), End process tree, Force quit, Suspend and Resume, Efficiency mode (the lowest CPU priority and idle disk priority), Set priority, Set disk priority, Set processors, Open file location, Go to service, Properties (general facts, open files, environment, memory maps, limits) and Copy. Lowering your own programs' priority is always allowed; raising it, or changing another user's program, asks for the administrator password. **Run new task** opens a program, folder or file, optionally as administrator.

## Settings (--page settings)
Real-time update speed, default start page, Firewall backend, Security module (see FILES). The page also reminds you of Ctrl+Shift+Esc.

# EXIT STATUS
0
: Normal exit, and after **--help** or **--version**.

2
: An option was not recognised.

Other non-zero
: The application framework could not start (for example no display); the reason is on standard error.

# ENVIRONMENT
DKDE_TASKS_NEW
: When set (any value), start a separate Task Manager even when one is open.

DKDE_LOG, DKDE_LOG_FILE, DKDE_EXIT_AFTER_MS
: Logging and a test aid, as for every DKDE program.

XDG_RUNTIME_DIR
: Where the hand-over socket is made.

# FILES
~/.config/dkde/tasks.toml
: Group **[tasks]**. **update-speed**: high (every 0.5 s), normal (1 s, default), low (4 s) or paused. **start-page**: processes (default), performance, startup, users, services, security or firewall (settings is not used as a start page). **firewall-backend**: auto (default), firewalld, ufw, nft, iptables or none; **security-module**: auto (default), apparmor, selinux or none; these replace what Task Manager detects, none hides the page, and a change applies at once. **rail-collapsed** (false), **width** (980), **height** (680), **maximized** (false): the size to start at; Task Manager never writes them, and unset the window opens as it was last left (see **[window-memory]** in dkde.toml(5)). The Settings page writes them; other keys are kept.

~/.local/state/dkde/tasks.state
: The columns shown on Processes, their widths, the sort order and the grouping.

~/.config/autostart/
: Your startup apps, and your copies of system entries that you turned off (Hidden=true).

~/.config/dkde/panel.toml
: **[session] startup-apps** = false stops dkde-panel starting the startup apps.

$XDG_RUNTIME_DIR/dkde-tasks.sock
: How a second start reaches the open Task Manager (the line "show PAGE"). It is removed and re-made at start.

/var/lib/dkde/backups
: Copies kept before Task Manager changes a system file as administrator: the first original of a dinit service file (dinit/) or an AppArmor profile (apparmor/) you edit, and dated copies of the firewall rule files you save for restart (firewall/).

$XDG_DATA_DIRS/dkde/style.css
: The stylesheet shared by every DKDE program. Anything in it can be overridden in ~/.config/dkde/style.css.

# EXAMPLES
Open the task manager:

    dkde-tasks

Open on Services, or on the Firewall page:

    dkde-tasks --page services
    dkde-tasks --page firewall

Look at one disk or network adapter:

    dkde-tasks --resource sda
    dkde-tasks --resource eth0

A second window beside the open one:

    DKDE_TASKS_NEW=1 dkde-tasks

# DIAGNOSTICS
dkde-tasks: unknown option 'X'
: Status 2.

Cannot do this to the process / It may already have ended.
: The process vanished before the signal arrived.

Some processes could not be ended
: They belong to another user; ending them needs administrator rights (use End task on the single process, which asks for the password).

The service could not be changed
: systemctl or dinitctl refused; the page shows the tool's message. Wrong password or no sudo permission also end here.

Nothing was shown (log)
: Only administrators and members of the systemd-journal or adm groups may read the system log.

dinit tells the state of system services only to the administrator
: Use **Show states...** and give the password.

# SECURITY CONSIDERATIONS
Reading is done as you. Anything that changes another user's process, a system service, the firewall or the security policy runs through the administrator dialog (sudo; the password is held in this program's memory only, never on a command line, with three attempts per request). The padlock-like dialog is per program. Names, ports, addresses, paths and policy types are validated and passed to tools as separate arguments or on standard input, never as shell text. Destructive acts ask first: ending process 1 or this program's own session, and Force quit. The firewall and the security module can lock you out of the network or of a program: **Policy: drop**, **Turn off**, **Disable** a profile and **Make enforcing** are immediate; remote sessions are at risk. Saving a rule set for restart overwrites /etc/nftables.conf or iptables' rule files (a dated copy of the old file is kept in /var/lib/dkde/backups/firewall).

# LIMITATIONS
- `--page=PAGE` and `--resource=NAME` (equals form) are refused with exit status 2; use a separate argument.
- OpenRC and runit are not supported on the Services page.
- A GPU whose driver reports no utilization shows a dash.
- Per-process GPU figures need the kernel's fdinfo; NVIDIA's own driver reports through nvidia-smi only.
- Not verified here: behaviour on the Security page of a machine with both AppArmor and SELinux; Task Manager was not run for this review.

# SEE ALSO
dkde-panel(1), dkde-help(1), dkde-settings(1), systemctl(1), journalctl(1), dinitctl(8)

# AUTHOR
DKDE contributors.

# COPYRIGHT
Copyright DKDE contributors. SPDX-License-Identifier: GPL-2.0-or-later

# AVAILABILITY
Source code: https://github.com/BearzRobotics/dkde

Releases: https://github.com/BearzRobotics/dkde/releases

Issue tracker: https://github.com/BearzRobotics/dkde/issues

# VERSION
This manual describes dkde-tasks as of DKDE 0.3.9-rc31 (with later unreleased changes).
