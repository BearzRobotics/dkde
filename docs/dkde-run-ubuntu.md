# dkde-run on Ubuntu: webcam, sound and other devices

Ubuntu hands out device access (webcam, sound, GPU) through logind, for the user at the active desktop.
A program started with `dkde-run` from a console (a dkconsole tty, or a text login on a VT) is not that
session, so it can find no webcam, sound card or GPU. The fix is group membership, and it has two steps
that are easy to miss.

## 1. Put the user in the device groups

```
sudo usermod -aG video,audio,render $USER
```

| Group | What it opens |
|---|---|
| `video` | webcams (`/dev/video*`) |
| `audio` | sound cards (`/dev/snd`) |
| `render` | the GPU's render nodes (`/dev/dri/renderD*`) |
| `input` | only for programs that read game controllers or keyboards directly (optional) |

## 2. Log out of everything, then back in (or reboot)

Group membership is fixed when a process starts. Signing in again on the console is **not** enough: the
sound server (PipeWire and WirePlumber) belongs to the *desktop* login's user manager, which keeps the old
groups until your last session ends. Until then the console session sees only a "Dummy Output" and no
microphone, even though the webcam may already work.

Log out of the desktop and every console, then sign in again, or reboot. To check that it took:

```
id                                  # video, audio and render are listed
grep Groups /proc/$(pgrep -u $USER -x pipewire | head -1)/status
                                    # the numbers of audio and video are listed (getent group audio video)
wpctl status                        # real sinks and sources, not only a dummy output
```

`dkde-run` says so when a device exists but cannot be opened:

```
dkde-run: dakota cannot open /dev/video0 (the webcam); its group is video: sudo usermod -aG video dakota, then sign in again.
```

## Inside a session

- **Ctrl+Q** leaves a `dkde-run --inline` session. The program never sees that key.
- **Shift+F8** opens the sound panel (`--inline`): Up/Down choose a device, Left/Right change its volume,
  M mutes, Return makes it the default, Tab switches outputs and inputs, L shows a live level for the chosen
  input (it listens only while the bar is on), Esc closes. The panel also lists the cameras. dkconsole keeps
  Shift+F1 to Shift+F5 for itself, so those keys do not reach the program.
- The panel only lists what the sound server offers. With a dummy output only, fix step 2 first.

## A webcam that disappears

If the kernel log shows `usb ...: device descriptor read/64, error -110` or `unable to enumerate USB
device`, the camera has dropped off the USB bus; no group or setting brings it back. Unplug it for ten
seconds and plug it into a port on the computer itself, not a hub or keyboard. A camera that was cut off
while streaming can lock up, so close a program that is using it before unplugging.

## Other distributions

dkde's own distribution (FenrirOS) puts the first user in these groups when the account is made, and its
seat daemon uses the `video` group, so none of this applies there. On other systems without logind the
same groups are the way to get at the devices.
