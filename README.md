# share_benchmark.sh

A single-file Bash tool that measures the performance of an **NFS** or **SMB** file share from a Linux client, using [fio](https://github.com/axboe/fio). It was written for testing Cohesity SmartFiles, but it works against any NFS or SMB mount.

It runs a fixed series of throughput, IOPS and latency tests, and saves everything to a timestamped results folder, so a run can be reviewed later, compared with other runs, or sent to someone else as a single archive.

- [What it does](#what-it-does)
- [Requirements](#requirements)
- [Quick start](#quick-start)
- [Options](#options)
- [The tests](#the-tests)
- [Output](#output)
- [Reading the results](#reading-the-results)
- [How it avoids misleading numbers](#how-it-avoids-misleading-numbers)
- [Safety](#safety)
- [Good practice for meaningful results](#good-practice-for-meaningful-results)
- [Troubleshooting](#troubleshooting)
- [Known limitations](#known-limitations)

---

## What it does

1. Checks that the path you gave is really a mounted NFS or SMB share, that it has enough free space, and that results won't be written onto the share being tested.
2. Records details of the client, the mount options and the network link.
3. Runs up to five fio tests (sequential write and read, random read, random write, mixed random).
4. While each test runs, samples client-side NFS or SMB statistics every two seconds.
5. Reads fio's JSON output and appends one row per test to `summary.csv`.
6. Deletes its test files, prints a summary table, and packs the results into a `.tar.gz`.

## Requirements

| Needed | Why | Debian / Ubuntu | RHEL / Rocky / Alma |
|---|---|---|---|
| `fio` | the benchmark engine | `apt install fio` | `dnf install fio` |
| `jq` | reads fio's JSON output | `apt install jq` | `dnf install jq` |
| `nfsiostat`, `nfsstat` (NFS only) | live and before/after NFS statistics | `apt install nfs-common` | `dnf install nfs-utils` |
| `findmnt`, `df`, `numfmt`, `awk` | pre-flight checks | normally already installed | normally already installed |

Optional extras: `column` (neater summary table), `ip` and `getent` (to detect the network interface and link speed).

You also need:

- The share already **mounted** on the client.
- **Write access** to the share.
- **Root (or sudo)** is recommended. It lets the script drop the client's cache between tests. Without root the tests still run, and `O_DIRECT` already bypasses most client caching (see [below](#how-it-avoids-misleading-numbers)).

## Quick start

```bash
chmod +x share_benchmark.sh

# NFS or SMB, default settings (4 jobs x 4 GiB, 60 s timed tests)
sudo ./share_benchmark.sh -p /mnt/nfs -o /var/tmp/bench
```

Results are written under `/var/tmp/bench/`. The output folder must be on **local** storage, not on the share being tested.

More examples:

```bash
# Quick smoke test: small files, short runs, two tests only
sudo ./share_benchmark.sh -p /mnt/smb -s 1G -r 20 -t seq-write,seq-read -o ./results

# Heavier test: 8 jobs of 8 GiB each (64 GiB total), 120 s timed tests
sudo ./share_benchmark.sh -p /mnt/nfs -s 8G -j 8 -r 120 -o /var/tmp/bench

# Keep the test files afterwards, and don't touch the client cache
sudo ./share_benchmark.sh -p /mnt/nfs -k -D -o /var/tmp/bench
```

## Options

| Option | Default | Meaning |
|---|---|---|
| `-p DIR` | *(required)* | Path inside the mounted share to test |
| `-s SIZE` | `4G` | Data size **per job**. Total data is `SIZE x jobs` (default 16 GiB) |
| `-j N` | `4` | Number of parallel jobs. Each job uses its own file |
| `-q N` | `4` | I/O queue depth for the sequential tests |
| `-Q N` | `16` | I/O queue depth for the random tests |
| `-r SECS` | `60` | Duration of each timed test, after a 5 s warm-up that is not counted |
| `-t LIST` | all | Comma-separated tests to run: `seq-write,seq-read,rand-read,rand-write,rand-rw70` |
| `-o DIR` | `.` | Where to put the results. Must not be on the share under test |
| `-k` | off | Keep the test files on the share afterwards |
| `-D` | off | Do **not** drop the client cache between tests (it is dropped by default when running as root) |
| `-F` | off | Run even if the path isn't detected as NFS or SMB (for example a local disk, to try the script out) |
| `-h` | | Show help |

Three environment variables change the fio settings further:

| Variable | Default | Meaning |
|---|---|---|
| `IOENGINE` | `libaio` | fio I/O engine |
| `SEQ_BS` | `1M` | Block size for the sequential tests |
| `RND_BS` | `4k` | Block size for the random tests |

```bash
SEQ_BS=4M RND_BS=8k sudo -E ./share_benchmark.sh -p /mnt/nfs -o /var/tmp/bench
```

## The tests

Tests run in this order. All use direct I/O (the client cache is bypassed) and unique, incompressible data.

| Test | Pattern | Block size | Queue depth | How it ends | What it tells you |
|---|---|---|---|---|---|
| `seq-write` | Sequential write | 1 MiB | 4 | After all data is written and flushed | Maximum write throughput. This also creates the files the later tests use |
| `seq-read` | Sequential read | 1 MiB | 4 | Timed (`-r`) | Maximum read throughput |
| `rand-read` | Random read | 4 KiB | 16 | Timed | Read IOPS and latency |
| `rand-write` | Random write | 4 KiB | 16 | Timed | Write IOPS and latency |
| `rand-rw70` | Random mix, 70% read / 30% write | 4 KiB | 16 | Timed | IOPS and latency under a more realistic mixed load |

If you skip `seq-write` with `-t`, fio creates the files itself before the first test that needs them. That setup time is not included in the results.

A rough idea of how long a run takes: the four timed tests take about `4 x (runtime + 5 s)` (about 4.5 minutes at the defaults), plus however long the sequential write needs to write the full data set.

## Output

Each run creates a folder named `sharebench_<hostname>_<date>_<time>` inside the `-o` directory, and a `.tar.gz` of the same name next to it.

```
sharebench_myhost_2026-12-09_101500/
├── summary.csv                   one row per test: the main results
├── environment.txt               client, mount and network details
├── run.log                       everything the script printed
├── seq-write.json                full fio output for each test
├── seq-write.nfsiostat.log       2-second NFS client stats during the test (NFS)
├── seq-write.nfsstat.before      NFS counters before the test (NFS)
├── seq-write.nfsstat.after       NFS counters after the test (NFS)
├── seq-write.cifsstats.log       2-second SMB client stats during the test (SMB)
├── seq-write.cifsstats.before    SMB counters before the test (SMB)
├── seq-write.cifsstats.after     SMB counters after the test (SMB)
├── seq-write.stderr              only present if fio printed warnings or errors
└── ... the same set of files for each other test
```

### `summary.csv` columns

| Column | Meaning |
|---|---|
| `test`, `rw`, `bs`, `jobs`, `iodepth` | The settings used |
| `fio_rc` | fio's exit code. `0` means fio finished cleanly |
| `read_MiBps`, `write_MiBps` | Throughput in MiB/s |
| `read_iops`, `write_iops` | I/O operations per second |
| `read_lat_mean_ms`, `write_lat_mean_ms` | Average completion latency in milliseconds |
| `read_p99_ms`, `write_p99_ms` | 99th-percentile completion latency in milliseconds (1 in 100 operations took longer than this) |
| `cpu_usr_pct`, `cpu_sys_pct` | Client CPU used by fio (user and kernel) |
| `rpc_calls`, `rpc_retrans` | NFS RPC calls and retransmissions during this test. `NA` for SMB |
| `elapsed_s` | Wall-clock time of the test in seconds |

Values for a direction that the test doesn't use (for example, write figures during `seq-read`) show as `0`.

### `environment.txt`

A record of the conditions the test ran under: date, host, kernel, fio version, CPU and memory, the exact mount options, and, where it can be detected, the network interface used to reach the server, its link speed and the resulting theoretical throughput ceiling. If you are comparing runs, this is what explains the differences.

## Reading the results

**Throughput (MiB/s).** Compare the sequential results with the network ceiling printed at the end of the run and in `environment.txt`. A 10 GbE link tops out at about 1,190 MiB/s on paper, and roughly 1,100 to 1,150 MiB/s in practice. If you are close to the ceiling, the network is the limit. If you are well below it, look at the server, the mount options, or the queue depth and job count.

**IOPS.** Read these from the **random** tests. IOPS from 1 MiB sequential tests are not meaningful for comparison.

**Latency.** The mean tells you the typical response time. The p99 shows how bad the slow tail gets. A mean that looks fine alongside a very high p99 usually means occasional stalls, which users notice.

**Retransmissions (NFS).** `rpc_retrans` should be `0`, or very close to it. A steadily rising value points to packet loss or server timeouts on the network path.

**Client CPU.** If `cpu_sys_pct` is high and throughput has stopped growing as you add jobs, the client may be the bottleneck rather than the storage.

**Live statistics.** The per-test `*.nfsiostat.log` and `*.cifsstats.log` files let you check that fio and the operating system agree on the throughput, and see how it varied over the test.

## How it avoids misleading numbers

Benchmarks of shared storage are easy to get wrong. This script deals with the common causes:

- **Client cache:** all tests use `--direct=1` (O_DIRECT), and the client cache is dropped between tests when running as root, so you measure the share and not local RAM.
- **Deduplication and compression:** fio is told to generate fresh, unique data for every write (`--refill_buffers --randrepeat=0`). Repetitive data would be shrunk by a dedupe or compressing storage system and give inflated numbers.
- **One file per job:** each job reads and writes its own file, so jobs don't overwrite or fight over the same data.
- **Complete data set:** the sequential write finishes writing and flushing the whole data set, so the read tests have a full file to read.
- **Warm-up:** timed tests ignore the first 5 seconds while the workload settles.
- **Per-test counters:** NFS retransmissions are reported as the change during each test, not as a total since the client booted.

## Safety

- The script **only writes inside one hidden directory** named `.sharebench.XXXXXX`, created at the **root of the mount** that contains the path you gave with `-p`.
- On exit, including after Ctrl-C, it deletes that directory, but only if its name matches that pattern. Use `-k` to keep it.
- It refuses to run if the share doesn't have about 110% of the required free space (`SIZE x jobs`).
- It refuses to save results onto the share it is testing.
- It never writes to anything outside the test directory and the output folder.

Even so, it generates a lot of write traffic. Run it in an agreed window, and tell whoever manages the storage first.

## Good practice for meaningful results

- **Make the data set bigger than any cache you want to see past.** `O_DIRECT` bypasses the client cache, but the storage system has its own cache. If `SIZE x jobs` fits entirely in it, you will mostly measure the cache. Increase `-s` or `-j` for a real-world figure.
- **Repeat the test** at different times of day and compare the CSVs. One run can be affected by other tenants, backups or maintenance jobs.
- **Change one thing at a time** (queue depth, number of jobs, mount options) so you can see what made the difference.
- **Test from a client that isn't already busy.** Other work on the client or its network link will distort the results.
- **Check `environment.txt`** to confirm the mount options are what you intended (for example `nconnect`, `rsize`/`wsize`, or the SMB version and `cache=` setting).

## Troubleshooting

| Symptom | Likely cause and fix |
|---|---|
| `'fio' is not installed` (or `jq`) | Install the missing package (see [Requirements](#requirements)) |
| `... is 'ext4', not NFS/SMB` | The path isn't on a network mount. Check `findmnt`, or use `-F` for a deliberate local test |
| `-o results directory is on the share under test` | Choose a local output folder, such as `/var/tmp/bench` |
| `need ~X free on the share` | Lower `-s` or `-j`, or free up space on the share |
| `cannot write to ...` | The share is mounted read-only, or your user lacks write permission |
| `WARN: could not drop caches` | You are not root. This is harmless. Run with `sudo` or pass `-D` to hide the warning |
| `WARN: nfsiostat/nfsstat missing` | Install `nfs-utils` or `nfs-common`. The tests still run, but without NFS statistics |
| A test shows `FAILED (fio rc=...)` | Read `<test>.stderr` in the results folder. On SMB mounts, direct I/O can be refused depending on the mount's cache setting. Try `IOENGINE=psync`, or remount with different options |
| Throughput is far below the network ceiling | Try more jobs (`-j`) or a higher queue depth (`-q`), and check the mount options for `rsize`/`wsize` and `nconnect` |
| Retransmissions are not zero | Look for packet loss, MTU mismatches or switch errors between client and server |

## Known limitations

- Retransmission counts and `nfsiostat` logs are NFS only. SMB runs get the client's `/proc/fs/cifs/Stats` samples instead, which have no equivalent retransmit figure.
- Link speed detection depends on `ip`, `getent` and a physical interface that reports its speed. On bonded, virtual or cloud interfaces it may show as unknown, in which case no ceiling is printed.
- It measures one client against one share. It doesn't test many clients at once. To measure the aggregate capability of the storage, run it from several clients at the same time and add up the results.
- Metadata-heavy workloads (creating, listing and deleting very large numbers of small files) are not covered.
- The warm-up time (5 s) is fixed in the script and has no command-line option.
