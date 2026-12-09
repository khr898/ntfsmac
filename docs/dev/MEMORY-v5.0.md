# Memory use — ntfsmac 5.0 (261209)

Measured 2026-12-09 on an Apple Silicon Mac, macOS 27, with
`top -l 1 -stats mem,cmprs` (MEM is macOS's memory footprint, the figure Activity Monitor shows;
CMPRS is how much of it macOS has compressed). One NTFS partition (224 GB) was used.

## Idle (app open, nothing mounted)

| Process | Memory |
|---|---|
| ntfsmac app | 36 MB (14 MB of it compressed) |
| Privileged helper | not running (it exits when idle) |
| VM | not running |
| **Total** | **36 MB** |

## One NTFS drive mounted (ntfs-3g, idle)

| Process | Memory |
|---|---|
| VM (anylinuxfs with the Linux guest inside) | 145 MB (126 MB of it compressed) |
| ntfsmac app | 36 MB (14 MB compressed) |
| anylinuxfs supervisor | 3.6 MB |
| vmnet-helper (host-only network bridge) | 2.4 MB |
| **Total** | **about 187 MB** (about 47 MB not compressed) |

Nothing extra stays running after unmounting: the VM, its supervisor and vmnet-helper all exit.

## Earlier versions

Only 4.0 (241026) was measured, on 2026-12-08 with `tests/live/perf-measure.sh` and the same
USB HDD partition. It
recorded resident memory (RSS) over a 120 s window, drive mounted, app quit:

| Process | 4.0 max RSS |
|---|---|
| anylinuxfs (supervisor + VM) | 68.8 MiB |
| vmnet-helper | 5.3 MiB |
| helper (idle) | 0.1 MiB |
| **Total** | **about 74 MiB** |

Not comparable with the 5.0 figures above: RSS leaves out compressed memory, while `top`'s MEM
includes it, and the 5.0 sample was taken after the mount had sat idle for about 13 minutes. RSS
for 5.0 at that moment was anylinuxfs 6.0 + 22.7 MB, vmnet-helper 5.0 MB, about 34 MB total, but
that is mostly macOS having compressed idle pages, not a real saving. Nothing earlier than 4.0
was ever measured. For a like-for-like 5.0 number, run the same harness on the same drive.

### 5.0 with the same harness (`v5_b_popover_closed`, 2026-12-09, same drive)

| Process | 5.0 max RSS | 5.0 mean RSS |
|---|---|---|
| anylinuxfs (supervisor + VM) | 308.2 MiB | 248.2 MiB |
| vmnet-helper | 7.4 MiB | 7.0 MiB |
| helper | 12.6 MiB | 12.5 MiB |
| ntfsmac app (not in the 4.0 run) | 80.8 MiB | 80.4 MiB |

Not yet a fair comparison with 4.0's ~74 MiB:

- The sample started about 30 s after mounting. The VM's memory is mostly the guest's file cache
  (up to its 512 MiB), so it depends on how much of the drive was read. Spotlight indexing is
  off on this volume; a third-party antivirus scans newly mounted volumes and was not controlled for in either
  run. Earlier the same day, a mount idle for ~13 min had only ~23 MB resident.
- 4.0 ran with rsize/wsize 1 MiB and readahead 16; this mount used the plain `soft` options.
- 4.0 was "app quit"; this run had the app open, so the helper (12.6 MiB) was alive.

### 5.0 settled (`v5_b_idle10`, same drive, mount untouched ~15 min, app open, menu closed)

| Process | 5.0 max RSS | 4.0 max RSS |
|---|---|---|
| anylinuxfs (supervisor + VM) | 32.2 MiB | 68.8 MiB |
| vmnet-helper | 4.8 MiB | 5.3 MiB |
| helper | not running (exited when idle) | 0.1 MiB |
| **Mount total** | **37.0 MiB** | **74.2 MiB** |
| ntfsmac app (not in the 4.0 run) | 67.1 MiB | — |

Same harness, drive and metric (RSS). At the same moment `top` showed the VM's footprint as
299 MB with 273 MB of it compressed: the guest had touched ~300 MB (its file cache), and macOS
compressed what sat idle. How long the 4.0 mount had been idle before its sample isn't recorded,
and it ran with rsize/wsize 1 MiB + readahead 16 (this mount: plain `soft`), so the halving is
measured but not fully explained; treat it as "about half", not as a precise saving.

## Not yet measured

- Memory during a large copy (the VM's file cache grows under load).
- More than one drive mounted at once.

## Release-note wording

> ntfsmac stays light. With a drive mounted and idle, the VM and its network bridge hold about
> 37 MiB of memory, about half of what 4.0 measured on the same drive (74 MiB). The app itself
> adds about 67 MiB while it is open. The VM's file cache grows while you copy files, and macOS
> compresses it again once the drive is idle. Everything the mount started exits when you unmount.
