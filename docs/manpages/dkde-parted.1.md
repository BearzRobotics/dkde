% dkde-parted(1) Version 0.3.9-rc13 | DKDE Manual
% DKDE contributors
% 2026-12-13

# NAME
dkde-parted - partition manager: view disks, create partition tables and partitions, format, resize, label, mount and check (GParted-style), also on disk image files

# SYNOPSIS
dkde-parted [-h | --help] [-V | --version]

dkde-parted [IMAGE...]

dkde-parted --selftest IMAGE

# WARNING
**dkde-parted can destroy all data on a disk.** Creating a partition table, deleting, formatting, erasing or shrinking a partition cannot be undone, and a power cut or a wrong choice during Apply can leave a disk unreadable. Back up first. Check the disk's name, model and size in the Apply question before pressing **Apply**. If you only want to learn the program, use a disk image file (see IMAGES) or a spare disk you do not care about, never your only copy of anything.

# DESCRIPTION
dkde-parted shows the disks of the computer and what is on them, and changes them the way GParted does. Use it to prepare a new drive or USB stick, to split a disk, to format a partition, to make a partition bigger or smaller, to change a filesystem label or a partition flag (for example `esp`), to mount or unmount a partition, to run a read-only filesystem check, or to try all of these on a disk image file without risk to a real disk. Inspecting disks needs no administrator rights.

The window has a toolbar (Rescan, New table, New partition, Delete, Resize, Format and a **More** menu), a disk chooser at the top right ("/dev/sda  (931.5 GiB)"; image files are listed as "NAME  (image, SIZE)"), a coloured **size bar** drawing the partitions and free space of the chosen disk (click a part of it to select that row), and a table with the columns Partition, File system, Mount point, Label, Size, Used, Unused and Flags. Free space ("unallocated") is a row of its own and is where New partition works. A red notice at the top names any program that is missing (parted, lsblk, losetup, sudo) and the package that has it.

It does not link a partitioning library. It reads the system with `lsblk -J -b -o ...` (a second try without the usage columns FSUSED and FSAVAIL for old lsblk) and for image files with `parted -m -s IMAGE unit B print`, and it changes things only by running `parted`, the `mkfs.*` programs, `wipefs`, `mount`, `umount`, `losetup` and the filesystem checkers and resizers. A filesystem is offered only if its tools are installed (the **Filesystems** entry lists what is missing and the package to install). `/usr/local/sbin`, `/usr/sbin` and `/sbin` are appended to PATH for these programs.

## How changes are made: queue, then Apply
Most actions are not run when you choose them. They are put in a **pending operations** list shown under the table ("Pending operations (nothing changes until you Apply)") and the window shows the predicted layout, so the next operation sees the earlier ones. Queued: New table, New partition (and the format chosen with it), Delete, Format, Resize, Label, Flag, Erase. You can **Undo last**, **Clear all**, or **Show commands** (the exact shell commands, marked "# as administrator" where they need root) before **Apply N operations**.

Pressing Apply asks "Apply the pending operations?" listing the operations, the device, model and size of each disk and "These changes cannot be undone. Make sure you have a backup of anything important on these disks." Only **Apply** in that question starts work. Then:

1. The disks are read again; if a disk is no longer there, changed since it was read (size, table, model, serial, partitions, filesystems and labels are compared), or has become busy (this re-read is made for real disks; for images only the refusals above are re-checked), nothing is applied ("Nothing was applied: ..." and the lists are re-read; the queue is dropped).
2. One shell script is built with `set -e` from all the commands, in order, and runs once. If any step needs administrator rights the whole script runs as administrator (see below). It begins with a guard check run as root that stops everything if the device is not the disk that was read (size, partition-table UUID or serial differ) or is now in use (mounted, or has devices other than disk or partition stacked on it, such as encryption or LVM), or, for an image, is attached to a loop device.
3. A failed step stops the script; earlier steps are not rolled back ("Earlier steps may already have been applied. The layout shown has been re-read from the disks.").

Once started, an Apply **cannot be cancelled**. A pulsing bar shows that work goes on. Rescanning (Rescan, or any change of disks) drops queued operations ("The disks were read again, so the queued operations were dropped.").

Not queued, but run at once: **New image**, **Open image**, **Mount**, **Unmount** and **Check**. Mount, Unmount and Check are disabled while operations are pending.

# ACTIONS
All except Rescan, Open image, New image and Filesystems apply to the selected disk or partition.

| Action | What it does | Command (shortened) |
|---|---|---|
| Rescan | Read the disks and images again. | lsblk, parted -m |
| New table | Replace the partition table (GPT "modern, recommended" or MBR "old BIOS, DOS"). **Every partition on the disk becomes inaccessible.** Data is not wiped but is very hard to get back. | `parted -s DEV mklabel gpt|msdos` |
| New partition | In the selected free space: size in MiB (default: all of it, from 1 MiB), optionally formatted at once with a filesystem and label, optionally "Take ownership". Created as `primary`, aligned optimally, on whole MiB. The first MiB and last MiB of the disk are never used. | `parted -s -a optimal DEV mkpart primary STARTMiB ENDMiB` |
| Delete | Remove the partition entry; the data stays on the disk but is no longer reachable. | `parted -s DEV rm N` |
| Format | **Erases all data on the partition.** Choose a filesystem (only those whose mkfs is installed), an optional label, optionally "Take ownership, so that I can write to it". | `mkfs.TYPE [flags] [label] DEV` |
| Resize | Change the end of the partition (the start never moves): New size in MiB, up to its size plus the free space right after it. Shrinking checks and shrinks the filesystem first, then the partition; growing grows the partition, then the filesystem. Refused when the filesystem cannot be resized in that direction (for example xfs cannot shrink, F2FS only grows, an unrecognised filesystem cannot be shrunk). **Shrinking is the riskiest operation: back up.** | `resize2fs`, `ntfsresize`, `btrfs filesystem resize`, `fatresize`, `xfs_growfs`, ... then `parted resizepart` |
| Label | Change the filesystem label (only if a labelling tool is known for that filesystem). | `e2label`, `btrfs filesystem label`, `fatlabel`, `ntfslabel`, `xfs_admin -L`, ... |
| Flag | Turn a flag on or off: boot, esp, bios_grub, msftdata, swap, lvm, raid, hidden. | `parted -s DEV set N FLAG on|off` |
| Erase | Remove the filesystem, RAID, LVM and swap signatures from the partition (the partition stays). **Data becomes unreachable.** | `wipefs -a DEV` |
| New image | Create a sparse disk image file (it uses disk space only as data is written): full path (default ~/disk.img), size 1 to 4194304 MiB (default 1024), table GPT, MBR or none. Run at once; no administrator rights. A path that already has content, a device or a symlink is refused ("PATH already exists: choose a name that is not in use", shown as the failed operation); an existing empty regular file is filled. | `truncate -s SIZE FILE && parted -s FILE mklabel KIND` |
| Open image | Choose an existing image file to add to the list (this session only). | `parted -m -s FILE unit B print` |
| Mount | Mount the partition at a folder (default /mnt/LABEL or /mnt/NAME, created if missing). Needs a recognised filesystem; not available for images or when it is already mounted. Administrator rights. | `mkdir -p DIR && mount DEV DIR` |
| Unmount | Unmount a mounted partition (not on the system disk). Administrator rights. | `umount DEV` |
| Check | A **read-only** filesystem check of an unmounted partition, as administrator; "The check found no problems." when the checker returns 0. | `e2fsck -n`, `btrfs check --readonly`, `xfs_repair -n`, `fsck.vfat -n`, `fsck.exfat -n`, `ntfsfix -n`, `fsck.f2fs --dry-run`, `jfs_fsck -n`, `reiserfsck --check`, `fsck.hfsplus -n` |
| Filesystems | List which filesystems can be created or resized with the tools now installed, and the package for the missing ones. | |
| Log | Show ~/.local/state/dkde/parted.log. | |

Filesystems known (create / label / resize): ext2, ext3, ext4, btrfs, xfs, FAT32, FAT16, exFAT, NTFS, F2FS, JFS, ReiserFS, NILFS2, UDF, HFS+ and swap; not every tool exists for every filesystem (the Filesystems dialog is authoritative for this machine). "Take ownership" is offered for filesystems that keep a file owner (ext2/3/4, btrfs, xfs, F2FS, JFS, ReiserFS, NILFS2) and gives the new top folder to the user who started the program (the SUDO_UID and SUDO_GID user when started with sudo); it is on by default for removable drives. FAT, exFAT and NTFS keep no owner, so none is needed.

# WHAT IS REFUSED
A disk is read-only to the program, with the reason shown in the status line and the buttons that would change it switched off, when:

- it is read-only ("This disk is read-only.");
- it holds the running system: something of `/`, `/boot`, `/boot/efi`, `/usr`, `/var`, `/home` or `[SWAP]` is on it ("This disk holds your running system, so it cannot be changed here.");
- a partition of it is mounted ("A partition of this disk is mounted. Unmount it first.");
- it is in use by encryption, LVM, RAID or a storage pool (btrfs or ZFS) ("This disk is in use by encryption, LVM, RAID or a storage pool. Close that first.").

Applying re-checks these just before running (see the Apply steps). Resize also refuses when the filesystem tool is missing or the direction is not supported.

# IMAGES
A disk image is an ordinary file that contains a disk, so experiments are harmless to real disks. Create one with **New image** (or `truncate -s 1G disk.img`), or give it on the command line. Images behave like disks in the list, with these differences: a new table, new partition, delete and flag on an image **you may write to** run without administrator rights, whereas format, label, erase, check and resizing a partition that holds a filesystem attach the image to a loop device (detached again when the step ends, also when it fails) and so need them (an image owned by another user needs them for everything); the guard at Apply only checks that the image is not attached to a loop device; images cannot be mounted; the list of images is kept only for the session.

**All testing of dkde-parted is done on image files, never on a real disk.** The self-test below works only on an image it creates itself, refuses any existing path, and deletes it at the end.

# OPTIONS
-h, --help
: Print help to standard output and exit 0.

-V, --version
: Print "dkde-parted VERSION" to standard output and exit 0.

--selftest IMAGE
: Run the program's own test of its command generation without a window, then exit. It must be the first argument followed by the image path. As root (it needs loop devices; run it with sudo on a machine where that is safe) it creates the **new** file IMAGE (768 MiB, GPT, mode 0600; an existing file, device or link, even a broken one, is refused and left alone), and for each filesystem whose mkfs is installed it creates a 64 MiB partition, formats it with the label "dkdetest", checks it, relabels it "renamed", grows it to 96 MiB and deletes it, reading the table back after each step. It prints `pass` or `FAIL` for every step, "N filesystems tested, M steps failed.", skipped filesystems with the missing tool and package, and finally removes the image. It never touches any disk other than the image file. Without a following IMAGE argument the option is ignored and the window opens.

Operands: see below. Unknown options are rejected: `dkde-parted: unknown option 'X'` and `Try 'dkde-parted --help'.` on standard error, status 2.

# OPERANDS
IMAGE
: An absolute path (beginning with `/`) of a disk image file to list at start-up. Several may be given. Operands that do not begin with `/` are ignored without a message. A path that is not an ordinary file (a device such as */dev/sda*, a folder, a pipe) is refused with a line in the log: real disks are listed by themselves, with the checks real disks get (mounted file systems, the running system's own disk), which an image does not have. A path that is not a readable disk image shows as an image with no recognised table.

# EXIT STATUS
0
: Normal exit of the window; `--help`, `--version`; **--selftest** with every step passed.

1
: **--selftest**: at least one step failed, or no filesystem could be tested (no mkfs tool installed).

2
: Unknown option; **--selftest** not run as root ("The self-test needs administrator rights (it attaches loop devices). Run it with sudo.") or the image could not be created or already exists ("Cannot create IMAGE. Give a file name that does not exist yet, in a folder you can write to.").

A failed operation in the window is shown in a dialog ("The operations failed", "The operation failed") and is not an exit status.

# ENVIRONMENT
PATH
: Searched for parted, lsblk, losetup, mkfs.*, the checkers and sudo. `/usr/local/sbin:/usr/sbin:/sbin` is appended for the program and its children.

SUDO_UID, SUDO_GID
: If the program runs as root, the account named by these receives ownership of new filesystems when "Take ownership" is ticked.

DKDE_LOG, DKDE_LOG_FILE
: Logging, as for every DKDE program (see dkde-help(1)). Applied operations are also logged at info level, failures at warning.

# FILES
~/.local/state/dkde/parted.log
: The record of changes. For every Apply: the tag APPLY with the commands, then DONE, FAILED, CANCELLED or NOT APPLIED with the message, each with a date. Only the last 200 KiB are kept. It is written atomically. Shown by **More, Log**.

~/.config/dkde/dkde.toml
: Shared appearance (dark mode, accent colour, font); see dkde.toml(5).

$XDG_DATA_DIRS/dkde/style.css
: The stylesheet shared by every DKDE program. Anything in it can be overridden in ~/.config/dkde/style.css.

There is no parted-specific configuration file.

# EXAMPLES
All examples use an image file, so no real disk is touched.

Make a practice disk and open it:

    truncate -s 2G /home/USER/practice.img
    dkde-parted /home/USER/practice.img

(replace USER with your own account name). Inside, choose the image in the disk chooser, **New table** (GPT), select the free space, **New partition**, **Format**, then **Apply**. Nothing outside the file changes.

Run the program's self-test on a scratch file that does not exist yet (needs root; the file is created and deleted by the test):

    sudo dkde-parted --selftest /var/tmp/dkde-selftest.img

Look at disks without being able to change anything: simply do not press Apply; inspection needs no password.

# DIAGNOSTICS
lsblk is missing or failed, so the disks cannot be listed.
: Install util-linux; the program needs lsblk.

Nothing was applied: A disk changed since it was read. / A disk is no longer there. / This disk is read-only. / ... is mounted ...
: The re-check before Apply found the disk different from the one you queued changes for (another drive can take a name while the password is typed). Nothing ran. Read the disks again and queue the changes again.

DEV is not the disk that was read. Nothing was changed. / DEV is now in use. Nothing was changed. / IMAGE is attached to a loop device. Detach it first. Nothing was changed.
: The guard script, run as root, refused (`losetup -d` the image, or unmount, and queue again).

The operations failed
: A command in the script failed; the dialog shows the message (the last 700 bytes). Earlier steps may have run. The log has the details. Re-read the layout in the window before doing anything else.

Cancelled. Nothing was applied.
: The password dialog was cancelled before any change.

Give a full file path, such as /home/you/disk.img. / Give a full folder path, such as /mnt/data.
: The path must begin with `/`.

There is no checker for this filesystem. / No mkfs tools are installed. Press Filesystems to see what to install. / This filesystem cannot be resized here. / xfs cannot be shrunk. / F2FS can only grow.
: Install the tool named by the Filesystems dialog, or choose another action.

Some operation cannot be turned into commands.
: A queued operation no longer fits the predicted layout (for example the partition number is gone). Clear all and queue again.

# SECURITY CONSIDERATIONS
Changes run as root through sudo, asked for with the password dialog shared by the DKDE tools (the password goes only to sudo's standard input); sudo's own rules apply. Device paths, labels and mount folders are quoted for the shell. dkde-parted does not run anything for an unmounted or hostile filesystem except the standard tools (mkfs, checkers, resizers, mount); mounting an untrusted filesystem can expose kernel filesystem-driver bugs.

# CONCURRENCY AND ATOMICITY
There is no transaction: an Apply is one shell script that stops at the first failure, and the steps already done stay done. Do not partition a disk with another tool at the same time; the guard re-checks the disk only once, just before the first change. Closing the window while a command runs stops the program's child process; the administrator script keeps its own life (not verified).

# COMPATIBILITY
Linux with GTK 4. Requires `lsblk` and `parted`; `losetup` for images and for formatting or resizing inside them; `sudo` for changes. Partition tables supported: GPT and MBR (msdos). On an MBR disk, deleting a logical partition renumbers the logical partitions after it (as the kernel does), and the queue follows: a later step on "partition 6" means the partition that has number 6 at that point of the queue. The start of a partition is read from **lsblk**, which counts 512-byte units whatever the disk's sector size, and is converted. New partitions are always created "primary": MBR disks are therefore limited to four, and no extended or logical partitions are made. Sector size is read from lsblk (LOG-SEC). Alignment is 1 MiB.

# LIMITATIONS
- No LVM, RAID, LUKS or ZFS management; such disks are refused.
- No moving of partitions, no copying, no data-recovery, no disk cloning; resize keeps the start fixed.
- No cancel once Apply has started.
- Mount and Check act on the disk at once and are not part of the queue.
- Mount points are not saved to /etc/fstab.
- New image refuses a path that already has content, a device or a symlink; only an existing empty regular file is filled (see Actions).
- Partition names (GPT names) are not set.

# TROUBLESHOOTING
A disk or partition cannot be changed
: Read the status line: it names the reason (mounted, system disk, in use). Unmount with **Unmount**, then try again.

A mkfs entry is missing from Format
: Press **Filesystems** to see which package to install.

An image is not shown
: Give an absolute path; a file that parted cannot read is shown without a table.

After Apply the layout looks old
: Press **Rescan**; the kernel may not have re-read the table because a partition is in use. Reboot if so.

# SEE ALSO
dkde-files(1), dkde-settings(1), dkde-tasks(1), dkde-help(1), parted(8), lsblk(8), losetup(8), wipefs(8)

# AUTHOR
DKDE contributors.

# COPYRIGHT
Copyright DKDE contributors. SPDX-License-Identifier: GPL-2.0-or-later

# AVAILABILITY
Source code: https://github.com/BearzRobotics/dkde

Releases: https://github.com/BearzRobotics/dkde/releases

Issue tracker: https://github.com/BearzRobotics/dkde/issues

# VERSION
This manual describes dkde-parted as of DKDE 0.3.9-rc13 (with later unreleased changes).
