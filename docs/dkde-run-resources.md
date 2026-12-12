# What dkde-run costs

Measured 2026-12-12 on the development machine (12 cores, 30 GB), release build (`-Doptimize=ReleaseSafe`),
a 1360x742 picture, `dkde-run --inline PROGRAM` with a stand-in terminal that accepts the pictures. Memory is
PSS (shared pages counted once, divided among the processes that share them); CPU is a share of one core
over 20 seconds after the first 8.

| | an idle calculator | glxgears (30 frames a second) |
|---|---|---|
| processes | 18 | 12 |
| memory, all | about 138 MB | about 136 MB |
| dkde-compositor | 53 MB, 0.6 % | 42 MB, 1.8 % |
| dkde-stream | 2.7 MB, 1.5 % | 6.4 MB, 6.2 % |
| the program | 37 MB, 0.4 % | 23 MB, 0.7 % (+ Xwayland 38 MB, 0.4 %) |
| sound server (pipewire, wireplumber, pipewire-pulse) | about 26 MB, idle | about 26 MB, idle |
| portals, gvfs, at-spi (started by the message bus on demand) | about 17 MB | not started |

So a program run this way costs the program itself, plus about 50 MB for the compositor, 3 to 6 MB for
`dkde-stream`, and about 26 MB for the sound server, with 2 to 8 % of a core to put it on the terminal. For
comparison, `agetty` is 2.8 MB and a dkconsole is 12 to 13 MB. What the terminal spends to decode and draw the
pictures is not in these numbers: the stand-in does not draw them.

Things that are not free:

- **A moving picture** costs about 6 % of a core in `dkde-stream` (converting 30 pictures a second, 4 MB
  each) and the same again in the terminal. A still screen costs almost nothing: `dkde-stream` asks the
  compositor to answer only when the screen changed, and sends one picture every 5 seconds anyway in case the
  terminal dropped it.
- **Shared memory**: each picture travels in a shared-memory segment of 4 MB at this size. `dkde-stream` keeps
  the last 8 and deletes older ones, so at most about 32 MB sit in `/dev/shm` if the terminal never frees them.
- **Sound with unreadable cards**: if some sound cards cannot be opened (the user is not in the `audio` group),
  WirePlumber tries them again and again and uses 15 to 25 % of a core for as long as it runs. When no card at
  all can be opened, `dkde-run` does not start the sound server. See `dkde-run-ubuntu.md` for the groups.

To measure it yourself: start the program with `DKDE_STREAM_STATS=1` for the frame rate and timings (in the
`dkde-run-inline.log` and `.err` files), and use `ps -eo pid,rss,pcpu,comm` or `smem` for the rest.
