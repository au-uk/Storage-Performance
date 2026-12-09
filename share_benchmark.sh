#!/usr/bin/env bash
# ----------------------------------------------------------------------------
# NFS / SMB share benchmark (Linux client -> Cohesity SmartFiles or any share)
#
#   Runs a fixed series of fio tests against a mounted share, with client page
#   cache bypassed (O_DIRECT) and compression/dedupe-friendly data avoided, and
#   records everything to a timestamped results directory:
#
#     <outdir>/sharebench_<host>_<timestamp>/
#         summary.csv            one row per test (throughput, IOPS, latency, CPU, RPC retrans)
#         <test>.json            full fio output per test
#         <test>.nfsiostat.log   2-second client-side NFS stats during the test (NFS)
#         <test>.cifsstats.log   2-second /proc/fs/cifs/Stats samples (SMB)
#         <test>.nfsstat.before/.after   RPC counters around each test (NFS)
#         environment.txt        kernel, fio version, mount options, NIC speed, ...
#         run.log                everything printed to screen
#       + sharebench_<host>_<timestamp>.tar.gz   (handy for sending back)
#
#   Requires : fio jq util-linux(findmnt) coreutils(numfmt)
#              NFS: nfs-utils / nfs-common (nfsiostat, nfsstat)
#   Install  : dnf install fio jq nfs-utils      |  apt install fio jq nfs-common
#
#   Usage    : ./share_benchmark.sh -p /mnt/nfs [options]
#     -p DIR     mounted share to test (required)
#     -s SIZE    data size PER JOB, e.g. 4G (default 4G; total = SIZE x jobs)
#     -j N       parallel jobs / files (default 4)
#     -q N       iodepth for sequential tests (default 4)
#     -Q N       iodepth for random tests (default 16)
#     -r SECS    runtime of each timed test (default 60)
#     -t LIST    comma list of tests (default all):
#                  seq-write,seq-read,rand-read,rand-write,rand-rw70
#     -o DIR     where to store results - must NOT be on the share (default .)
#     -k         keep test files on the share afterwards
#     -D         do not drop client caches between tests (default: drop if root)
#     -F         force run even if the path is not detected as NFS/SMB
#     -h         help
#
#   Tip: for tests that mean anything, make SIZE x jobs larger than the
#   SmartFiles cache tier you're trying to look past, not just client RAM.
# ----------------------------------------------------------------------------
set -uo pipefail

MNT="" SIZE=4G JOBS=4 SEQ_QD=4 RND_QD=16 RT=60 RAMP=5
OUTROOT="." KEEP=0 DROP=auto FORCE=0
TESTS="seq-write,seq-read,rand-read,rand-write,rand-rw70"
IOENGINE=${IOENGINE:-libaio}
SEQ_BS=${SEQ_BS:-1M}
RND_BS=${RND_BS:-4k}

usage() { sed -n '/^#   Usage/,/^#     -h/p' "$0" | sed 's/^# \{0,3\}//'; exit "${1:-0}"; }
die()   { echo "ERROR: $*" >&2; exit 1; }

while getopts "p:s:j:q:Q:r:t:o:kDFh" opt; do
    case $opt in
        p) MNT=$OPTARG ;;   s) SIZE=$OPTARG ;;   j) JOBS=$OPTARG ;;
        q) SEQ_QD=$OPTARG ;; Q) RND_QD=$OPTARG ;; r) RT=$OPTARG ;;
        t) TESTS=$OPTARG ;; o) OUTROOT=$OPTARG ;; k) KEEP=1 ;;
        D) DROP=0 ;;        F) FORCE=1 ;;        h) usage 0 ;;
        *) usage 1 ;;
    esac
done
[[ -n $MNT ]] || usage 1

# ---- pre-flight --------------------------------------------------------
for c in fio jq findmnt numfmt df awk; do
    command -v "$c" >/dev/null 2>&1 || die "'$c' is not installed"
done
[[ -d $MNT ]] || die "$MNT is not a directory"

MNT_ROOT=$(findmnt -T "$MNT" -no TARGET)
FSTYPE=$(findmnt -T "$MNT" -no FSTYPE)
SRC=$(findmnt -T "$MNT" -no SOURCE)
case $FSTYPE in
    nfs|nfs4)  PROTO=nfs ;;
    cifs|smb3) PROTO=smb ;;
    *) if (( FORCE )); then PROTO=other; else
           die "$MNT is '$FSTYPE', not NFS/SMB (use -F to run anyway)"; fi ;;
esac
[[ $PROTO == nfs ]] && ! command -v nfsiostat >/dev/null 2>&1 &&
    echo "WARN: nfsiostat/nfsstat missing - client NFS stats will not be recorded"

[[ $(findmnt -T "$OUTROOT" -no TARGET 2>/dev/null) != "$MNT_ROOT" ]] ||
    die "-o results directory is on the share under test; choose a local path"

SIZE_B=$(numfmt --from=iec "$SIZE") || die "bad size '$SIZE'"
NEED=$(( SIZE_B * JOBS ))
AVAIL=$(df -B1 --output=avail "$MNT" | tail -1 | tr -d ' ')
(( AVAIL > NEED * 11 / 10 )) ||
    die "need ~$(numfmt --to=iec $((NEED*11/10))) free on the share, only $(numfmt --to=iec "$AVAIL") available"

[[ $DROP == auto ]] && { (( EUID == 0 )) && DROP=1 || DROP=0; }

STAMP=$(date +"%Y-%m-%d_%H%M%S")
RUN="$OUTROOT/sharebench_$(hostname -s)_$STAMP"
mkdir -p "$RUN" || die "cannot create $RUN"
RUN=$(cd "$RUN" && pwd)
exec > >(tee -a "$RUN/run.log") 2>&1

TESTDIR=$(mktemp -d "$MNT_ROOT/.sharebench.XXXXXX") || die "cannot write to $MNT_ROOT"
SAMPLER=""

stop_sampler() {
    if [[ -n $SAMPLER ]]; then kill "$SAMPLER" 2>/dev/null; wait "$SAMPLER" 2>/dev/null || true; SAMPLER=""; fi
}
cleanup() {
    stop_sampler
    if (( KEEP )); then echo "Test files kept in $TESTDIR"
    elif [[ -n ${TESTDIR:-} && $TESTDIR == "$MNT_ROOT"/.sharebench.* ]]; then
        echo "Removing test files..."; rm -rf -- "$TESTDIR"
    fi
}
trap cleanup EXIT
trap 'echo "Interrupted"; exit 130' INT TERM

# ---- environment record ------------------------------------------------
record_environment() {
    {
        echo "== run ==";      date -Is; echo "host: $(hostname -f 2>/dev/null || hostname)"
        echo "protocol: $PROTO  source: $SRC  mount: $MNT_ROOT  fstype: $FSTYPE"
        echo "size/job: $SIZE  jobs: $JOBS  seq_qd: $SEQ_QD  rand_qd: $RND_QD  runtime: ${RT}s  ramp: ${RAMP}s  engine: $IOENGINE  drop_caches: $DROP"
        echo; echo "== client =="; uname -a; fio --version
        grep -m1 'model name' /proc/cpuinfo; echo "cpus: $(nproc)"; free -h
        echo; echo "== mount options =="; findmnt -T "$MNT" -o TARGET,SOURCE,FSTYPE,OPTIONS
        [[ $PROTO == nfs ]] && command -v nfsstat >/dev/null && { echo; nfsstat -m; }
        echo; echo "== network path =="
        local host ip dev speed
        case $PROTO in
            nfs) host=${SRC%%:*} ;;
            smb) host=${SRC#//}; host=${host%%/*} ;;
            *)   host="" ;;
        esac
        if [[ -n $host ]] && command -v ip >/dev/null; then
            ip=$(getent ahosts "$host" | awk 'NR==1{print $1}')
            dev=$(ip -o route get "$ip" 2>/dev/null | sed -n 's/.* dev \([^ ]*\).*/\1/p')
            speed=$(cat "/sys/class/net/$dev/speed" 2>/dev/null)
            echo "server: $host ($ip) via $dev, link speed: ${speed:-unknown} Mb/s"
            if [[ ${speed:-0} =~ ^[0-9]+$ ]] && (( speed > 0 )); then
                echo "theoretical ceiling: $(( speed * 1000000 / 8 / 1048576 )) MiB/s (expect roughly 90-95% in practice)"
            fi
        fi
    } > "$RUN/environment.txt" 2>&1
    CEILING=$(sed -n 's/^theoretical ceiling: \([0-9]*\) MiB.*/\1/p' "$RUN/environment.txt")
}

# ---- helpers -----------------------------------------------------------
rpc_counts() {   # prints "calls retrans" (NFS) or "NA NA"
    local out=""
    [[ $PROTO == nfs ]] && command -v nfsstat >/dev/null &&
        out=$(nfsstat -c -r 2>/dev/null | awk '/calls/ {getline; print $1, $2; exit}')
    echo "${out:-NA NA}"
}
start_sampler() {
    case $PROTO in
        nfs) command -v nfsiostat >/dev/null &&
               { nfsiostat 2 "$MNT_ROOT" >"$RUN/$1.nfsiostat.log" 2>&1 & SAMPLER=$!; } ;;
        smb) [[ -r /proc/fs/cifs/Stats ]] &&
               { ( while :; do date +%T; cat /proc/fs/cifs/Stats; sleep 2; done ) \
                   >"$RUN/$1.cifsstats.log" 2>&1 & SAMPLER=$!; } ;;
    esac
}
snapshot() {     # $1=name $2=before|after
    [[ $PROTO == nfs ]] && command -v nfsstat >/dev/null && nfsstat -c >"$RUN/$1.nfsstat.$2" 2>&1
    [[ $PROTO == smb && -r /proc/fs/cifs/Stats ]] && cat /proc/fs/cifs/Stats >"$RUN/$1.cifsstats.$2"
    return 0
}
drop_caches() {
    sync
    (( DROP )) && { echo 3 > /proc/sys/vm/drop_caches 2>/dev/null || echo "WARN: could not drop caches"; }
}

CSV="$RUN/summary.csv"
echo "test,rw,bs,jobs,iodepth,fio_rc,read_MiBps,read_iops,read_lat_mean_ms,read_p99_ms,write_MiBps,write_iops,write_lat_mean_ms,write_p99_ms,cpu_usr_pct,cpu_sys_pct,rpc_calls,rpc_retrans,elapsed_s" > "$CSV"

# Pull the numbers we care about out of fio's JSON (group_reporting => jobs[0]).
JQ_ROW='.jobs[0] as $j
  | def ms($x): (($x // 0) / 1e6);
    [ ($j.read.bw_bytes  / 1048576), $j.read.iops,
      ms($j.read.clat_ns.mean),  ms($j.read.clat_ns.percentile["99.000000"]),
      ($j.write.bw_bytes / 1048576), $j.write.iops,
      ms($j.write.clat_ns.mean), ms($j.write.clat_ns.percentile["99.000000"]),
      $j.usr_cpu, $j.sys_cpu ]
  | map(. * 100 | round / 100) | @csv'

# run_test NAME RW BS IODEPTH MODE(size|time) [extra fio args...]
run_test() {
    local name=$1 rw=$2 bs=$3 qd=$4 mode=$5; shift 5
    local json="$RUN/$name.json" rc t0 elapsed before after row
    local -a args=(
        --name="$name" --directory="$TESTDIR" --filename_format='bench.$jobnum'
        --ioengine="$IOENGINE" --direct=1 --rw="$rw" --bs="$bs" --size="$SIZE"
        --numjobs="$JOBS" --iodepth="$qd" --group_reporting
        --randrepeat=0 --refill_buffers          # unique data: defeats dedupe/compression
        --output-format=json --output="$json"
    )
    if [[ $mode == time ]]; then
        args+=(--time_based --runtime="$RT" --ramp_time="$RAMP")
    else
        args+=(--end_fsync=1)                    # sequential write: write the whole data set
    fi
    args+=("$@")

    echo; echo ">>> $name: rw=$rw bs=$bs jobs=$JOBS iodepth=$qd ($mode)"
    drop_caches
    snapshot "$name" before; before=$(rpc_counts); start_sampler "$name"
    t0=$SECONDS
    fio "${args[@]}" 2>"$RUN/$name.stderr"; rc=$?
    elapsed=$(( SECONDS - t0 ))
    stop_sampler; snapshot "$name" after; after=$(rpc_counts)
    [[ -s $RUN/$name.stderr ]] || rm -f "$RUN/$name.stderr"

    local calls=NA retrans=NA
    if [[ $before != "NA NA" && $after != "NA NA" ]]; then
        calls=$(( ${after% *} - ${before% *} )); retrans=$(( ${after#* } - ${before#* } ))
    fi
    if row=$(jq -r "$JQ_ROW" "$json" 2>/dev/null); then
        echo "$name,$rw,$bs,$JOBS,$qd,$rc,$row,$calls,$retrans,$elapsed" >> "$CSV"
        echo "    $(awk -F, -v n="$name" 'END{printf "read %s MiB/s %s IOPS | write %s MiB/s %s IOPS | rpc retrans %s", $7,$8,$11,$12,$18}' "$CSV")"
    else
        echo "$name,$rw,$bs,$JOBS,$qd,$rc,,,,,,,,,,,$calls,$retrans,$elapsed" >> "$CSV"
        echo "    FAILED (fio rc=$rc) - see $RUN/$name.stderr"
    fi
    (( rc == 0 )) || echo "    WARN: fio exited with $rc"
}
want() { [[ ,$TESTS, == *,$1,* ]]; }

# ---- go ----------------------------------------------------------------
record_environment
echo "Share benchmark: $SRC ($PROTO) at $MNT_ROOT"
echo "Results       : $RUN"
echo "Test files    : $TESTDIR  (~$(numfmt --to=iec "$NEED"))"
[[ -n ${CEILING:-} ]] && echo "Network ceiling: ~${CEILING} MiB/s"
echo "Started       : $(date)"

want seq-write  && run_test seq-write  write     "$SEQ_BS" "$SEQ_QD" size
want seq-read   && run_test seq-read   read      "$SEQ_BS" "$SEQ_QD" time
want rand-read  && run_test rand-read  randread  "$RND_BS" "$RND_QD" time
want rand-write && run_test rand-write randwrite "$RND_BS" "$RND_QD" time
want rand-rw70  && run_test rand-rw70  randrw    "$RND_BS" "$RND_QD" time --rwmixread=70

# ---- report ------------------------------------------------------------
echo; echo "===================== SUMMARY ====================="
if command -v column >/dev/null; then column -t -s, "$CSV"; else cat "$CSV"; fi
[[ -n ${CEILING:-} ]] && echo && echo "Network ceiling ~${CEILING} MiB/s - compare with the sequential MiB/s above."
if [[ $PROTO == nfs ]]; then
    echo "rpc_retrans > 0 during a test suggests packet loss / server timeouts on the path."
fi
echo "Finished: $(date)"
echo "Results : $RUN"

cleanup; trap - EXIT
tar -czf "$RUN.tar.gz" -C "$(dirname "$RUN")" "$(basename "$RUN")" 2>/dev/null &&
    echo "Archive : $RUN.tar.gz"
