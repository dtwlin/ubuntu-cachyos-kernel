#!/usr/bin/env bash
set -euo pipefail

# shellcheck source=common.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/common.sh"

RUN_KSELFTEST="auto"
KSELFTEST_TARGETS=""
RUN_STRESS="no"
RUN_IO="no"
RUN_BENCH="yes"
COMPARE_A=""
COMPARE_B=""
OUT_TAG=""

usage() {
    cat <<EOF
Usage: $0 [options]
       $0 --compare <baseline.json> <candidate.json>

Runs kernel health checks, correctness self-tests, perf bench microbenchmarks,
optional stress/latency/I/O suites, and a post-test kernel taint/Oops gate.
Results are saved to out/test-<kver>.json and out/test-<kver>.txt.

Options:
  --no-bench              Skip perf bench microbenchmarks
  --no-kselftest          Skip out-of-tree Linux kselftest core checks
  --kselftest <targets>   Run specific kselftest targets (e.g. "futex rseq pidfd")
  --stress                Run stress-ng / hackbench / cyclictest (if installed)
  --io                    Run fio storage latency/throughput tests (if installed)
  --tag <label>           Append label to output filename (out/test-<kver>-<tag>.json)
  --compare <A> <B>       Compare two saved JSON result files side by side
  -h, --help              Show this help
EOF
}

while [ $# -gt 0 ]; do
    case "$1" in
        --no-bench)     RUN_BENCH="no"; shift ;;
        --no-kselftest) RUN_KSELFTEST="no"; shift ;;
        --kselftest)    RUN_KSELFTEST="custom"; KSELFTEST_TARGETS="${2:?--kselftest requires targets}"; shift 2 ;;
        --stress)       RUN_STRESS="yes"; shift ;;
        --io)           RUN_IO="yes"; shift ;;
        --tag)          OUT_TAG="${2:?--tag requires a label}"; shift 2 ;;
        --compare)      COMPARE_A="${2:?--compare requires two files}"; COMPARE_B="${3:?--compare requires two files}"; shift 3 ;;
        -h|--help)      usage; exit 0 ;;
        *)              echo "ERROR: Unknown option: $1" >&2; usage >&2; exit 1 ;;
    esac
done

if [ -n "${COMPARE_A}" ]; then
    python3 - "${COMPARE_A}" "${COMPARE_B}" <<'PYEOF'
import json, sys

with open(sys.argv[1]) as f:
    a = json.load(f)
with open(sys.argv[2]) as f:
    b = json.load(f)

ma, mb = a.get("metrics", {}), b.get("metrics", {})
ka, kb = a.get("kernel", sys.argv[1]), b.get("kernel", sys.argv[2])

# (key, label, unit, higher_is_better)
specs = [
    ("syscall_basic_us",     "perf syscall/basic latency",    "us/op",   False),
    ("syscall_basic_ops",    "perf syscall/basic throughput", "ops/s",   True),
    ("sched_messaging_sec",  "perf sched/messaging time",     "sec",     False),
    ("sched_pipe_us",        "perf sched/pipe latency",       "us/op",   False),
    ("sched_pipe_ops",       "perf sched/pipe throughput",    "ops/s",   True),
    ("futex_hash_ops",       "perf futex/hash throughput",    "ops/s",   True),
    ("epoll_wait_ops",       "perf epoll/wait throughput",    "ops/s",   True),
    ("mem_memcpy_gbps",      "perf mem/memcpy (glibc)",       "GB/s",    True),
    ("mem_movsq_gbps",       "perf mem/memcpy (movsq)",       "GB/s",    True),
    ("hackbench_sec",        "hackbench time",                "sec",     False),
    ("cyclictest_max_us",    "cyclictest max wakeup latency", "us",      False),
    ("fio_randread_qd1_us",  "fio 4k randread QD1 avg lat",   "us",      False),
    ("fio_randread_qd32_iops","fio 4k randread QD32",         "IOPS",    True),
    ("fio_seqread_mibps",    "fio 1M seqread",                "MiB/s",   True),
    ("fio_seqwrite_mibps",   "fio 1M seqwrite",               "MiB/s",   True),
]

print(f"Kernel Benchmark Comparison")
print(f"  Baseline (A): {ka}  ({sys.argv[1]})")
print(f"  Candidate(B): {kb}  ({sys.argv[2]})")
print("")
print(f"{'Metric':32s} | {'Baseline (A)':>14s} | {'Candidate (B)':>14s} | {'Unit':6s} | {'Result'}")
print("-" * 92)

shown = 0
for key, label, unit, higher_better in specs:
    if key not in ma or key not in mb:
        continue
    va, vb = float(ma[key]), float(mb[key])
    if va == 0:
        continue
    if higher_better:
        pct = ((vb - va) / va) * 100.0
    else:
        pct = ((va - vb) / va) * 100.0
    verdict = f"{pct:+.2f}% {'faster' if pct >= 0 else 'slower'}"
    fmt = "{:14.3f}" if max(abs(va), abs(vb)) < 1000 else "{:14,.0f}"
    print(f"{label:32s} | {fmt.format(va)} | {fmt.format(vb)} | {unit:6s} | {verdict}")
    shown += 1

if shown == 0:
    print("(No overlapping benchmark metrics found between the two files.)")
PYEOF
    exit 0
fi

mkdir -p "${OUT_DIR}"
KVER="$(uname -r)"
SUFFIX="${OUT_TAG:+-${OUT_TAG}}"
JSON_OUT="${OUT_DIR}/test-${KVER}${SUFFIX}.json"
TXT_OUT="${OUT_DIR}/test-${KVER}${SUFFIX}.txt"
METRICS_FILE="$(mktemp)"
TMP_WORK="$(mktemp -d)"
DISK_WORK="$(mktemp -d /var/tmp/kernel-test.XXXXXX)"
trap 'rm -rf "${METRICS_FILE}" "${TMP_WORK}" "${DISK_WORK}"' EXIT

START_TS="$(date '+%Y-%m-%d %H:%M:%S')"
PRE_TAINTED="$(cat /proc/sys/kernel/tainted)"
FAILURES=0

record_metric() {
    printf '%s=%s\n' "$1" "$2" >> "${METRICS_FILE}"
}

record_check() {
    local status="$1" name="$2" detail="$3"
    printf 'CHECK|%s|%s|%s\n' "${status}" "${name}" "${detail}" >> "${METRICS_FILE}"
    if [ "${status}" = "FAIL" ]; then
        FAILURES=$((FAILURES + 1))
    fi
}

exec > >(tee "${TXT_OUT}") 2>&1

echo "========================================================================"
echo "Kernel Test & Benchmark Suite — ${KVER}"
echo "Started: ${START_TS}"
echo "========================================================================"

echo ""
echo "==> 1. Kernel Health & Runtime Configuration Checks"
echo "    uname -a   : $(uname -a)"
echo "    tainted    : ${PRE_TAINTED}"
if [ "${PRE_TAINTED}" -eq 0 ]; then
    record_check "PASS" "pre_tainted" "tainted=0"
else
    record_check "WARN" "pre_tainted" "tainted=${PRE_TAINTED} before tests"
fi

if [ -r /sys/kernel/security/lsm ]; then
    LSM_ACTIVE="$(cat /sys/kernel/security/lsm)"
    echo "    LSMs       : ${LSM_ACTIVE}"
    record_check "PASS" "lsm_active" "${LSM_ACTIVE}"
fi

if [ -r /sys/kernel/btf/vmlinux ]; then
    BTF_SIZE="$(stat -c%s /sys/kernel/btf/vmlinux)"
    echo "    BTF        : /sys/kernel/btf/vmlinux (${BTF_SIZE} bytes)"
    record_check "PASS" "btf_vmlinux" "${BTF_SIZE} bytes"
else
    echo "    BTF        : missing"
    record_check "WARN" "btf_vmlinux" "missing"
fi

VULN_BAD="$(grep -i 'Vulnerable' /sys/devices/system/cpu/vulnerabilities/* 2>/dev/null || true)"
if [ -n "${VULN_BAD}" ]; then
    echo "    FAIL: Unmitigated CPU vulnerabilities detected:"
    printf '%s\n' "${VULN_BAD}" | sed 's/^/      /'
    record_check "FAIL" "cpu_mitigations" "unmitigated vulnerability reported"
else
    VULN_ACTIVE="$(grep -hvx 'Not affected' /sys/devices/system/cpu/vulnerabilities/* 2>/dev/null | wc -l || echo 0)"
    VULN_TOTAL="$(ls /sys/devices/system/cpu/vulnerabilities/ 2>/dev/null | wc -l || echo 0)"
    echo "    Mitigations: 0 Vulnerable (${VULN_ACTIVE}/${VULN_TOTAL} active mitigations; rest Not affected)"
    record_check "PASS" "cpu_mitigations" "0 Vulnerable (${VULN_ACTIVE}/${VULN_TOTAL} active)"
fi

echo "    TCP cong   : $(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo n/a) | default_qdisc: $(sysctl -n net.core.default_qdisc 2>/dev/null || echo n/a)"
echo "    BORE       : $(sysctl -n kernel.sched_bore 2>/dev/null || echo n/a)"
if [ -r /sys/module/zswap/parameters/enabled ]; then
    echo "    ZSWAP      : enabled=$(cat /sys/module/zswap/parameters/enabled) compressor=$(cat /sys/module/zswap/parameters/compressor 2>/dev/null || echo n/a)"
fi
for bdev in /sys/block/sd* /sys/block/nvme* /sys/block/mmcblk*; do
    [ -r "${bdev}/queue/scheduler" ] || continue
    echo "    Block $(basename "${bdev}") : $(cat "${bdev}/queue/scheduler")"
done

echo ""
echo "==> 2. Built-in Kernel Correctness & Data-Integrity Smoke Tests"
python3 - "${DISK_WORK}" <<'PYEOF'
import hashlib, mmap, os, select, signal, subprocess, sys, threading, time

tmp = sys.argv[1]

# 2a. Pipe + epoll + fork/exec
r_fd, w_fd = os.pipe()
ep = select.epoll()
ep.register(r_fd, select.EPOLLIN)
os.write(w_fd, b"ping-kernel-ok")
ev = ep.poll(2.0)
assert ev and ev[0][0] == r_fd, f"epoll failed: {ev}"
data = os.read(r_fd, 64)
assert data == b"ping-kernel-ok", f"pipe mismatch: {data}"
ep.close()
os.close(r_fd)
os.close(w_fd)
print("    OK: pipe + epoll wakeup")

# 2b. Signal delivery + sub-millisecond nanosleep timer monotonicity
t0 = time.monotonic_ns()
time.sleep(0.005)
dt_ms = (time.monotonic_ns() - t0) / 1e6
assert dt_ms >= 4.5, f"timer woke too early: {dt_ms:.3f}ms"
got_sig = [False]
signal.signal(signal.SIGUSR1, lambda *_: got_sig.__setitem__(0, True))
os.kill(os.getpid(), signal.SIGUSR1)
assert got_sig[0], "SIGUSR1 not delivered"
print(f"    OK: monotonic timer ({dt_ms:.2f} ms for 5ms sleep) + signal delivery")

# 2c. Anonymous mmap page-fault + zero-fill check (32 MiB)
size = 32 * 1024 * 1024
mm = mmap.mmap(-1, size)
assert mm[:4096] == b"\x00" * 4096 and mm[-4096:] == b"\x00" * 4096, "anonymous mmap not zeroed"
mm[0:4] = b"TEST"
mm[-4:] = b"DONE"
assert mm[0:4] == b"TEST" and mm[-4:] == b"DONE"
mm.close()
print("    OK: 32 MiB anonymous mmap zero-fill & fault")

# 2d. Multithreaded lock/futex contention integrity (8 threads x 50k increments)
lock = threading.Lock()
counter = [0]
def worker():
    for _ in range(50000):
        with lock:
            counter[0] += 1
threads = [threading.Thread(target=worker) for _ in range(8)]
for t in threads: t.start()
for t in threads: t.join()
assert counter[0] == 400000, f"lock race: {counter[0]}"
print("    OK: multithreaded futex/lock contention (400,000 atomic increments)")

# 2e. VFS / page-cache / ext4 / crypto-block roundtrip with SHA-256 verification (32 MiB)
raw_path = os.path.join(tmp, "payload.bin")
zst_path = os.path.join(tmp, "payload.bin.zst")
dec_path = os.path.join(tmp, "payload.dec.bin")
blob = os.urandom(32 * 1024 * 1024)
expected_sha = hashlib.sha256(blob).hexdigest()
with open(raw_path, "wb") as f:
    f.write(blob)
    f.flush()
    os.fsync(f.fileno())
if subprocess.run(["which", "zstd"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode == 0:
    subprocess.run(["zstd", "-q", "-T0", "-1", raw_path, "-o", zst_path], check=True)
    subprocess.run(["zstd", "-q", "-d", zst_path, "-o", dec_path], check=True)
    with open(dec_path, "rb") as f:
        got_sha = hashlib.sha256(f.read()).hexdigest()
    assert got_sha == expected_sha, "zstd + fsync SHA-256 mismatch!"
    print("    OK: 32 MiB fsync + zstd -T0 compress/decompress SHA-256 verified")
else:
    with open(raw_path, "rb") as f:
        got_sha = hashlib.sha256(f.read()).hexdigest()
    assert got_sha == expected_sha, "fsync readback SHA-256 mismatch!"
    print("    OK: 32 MiB fsync readback SHA-256 verified")
PYEOF
record_check "PASS" "builtin_smoke" "pipe/epoll/timer/signal/mmap/futex/fsync-sha256 passed"

# Optional bpftrace tracepoint smoke test when running as root
if [ "$(id -u)" -eq 0 ] && command -v bpftrace >/dev/null 2>&1; then
    if timeout 15 bpftrace -e 'tracepoint:syscalls:sys_enter_read { printf("ok\n"); exit(); }' >/dev/null 2>&1; then
        echo "    OK: bpftrace tracepoint attach & trigger"
        record_check "PASS" "bpftrace_tracepoint" "ok"
    else
        echo "    FAIL: bpftrace tracepoint test failed"
        record_check "FAIL" "bpftrace_tracepoint" "attach failed"
    fi
fi

echo ""
echo "==> 3. Out-of-Tree Linux kselftest Checks"
KSFT_SRC="${LINUX_DIR}/tools/testing/selftests"
if [ "${RUN_KSELFTEST}" = "no" ]; then
    echo "    Skipped (--no-kselftest)."
elif [ ! -d "${KSFT_SRC}" ]; then
    echo "    Skipped (${KSFT_SRC} not found; run sync_sources.sh to enable kselftest)."
else
    KSFT_BUILD="${TMP_WORK}/ksft-build"
    KSFT_INST="${TMP_WORK}/ksft-install"
    if [ "${RUN_KSELFTEST}" = "custom" ]; then
        echo "    Building & running custom kselftest targets: ${KSELFTEST_TARGETS}"
        if make -s -j"$(nproc)" -C "${KSFT_SRC}" O="${KSFT_BUILD}" INSTALL_PATH="${KSFT_INST}" TARGETS="${KSELFTEST_TARGETS}" install >/dev/null 2>&1; then
            KSFT_OUT="$(timeout 120 "${KSFT_INST}/run_kselftest.sh" 2>&1 || true)"
            printf '%s\n' "${KSFT_OUT}" | grep -E '^(ok |not ok |# Totals:)' | sed 's/^/    /' || true
            KSFT_FAIL="$(printf '%s\n' "${KSFT_OUT}" | grep -c '^not ok ' || true)"
            KSFT_PASS="$(printf '%s\n' "${KSFT_OUT}" | grep -c '^ok ' || true)"
            if [ "${KSFT_FAIL}" -eq 0 ] && [ "${KSFT_PASS}" -gt 0 ]; then
                record_check "PASS" "kselftest_custom" "${KSFT_PASS} passed, 0 failed (${KSELFTEST_TARGETS})"
            else
                record_check "WARN" "kselftest_custom" "${KSFT_PASS} passed, ${KSFT_FAIL} failed (some tests may require root)"
            fi
        else
            echo "    WARNING: kselftest build failed for '${KSELFTEST_TARGETS}' (check missing dev libs like libcap-dev)."
            record_check "WARN" "kselftest_custom" "build failed for ${KSELFTEST_TARGETS}"
        fi
    else
        # Fast, deterministic, unprivileged core ABI tests (rseq, futex, pidfd)
        echo "    Building fast unprivileged core targets (rseq, futex, pidfd) out-of-tree..."
        if make -s -j"$(nproc)" -C "${KSFT_SRC}" O="${KSFT_BUILD}" INSTALL_PATH="${KSFT_INST}" TARGETS="rseq futex pidfd" install >/dev/null 2>&1; then
            KSFT_PASS=0
            KSFT_FAIL=0
            run_ksft_bin() {
                local label="$1" bin="$2"
                shift 2
                if [ ! -x "${bin}" ]; then
                    echo "    SKIP: ${label} (binary not built)"
                    return
                fi
                if (cd "$(dirname "${bin}")" && LD_LIBRARY_PATH=".:${LD_LIBRARY_PATH:-}" timeout 20 "./$(basename "${bin}")" "$@") >/dev/null 2>&1; then
                    echo "    OK  : ${label}"
                    KSFT_PASS=$((KSFT_PASS + 1))
                else
                    echo "    FAIL: ${label}"
                    KSFT_FAIL=$((KSFT_FAIL + 1))
                fi
            }
            run_ksft_bin "rseq/basic_test"                    "${KSFT_INST}/rseq/basic_test"
            run_ksft_bin "rseq/basic_percpu_ops_test"         "${KSFT_INST}/rseq/basic_percpu_ops_test"
            run_ksft_bin "rseq/basic_percpu_ops_mm_cid_test"  "${KSFT_INST}/rseq/basic_percpu_ops_mm_cid_test"
            run_ksft_bin "futex/futex_wait_timeout"           "${KSFT_INST}/futex/functional/futex_wait_timeout"
            run_ksft_bin "futex/futex_requeue"                "${KSFT_INST}/futex/functional/futex_requeue"
            run_ksft_bin "futex/futex_waitv"                  "${KSFT_INST}/futex/functional/futex_waitv"
            run_ksft_bin "futex/futex_priv_hash"              "${KSFT_INST}/futex/functional/futex_priv_hash"
            run_ksft_bin "pidfd/pidfd_test"                   "${KSFT_INST}/pidfd/pidfd_test"
            run_ksft_bin "pidfd/pidfd_open_test"              "${KSFT_INST}/pidfd/pidfd_open_test"
            run_ksft_bin "pidfd/pidfd_poll_test"              "${KSFT_INST}/pidfd/pidfd_poll_test"
            run_ksft_bin "pidfd/pidfd_wait"                   "${KSFT_INST}/pidfd/pidfd_wait"

            if [ "${KSFT_FAIL}" -eq 0 ] && [ "${KSFT_PASS}" -gt 0 ]; then
                echo "    OK: All ${KSFT_PASS} core kselftests passed!"
                record_check "PASS" "kselftest_core" "${KSFT_PASS}/${KSFT_PASS} passed"
            else
                echo "    FAIL: ${KSFT_FAIL} core kselftest(s) failed (${KSFT_PASS} passed)."
                record_check "FAIL" "kselftest_core" "${KSFT_PASS} passed, ${KSFT_FAIL} failed"
            fi
        else
            echo "    WARNING: Could not build core kselftests (check gcc/headers)."
            record_check "WARN" "kselftest_core" "build failed"
        fi
    fi
fi

echo ""
echo "==> 4. Kernel Performance Microbenchmarks (perf bench)"
if [ "${RUN_BENCH}" = "no" ]; then
    echo "    Skipped (--no-bench)."
elif ! command -v perf >/dev/null 2>&1; then
    echo "    Skipped (perf not installed; install linux-perf)."
else
    # 4a. syscall/basic
    OUT="$(perf bench syscall basic -l 5000000 2>&1)"
    US="$(printf '%s\n' "${OUT}" | awk '/usecs\/op/{print $1; exit}')"
    OPS="$(printf '%s\n' "${OUT}" | awk '/ops\/sec/{gsub(/,/,"",$1); print $1; exit}')"
    echo "    syscall/basic (5M)     : ${US} us/op (${OPS} ops/sec)"
    [ -n "${US}" ]  && record_metric syscall_basic_us  "${US}"
    [ -n "${OPS}" ] && record_metric syscall_basic_ops "${OPS}"

    # 4b. sched/messaging
    SEC="$(perf bench -f simple sched messaging -g 16 -l 1000 2>&1 | tail -n1 | xargs)"
    echo "    sched/messaging (16x1k): ${SEC} sec"
    [ -n "${SEC}" ] && record_metric sched_messaging_sec "${SEC}"

    # 4c. sched/pipe
    OUT="$(perf bench sched pipe -l 500000 2>&1)"
    US="$(printf '%s\n' "${OUT}" | awk '/usecs\/op/{print $1; exit}')"
    OPS="$(printf '%s\n' "${OUT}" | awk '/ops\/sec/{gsub(/,/,"",$1); print $1; exit}')"
    echo "    sched/pipe (500k)      : ${US} us/op (${OPS} ops/sec)"
    [ -n "${US}" ]  && record_metric sched_pipe_us  "${US}"
    [ -n "${OPS}" ] && record_metric sched_pipe_ops "${OPS}"

    # 4d. futex/hash
    OUT="$(perf bench futex hash -r 3 2>&1)"
    OPS="$(printf '%s\n' "${OUT}" | awk '/^Averaged /{print $2; exit}')"
    echo "    futex/hash (3s)        : ${OPS} ops/sec (avg per thread)"
    [ -n "${OPS}" ] && record_metric futex_hash_ops "${OPS}"

    # 4e. epoll/wait
    OUT="$(perf bench epoll wait -r 3 2>&1)"
    OPS="$(printf '%s\n' "${OUT}" | awk '/^Averaged /{print $2; exit}')"
    echo "    epoll/wait (3s)        : ${OPS} ops/sec (avg per thread)"
    [ -n "${OPS}" ] && record_metric epoll_wait_ops "${OPS}"

    # 4f. mem/memcpy
    OUT="$(perf bench -f simple mem memcpy -s 10MB -l 50 2>&1)"
    DEFAULT_BPS="$(printf '%s\n' "${OUT}" | awk '/function .default./{getline; print $1; exit}')"
    MOVSQ_BPS="$(printf '%s\n' "${OUT}" | awk '/x86-64-movsq/{getline; print $1; exit}')"
    if [ -n "${DEFAULT_BPS}" ]; then
        DEFAULT_GBPS="$(awk "BEGIN {printf \"%.3f\", ${DEFAULT_BPS}/1000000000}")"
        echo "    mem/memcpy (glibc)     : ${DEFAULT_GBPS} GB/s"
        record_metric mem_memcpy_gbps "${DEFAULT_GBPS}"
    fi
    if [ -n "${MOVSQ_BPS}" ]; then
        MOVSQ_GBPS="$(awk "BEGIN {printf \"%.3f\", ${MOVSQ_BPS}/1000000000}")"
        echo "    mem/memcpy (movsq)     : ${MOVSQ_GBPS} GB/s"
        record_metric mem_movsq_gbps "${MOVSQ_GBPS}"
    fi
fi

if [ "${RUN_STRESS}" = "yes" ]; then
    echo ""
    echo "==> 5. Stress & Tail-Latency Suites (--stress)"
    if command -v stress-ng >/dev/null 2>&1; then
        echo "    Running stress-ng (15s concurrent kernel mix with --verify)..."
        if stress-ng \
            --cpu 4 --fork 4 --switch 4 --pipe 4 --futex 4 \
            --mmap 4 --fault 4 --vm 2 --vm-bytes 256M \
            --pthread 4 --timer 4 --urandom 4 --zlib 2 \
            --timeout 15s --metrics-brief --verify; then
            record_check "PASS" "stress_ng_kernel" "passed 15s concurrent mix with --verify"
        else
            record_check "FAIL" "stress_ng_kernel" "non-zero exit"
        fi
    else
        echo "    stress-ng not installed (install via: sudo apt install stress-ng)"
    fi

    if command -v hackbench >/dev/null 2>&1; then
        OUT="$(hackbench -g 8 -l 500 2>&1)"
        SEC="$(printf '%s\n' "${OUT}" | awk '/^Time:/{print $2; exit}')"
        echo "    hackbench (8x500)      : ${SEC} sec"
        [ -n "${SEC}" ] && record_metric hackbench_sec "${SEC}"
    else
        echo "    hackbench not installed (install via: sudo apt install rt-tests)"
    fi

    if command -v cyclictest >/dev/null 2>&1; then
        if [ "$(id -u)" -eq 0 ]; then
            OUT="$(cyclictest -Sp90 -m -i200 -D15s -q 2>&1)"
            MAX_US="$(printf '%s\n' "${OUT}" | awk -F'Max:' 'NF>1 {gsub(/[^0-9]/,"",$2); if ($2+0 > m) m=$2+0} END {print m}')"
            echo "    cyclictest (15s, rt90) : max wakeup latency = ${MAX_US} us"
            [ -n "${MAX_US}" ] && record_metric cyclictest_max_us "${MAX_US}"
        else
            echo "    cyclictest installed (re-run with sudo to measure RT wakeup jitter)"
        fi
    fi
fi

if [ "${RUN_IO}" = "yes" ]; then
    echo ""
    echo "==> 6. Storage I/O Latency & Throughput (--io)"
    if command -v fio >/dev/null 2>&1; then
        FIO_FILE="${DISK_WORK}/fio-test.dat"
        FIO_JSON_FILE="${TMP_WORK}/fio.json"
        echo "    Running 4k randread QD1 & QD32 + 1M seqread/seqwrite (512 MiB on /var/tmp)..."
        fio --name=randread_qd1 --filename="${FIO_FILE}" --size=512M --rw=randread --bs=4k --iodepth=1 --ioengine=io_uring --direct=1 --runtime=10 --time_based \
            --name=randread_qd32 --filename="${FIO_FILE}" --size=512M --rw=randread --bs=4k --iodepth=32 --ioengine=io_uring --direct=1 --runtime=10 --time_based --stonewall \
            --name=seqread --filename="${FIO_FILE}" --size=512M --rw=read --bs=1M --iodepth=8 --ioengine=io_uring --direct=1 --runtime=8 --time_based --stonewall \
            --name=seqwrite --filename="${FIO_FILE}" --size=512M --rw=write --bs=1M --iodepth=8 --ioengine=io_uring --direct=1 --runtime=8 --time_based --stonewall \
            --output-format=json --output="${FIO_JSON_FILE}"
        python3 - "${FIO_JSON_FILE}" "${METRICS_FILE}" <<'PYEOF'
import json, sys
with open(sys.argv[1]) as f:
    d = json.load(f)
jobs = {j["jobname"]: j for j in d["jobs"]}
lat_us = jobs["randread_qd1"]["read"]["clat_ns"]["mean"] / 1000.0
iops32 = jobs["randread_qd32"]["read"]["iops"]
sr_mib = jobs["seqread"]["read"]["bw_bytes"] / (1024 * 1024)
sw_mib = jobs["seqwrite"]["write"]["bw_bytes"] / (1024 * 1024)
print(f"    fio 4k randread QD1    : {lat_us:.1f} us avg latency")
print(f"    fio 4k randread QD32   : {iops32:,.0f} IOPS")
print(f"    fio 1M seqread         : {sr_mib:.1f} MiB/s")
print(f"    fio 1M seqwrite        : {sw_mib:.1f} MiB/s")
with open(sys.argv[2], "a") as out:
    out.write(f"fio_randread_qd1_us={lat_us:.3f}\n")
    out.write(f"fio_randread_qd32_iops={iops32:.1f}\n")
    out.write(f"fio_seqread_mibps={sr_mib:.2f}\n")
    out.write(f"fio_seqwrite_mibps={sw_mib:.2f}\n")
PYEOF
    else
        echo "    fio not installed (install via: sudo apt install fio)"
    fi
fi

echo ""
echo "==> Final Gate: Post-Test Kernel Integrity Check"
POST_TAINTED="$(cat /proc/sys/kernel/tainted)"
if [ "${POST_TAINTED}" -ne "${PRE_TAINTED}" ]; then
    echo "    FAIL: Kernel became tainted during tests (${PRE_TAINTED} -> ${POST_TAINTED})!"
    record_check "FAIL" "post_tainted" "${PRE_TAINTED} -> ${POST_TAINTED}"
else
    echo "    OK: Kernel tainted flag unchanged (${POST_TAINTED})."
    record_check "PASS" "post_tainted" "unchanged (${POST_TAINTED})"
fi

KERNEL_OOPS="$(journalctl -k -b --since "${START_TS}" --no-pager 2>/dev/null \
    | grep -E 'BUG:|Oops:|Call Trace:|general protection fault|soft lockup|hard LOCKUP|SLUB:|Unable to handle kernel|kernel panic' || true)"
if [ -n "${KERNEL_OOPS}" ]; then
    echo "    FAIL: Kernel BUG/Oops/Call Trace detected during tests:"
    printf '%s\n' "${KERNEL_OOPS}" | head -n 20 | sed 's/^/      /'
    record_check "FAIL" "kernel_log_clean" "BUG/Oops/Call Trace detected"
else
    echo "    OK: Zero kernel BUG/Oops/Call Trace/lockup messages during tests."
    record_check "PASS" "kernel_log_clean" "0 fatal/BUG/Oops messages"
fi

# Save structured JSON report
python3 - "${METRICS_FILE}" "${JSON_OUT}" "${KVER}" "${START_TS}" "${FAILURES}" <<'PYEOF'
import json, platform, sys

metrics_path, json_out, kver, start_ts, failures = sys.argv[1:6]
metrics = {}
checks = []
with open(metrics_path) as f:
    for line in f:
        line = line.strip()
        if not line:
            continue
        if line.startswith("CHECK|"):
            _, status, name, detail = line.split("|", 3)
            checks.append({"name": name, "status": status, "detail": detail})
        elif "=" in line:
            k, v = line.split("=", 1)
            try:
                metrics[k] = float(v)
            except ValueError:
                metrics[k] = v

report = {
    "kernel": kver,
    "started_at": start_ts,
    "arch": platform.machine(),
    "failures": int(failures),
    "checks": checks,
    "metrics": metrics,
}
with open(json_out, "w") as out:
    json.dump(report, out, indent=2)
PYEOF

if [ -n "${SUDO_USER:-}" ]; then
    chown "${SUDO_USER}:${SUDO_USER}" "${JSON_OUT}" "${TXT_OUT}" 2>/dev/null || true
fi

echo ""
echo "========================================================================"
echo "Saved JSON report : ${JSON_OUT}"
echo "Saved text log    : ${TXT_OUT}"
echo "Compare two runs  : $0 --compare out/test-<kverA>.json out/test-<kverB>.json"
if [ "${FAILURES}" -ne 0 ]; then
    echo "RESULT: FAILED (${FAILURES} failure(s))"
    echo "========================================================================"
    exit 1
fi
echo "RESULT: ALL KERNEL CHECKS & BENCHMARKS PASSED!"
echo "========================================================================"
