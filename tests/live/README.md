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

Throughput and latency (needs 3 GiB free; writes only to `.ntfsmac-perf-<uuid>/` on the volume and
deletes it afterwards):

```bash
tests/live/perf-measure.sh --disk disk4s2 --scenario ssd_throughput --duration 10 --throughput --remount
```

Run each scenario twice. The two runs should be within about 10% of each other; note the spread
in the report if they aren't.

## throughput-matrix

See the header of `throughput-matrix.sh`. Only ever run it against a drive you have marked as
disposable: the `async` (K6) and `ntfs3` (K7) variants can lose data if the drive is unplugged.
