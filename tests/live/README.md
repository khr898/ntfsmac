# Live scripts

Scripts in this folder run against real hardware on the maintainer's Mac. CI never runs them; the
pure parts are covered by bats under `tests/cli/`. None of them print volume labels, mount paths,
serial numbers, IP addresses, interface names or usernames.

| Script | What it checks |
|---|---|
| `verify-nfs-transport.sh` | every ntfsmac mount is vmnet-routed, private, `soft`, with no loopback listener |
| `verify-security-transaction.sh` | the PF/route security transaction for an active mount |
| `perf-measure.sh` | memory, CPU, process starts, mount latency and throughput for one mount |
| `throughput-matrix.sh` | one-knob-at-a-time transfer-speed matrix (bench only) |
| `drive-gate.sh` | T16 drive gate for one drive: mount, transport, list, write/cold read-back, unplug (writes only its own `.ntfsmac-gate-<uuid>/`) |
| `verify-trim.sh` | a first-booted guest rootfs is pruned, complete and links cleanly (read-only) |

## perf-measure

Run as your own user (not `sudo`). It asks for a password only for `purge` (cold-cache reads)
and for `--remount`. Each run appends one JSON line to `next_ver/perf/runs.jsonl` and prints a
summary table. Use a drive that ntfsmac already has mounted.

Process starts (`pids`) are counted from 1-second `ps` samples, so a `list` process that lives
for less than a second can be missed. Treat the count as a lower bound.

Idle/polling scenarios (120 s each, one mount active):

```bash
# a) GUI quit, CLI mount idle
tests/live/perf-measure.sh --disk disk4s2 --scenario a_gui_quit
# b) GUI running, popover closed
tests/live/perf-measure.sh --disk disk4s2 --scenario b_popover_closed
# c) GUI running, popover open for the whole window
tests/live/perf-measure.sh --disk disk4s2 --scenario c_popover_open
```

Throughput and latency (needs 3 GiB free; writes only to `ntfsmac-bench/run-<uuid>/` on the volume
and deletes it afterwards, plus `ntfsmac-bench/` itself if the run created it). The default workload
is 2 GiB sequential + 5,000 × 16 KiB files; shrink it for a slow drive with
`NTFSMAC_PERF_SEQ_MIB=512 NTFSMAC_PERF_SMALL_COUNT=1000`. Each JSON line records the workload
size, so only compare runs with the same `workload`:

```bash
tests/live/perf-measure.sh --disk disk4s2 --scenario ssd_throughput --duration 10 --throughput --remount
```

Concurrent workloads (T18b): `--parallel N` splits the same 2 GiB and 5,000 files over N concurrent
streams and records aggregate `par_*` rates (total work over the wall time of all streams). Extra
guest nfsd threads only help concurrent requests, so the vCPU/thread ladder uses both workloads:

```bash
tests/live/perf-measure.sh --disk disk4s2 --scenario par4 --duration 10 --throughput --parallel 4
```

Run each scenario twice. The two runs should be within about 10% of each other; note the spread
in the report if they aren't.

## throughput-matrix

Only ever run it against an NTFS drive you have marked as disposable: the `async` (K6) and
`ntfs3` (K7) variants can lose data if the drive is unplugged. Variants that ntfsmac doesn't
expose yet are mounted with `anylinuxfs mount` directly, which skips the PF/route transaction:
keep any VPN off while it runs. It restores your anylinuxfs vCPU/RAM settings and remounts the
drive normally at the end.

```bash
# whole matrix, 3 runs per variant (prints an ETA first)
sudo tests/live/throughput-matrix.sh --disk disk4s2 --disposable
# only some knobs (the baseline is always included)
sudo tests/live/throughput-matrix.sh --disk disk4s2 --disposable --knobs K1,K6 --runs 3
# a drive with data on it: safe variants only (no async export, ntfs3, NFSv4 or actimeo)
sudo tests/live/throughput-matrix.sh --disk disk4s2 --safe-only
```

Every variant runs the single-stream workloads and the `--parallel 4` workloads (change with
`--parallel N`). K1 ladders vCPUs 1, 2, 4, 6, 8 and drops counts above the host's performance cores
(`hw.perflevel0.physicalcpu`). K10 ladders guest nfsd threads 1, 2, 4, 8, 16 through
`NTFSMAC_NFSD_THREADS` at a fixed vCPU count (`--k10-vcpus N`, default: your current setting); it
needs the T18b anylinuxfs patch, which forwards that variable to the guest. Pick values with
`matrix_ladder_pick` (rule in `next_ver/tasks/T18b-nfsd-threads-vcpus.md`).

```bash
sudo tests/live/throughput-matrix.sh --disk disk4s2 --disposable --knobs K1 --runs 3
sudo tests/live/throughput-matrix.sh --disk disk4s2 --disposable --knobs K10 --k10-vcpus 2 --runs 3
```

### K6 (async) unplug safety gate

Before `async` can be recommended for the opt-in Performance profile:

1. Mount the disposable drive with the async variant (`--knobs K6`, or once T19 lands
   `ntfsmac mount --performance diskXsY`).
2. Start a large copy onto it (`dd if=/dev/zero of=/Volumes/<vol>/big bs=1m count=4096`).
3. Unplug the drive mid-copy. The Mac must not panic (`soft` NFS).
4. Plug it back in. Record whether macOS/ntfs-3g reports it dirty, whether `ntfsfix -n` (in the
   guest) or Windows `chkdsk` finds damage beyond the partly written file, and what was lost.
5. Repeat with the baseline (sync) export for comparison.

## verify-trim

Run as your own user after one mount with a trim build has initialized the guest. It only reads the
rootfs: the profile marker, every prune target gone, no staging directory left, every binary the
guest runs present, every library they link resolving (parsed from the ELF files, no VM boot), the
`!python3-pyc` constraint applied, and the size under a 30 MiB ceiling. It then prints the manual
drive gate (NTFS with both drivers, ext4, BitLocker, hot-unplug), which must also pass before the
trim branch merges.

```bash
tests/live/verify-trim.sh
```
