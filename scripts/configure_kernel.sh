#!/usr/bin/env bash
set -euo pipefail

# shellcheck source=common.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/common.sh"

mkdir -p "${OUT_DIR}"

if [ ! -f "${DISTRO_BASE_CFG}" ]; then
    echo "ERROR: Distro baseline config not found at ${DISTRO_BASE_CFG}" >&2
    exit 1
fi

cd "${LINUX_DIR}"

if [ -n "$(git status --porcelain --untracked-files=no)" ]; then
    echo "ERROR: ${LINUX_DIR} has uncommitted tracked changes (would append '+' to kernel.release)." >&2
    git status -sb >&2
    exit 1
fi

CPU_VENDOR="$(detect_cpu_vendor)"
echo "==> Host CPU vendor: ${CPU_VENDOR:-unknown} | NUMA=${ENABLE_NUMA} | NR_CPUS=${NR_CPUS}"

export CC=clang
export LD=ld.lld
export LLVM=1
export LLVM_IAS=1

echo "==> Copying distro baseline config: ${DISTRO_BASE_CFG}"
cp "${DISTRO_BASE_CFG}" .config

echo "==> Running initial olddefconfig with Clang/LLVM..."
make CC=clang LD=ld.lld LLVM=1 LLVM_IAS=1 olddefconfig

SC="./scripts/config"

echo "==> Applying stability-hardened CachyOS + native CPU optimizations..."

# 1. Identity
"${SC}" \
    --set-str LOCALVERSION "${LOCALVERSION_V1}" \
    -d LOCALVERSION_AUTO

# 2. Compiler, ThinLTO, -O2, ORC Unwinder, register-zeroing balance
"${SC}" \
    -d LTO_NONE -d LTO_CLANG_FULL -d LTO_CLANG_THIN_DIST -e LTO_CLANG_THIN \
    -e CC_OPTIMIZE_FOR_PERFORMANCE -d CC_OPTIMIZE_FOR_PERFORMANCE_O3 -d CC_OPTIMIZE_FOR_SIZE \
    -d UNWINDER_FRAME_POINTER -e UNWINDER_ORC \
    -d ZERO_CALL_USED_REGS

# 3. CPU Target & Topology
"${SC}" \
    -d GENERIC_CPU -d MZEN4 -e X86_NATIVE_CPU \
    -e SCHED_MC_PRIO \
    -d MAXSMP -d CPUMASK_OFFSTACK --set-val NR_CPUS "${NR_CPUS}" \
    -d X86_EXTENDED_PLATFORM \
    -e X86_POSTED_MSI \
    -d X86_KERNEL_IBT

if [ "${CPU_VENDOR}" = "GenuineIntel" ]; then
    "${SC}" -e INTEL_HFI_THERMAL
fi

if [ "${ENABLE_NUMA}" = "yes" ]; then
    "${SC}" -e NUMA
else
    "${SC}" -d NUMA -d NUMA_BALANCING -d DMA_NUMA_CMA
fi

# 4. Scheduler, Preemption & Tick
"${SC}" \
    -e CACHY \
    -e SCHED_BORE \
    -e SCHED_CLASS_EXT \
    -e SCHED_AUTOGROUP \
    -e IRQ_TIME_ACCOUNTING \
    -e PREEMPT -d PREEMPT_LAZY -e PREEMPT_DYNAMIC \
    -d HZ_100 -d HZ_250 -d HZ_300 -d HZ_500 -d HZ_600 -d HZ_750 -e HZ_1000 --set-val HZ 1000 \
    -d RCU_EXPERT

# 5. I/O & Storage (mq-deadline, ADIOS/kyber/BFQ built-in, cgroup iolatency)
"${SC}" \
    -e MQ_IOSCHED_DEADLINE \
    -e MQ_IOSCHED_ADIOS -d MQ_IOSCHED_DEFAULT_ADIOS \
    -e MQ_IOSCHED_KYBER \
    -e IOSCHED_BFQ \
    -e BLK_CGROUP_IOLATENCY \
    -e SATA_AHCI \
    -e BLK_DEV_DM -m DM_CRYPT

# 6. Networking (TCP BBRv3 + Fair Queueing default, CUBIC built-in fallback)
"${SC}" \
    -e TCP_CONG_ADVANCED \
    -e TCP_CONG_BBR3 -e TCP_CONG_CUBIC \
    -d DEFAULT_CUBIC -d DEFAULT_BBR -e DEFAULT_BBR3 --set-str DEFAULT_TCP_CONG bbr3 \
    -e NET_SCH_DEFAULT \
    -e NET_SCH_FQ -e NET_SCH_FQ_CODEL \
    -d DEFAULT_FQ_CODEL -e DEFAULT_FQ --set-str DEFAULT_NET_SCH fq

# 7. Memory & Compression (THP madvise, shmem/tmpfs advise, ZSWAP zstd on, ZRAM zstd, MGLRU)
"${SC}" \
    -e TRANSPARENT_HUGEPAGE -e TRANSPARENT_HUGEPAGE_MADVISE -d TRANSPARENT_HUGEPAGE_ALWAYS \
    -d TRANSPARENT_HUGEPAGE_SHMEM_HUGE_NEVER -e TRANSPARENT_HUGEPAGE_SHMEM_HUGE_ADVISE \
    -d TRANSPARENT_HUGEPAGE_TMPFS_HUGE_NEVER -e TRANSPARENT_HUGEPAGE_TMPFS_HUGE_ADVISE \
    -e ZSWAP -e ZSWAP_DEFAULT_ON -e ZSWAP_SHRINKER_DEFAULT_ON \
    -d ZSWAP_COMPRESSOR_DEFAULT_LZO -e ZSWAP_COMPRESSOR_DEFAULT_ZSTD --set-str ZSWAP_COMPRESSOR_DEFAULT zstd \
    -e CRYPTO_ZSTD \
    -m ZRAM -d ZRAM_DEF_COMP_LZORLE -e ZRAM_DEF_COMP_ZSTD --set-str ZRAM_DEF_COMP zstd -e ZRAM_MULTI_COMP \
    -e LRU_GEN -e LRU_GEN_ENABLED

# 8. Strip Distro Runtime Debug Overhead
"${SC}" \
    -d DEBUG_VFS \
    -d X86_DEBUG_FPU \
    -d ACPI_DEBUGGER \
    -d PM_ADVANCED_DEBUG \
    -d DEBUG_MISC \
    -d THERMAL_EMULATION \
    -d THERMAL_STATISTICS \
    -d CRYPTO_KRB5_SELFTESTS \
    -d IWLWIFI_DEBUG

# 9. Preserve Ubuntu/Debian AppArmor, Snap, Boot & Desktop Safety
"${SC}" \
    -e SECURITY_APPARMOR -e DEFAULT_SECURITY_APPARMOR -d DEFAULT_SECURITY_DAC \
    --set-str LSM "landlock,lockdown,yama,integrity,apparmor,bpf" \
    -e SQUASHFS -e SQUASHFS_COMP_CACHE_FULL \
    -e BLK_DEV_LOOP -e VFAT_FS -e EXT4_FS \
    -e HID -e USB_HID -e HID_GENERIC \
    --set-str DRM_I915_FORCE_PROBE ""

# 10. Build Hygiene, BTF (C-only), Certs, Module Compression & Signing
"${SC}" \
    -d RUST -d GENDWARFKSYMS \
    -e DEBUG_INFO -e DEBUG_INFO_DWARF5 -d DEBUG_INFO_NONE -d DEBUG_INFO_REDUCED \
    -e DEBUG_INFO_BTF -e DEBUG_INFO_BTF_MODULES \
    --set-str SYSTEM_TRUSTED_KEYS "" \
    --set-str SYSTEM_REVOCATION_KEYS "" \
    -e MODULE_COMPRESS -e MODULE_COMPRESS_ZSTD -e MODULE_COMPRESS_ALL \
    -e MODULE_SIG -e MODULE_SIG_ALL -d MODULE_SIG_FORCE \
    -d WERROR -d KVM_WERROR \
    --set-val FRAME_WARN 1024

echo "==> Running final olddefconfig & resolving kernel.release with Clang/LLVM..."
make CC=clang LD=ld.lld LLVM=1 LLVM_IAS=1 LOCALVERSION="" olddefconfig
make CC=clang LD=ld.lld LLVM=1 LLVM_IAS=1 LOCALVERSION="" include/config/kernel.release

KERNELRELEASE="$(cat include/config/kernel.release)"
echo "==> Resolved KERNELRELEASE: ${KERNELRELEASE}"
if [[ "${KERNELRELEASE}" != *"${LOCALVERSION_V1}" ]] || [[ "${KERNELRELEASE}" == *+ ]]; then
    echo "ERROR: Unexpected KERNELRELEASE '${KERNELRELEASE}' (expected suffix '${LOCALVERSION_V1}', no '+')" >&2
    exit 1
fi

cp .config "${OUT_DIR}/config-${KERNELRELEASE}"

EXTRA_SPEC="$(printf '%s\n' "${EXTRA_REQUIRED_CONFIGS[@]+"${EXTRA_REQUIRED_CONFIGS[@]}"}")"

echo "==> Running automated v1 Config & Hardening Audit..."
python3 - "${LINUX_DIR}/.config" "${DISTRO_BASE_CFG}" "${CACHY_REF_CFG}" "${OUT_DIR}/config-diff.txt" \
    "${LOCALVERSION_V1}" "${ENABLE_NUMA}" "${NR_CPUS}" "${CPU_VENDOR}" "${EXTRA_SPEC}" <<'PYEOF'
import os, re, sys

cfg_path, base_path, cachy_path, diff_out, localver, enable_numa, nr_cpus, cpu_vendor, extra_spec = sys.argv[1:10]

def parse(path):
    d = {}
    if not os.path.exists(path):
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
ub = parse(base_path)
ca = parse(cachy_path)

expected = {
    # Compiler / LTO / Unwinder
    "CONFIG_CC_IS_CLANG": "y",
    "CONFIG_LD_IS_LLD": "y",
    "CONFIG_LTO_CLANG_THIN": "y",
    "CONFIG_LTO_NONE": "n",
    "CONFIG_CC_OPTIMIZE_FOR_PERFORMANCE": "y",
    "CONFIG_CC_OPTIMIZE_FOR_PERFORMANCE_O3": "n",
    "CONFIG_UNWINDER_ORC": "y",
    "CONFIG_UNWINDER_FRAME_POINTER": "n",
    "CONFIG_ZERO_CALL_USED_REGS": "n",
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
    # I/O & Storage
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
    # Networking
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
    # Memory & Compression
    "CONFIG_TRANSPARENT_HUGEPAGE_MADVISE": "y",
    "CONFIG_TRANSPARENT_HUGEPAGE_ALWAYS": "n",
    "CONFIG_TRANSPARENT_HUGEPAGE_SHMEM_HUGE_ADVISE": "y",
    "CONFIG_TRANSPARENT_HUGEPAGE_TMPFS_HUGE_ADVISE": "y",
    "CONFIG_ZSWAP_DEFAULT_ON": "y",
    "CONFIG_ZSWAP_SHRINKER_DEFAULT_ON": "y",
    "CONFIG_ZSWAP_COMPRESSOR_DEFAULT_ZSTD": "y",
    "CONFIG_CRYPTO_ZSTD": "y",
    "CONFIG_ZRAM_DEF_COMP_ZSTD": "y",
    "CONFIG_ZRAM_MULTI_COMP": "y",
    "CONFIG_LRU_GEN_ENABLED": "y",
    # Debug trims
    "CONFIG_DEBUG_VFS": "n",
    "CONFIG_X86_DEBUG_FPU": "n",
    "CONFIG_ACPI_DEBUGGER": "n",
    "CONFIG_PM_ADVANCED_DEBUG": "n",
    "CONFIG_DEBUG_MISC": "n",
    "CONFIG_IWLWIFI_DEBUG": "n",
    # Desktop & Ubuntu/Debian OS parity
    "CONFIG_USB_HID": "y",
    "CONFIG_HID_GENERIC": "y",
    "CONFIG_SQUASHFS": "y",
    "CONFIG_SQUASHFS_COMP_CACHE_FULL": "y",
    "CONFIG_BLK_DEV_LOOP": "y",
    "CONFIG_SECURITY_APPARMOR": "y",
    "CONFIG_DEFAULT_SECURITY_APPARMOR": "y",
    "CONFIG_LSM": '"landlock,lockdown,yama,integrity,apparmor,bpf"',
    # Hardening & Lockup Detectors
    "CONFIG_STACKPROTECTOR_STRONG": "y",
    "CONFIG_VMAP_STACK": "y",
    "CONFIG_FORTIFY_SOURCE": "y",
    "CONFIG_HARDENED_USERCOPY": "y",
    "CONFIG_HARDENED_USERCOPY_DEFAULT_ON": "y",
    "CONFIG_SLAB_FREELIST_HARDENED": "y",
    "CONFIG_SLAB_FREELIST_RANDOM": "y",
    "CONFIG_SHUFFLE_PAGE_ALLOCATOR": "y",
    "CONFIG_INIT_ON_ALLOC_DEFAULT_ON": "y",
    "CONFIG_CPU_MITIGATIONS": "y",
    "CONFIG_SOFTLOCKUP_DETECTOR": "y",
    "CONFIG_HARDLOCKUP_DETECTOR": "y",
    "CONFIG_DETECT_HUNG_TASK": "y",
    "CONFIG_PANIC_ON_OOPS": "n",
    "CONFIG_FRAME_WARN": "1024",
    # Build hygiene & BTF
    "CONFIG_DEBUG_INFO_BTF": "y",
    "CONFIG_DEBUG_INFO_BTF_MODULES": "y",
    "CONFIG_SYSTEM_TRUSTED_KEYS": '""',
    "CONFIG_SYSTEM_REVOCATION_KEYS": '""',
    "CONFIG_MODULE_COMPRESS_ZSTD": "y",
    "CONFIG_MODULE_COMPRESS_ALL": "y",
    "CONFIG_MODULE_SIG_ALL": "y",
    "CONFIG_LOCALVERSION": f'"{localver}"',
}

if cpu_vendor == "GenuineIntel":
    expected["CONFIG_INTEL_HFI_THERMAL"] = "y"
    expected["CONFIG_KVM_INTEL"] = "m"
elif cpu_vendor == "AuthenticAMD":
    expected["CONFIG_KVM_AMD"] = "m"

for line in extra_spec.splitlines():
    line = line.strip()
    if not line or "=" not in line:
        continue
    k, v = line.split("=", 1)
    expected[k.strip()] = v.strip()

failures = []
for k, want in expected.items():
    got = cfg.get(k, "<missing>")
    if got != want:
        failures.append((k, want, got))

if cfg.get("CONFIG_RUST", "n") != "n":
    failures.append(("CONFIG_RUST", "n (or absent)", cfg.get("CONFIG_RUST")))
if cfg.get("CONFIG_GENDWARFKSYMS", "n") != "n":
    failures.append(("CONFIG_GENDWARFKSYMS", "n (or absent)", cfg.get("CONFIG_GENDWARFKSYMS")))

with open(diff_out, "w") as out:
    out.write(f"Config diff: Custom ({cfg_path}) vs Distro ({base_path}) & CachyOS ({cachy_path})\n")
    out.write("=" * 100 + "\n")
    for k in sorted(set(cfg) | set(ub)):
        cv, uv = cfg.get(k, "<missing>"), ub.get(k, "<missing>")
        if cv != uv:
            cav = ca.get(k, "<missing>")
            out.write(f"{k:48s} Distro={uv:14s} -> Custom={cv:14s} (CachyOS={cav})\n")

print(f"Audited {len(expected)} invariants; wrote full diff to {diff_out}.")
if failures:
    print("AUDIT FAILURES:", file=sys.stderr)
    for k, want, got in failures:
        print(f"  {k}: expected {want}, got {got}", file=sys.stderr)
    sys.exit(1)
print("ALL CONFIG & HARDENING INVARIANTS PASSED.")
PYEOF
