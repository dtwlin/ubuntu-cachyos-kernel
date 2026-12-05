#!/usr/bin/env bash
set -euo pipefail

# shellcheck source=common.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/common.sh"

V1_BASE_CFG="${OUT_DIR}/config-${TARGET_KVER_V1}"
PRINT_MITIGATIONS_ONLY="no"

usage() {
    cat >&2 <<EOF
Usage: $0 [--base <config-path>] [--print-mitigations]

Builds the lean v2 kernel config from a v1 baseline config (default:
out/config-\${TARGET_KVER_V1}), automatically tailoring CPU mitigations to
this host's /sys/devices/system/cpu/vulnerabilities/* unless V2_MITIGATION_MODE=manual.
EOF
}

while [ $# -gt 0 ]; do
    case "$1" in
        --base)
            V1_BASE_CFG="${2:?--base requires a path}"
            shift 2
            ;;
        --print-mitigations)
            PRINT_MITIGATIONS_ONLY="yes"
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            echo "ERROR: Unknown option: $1" >&2
            usage
            exit 1
            ;;
    esac
done

# Inspect live CPU vulnerabilities and determine safe-to-disable vs required-on mitigations.
MITIGATION_PLAN="$(python3 - "${V2_MITIGATION_MODE}" "${V2_DISABLE_SLS}" "${V2_MANUAL_DISABLE_MITIGATIONS[*]+${V2_MANUAL_DISABLE_MITIGATIONS[*]}}" <<'PYEOF'
import glob, os, sys

mode, disable_sls, manual_raw = sys.argv[1], sys.argv[2], sys.argv[3]

vulns = {}
for p in sorted(glob.glob("/sys/devices/system/cpu/vulnerabilities/*")):
    try:
        with open(p) as f:
            vulns[os.path.basename(p)] = f.read().strip()
    except OSError:
        pass

def not_affected(name):
    return vulns.get(name, "").lower().startswith("not affected")

to_disable = []
must_keep = ["MITIGATION_SPECTRE_V1", "MITIGATION_SPECTRE_V2"]

if mode == "manual":
    to_disable = [x.strip() for x in manual_raw.split() if x.strip()]
else:
    if not vulns:
        print("ERROR: Could not read /sys/devices/system/cpu/vulnerabilities/* for auto mitigation mode.", file=sys.stderr)
        sys.exit(1)

    simple_map = [
        ("meltdown",                 "MITIGATION_PAGE_TABLE_ISOLATION"),
        ("l1tf",                     "MITIGATION_L1TF"),
        ("mds",                      "MITIGATION_MDS"),
        ("tsx_async_abort",          "MITIGATION_TAA"),
        ("mmio_stale_data",          "MITIGATION_MMIO_STALE_DATA"),
        ("srbds",                    "MITIGATION_SRBDS"),
        ("gather_data_sampling",     "MITIGATION_GDS"),
        ("indirect_target_selection","MITIGATION_ITS"),
        ("tsa",                      "MITIGATION_TSA"),
        ("reg_file_data_sampling",   "MITIGATION_RFDS"),
        ("vmscape",                  "MITIGATION_VMSCAPE"),
        ("spec_store_bypass",        "MITIGATION_SSB"),
    ]
    for vname, sym in simple_map:
        if not_affected(vname):
            to_disable.append(sym)
        elif vname in vulns:
            must_keep.append(sym)

    retbleed_safe = not_affected("retbleed")
    srso_safe = not_affected("spec_rstack_overflow")
    if retbleed_safe:
        to_disable.extend(["MITIGATION_RETBLEED", "MITIGATION_CALL_DEPTH_TRACKING", "MITIGATION_UNRET_ENTRY"])
    else:
        must_keep.append("MITIGATION_RETBLEED")
    if srso_safe:
        to_disable.append("MITIGATION_SRSO")
    else:
        must_keep.append("MITIGATION_SRSO")
    if retbleed_safe and srso_safe:
        to_disable.extend(["MITIGATION_IBPB_ENTRY", "MITIGATION_RETHUNK"])

    sv2 = vulns.get("spectre_v2", "")
    if ("Enhanced / Automatic IBRS" in sv2 or not_affected("spectre_v2")) and retbleed_safe and srso_safe:
        to_disable.append("MITIGATION_RETPOLINE")
    else:
        must_keep.append("MITIGATION_RETPOLINE")
    if "BHI" in sv2:
        must_keep.append("MITIGATION_SPECTRE_BHI")

    if disable_sls == "yes":
        to_disable.append("MITIGATION_SLS")

# Deduplicate preserving order
to_disable = list(dict.fromkeys(to_disable))
must_keep = [m for m in dict.fromkeys(must_keep) if m not in to_disable]

print("DISABLE:" + " ".join(to_disable))
print("KEEP:" + " ".join(must_keep))
PYEOF
)"

DISABLE_MITIGATIONS_LINE="$(printf '%s\n' "${MITIGATION_PLAN}" | sed -n 's/^DISABLE://p')"
KEEP_MITIGATIONS_LINE="$(printf '%s\n' "${MITIGATION_PLAN}" | sed -n 's/^KEEP://p')"

read -r -a DISABLE_MITIGATIONS <<< "${DISABLE_MITIGATIONS_LINE}"
read -r -a KEEP_MITIGATIONS <<< "${KEEP_MITIGATIONS_LINE}"

echo "==> CPU mitigation plan (mode=${V2_MITIGATION_MODE}, SLS_off=${V2_DISABLE_SLS}):"
echo "    Disable (${#DISABLE_MITIGATIONS[@]}): ${DISABLE_MITIGATIONS[*]:-<none>}"
echo "    Keep ON (${#KEEP_MITIGATIONS[@]}): ${KEEP_MITIGATIONS[*]:-<none>}"

if [ "${PRINT_MITIGATIONS_ONLY}" = "yes" ]; then
    exit 0
fi

# Guard against stripping guest paravirt inside a VM
if [ "${BARE_METAL}" = "yes" ] && command -v systemd-detect-virt >/dev/null 2>&1; then
    if VIRT_TYPE="$(systemd-detect-virt 2>/dev/null)" && [ "${VIRT_TYPE}" != "none" ]; then
        echo "ERROR: Detected virtualized environment '${VIRT_TYPE}', but BARE_METAL=yes!" >&2
        echo "       Set BARE_METAL=\"no\" in config.local.env to keep guest paravirt drivers." >&2
        exit 1
    fi
fi

mkdir -p "${OUT_DIR}"

if [ ! -f "${V1_BASE_CFG}" ]; then
    echo "ERROR: v1 baseline config not found at ${V1_BASE_CFG}" >&2
    echo "       Run ./scripts/configure_kernel.sh first or pass --base <config-path>." >&2
    exit 1
fi

cd "${LINUX_DIR}"

if [ -n "$(git status --porcelain --untracked-files=no)" ]; then
    echo "ERROR: ${LINUX_DIR} has uncommitted tracked changes (would append '+' to kernel.release)." >&2
    git status -sb >&2
    exit 1
fi

CPU_VENDOR="$(detect_cpu_vendor)"
export CC=clang
export LD=ld.lld
export LLVM=1
export LLVM_IAS=1

echo "==> Copying v1 baseline config: ${V1_BASE_CFG}"
cp "${V1_BASE_CFG}" .config

SC="./scripts/config"

echo "==> Applying risk-reviewed v2 optimizations (${LOCALVERSION_V2}, bare-metal=${BARE_METAL})..."

# 1. Identity
"${SC}" \
    --set-str LOCALVERSION "${LOCALVERSION_V2}" \
    -d LOCALVERSION_AUTO

# 2. Apply CPU-tailored mitigation plan
for sym in "${DISABLE_MITIGATIONS[@]}"; do
    [ -n "${sym}" ] && "${SC}" -d "${sym}"
done
for sym in "${KEEP_MITIGATIONS[@]}"; do
    [ -n "${sym}" ] && "${SC}" -e "${sym}"
done

# 3. Disable function-tracer family (-pg -mfentry) while keeping FTRACE core,
#    kprobes/uprobes/events, FTRACE_SYSCALLS, and BPF_LSM for bpftrace/bcc
"${SC}" \
    -d LIVEPATCH \
    -d STACK_TRACER \
    -d FUNCTION_PROFILER \
    -d FPROBE \
    -d FUNCTION_GRAPH_TRACER \
    -d FUNCTION_TRACER \
    -e FTRACE \
    -e KPROBES -e KPROBE_EVENTS \
    -e UPROBES -e UPROBE_EVENTS \
    -e BPF_EVENTS -e FTRACE_SYSCALLS -e BPF_LSM

# 4. Bare-metal host: disable guest paravirtualization (KVM host unaffected)
if [ "${BARE_METAL}" = "yes" ]; then
    "${SC}" \
        -d HYPERVISOR_GUEST \
        -d PARAVIRT -d PARAVIRT_XXL -d PARAVIRT_SPINLOCKS -d PARAVIRT_CLOCK \
        -d XEN -d XEN_DOM0 -d XEN_PV -d XEN_PVHVM_GUEST -d XEN_PVH \
        -d HYPERV -d HYPERV_TIMER \
        -d AMD_MEM_ENCRYPT
fi

# 5. Disable debug & crash-dump overhead (keep BTF/DWARF5 for eBPF/bpftrace)
"${SC}" \
    -d UBSAN \
    -d SLUB_DEBUG \
    -d KFENCE \
    -d PAGE_POISONING \
    -d DEBUG_BUGVERBOSE \
    -d DEBUG_WX \
    -d CRASH_DUMP \
    -d KEXEC -d KEXEC_FILE -d KEXEC_JUMP -d KEXEC_HANDOVER

# 6. Disable extra scheduler/task accounting & lockup watchdogs
#    (keep TASKSTATS, TASK_XACCT, TASK_IO_ACCOUNTING, PSI, IRQ_TIME_ACCOUNTING;
#     LATENCYTOP must be off because it does 'select SCHEDSTATS')
"${SC}" \
    -d LATENCYTOP \
    -d SCHEDSTATS \
    -d TASK_DELAY_ACCT \
    -d SCHED_CORE \
    -d LOCKUP_DETECTOR \
    -d SOFTLOCKUP_DETECTOR \
    -d HARDLOCKUP_DETECTOR \
    -d DETECT_HUNG_TASK

# 7. Disable 8 unused LSMs while keeping AppArmor, Landlock, Lockdown, Yama, BPF
#    and INTEGRITY platform/machine keyrings for UEFI Secure Boot MOK loading
"${SC}" \
    -d IMA -d EVM \
    -d SECURITY_SELINUX \
    -d SECURITY_SMACK \
    -d SECURITY_TOMOYO \
    -d SECURITY_IPE \
    -d SECURITY_SAFESETID \
    -d SECURITY_INFINIBAND \
    --set-str LSM "landlock,lockdown,yama,apparmor,bpf"

# 8. Hardening (adjusted Profile 2): keep INIT_STACK_ALL_ZERO and core memory/stack protections
"${SC}" \
    -d INIT_ON_ALLOC_DEFAULT_ON \
    -d RANDOMIZE_KSTACK_OFFSET_DEFAULT \
    -d SLAB_FREELIST_RANDOM \
    -e INIT_STACK_ALL_ZERO -d INIT_STACK_NONE \
    -e HARDENED_USERCOPY -e HARDENED_USERCOPY_DEFAULT_ON \
    -e SLAB_FREELIST_HARDENED \
    -e LIST_HARDENED \
    -e STACKPROTECTOR_STRONG \
    -e FORTIFY_SOURCE \
    -e VMAP_STACK

# 9. Explicitly keep unchanged-on-purpose choices
"${SC}" \
    -e IOMMU_DEFAULT_DMA_LAZY -d IOMMU_DEFAULT_PASSTHROUGH \
    -e SHUFFLE_PAGE_ALLOCATOR \
    -d AUTOFDO_CLANG

echo "==> Running olddefconfig & resolving kernel.release with Clang/LLVM..."
make CC=clang LD=ld.lld LLVM=1 LLVM_IAS=1 LOCALVERSION="" olddefconfig
make CC=clang LD=ld.lld LLVM=1 LLVM_IAS=1 LOCALVERSION="" include/config/kernel.release

KERNELRELEASE="$(cat include/config/kernel.release)"
echo "==> Resolved KERNELRELEASE: ${KERNELRELEASE}"
if [[ "${KERNELRELEASE}" != *"${LOCALVERSION_V2}" ]] || [[ "${KERNELRELEASE}" == *+ ]]; then
    echo "ERROR: Unexpected KERNELRELEASE '${KERNELRELEASE}' (expected suffix '${LOCALVERSION_V2}', no '+')" >&2
    exit 1
fi

cp .config "${OUT_DIR}/config-${KERNELRELEASE}"

EXTRA_SPEC="$(printf '%s\n' "${EXTRA_REQUIRED_CONFIGS[@]+"${EXTRA_REQUIRED_CONFIGS[@]}"}")"

echo "==> Running automated v2 Config & Invariant Audit..."
python3 - "${LINUX_DIR}/.config" "${V1_BASE_CFG}" "${STOCK_REF_CFG}" "${CACHY_REF_CFG}" "${OUT_DIR}/config-diff-v2.txt" \
    "${LOCALVERSION_V2}" "${ENABLE_NUMA}" "${NR_CPUS}" "${BARE_METAL}" "${CPU_VENDOR}" \
    "${DISABLE_MITIGATIONS_LINE}" "${KEEP_MITIGATIONS_LINE}" "${EXTRA_SPEC}" <<'PYEOF'
import os, re, sys

(cfg_path, v1_path, stock_path, cachy_path, diff_out,
 localver, enable_numa, nr_cpus, bare_metal, cpu_vendor,
 disable_mits_str, keep_mits_str, extra_spec) = sys.argv[1:14]

def parse(path):
    d = {}
    if not path or not os.path.exists(path):
        return d
    with open(path) as f:
        for line in f:
            line = line.strip()
            m = re.match(r'^(CONFIG_[A-Z0-9_]+)=(.+)$', line)
            if m:
                d[m.group(1)] = m.group(2)
            else:
                m2 = re.match(r'^# (CONFIG_[A-Z0-9_]+) is not set$', line)
                if m2:
                    d[m2.group(1)] = 'n'
    return d

cfg = parse(cfg_path)
v1 = parse(v1_path)
st = parse(stock_path)
ca = parse(cachy_path)

exact = {
    # Identity
    "CONFIG_LOCALVERSION": f'"{localver}"',
    "CONFIG_LOCALVERSION_AUTO": "n",
    # Compiler / LTO / Unwinder / AutoFDO
    "CONFIG_CC_IS_CLANG": "y",
    "CONFIG_LD_IS_LLD": "y",
    "CONFIG_LTO_CLANG_THIN": "y",
    "CONFIG_LTO_NONE": "n",
    "CONFIG_CC_OPTIMIZE_FOR_PERFORMANCE": "y",
    "CONFIG_CC_OPTIMIZE_FOR_PERFORMANCE_O3": "n",
    "CONFIG_UNWINDER_ORC": "y",
    "CONFIG_UNWINDER_FRAME_POINTER": "n",
    "CONFIG_ZERO_CALL_USED_REGS": "n",
    "CONFIG_AUTOFDO_CLANG": "n",
    # CPU / Topology
    "CONFIG_X86_NATIVE_CPU": "y",
    "CONFIG_MAXSMP": "n",
    "CONFIG_NR_CPUS": nr_cpus,
    "CONFIG_NUMA": "y" if enable_numa == "yes" else "n",
    "CONFIG_X86_EXTENDED_PLATFORM": "n",
    "CONFIG_X86_POSTED_MSI": "y",
    "CONFIG_X86_KERNEL_IBT": "n",
    "CONFIG_SCHED_MC_PRIO": "y",
    # Scheduler & Tick
    "CONFIG_CACHY": "y",
    "CONFIG_SCHED_BORE": "y",
    "CONFIG_SCHED_CLASS_EXT": "y",
    "CONFIG_SCHED_AUTOGROUP": "y",
    "CONFIG_IRQ_TIME_ACCOUNTING": "y",
    "CONFIG_PREEMPT": "y",
    "CONFIG_PREEMPT_LAZY": "n",
    "CONFIG_PREEMPT_DYNAMIC": "y",
    "CONFIG_HZ_1000": "y",
    "CONFIG_HZ": "1000",
    "CONFIG_NO_HZ_FULL": "y",
    "CONFIG_CONTEXT_TRACKING_USER_FORCE": "n",
    "CONFIG_RCU_EXPERT": "n",
    "CONFIG_RCU_LAZY": "y",
    "CONFIG_RCU_LAZY_DEFAULT_OFF": "y",
    # CPU mitigations framework
    "CONFIG_CPU_MITIGATIONS": "y",
    # FTRACE core & eBPF/bpftrace tracing (must stay ON)
    "CONFIG_FTRACE": "y",
    "CONFIG_KPROBES": "y",
    "CONFIG_KPROBE_EVENTS": "y",
    "CONFIG_UPROBES": "y",
    "CONFIG_UPROBE_EVENTS": "y",
    "CONFIG_BPF": "y",
    "CONFIG_BPF_SYSCALL": "y",
    "CONFIG_BPF_JIT": "y",
    "CONFIG_BPF_EVENTS": "y",
    "CONFIG_FTRACE_SYSCALLS": "y",
    "CONFIG_BPF_LSM": "y",
    "CONFIG_DEBUG_INFO_BTF": "y",
    "CONFIG_DEBUG_INFO_BTF_MODULES": "y",
    # Accounting preserved for desktop/tools
    "CONFIG_TASKSTATS": "y",
    "CONFIG_TASK_XACCT": "y",
    "CONFIG_TASK_IO_ACCOUNTING": "y",
    "CONFIG_PSI": "y",
    # I/O & Storage & Crypto
    "CONFIG_MQ_IOSCHED_DEADLINE": "y",
    "CONFIG_MQ_IOSCHED_ADIOS": "y",
    "CONFIG_MQ_IOSCHED_DEFAULT_ADIOS": "n",
    "CONFIG_MQ_IOSCHED_KYBER": "y",
    "CONFIG_IOSCHED_BFQ": "y",
    "CONFIG_BLK_CGROUP_IOLATENCY": "y",
    "CONFIG_SATA_AHCI": "y",
    "CONFIG_BLK_DEV_DM": "y",
    "CONFIG_DM_CRYPT": "m",
    "CONFIG_EXT4_FS": "y",
    "CONFIG_VFAT_FS": "y",
    "CONFIG_FUSE_FS": "y",
    "CONFIG_OVERLAY_FS": "m",
    "CONFIG_TMPFS": "y",
    # Networking & Firewall
    "CONFIG_TCP_CONG_BBR3": "y",
    "CONFIG_DEFAULT_BBR3": "y",
    "CONFIG_DEFAULT_TCP_CONG": '"bbr3"',
    "CONFIG_TCP_CONG_CUBIC": "y",
    "CONFIG_NET_SCH_DEFAULT": "y",
    "CONFIG_NET_SCH_FQ": "y",
    "CONFIG_DEFAULT_FQ": "y",
    "CONFIG_DEFAULT_NET_SCH": '"fq"',
    "CONFIG_NF_TABLES": "m",
    "CONFIG_IP_NF_IPTABLES": "m",
    "CONFIG_TUN": "y",
    "CONFIG_WIREGUARD": "m",
    # Memory & Compression
    "CONFIG_TRANSPARENT_HUGEPAGE_MADVISE": "y",
    "CONFIG_TRANSPARENT_HUGEPAGE_ALWAYS": "n",
    "CONFIG_TRANSPARENT_HUGEPAGE_SHMEM_HUGE_ADVISE": "y",
    "CONFIG_TRANSPARENT_HUGEPAGE_TMPFS_HUGE_ADVISE": "y",
    "CONFIG_ZSWAP_DEFAULT_ON": "y",
    "CONFIG_ZSWAP_SHRINKER_DEFAULT_ON": "y",
    "CONFIG_ZSWAP_COMPRESSOR_DEFAULT_ZSTD": "y",
    "CONFIG_CRYPTO_ZSTD": "y",
    "CONFIG_ZRAM": "m",
    "CONFIG_ZRAM_DEF_COMP_ZSTD": "y",
    "CONFIG_ZRAM_MULTI_COMP": "y",
    "CONFIG_LRU_GEN_ENABLED": "y",
    # Desktop & Ubuntu/Debian OS Parity
    "CONFIG_KVM": "m",
    "CONFIG_USB_HID": "y",
    "CONFIG_HID_GENERIC": "y",
    "CONFIG_INPUT_EVDEV": "y",
    "CONFIG_INPUT_UINPUT": "y",
    "CONFIG_BACKLIGHT_CLASS_DEVICE": "y",
    "CONFIG_ACPI_AC": "y",
    "CONFIG_ACPI_BATTERY": "y",
    "CONFIG_ACPI_BUTTON": "y",
    "CONFIG_IOMMU_DEFAULT_DMA_LAZY": "y",
    "CONFIG_IOMMU_DEFAULT_PASSTHROUGH": "n",
    "CONFIG_SQUASHFS": "y",
    "CONFIG_SQUASHFS_COMP_CACHE_FULL": "y",
    "CONFIG_BLK_DEV_LOOP": "y",
    # Security / AppArmor / Snap / D-Bus / UEFI MOK Keyrings
    "CONFIG_AUDIT": "y",
    "CONFIG_AUDITSYSCALL": "y",
    "CONFIG_SECCOMP": "y",
    "CONFIG_SECCOMP_FILTER": "y",
    "CONFIG_SECURITY_APPARMOR": "y",
    "CONFIG_DEFAULT_SECURITY_APPARMOR": "y",
    "CONFIG_SECURITY_LANDLOCK": "y",
    "CONFIG_SECURITY_LOCKDOWN_LSM": "y",
    "CONFIG_SECURITY_YAMA": "y",
    "CONFIG_INTEGRITY": "y",
    "CONFIG_INTEGRITY_PLATFORM_KEYRING": "y",
    "CONFIG_INTEGRITY_MACHINE_KEYRING": "y",
    "CONFIG_LSM": '"landlock,lockdown,yama,apparmor,bpf"',
    # Hardening Retained (Adjusted Profile 2)
    "CONFIG_INIT_STACK_ALL_ZERO": "y",
    "CONFIG_INIT_STACK_NONE": "n",
    "CONFIG_HARDENED_USERCOPY": "y",
    "CONFIG_HARDENED_USERCOPY_DEFAULT_ON": "y",
    "CONFIG_SLAB_FREELIST_HARDENED": "y",
    "CONFIG_LIST_HARDENED": "y",
    "CONFIG_STACKPROTECTOR_STRONG": "y",
    "CONFIG_FORTIFY_SOURCE": "y",
    "CONFIG_VMAP_STACK": "y",
    "CONFIG_SHUFFLE_PAGE_ALLOCATOR": "y",
    "CONFIG_PANIC_ON_OOPS": "n",
    "CONFIG_FRAME_WARN": "1024",
    # Hardening Trimmed (Adjusted Profile 2)
    "CONFIG_INIT_ON_ALLOC_DEFAULT_ON": "n",
    "CONFIG_RANDOMIZE_KSTACK_OFFSET_DEFAULT": "n",
    "CONFIG_SLAB_FREELIST_RANDOM": "n",
    # Build Hygiene
    "CONFIG_SYSTEM_TRUSTED_KEYS": '""',
    "CONFIG_SYSTEM_REVOCATION_KEYS": '""',
    "CONFIG_MODULE_COMPRESS_ZSTD": "y",
    "CONFIG_MODULE_COMPRESS_ALL": "y",
    "CONFIG_MODULE_SIG_ALL": "y",
}

if cpu_vendor == "GenuineIntel":
    exact["CONFIG_INTEL_HFI_THERMAL"] = "y"
    exact["CONFIG_X86_INTEL_PSTATE"] = "y"
    exact["CONFIG_INTEL_IOMMU"] = "y"
    exact["CONFIG_KVM_INTEL"] = "m"
elif cpu_vendor == "AuthenticAMD":
    exact["CONFIG_X86_AMD_PSTATE"] = "y"
    exact["CONFIG_AMD_IOMMU"] = "y"
    exact["CONFIG_KVM_AMD"] = "m"

for sym in keep_mits_str.split():
    exact["CONFIG_" + sym] = "y"

for line in extra_spec.splitlines():
    line = line.strip()
    if not line or "=" not in line:
        continue
    k, v = line.split("=", 1)
    exact[k.strip()] = v.strip()

must_be_off = [
    # Function-tracer family
    "CONFIG_LIVEPATCH",
    "CONFIG_STACK_TRACER",
    "CONFIG_FUNCTION_PROFILER",
    "CONFIG_FPROBE",
    "CONFIG_FPROBE_EVENTS",
    "CONFIG_FUNCTION_GRAPH_TRACER",
    "CONFIG_FUNCTION_TRACER",
    "CONFIG_DYNAMIC_FTRACE",
    # Debug & crash
    "CONFIG_UBSAN",
    "CONFIG_SLUB_DEBUG",
    "CONFIG_KFENCE",
    "CONFIG_PAGE_POISONING",
    "CONFIG_DEBUG_BUGVERBOSE",
    "CONFIG_DEBUG_WX",
    "CONFIG_CRASH_DUMP",
    "CONFIG_KEXEC",
    "CONFIG_KEXEC_FILE",
    "CONFIG_DEBUG_VFS",
    "CONFIG_X86_DEBUG_FPU",
    "CONFIG_ACPI_DEBUGGER",
    "CONFIG_PM_ADVANCED_DEBUG",
    "CONFIG_DEBUG_MISC",
    "CONFIG_IWLWIFI_DEBUG",
    # Accounting & watchdogs
    "CONFIG_LATENCYTOP",
    "CONFIG_SCHEDSTATS",
    "CONFIG_TASK_DELAY_ACCT",
    "CONFIG_SCHED_CORE",
    "CONFIG_LOCKUP_DETECTOR",
    "CONFIG_SOFTLOCKUP_DETECTOR",
    "CONFIG_HARDLOCKUP_DETECTOR",
    "CONFIG_DETECT_HUNG_TASK",
    # 8 Unused LSMs
    "CONFIG_IMA",
    "CONFIG_EVM",
    "CONFIG_SECURITY_SELINUX",
    "CONFIG_SECURITY_SMACK",
    "CONFIG_SECURITY_TOMOYO",
    "CONFIG_SECURITY_IPE",
    "CONFIG_SECURITY_SAFESETID",
    "CONFIG_SECURITY_INFINIBAND",
    # Toolchain hygiene
    "CONFIG_RUST",
    "CONFIG_GENDWARFKSYMS",
]

disable_mits = disable_mits_str.split()
for sym in disable_mits:
    must_be_off.append("CONFIG_" + sym)
if "MITIGATION_CALL_DEPTH_TRACKING" in disable_mits:
    must_be_off.extend(["CONFIG_CALL_PADDING", "CONFIG_CALL_THUNKS"])

if bare_metal == "yes":
    must_be_off.extend([
        "CONFIG_HYPERVISOR_GUEST",
        "CONFIG_PARAVIRT",
        "CONFIG_PARAVIRT_XXL",
        "CONFIG_PARAVIRT_SPINLOCKS",
        "CONFIG_PARAVIRT_CLOCK",
        "CONFIG_XEN",
        "CONFIG_HYPERV",
        "CONFIG_AMD_MEM_ENCRYPT",
        "CONFIG_KVM_GUEST",
    ])

failures = []
for k, want in exact.items():
    got = cfg.get(k, "<missing>")
    if got != want:
        failures.append((k, want, got))

for k in dict.fromkeys(must_be_off):
    got = cfg.get(k, "n")
    if got != "n":
        failures.append((k, "n (or absent)", got))

total_checks = len(exact) + len(set(must_be_off))

with open(diff_out, "w") as out:
    out.write(f"Config diff: v2 ({cfg_path}) vs v1 ({v1_path})\n")
    out.write(f"Reference columns: Distro ({stock_path}), CachyOS ({cachy_path})\n")
    out.write("=" * 116 + "\n")
    changed = 0
    for k in sorted(set(cfg) | set(v1)):
        v2v, v1v = cfg.get(k, "<absent>"), v1.get(k, "<absent>")
        if v2v != v1v:
            changed += 1
            stv = st.get(k, "<absent>")
            cav = ca.get(k, "<absent>")
            out.write(f"{k:48s} v1={v1v:12s} -> v2={v2v:12s} (Distro={stv:10s} CachyOS={cav})\n")
    out.write("=" * 116 + "\n")
    out.write(f"Total changed symbols between v1 and v2: {changed}\n")

print(f"Audited {total_checks} invariants ({len(exact)} exact + {len(set(must_be_off))} disabled); {changed} symbols changed vs v1; diff written to {diff_out}.")
if failures:
    print("AUDIT FAILURES:", file=sys.stderr)
    for k, want, got in failures:
        print(f"  {k}: expected {want}, got {got}", file=sys.stderr)
    sys.exit(1)
print("ALL v2 CONFIG & INVARIANT CHECKS PASSED.")
PYEOF
