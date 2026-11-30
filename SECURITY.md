# Security policy

dkde is early software (0.x). Please treat it accordingly, and read the notes
below before running it on a machine you care about.

## Reporting a vulnerability

Please report security problems **privately**, not in a public issue. Use
GitHub's "Report a vulnerability" button on the Security tab of this
repository (private vulnerability reporting). If that is unavailable, open an
issue that says only that you have a security report and how to reach you,
without any details.

I will acknowledge a report as soon as I can, and fix confirmed problems
before they are discussed in public. There is no bug bounty.

## What is security-relevant here

Reports about any of these are the most valuable.

- **The administrator-password dialog** (`common.elevate`). dkde's own tools
  ask for your password in this dialog and run the command through `sudo`. A
  command is first tried with `sudo -k -n` and only its own input, so under
  `NOPASSWD` no password is sent. When sudo asks for one, `sudo -S -k -v` checks
  it with nothing else on standard input, and only then is the command run with
  the password ahead of its input. The password is never put on a command line,
  in the environment or in a file. One case is not covered, for commands without
  input of their own: an authentication module that lets you in without reading
  the password, with a sudo that does not try that module under `-n`.
- **The padlock.** Pages with a padlock keep the password in the program's
  memory while unlocked: until you lock it, until 5 minutes after the last
  action (`unlock-minutes` in `dkde.toml`, up to 24 hours), or, with
  `unlock-minutes = 0`, until the program exits.
- **Wiping.** dkde overwrites its own copies of a password when it is done with
  them. It cannot do the same for copies held by GTK's entry widget, by D-Bus,
  by `sudo` or by PAM, and does not claim that no copy is left in memory or swap.
- **Scripts run as administrator.** The account scripts receive what you type as
  positional parameters or on standard input. dkde-parted instead builds the
  text of its script, with values such as filesystem labels and image paths
  shell-quoted into it, so its quoting (`src/parted`) is security-relevant.
- **dkde-parted** writes partition tables and filesystems.
- **The polkit agent** (`dkde-polkit` and `dkde-polkit-ui`) is for other
  programs that use polkit. The session scripts start it where `pkexec` is
  installed. It passes your password to polkit's own helper.
- **The login screen** (`dkde-greeter`) talks to greetd over its socket and
  sends it the password.
- **The compositor and window managers**, including the lock screen and what
  sandboxed applications may do.
- **Session services.** Notifications and the system tray use the user's
  session D-Bus and trust the applications on it, as other desktops do.

## Known limits

- Bluetooth pairing cannot handle devices that need a PIN typed or confirmed.
- Under X11, any program in the session can read input and capture the screen.

## Supported versions

Only the latest release and the latest commit on the default branch.
