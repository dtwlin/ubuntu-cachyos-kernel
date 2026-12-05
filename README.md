# CachyOS-Tuned Linux Kernel Builder for Ubuntu / Debian (`x86_64`)

A reproducible, safety-gated workflow for building, auditing, Secure-Boot-signing, and side-by-side installing performance-optimized [CachyOS](https://github.com/CachyOS/linux) Linux kernels on Ubuntu / Debian `x86_64` desktops and laptops.

The pipeline starts from your running distro `.config` (preserving hardware drivers, desktop plumbing, AppArmor, Snaps, and LUKS/LVM boot support), layers CachyOS kernel patches and native Clang ThinLTO tuning on top, and enforces automated verification gates before anything touches `/boot` or GRUB.

> [!CAUTION]
> **Read [Adapting for a Different PC](#adapting-for-a-different-pc) before building on new hardware.** Several v2 config options (CPU vulnerability mitigations, single-socket topology, bare-metal paravirt removal, and hardware audit assertions) are **hardware-specific** and must match the target machine's CPU, storage stack, and drivers.

---

## Design Principles & Anti-Brick Guarantees

| Guarantee | How it is enforced |
|---|---|
| **No destructive disk/EFI edits** | Zero changes to partitions, LUKS headers, LVM, `/etc/fstab`, `/etc/crypttab`, or EFI bootloader binaries |
| **Side-by-side `.deb` packages** | Every custom build uses a distinct `KERNELRELEASE`; your stock distro kernel (`linux-generic`) and previous working custom kernel remain intact |
| **A broken kernel cannot stick** | `install_and_sign.sh` pins your working fallback in GRUB **before** initramfs checks; new kernels are test-booted via one-shot `grub-reboot` |
| **Verified Secure Boot signing** | Signs a temp copy of `vmlinuz` with a persistent local MOK and passes `sbverify` **before** replacing `/boot/vmlinuz-*` |
| **Automated pre-boot gates** | 230+ Kconfig invariant assertions, full `.o.cmd` compiler-flag scan, `0` `objtool` warnings, `.BTF`/`.orc_unwind` checks, `100%` `lsmod` module parity, and initramfs parity |
| **Reversible system tuning** | Runtime tweaks live in 3 isolated managed files with `--dry-run` preview and `--undo` rollback |

---

## Repository Layout

```text
.
├── .gitignore                      # Excludes upstream clones, out/ build artifacts, and config.local.env
├── README.md
├── config.env                      # Shared generic defaults (kernel tag, suffixes, topology, mitigation mode)
├── config.local.env                # Optional per-machine overrides (gitignored)
└── scripts/
    ├── common.sh                   # Dynamic ROOT_DIR, config.env/config.local.env loader & distro/CPU helpers
    ├── sync_sources.sh             # Unprivileged: clone/update CachyOS linux, config & patches, commit cleanly
    ├── configure_kernel.sh         # Unprivileged: v1 baseline config (distro base + CachyOS + Clang ThinLTO)
    ├── configure_kernel_v2.sh      # Unprivileged: v2 lean desktop config + auto CPU mitigation audit
    ├── build_deb.sh                # Unprivileged: clean Clang/LLD ThinLTO build -> .deb packages in out/
    ├── verify_artifacts.sh         # Unprivileged: pre-boot gates (banner, BTF/ORC, compiler flags, objtool, lsmod)
    ├── install_and_sign.sh         # sudo: side-by-side install, pin fallback first, MOK sign, initramfs verify
    ├── apply_runtime_tweaks.sh     # sudo (--dry-run unprivileged): sysctl, SSD I/O udev rule, audit=0 (+ --undo)
    ├── promote_default_kernel.sh   # sudo: promote verified kernel to GRUB default & set menu timeout
    └── test_kernel.sh              # Unprivileged (optional sudo): health, kselftest, perf bench, stress/IO & --compare
```

Generated directories (automatically ignored by `.gitignore`):
- `linux/`, `linux-cachyos/`, `kernel-patches/` — upstream Git clones
- `out/` — compiled `.deb` packages, `.buildinfo`/`.changes`, build logs, config snapshots, and diffs
- `config.local.env` — your per-machine overrides (keeps `git status` clean)

---

## What Optimizations Are Included

### 1. Baseline CachyOS + Native Build (`configure_kernel.sh`)
- **Toolchain & Codegen:** Clang + LLD **ThinLTO** (`CONFIG_LTO_CLANG_THIN=y`), `-O2`, native CPU tuning (`CONFIG_X86_NATIVE_CPU=y` / `-march=native`), `CONFIG_UNWINDER_ORC=y` (no frame-pointer overhead), `CONFIG_ZERO_CALL_USED_REGS=n`.
- **Scheduler & Tick:** CachyOS **BORE** scheduler (`CONFIG_SCHED_BORE=y`), `CONFIG_CACHY=y`, `CONFIG_SCHED_CLASS_EXT=y`, `CONFIG_PREEMPT=y` + `PREEMPT_DYNAMIC`, **1000 Hz** tick, `NO_HZ_FULL`.
- **Single-Socket Desktop Topology:** `NR_CPUS=64`, `MAXSMP=n`, `NUMA=n`, `X86_EXTENDED_PLATFORM=n`, `X86_POSTED_MSI=y`. *(Re-enable `NUMA` on multi-socket/multi-NUMA systems.)*
- **Networking:** **TCP BBRv3** + **Fair Queueing (`fq`)** default (`DEFAULT_TCP_CONG="bbr3"`, `DEFAULT_NET_SCH="fq"`), keeping CUBIC built-in.
- **Memory & Storage:** **MGLRU** (`LRU_GEN_ENABLED=y`), **ZSWAP** (`zstd`, enabled + shrinker on), **ZRAM** (`zstd`, multi-comp), **THP `madvise`** (including shmem/tmpfs `advise`), `SQUASHFS_COMP_CACHE_FULL=y`, built-in `mq-deadline` / `kyber` / `bfq` / `adios`.
- **Distro Debug Cleanup:** Disables `DEBUG_VFS`, `X86_DEBUG_FPU`, `ACPI_DEBUGGER`, `PM_ADVANCED_DEBUG`, `DEBUG_MISC`, `THERMAL_EMULATION`, `THERMAL_STATISTICS`, `IWLWIFI_DEBUG`.
- **Distro Compatibility Preserved:** `APPARMOR`, `SQUASHFS`, `BLK_DEV_LOOP`, `FUSE_FS`, `AUDIT=y` (required by `dbus-broker --audit` and `apparmor.service`), `DEBUG_INFO_BTF` + `DWARF5`, `HID`/`USB_HID`/`HID_GENERIC` built-in, ZSTD module compression & signing.

### 2. Lean Desktop Profile (`configure_kernel_v2.sh` — *"Less Debuggable Is OK"*)
Builds on top of v1 to strip compile-time and runtime overhead that is unnecessary on a dedicated bare-metal desktop:
- **Hardware-Tailored CPU Mitigations:** Disables only the mitigations your CPU reports as `Not affected` (removing `-mretpoline-external-thunk`, `-mindirect-branch-cs-prefix`, `-mfunction-return=thunk-extern`, `-mharden-sls=all`, `-fpatchable-function-entry=16,16`) while keeping **all active mitigations** for your chip enabled.
- **Function-Tracer Family Removed (`-pg -mfentry` gone):** Disables `FUNCTION_TRACER`, `FUNCTION_GRAPH_TRACER`, `STACK_TRACER`, `FUNCTION_PROFILER`, `FPROBE`, and `LIVEPATCH`. Keeps `FTRACE` core, `KPROBES`/`UPROBES`/`*_EVENTS`, `BPF_EVENTS`, `FTRACE_SYSCALLS`, and `BPF_LSM`.
  - *Trade-off:* `bpftrace` tracepoints, uprobes, profile/interval events, and `BPF_LSM` work out of the box, while `fentry:`/`fexit:` are unavailable and `bpftrace kprobe:` requires `--traceable-functions` (since `/sys/kernel/debug/tracing/available_filter_functions` is only created by `DYNAMIC_FTRACE`).
- **Bare-Metal Host Trim:** Disables guest paravirtualization (`HYPERVISOR_GUEST`, `PARAVIRT*`, `XEN`, `HYPERV`, `AMD_MEM_ENCRYPT`) while preserving KVM host support (`KVM`, `KVM_INTEL`/`KVM_AMD`).
- **Debug, Crash & Accounting Trim:** Disables `UBSAN`, `SLUB_DEBUG` (removes `/proc/slabinfo`), `KFENCE`, `PAGE_POISONING`, `DEBUG_BUGVERBOSE`, `DEBUG_WX`, `CRASH_DUMP`, `KEXEC*`, `LATENCYTOP` (which otherwise selects `SCHEDSTATS`), `SCHEDSTATS`, `TASK_DELAY_ACCT`, `SCHED_CORE`, and soft/hard lockup & hung-task detectors. Keeps `TASKSTATS`, `TASK_XACCT`, `TASK_IO_ACCOUNTING`, and `PSI`.
- **Unused LSM Trim:** Disables `IMA`, `EVM`, `SELinux`, `Smack`, `TOMOYO`, `IPE`, `SafeSetID`, and `InfiniBand` LSMs, setting `LSM="landlock,lockdown,yama,apparmor,bpf"`. Keeps `INTEGRITY` platform/machine keyrings for UEFI Secure Boot MOK loading.
- **Balanced Hardening:** Relaxes `INIT_ON_ALLOC_DEFAULT_ON`, `RANDOMIZE_KSTACK_OFFSET_DEFAULT`, and `SLAB_FREELIST_RANDOM`, while **keeping** `INIT_STACK_ALL_ZERO`, `HARDENED_USERCOPY`, `SLAB_FREELIST_HARDENED`, `LIST_HARDENED`, `STACKPROTECTOR_STRONG`, `FORTIFY_SOURCE`, `VMAP_STACK`, and `IOMMU_DEFAULT_DMA_LAZY`.

### 3. Runtime System Tuning (`apply_runtime_tweaks.sh`)
Applied separately **only after** the new kernel passes its post-boot health check (supports `--dry-run` and `--undo`):
1. **`/etc/sysctl.d/99-custom-performance.conf`:** `net.core.default_qdisc = fq` (overrides Ubuntu's `55-bufferbloat.conf` and refreshes multiqueue NICs via `tc qdisc replace dev <iface> root mq` to keep per-TX-queue parallelism), `vm.dirty_ratio = 10`, `vm.dirty_background_ratio = 3`, `vm.vfs_cache_pressure = 50`, `-kernel.nmi_watchdog = 0`.
2. **`/etc/udev/rules.d/60-ioschedulers.rules`:** Whole-disk rules (`ENV{DEVTYPE}=="disk"`) setting `mq-deadline` for non-rotational SATA/MMC drives and `bfq` for rotational HDDs (NVMe keeps `none`).
3. **`/etc/default/grub.d/91-custom-cmdline.cfg`:** Idempotently appends `audit=0` to `GRUB_CMDLINE_LINUX_DEFAULT` (normal entries only, recovery entries untouched).
   - *Trade-off:* AppArmor continues enforcing profiles, but stops logging denial records to audit.

### Intentionally Excluded Options
- **`-O3`:** Higher UB and stack-frame bloat risk under Clang ThinLTO for negligible real-world gain over `-O2`.
- **`THP=always`:** Can cause latency stutters from memory compaction on 16 GiB-class desktops; `madvise` is safer.
- **`CONFIG_X86_KERNEL_IBT=y`:** Known `objtool` + ThinLTO jump-table fragility.
- **`IOMMU_DEFAULT_PASSTHROUGH=y`:** Weakens DMA protection on Thunderbolt/USB4 systems for minimal storage gain.
- **`INIT_STACK_NONE=y`:** Small (~1%) gain at the expense of uninitialized-stack stability/security risks.
- **`CONFIG_AUDIT=n`:** Breaks Ubuntu `dbus-broker-launch --audit` and `apparmor.service`; use `audit=0` at boot instead.

---

## Adapting for a Different PC

All scripts resolve `ROOT_DIR` dynamically from their own location and load [config.env](config.env) followed by an optional gitignored `config.local.env`. To customize for another PC without modifying tracked scripts, create `config.local.env` with only the keys you want to override.

### 1. CPU Vulnerabilities (Auto-Detected in v2, Always Preview First)
By default (`V2_MITIGATION_MODE="auto"`), `configure_kernel_v2.sh` inspects `/sys/devices/system/cpu/vulnerabilities/*` on the live host and disables **only** mitigations reported as `Not affected` while keeping **every active mitigation** enabled and audited. Preview what it will select on your CPU before building:
```bash
grep . /sys/devices/system/cpu/vulnerabilities/*
./scripts/configure_kernel_v2.sh --print-mitigations
```
- **AMD Zen CPUs:** `spec_rstack_overflow` (`SRSO`) is active, so `MITIGATION_SRSO`, `MITIGATION_RETHUNK`, `MITIGATION_IBPB_ENTRY`, and `MITIGATION_RETPOLINE` stay **on** automatically while Intel-only mitigations (`L1TF`, `MDS`, `TAA`, `MMIO_STALE_DATA`, `SRBDS`, `GDS`, `ITS`, `RFDS`) are disabled.
- **Older Intel CPUs (Skylake / Coffee Lake / Cascade Lake):** Affected mitigations (`PAGE_TABLE_ISOLATION`, `L1TF`, `MDS`, `TAA`, `RETBLEED`, `RETPOLINE`, `CALL_DEPTH_TRACKING`, etc.) stay **on** automatically.
- **Manual override:** Set `V2_MITIGATION_MODE="manual"` and `V2_MANUAL_DISABLE_MITIGATIONS=(...)` in `config.local.env` if you prefer explicit control.

### 2. CPU Vendor, Topology, VM & Extra Hardware Checks
- **Intel vs. AMD:** `configure_kernel*.sh` auto-detects `GenuineIntel` vs. `AuthenticAMD` for P-state, IOMMU, and KVM checks.
- **Multi-socket / Multi-NUMA workstations:** Set `ENABLE_NUMA="yes"` (and increase `NR_CPUS` if >64 threads) in `config.local.env`.
- **Virtual machines:** `configure_kernel_v2.sh` detects VMs via `systemd-detect-virt` and aborts if `BARE_METAL="yes"`. Set `BARE_METAL="no"` in `config.local.env` to keep guest paravirt drivers (`HYPERVISOR_GUEST`, `PARAVIRT*`, `KVM_GUEST`, `XEN`, `HYPERV`).
- **Extra hardware assertions:** Add critical driver checks to `EXTRA_REQUIRED_CONFIGS=(...)` in `config.local.env` (for example `"CONFIG_DRM_AMDGPU=m"`, `"CONFIG_R8169=m"`). `verify_artifacts.sh` also checks **100% `lsmod` module parity** automatically on every host.
- **DKMS / Out-of-tree modules (NVIDIA, OpenZFS, VirtualBox):** Verify DKMS builds cleanly under Clang (`CC=clang LD=ld.lld LLVM=1`) and sign out-of-tree `.ko` modules with your MOK if Secure Boot is enabled.

### 3. Storage, Initramfs & Distro Auto-Detection
- **Initramfs:** `install_and_sign.sh` supports both `dracut` (`lsinitrd`) and `initramfs-tools` (`update-initramfs` / `lsinitramfs`), and dynamically checks only the boot components present in your fallback initrd and root filesystem (`ext4`/`btrfs`/`xfs`, LUKS, LVM, AHCI, NVMe, Intel VMD, AES-NI).
- **Distro codename & naming:** `KDEB_CHANGELOG_DIST` auto-detects from `/etc/os-release`, and `LOCALVERSION_V1` / `LOCALVERSION_V2` / `KERNEL_TAG` can be overridden in `config.local.env`.

---

## Prerequisites

Install the build, packaging, BTF, and Secure Boot signing toolchain (Ubuntu / Debian):

```bash
sudo apt update
sudo apt install -y \
  clang lld llvm build-essential bc bison flex \
  libssl-dev libelf-dev zlib1g-dev dwarves cpio zstd \
  debhelper dpkg-dev rsync python3 git sbsigntool mokutil

# Optional: kernel testing, stress, wakeup-latency, and disk I/O benchmark tools
sudo apt install -y linux-perf stress-ng rt-tests fio
```

Recommended free disk space:
- **Workspace (`/` or `/home`):** ≥25 GiB free for source + ThinLTO build objects + `.deb` output.
- **`/boot`:** ≥200 MiB free (`install_and_sign.sh` checks and aborts if `< 200 MiB` free).

---

## Step-by-Step Workflow

### Phase A — Sync, Configure, Build, Verify & Test-Boot

1. **Sync CachyOS kernel source, config reference & patches (unprivileged):**
   ```bash
   ./scripts/sync_sources.sh
   ```
   Clones `CachyOS/linux`, `CachyOS/linux-cachyos`, and `CachyOS/kernel-patches`, applies BORE + `dkms-clang` patches, and commits them on a local branch so `scripts/setlocalversion` never appends `+`.

2. **Generate config & run automated Kconfig audit (unprivileged):**
   ```bash
   # First time on a machine (builds v1 baseline from running /boot/config-$(uname -r)):
   ./scripts/configure_kernel.sh

   # Optional lean desktop profile (builds v2 on top of v1 after auditing CPU mitigations):
   ./scripts/configure_kernel_v2.sh
   ```

3. **Compile kernel & headers `.deb` packages (unprivileged, ~45–70 min depending on CPU):**
   ```bash
   ./scripts/build_deb.sh
   ```

4. **Run automated pre-boot verification gates (unprivileged):**
   ```bash
   ./scripts/verify_artifacts.sh <TARGET_KVER>
   ```
   Verifies Clang/LLD banner, `.BTF`/`.orc_unwind`, zero forbidden compiler flags across all compiled kernel `.o.cmd` units, required `-flto=thin` / `-march=native` / `-ftrivial-auto-var-init=zero` flags, `0` `objtool` warnings, `vmlinuz` size, and `100%` `lsmod` module parity.

5. **Install side by side, pin fallback, MOK-sign & verify initramfs (`sudo`):**
   ```bash
   sudo ./scripts/install_and_sign.sh <TARGET_KVER> "$(uname -r)"
   ```
   - **First-time Secure Boot enrollment:** On a new machine with UEFI Secure Boot enabled, the script generates a persistent 4096-bit RSA MOK keypair under `/var/lib/shim-signed/mok/` and runs `mokutil --import` once. On reboot, select **Enroll MOK → Continue → Yes → enter password → Reboot** in the blue UEFI MOK Manager. Subsequent kernel builds reuse the enrolled key silently.

6. **Safe one-shot test-boot:**
   Run the exact `sudo grub-reboot '<entry-id>' && sudo reboot` command printed by `install_and_sign.sh`. Because `grub-reboot` is one-shot, a reboot or power cycle automatically returns to your pinned fallback kernel.

7. **Checkpoint A — Post-boot health check:**
   ```bash
   uname -r
   cat /proc/sys/kernel/tainted          # expect 0
   cat /sys/kernel/security/lsm          # verify apparmor & expected LSMs
   grep . /sys/devices/system/cpu/vulnerabilities/*
   systemctl --failed --no-pager
   journalctl -b -p err --no-pager -n 25
   mokutil --sb-state
   ```
   Also run `./scripts/test_kernel.sh` (or `sudo ./scripts/test_kernel.sh --stress --io --tag full` for full stress, RT latency, and SSD I/O verification — see [Testing, Stress Verification & A/B Benchmarking](#testing-stress-verification--ab-benchmarking)) and smoke-test your desktop environment, audio, Wi-Fi/Ethernet, Bluetooth, Snaps/Flatpaks, and suspend/resume.

### Phase B — Runtime Tweaks (Optional, after Checkpoint A passes)

Preview first (unprivileged):
```bash
./scripts/apply_runtime_tweaks.sh --dry-run
```

Apply and reboot back into `<TARGET_KVER>` so `audit=0` takes effect:
```bash
sudo ./scripts/apply_runtime_tweaks.sh
```

**Checkpoint B verification:**
```bash
cat /proc/cmdline
sysctl vm.dirty_ratio vm.dirty_background_ratio vm.vfs_cache_pressure net.core.default_qdisc
tc qdisc show
cat /sys/block/sda/queue/scheduler    # or your primary disk
```

Revert all Phase B changes cleanly at any time:
```bash
sudo ./scripts/apply_runtime_tweaks.sh --undo
```

### Phase C — Promote Default Kernel

Once Checkpoints A and B pass, promote the verified kernel as persistent GRUB default (default timeout: `1` second; Ubuntu's `recordfail` still forces a 30-second menu after any failed boot):
```bash
sudo ./scripts/promote_default_kernel.sh <TARGET_KVER>      # 1s menu
# Or keep a longer menu timeout:
sudo ./scripts/promote_default_kernel.sh <TARGET_KVER> 5    # 5s menu
```

---

### Testing, Stress Verification & A/B Benchmarking

#### Quick Verification (unprivileged, ~30–60s)
```bash
./scripts/test_kernel.sh
```
Checks kernel health (`tainted=0`, zero `Vulnerable` CPU mitigations, LSMs, BTF), runs built-in pipe/epoll/timer/signal/mmap/futex + 32 MiB real-disk `/var/tmp` `fsync`/`zstd` SHA-256 checks, compiles and runs 11 fast out-of-tree Linux `kselftest` core ABI tests (`rseq`, `futex`, `pidfd` without dirtying `linux/`), runs `perf bench` microbenchmarks (`syscall`, `sched`, `futex`, `epoll`, `mem`), and verifies zero kernel `BUG`/`Oops`/`Call Trace`/taint occurred during the run.

#### Full Stress, Wakeup-Latency & Storage I/O Suite (~90s, recommended before promoting)
Install the optional test tools once, then run with `sudo` (so RT-priority `cyclictest` and the `bpftrace` tracepoint check are included; output files in `out/` are automatically `chown`ed back to `$SUDO_USER`):
```bash
sudo apt install -y linux-perf stress-ng rt-tests fio
sudo ./scripts/test_kernel.sh --stress --io --tag full
```
In addition to everything in the quick run, `--stress --io` executes:
- **`stress-ng --verify` (15s concurrent mix, 44 stressors):** desktop-safe concurrent kernel stress (`cpu`, `fork`, `switch`, `pipe`, `futex`, `mmap`, `fault`, `vm`, `pthread`, `timer`, `urandom`, `zlib`) with data-integrity verification — avoids destructive root stressors like `oom-pipe`/`klog`.
- **`hackbench` + `cyclictest` (`rt-tests`):** scheduler throughput (`8x500`) and 15-second RT priority-90 max wakeup jitter (µs) across all CPUs.
- **`fio` (`io_uring`, `O_DIRECT` on `/var/tmp`):** 4k random-read QD1 avg latency, 4k random-read QD32 IOPS, and 1M sequential read/write on real storage (using `/var/tmp` so systems with `tmpfs` `/tmp` don't hit `O_DIRECT` `EINVAL`).
- **`bpftrace` tracepoint check** (when `bpftrace` is installed and running as root).
- **Post-test kernel integrity gate:** fails if `/proc/sys/kernel/tainted` changed or any `BUG:`/`Oops:`/`Call Trace:`/lockup/SLUB error appeared in `journalctl -k` during the run.

Results are written to `out/test-<kver>-full.{json,txt}`. You can also run additional `kselftest` targets explicitly:
```bash
./scripts/test_kernel.sh --kselftest "futex rseq pidfd"
```

#### Optional A/B Comparison Across Kernels
To compare performance against your stock distro kernel (or a previous custom kernel), run `test_kernel.sh` on both kernels and compare the saved JSON reports:
```bash
./scripts/test_kernel.sh --compare out/test-<stock-kver>.json out/test-<custom-kver>.json
```

---

## Upgrading to Newer Kernel Versions

- **Stock distro updates (`apt upgrade`):** Keep `linux-generic` installed and updated. Because `90-custom-kernel-safety.cfg` pins `GRUB_DEFAULT` by exact menuentry ID (not index `0`), distro kernel upgrades leave your custom default intact while keeping a fresh distro fallback in `/boot`.
- **Upgrading your custom kernel:**
  1. Update `KERNEL_TAG`, `KERNEL_MAJOR`, and `KERNEL_VERSION` in `config.env` (or `config.local.env`), or pass them directly:
     ```bash
     ./scripts/sync_sources.sh --update <NEW_KERNEL_TAG> <NEW_KERNEL_MAJOR>
     ```
  2. Carry forward your last proven config via `./scripts/configure_kernel_v2.sh --base out/config-<PREV_KVER>` (`olddefconfig` + invariant audit). On major series bumps (e.g., `7.3` → `7.4`), also review `out/config-diff-v2.txt` against upstream CachyOS/Ubuntu configs for new drivers or CPU mitigations.
  3. Run `build_deb.sh`, `verify_artifacts.sh <NEW_KVER>`, and `sudo install_and_sign.sh <NEW_KVER> "$(uname -r)"`.
  4. Test-boot via `grub-reboot`, verify with `sudo ./scripts/test_kernel.sh --stress --io --tag full`, and promote with `sudo ./scripts/promote_default_kernel.sh <NEW_KVER>`.
- **Pruning old custom kernels:** Keep at least **3 kernels** in `/boot` (current custom + previous working custom + stock distro). Once a new kernel has been stable for several days, purge only the oldest custom kernel:
  ```bash
  sudo apt purge linux-image-<OLD_CUSTOM_KVER> linux-headers-<OLD_CUSTOM_KVER>
  ```

---

## Notable Pitfalls Handled by These Scripts

- **`dpkg-buildpackage >= 1.23` + Kbuild `MAKEFLAGS` clash:** `make bindeb-pkg` can fail with `No rule to make target '--no-print-directory'` when `dpkg-buildpackage` appends flags after Kbuild's `--` separator. `build_deb.sh` runs `scripts/package/mkdebian` directly and invokes `env -u MAKEFLAGS -u MAKELEVEL dpkg-buildpackage`.
- **Skipping multi-GB `-dbg` packages & `libdw-dev`:** Uses `-d -Ppkg.linux-upstream.nokerneldbg` (`libdw-dev:native` is only required for Rust `gendwarfksyms`).
- **GRUB parser prefix collisions:** Matches exact kernel version tokens in `grub.cfg` (so e.g. `7.3.6-cachyos-custom` never matches `7.3.6-cachyos-custom2`), supports Ubuntu's `$menuentry_id_option`, and closes submenus only on unindented `^}`. Includes `--self-test-parser` for offline unit testing.
- **Hidden Kconfig `select` chains:** Explicitly disables `STACK_TRACER` (which selects `FUNCTION_TRACER`) and `LATENCYTOP` (which selects `SCHEDSTATS`).
- **Multiqueue NIC qdisc refresh:** Uses `tc qdisc replace dev <iface> root mq` on `mq` interfaces (attaching the updated `default_qdisc` to every hardware TX queue) instead of replacing `mq` with single-queue `fq`, and leaves `noqueue` interfaces (e.g. Wi-Fi `mac80211`) untouched.
- **MOK enrollment detection:** Compares the key's SHA-1 fingerprint separately against `mokutil --list-enrolled` and `mokutil --list-new` (since `mokutil --test-key` returns `1` for both).

---

## Optional Future Extensions

For further gains after the base workflow is settled:
- **LUKS2 SSD tuning:** Persistent `--allow-discards` (TRIM) and benchmark-gated `--perf-no_read_workqueue` / `--perf-no_write_workqueue` (always back up the LUKS2 header to `/boot` first).
- **AutoFDO Pass 2:** Enable `CONFIG_AUTOFDO_CLANG=y`, save unstripped `vmlinux`, collect an LBR `perf` profile (`BR_INST_RETIRED.NEAR_TAKEN:k`), convert with `llvm-profgen`, and rebuild a separate `-afdo` side-by-side kernel.
- **`x86-64-v3` (`amd64v3`) userspace:** On Ubuntu 25.10+/26.10+ with `x86-64-v3`-capable CPUs, opt into `APT::Architecture-Variants "amd64v3";` for vectorized system libraries.

---

## Disclaimer

Building custom kernels and disabling debug/mitigation options carries inherent risk if misconfigured for your hardware. Always keep a working stock distro kernel installed, never skip CPU vulnerability verification on new machines, and always test new builds with one-shot `grub-reboot` before promoting them.
