#!/usr/bin/env bash
set -euo pipefail

# shellcheck source=common.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/common.sh"

VMLINUX="${LINUX_DIR}/vmlinux"

TARGET_KVER="${1:-}"
if [ -z "${TARGET_KVER}" ]; then
    if [ -f "${LINUX_DIR}/include/config/kernel.release" ]; then
        TARGET_KVER="$(cat "${LINUX_DIR}/include/config/kernel.release")"
    else
        echo "Usage: $0 [TARGET_KVER]" >&2
        exit 1
    fi
fi

BUILD_LOG="${OUT_DIR}/build-${TARGET_KVER}.log"
if [ ! -f "${BUILD_LOG}" ] && [ -f "${OUT_DIR}/build.log" ]; then
    BUILD_LOG="${OUT_DIR}/build.log"
fi

CFG_FILE="${OUT_DIR}/config-${TARGET_KVER}"
if [ ! -f "${CFG_FILE}" ] && [ -f "${LINUX_DIR}/.config" ]; then
    CFG_FILE="${LINUX_DIR}/.config"
fi

if [ ! -f "${VMLINUX}" ]; then
    echo "ERROR: ${VMLINUX} not found." >&2
    exit 1
fi
if [ ! -f "${BUILD_LOG}" ]; then
    echo "ERROR: Build log not found at ${BUILD_LOG}." >&2
    exit 1
fi

shopt -s nullglob
IMAGE_DEBS=("${OUT_DIR}"/linux-image-"${TARGET_KVER}"_"${TARGET_KVER}"-*.deb)
HEADER_DEBS=("${OUT_DIR}"/linux-headers-"${TARGET_KVER}"_"${TARGET_KVER}"-*.deb)

if [ ${#IMAGE_DEBS[@]} -ne 1 ]; then
    echo "ERROR: Expected exactly 1 linux-image .deb for ${TARGET_KVER} in ${OUT_DIR}, found ${#IMAGE_DEBS[@]}" >&2
    exit 1
fi
if [ ${#HEADER_DEBS[@]} -ne 1 ]; then
    echo "ERROR: Expected exactly 1 linux-headers .deb for ${TARGET_KVER} in ${OUT_DIR}, found ${#HEADER_DEBS[@]}" >&2
    exit 1
fi

IMAGE_DEB="${IMAGE_DEBS[0]}"
HEADER_DEB="${HEADER_DEBS[0]}"

echo "==> Verifying artifacts for ${TARGET_KVER}"
echo "    Image deb  : ${IMAGE_DEB}"
echo "    Headers deb: ${HEADER_DEB}"
echo "    Build log  : ${BUILD_LOG}"

echo "==> 1. Verifying vmlinux compiler banner..."
BANNER="$(strings "${VMLINUX}" | grep -m1 '^Linux version ' || true)"
echo "    Banner: ${BANNER}"
echo "${BANNER}" | grep -Fq "Linux version ${TARGET_KVER} " || { echo "FAIL: Missing exact '${TARGET_KVER}' in banner" >&2; exit 1; }
echo "${BANNER}" | grep -qi "clang version" || { echo "FAIL: Not compiled with Clang" >&2; exit 1; }
echo "${BANNER}" | grep -qi "LLD" || { echo "FAIL: Not linked with LLD" >&2; exit 1; }

echo "==> 2. Verifying .BTF and .orc_unwind ELF sections in vmlinux..."
SECTIONS="$(readelf -SW "${VMLINUX}")"
echo "${SECTIONS}" | grep -E '\.BTF|\.orc_unwind'
echo "${SECTIONS}" | grep -q '\.BTF ' || { echo "FAIL: Missing .BTF section in vmlinux" >&2; exit 1; }
echo "${SECTIONS}" | grep -q '\.orc_unwind ' || { echo "FAIL: Missing .orc_unwind section in vmlinux" >&2; exit 1; }

echo "==> 3. Scanning kernel .o.cmd files for compiler flags..."
python3 - "${LINUX_DIR}" "${CFG_FILE}" <<'PYEOF'
import os, re, sys

linux_dir, cfg_file = sys.argv[1], sys.argv[2]

cfg = {}
if cfg_file and os.path.isfile(cfg_file):
    with open(cfg_file) as f:
        for line in f:
            line = line.strip()
            m = re.match(r'^(CONFIG_[A-Z0-9_]+)=(.+)$', line)
            if m:
                cfg[m.group(1)] = m.group(2)

# Derive forbidden/required flags from the kernel's actual .config so both v1/v2 and Intel/AMD work cleanly.
forbidden = []
if cfg.get("CONFIG_CALL_PADDING") != "y":
    forbidden.append("-fpatchable-function-entry")
if cfg.get("CONFIG_MITIGATION_RETHUNK") != "y":
    forbidden.append("-mfunction-return=thunk-extern")
if cfg.get("CONFIG_MITIGATION_SLS") != "y":
    forbidden.append("-mharden-sls")
if cfg.get("CONFIG_MITIGATION_RETPOLINE") != "y":
    forbidden.extend(["-mretpoline-external-thunk", "-mindirect-branch-cs-prefix"])
if cfg.get("CONFIG_FUNCTION_TRACER") != "y":
    forbidden.append("-mfentry")

required = []
if cfg.get("CONFIG_LTO_CLANG_THIN") == "y":
    required.append("-flto=thin")
if cfg.get("CONFIG_X86_NATIVE_CPU") == "y":
    required.append("-march=native")
if cfg.get("CONFIG_INIT_STACK_ALL_ZERO") == "y":
    required.append("-ftrivial-auto-var-init=zero")

scan_roots = ["kernel", "mm", "fs", "net", "block", "ipc", "security", "crypto", "arch/x86/kernel", "drivers"]
core_samples = [
    "kernel/.panic.o.cmd",
    "kernel/sched/.core.o.cmd",
    "mm/.slub.o.cmd",
    "fs/squashfs/.block.o.cmd",
    "block/.blk-core.o.cmd",
    "net/ipv4/.tcp_bbr.o.cmd",
]

scanned = 0
violations = []

for root_rel in scan_roots:
    root_abs = os.path.join(linux_dir, root_rel)
    if not os.path.isdir(root_abs):
        continue
    for dirpath, _, filenames in os.walk(root_abs):
        rel_dir = os.path.relpath(dirpath, linux_dir)
        if rel_dir.startswith("drivers/firmware/efi/libstub"):
            continue
        for fn in filenames:
            if not (fn.startswith(".") and fn.endswith(".o.cmd")):
                continue
            fpath = os.path.join(dirpath, fn)
            try:
                with open(fpath, "r", errors="replace") as f:
                    first_line = f.readline()
            except OSError:
                continue
            if ":= clang " not in first_line or "-D__KERNEL__" not in first_line:
                continue
            scanned += 1
            for flag in forbidden:
                if flag in first_line:
                    violations.append((os.path.relpath(fpath, linux_dir), flag))

if scanned < 500:
    print(f"FAIL: Expected >=500 kernel .o.cmd units scanned, only found {scanned}", file=sys.stderr)
    sys.exit(1)

print(f"    Scanned {scanned} kernel C compilation units (.o.cmd).")
if forbidden:
    if violations:
        print(f"FAIL: Found {len(violations)} forbidden compiler flag occurrences:", file=sys.stderr)
        for rel, flag in violations[:30]:
            print(f"  {rel}: contains {flag}", file=sys.stderr)
        sys.exit(1)
    print("    OK: Zero forbidden overhead flags across all scanned kernel units:")
    print("        " + ", ".join(forbidden))
else:
    print("    Note: No disabled overhead flags configured for exclusion in this build.")

checked_samples = 0
missing_req = []
for rel in core_samples:
    fpath = os.path.join(linux_dir, rel)
    if not os.path.isfile(fpath):
        continue
    checked_samples += 1
    with open(fpath, "r", errors="replace") as f:
        line = f.readline()
    for flag in required:
        if flag not in line:
            missing_req.append((rel, flag))

if checked_samples < 4:
    print(f"FAIL: Expected >=4 core sample .o.cmd files, only found {checked_samples}", file=sys.stderr)
    sys.exit(1)
if missing_req:
    print("FAIL: Missing required compiler flags in core kernel units:", file=sys.stderr)
    for rel, flag in missing_req:
        print(f"  {rel}: missing {flag}", file=sys.stderr)
    sys.exit(1)
print(f"    OK: All required flags ({', '.join(required)}) verified in {checked_samples} core kernel units.")
PYEOF

echo "==> 4. Scanning build log for stack-frame (-Wframe-larger-than) and objtool warnings..."
FRAME_WARNS="$(grep -E "Wframe-larger-than|frame size.*exceeds" "${BUILD_LOG}" || true)"
OBJTOOL_WARNS="$(grep -E "warning: objtool:" "${BUILD_LOG}" || true)"
if [ -n "${FRAME_WARNS}" ]; then
    echo "    WARNING: Frame size warnings found ($(printf '%s\n' "${FRAME_WARNS}" | wc -l) lines):"
    printf '%s\n' "${FRAME_WARNS}" | head -n 30
else
    echo "    OK: Zero -Wframe-larger-than warnings."
fi
if [ -n "${OBJTOOL_WARNS}" ]; then
    echo "FAIL: objtool warnings found ($(printf '%s\n' "${OBJTOOL_WARNS}" | wc -l) lines):" >&2
    printf '%s\n' "${OBJTOOL_WARNS}" | head -n 30 >&2
    exit 1
else
    echo "    OK: Zero objtool warnings."
fi

echo "==> 5. Comparing vmlinuz size & checking /boot free space..."
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "${TMP_DIR}"' EXIT

dpkg-deb -c "${IMAGE_DEB}" > "${TMP_DIR}/deb_files.txt"
NEW_VMLINUZ_BYTES="$(awk -v p="./boot/vmlinuz-${TARGET_KVER}" '$6 == p {print $3}' "${TMP_DIR}/deb_files.txt")"
if [ -z "${NEW_VMLINUZ_BYTES}" ]; then
    echo "FAIL: Could not find ./boot/vmlinuz-${TARGET_KVER} in ${IMAGE_DEB}" >&2
    exit 1
fi
printf "    %-32s : %s bytes (%.2f MiB) [new]\n" "vmlinuz-${TARGET_KVER}" "${NEW_VMLINUZ_BYTES}" "$(awk "BEGIN {printf \"%.2f\", ${NEW_VMLINUZ_BYTES}/1048576}")"
for ref in /boot/vmlinuz-*; do
    [ -f "${ref}" ] || continue
    [ "$(basename "${ref}")" = "vmlinuz-${TARGET_KVER}" ] && continue
    REF_BYTES="$(stat -c%s "${ref}")"
    printf "    %-32s : %s bytes (%.2f MiB)\n" "$(basename "${ref}")" "${REF_BYTES}" "$(awk "BEGIN {printf \"%.2f\", ${REF_BYTES}/1048576}")"
done
echo "    /boot free space: $(df -h --output=avail /boot | tail -n1 | xargs)"

echo "==> 6. Verifying module parity against all currently loaded modules (lsmod)..."
grep -oE '/lib/modules/[^ ]+\.ko(\.[a-z0-9]+)?$' "${TMP_DIR}/deb_files.txt" \
    | xargs -r -n1 basename \
    | sed -E 's/\.ko(\.[a-z0-9]+)?$//' \
    | tr '-' '_' \
    | sort -u > "${TMP_DIR}/pkg_mods.txt"

dpkg-deb --fsys-tarfile "${IMAGE_DEB}" \
    | tar -xO "./lib/modules/${TARGET_KVER}/modules.builtin" \
    | xargs -r -n1 basename \
    | sed 's/\.ko$//' \
    | tr '-' '_' \
    | sort -u > "${TMP_DIR}/builtin_mods.txt"

sort -u "${TMP_DIR}/pkg_mods.txt" "${TMP_DIR}/builtin_mods.txt" > "${TMP_DIR}/all_avail.txt"
lsmod | awk 'NR>1 {print $1}' | tr '-' '_' | sort -u > "${TMP_DIR}/loaded_mods.txt"

MISSING="$(comm -23 "${TMP_DIR}/loaded_mods.txt" "${TMP_DIR}/all_avail.txt" || true)"
echo "    Running kernel: $(uname -r) | Loaded modules: $(wc -l < "${TMP_DIR}/loaded_mods.txt") | Available in .deb (modules+builtin): $(wc -l < "${TMP_DIR}/all_avail.txt")"

if [ -n "${MISSING}" ]; then
    echo "    Loaded modules missing from ${TARGET_KVER}:"
    printf '%s\n' "${MISSING}" | sed 's/^/      - /'
    if [[ "$(uname -r)" == *-generic || "$(uname -r)" == *-amd64 ]] && [ -n "${ALLOW_STOCK_ONLY_MODULES}" ]; then
        ALLOW_RE="^($(printf '%s' "${ALLOW_STOCK_ONLY_MODULES}" | tr ' ' '|'))$"
        UNEXPECTED="$(printf '%s\n' "${MISSING}" | grep -v -E "${ALLOW_RE}" || true)"
    else
        UNEXPECTED="${MISSING}"
    fi
    if [ -n "${UNEXPECTED}" ]; then
        echo "FAIL: Unexpected missing loaded modules:" >&2
        printf '%s\n' "${UNEXPECTED}" >&2
        exit 1
    else
        echo "    OK: Only allowed stock-distro-specific modules (${ALLOW_STOCK_ONLY_MODULES}) differ."
    fi
else
    echo "    OK: 100% of currently loaded modules are present!"
fi

echo "==> 7. Verifying .deb contents & package metadata..."
dpkg-deb -I "${IMAGE_DEB}" | grep -E "Package:|Version:|Architecture:|Installed-Size:"
dpkg-deb -I "${HEADER_DEB}" | grep -E "Package:|Version:|Architecture:|Installed-Size:"
grep -E "/boot/(vmlinuz|config|System\.map)-${TARGET_KVER//./\\.}$" "${TMP_DIR}/deb_files.txt"

echo "==> ALL PRE-BOOT ARTIFACT VERIFICATIONS PASSED FOR ${TARGET_KVER}!"
