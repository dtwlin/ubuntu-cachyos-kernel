#!/usr/bin/env bash
set -euo pipefail

# shellcheck source=common.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/common.sh"

# Self-testable exact-token GRUB menuentry parser (does not require root)
parse_grub_entries() {
    local grub_cfg="$1"
    local fallback_ver="$2"
    local target_ver="$3"
    python3 - "${grub_cfg}" "${fallback_ver}" "${target_ver}" <<'PYEOF'
import re, sys

grub_cfg, fallback_ver, target_ver = sys.argv[1], sys.argv[2], sys.argv[3]
with open(grub_cfg) as f:
    lines = f.readlines()

submenu_id = None
fallback_id = None
target_id = None

id_pat = r"(?:\$menuentry_id_option|--id)\s+'([^']+)'"
sm_re = re.compile(r"^submenu\s+'([^']+)'[^\{]*" + id_pat)
me_re = re.compile(r"^(\s*)menuentry\s+'([^']+)'[^\{]*" + id_pat)

def matches_ver(title, mid, ver):
    # Match exact kernel version token (never let a prefix like '-custom' match '-custom2')
    if re.search(rf"(?:^|\s){re.escape(ver)}(?:$|\s)", title):
        return True
    if mid.startswith(f"gnulinux-{ver}-advanced-"):
        return True
    return False

for line in lines:
    sm = sm_re.match(line)
    if sm:
        submenu_id = sm.group(2)
        continue
    # Only an unindented '}' closes a top-level submenu block (inner menuentries end with '\t}')
    if submenu_id is not None and re.match(r"^\}\s*$", line):
        submenu_id = None
        continue
    me = me_re.match(line)
    if me:
        indent, title, mid = me.group(1), me.group(2), me.group(3)
        if "recovery mode" in title.lower() or "-recovery-" in mid:
            continue
        full_id = f"{submenu_id}>{mid}" if (submenu_id and len(indent) > 0) else mid
        if matches_ver(title, mid, fallback_ver) and fallback_id is None:
            fallback_id = full_id
        if matches_ver(title, mid, target_ver) and target_id is None:
            target_id = full_id

if not fallback_id:
    print(f"ERROR: Could not locate GRUB entry for fallback {fallback_ver}", file=sys.stderr)
    sys.exit(1)
if not target_id:
    print(f"ERROR: Could not locate GRUB entry for target {target_ver}", file=sys.stderr)
    sys.exit(1)
if fallback_id == target_id:
    print(f"ERROR: Fallback and target resolved to the same GRUB ID ({fallback_id})!", file=sys.stderr)
    sys.exit(1)

print(fallback_id)
print(target_id)
PYEOF
}

if [ "${1:-}" = "--self-test-parser" ]; then
    if [ $# -ne 4 ]; then
        echo "Usage: $0 --self-test-parser <grub.cfg> <fallback_ver> <target_ver>" >&2
        exit 1
    fi
    parse_grub_entries "$2" "$3" "$4"
    exit 0
fi

usage() {
    echo "Usage: sudo $0 <TARGET_KVER> [FALLBACK_KVER] [--reinstall]" >&2
    echo "Example: sudo $0 ${TARGET_KVER_V2} \"\$(uname -r)\"" >&2
}

if [ $# -lt 1 ]; then
    usage
    exit 1
fi

if [ "$(id -u)" -ne 0 ]; then
    echo "ERROR: Run this script with sudo: sudo $0 $*" >&2
    exit 1
fi

TARGET_KVER=""
FALLBACK_KVER=""
FORCE_REINSTALL=""

for arg in "$@"; do
    case "${arg}" in
        --reinstall)
            FORCE_REINSTALL="--reinstall"
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        -*)
            echo "ERROR: Unknown option: ${arg}" >&2
            usage
            exit 1
            ;;
        *)
            if [ -z "${TARGET_KVER}" ]; then
                TARGET_KVER="${arg}"
            elif [ -z "${FALLBACK_KVER}" ]; then
                FALLBACK_KVER="${arg}"
            else
                echo "ERROR: Too many positional arguments: ${arg}" >&2
                usage
                exit 1
            fi
            ;;
    esac
done

if [ -z "${TARGET_KVER}" ]; then
    usage
    exit 1
fi

if [ -z "${FALLBACK_KVER}" ]; then
    RUNNING_KVER="$(uname -r)"
    if [ "${RUNNING_KVER}" != "${TARGET_KVER}" ]; then
        FALLBACK_KVER="${RUNNING_KVER}"
    else
        FALLBACK_KVER="$(detect_latest_stock_kver)"
    fi
fi

if [ -z "${FALLBACK_KVER}" ] || [ "${TARGET_KVER}" = "${FALLBACK_KVER}" ]; then
    echo "ERROR: Could not determine a distinct FALLBACK_KVER (target='${TARGET_KVER}', fallback='${FALLBACK_KVER}')." >&2
    exit 1
fi

VMLINUZ="/boot/vmlinuz-${TARGET_KVER}"
INITRD="/boot/initrd.img-${TARGET_KVER}"
FALLBACK_VMLINUZ="/boot/vmlinuz-${FALLBACK_KVER}"
FALLBACK_INITRD="/boot/initrd.img-${FALLBACK_KVER}"
MOK_DIR="/var/lib/shim-signed/mok"
MOK_PRIV="${MOK_DIR}/MOK.priv"
MOK_PEM="${MOK_DIR}/MOK.pem"
MOK_DER="${MOK_DIR}/MOK.der"
GRUB_DROPIN="/etc/default/grub.d/90-custom-kernel-safety.cfg"

shopt -s nullglob
IMAGE_DEBS=("${OUT_DIR}"/linux-image-"${TARGET_KVER}"_"${TARGET_KVER}"-*.deb)
HEADER_DEBS=("${OUT_DIR}"/linux-headers-"${TARGET_KVER}"_"${TARGET_KVER}"-*.deb)

if [ ${#IMAGE_DEBS[@]} -ne 1 ] || [ ${#HEADER_DEBS[@]} -ne 1 ]; then
    echo "ERROR: Expected 1 image and 1 headers .deb for ${TARGET_KVER} in ${OUT_DIR}" >&2
    ls -la "${OUT_DIR}" >&2 || true
    exit 1
fi

TARGET_PKGVER="$(dpkg-deb -f "${IMAGE_DEBS[0]}" Version)"
if [ -z "${TARGET_PKGVER}" ]; then
    echo "ERROR: Could not read package Version from ${IMAGE_DEBS[0]}" >&2
    exit 1
fi

if [ ! -f "${FALLBACK_VMLINUZ}" ] || [ ! -f "${FALLBACK_INITRD}" ]; then
    echo "ERROR: Fallback kernel or initrd (${FALLBACK_VMLINUZ} / ${FALLBACK_INITRD}) missing! Aborting." >&2
    exit 1
fi

BOOT_AVAIL_MB="$(df -BM --output=avail /boot | tail -n1 | tr -dc '0-9')"
if [ ! -f "${VMLINUZ}" ] && [ "${BOOT_AVAIL_MB:-0}" -lt "${MIN_BOOT_FREE_MB}" ]; then
    echo "ERROR: Less than ${MIN_BOOT_FREE_MB} MiB free on /boot (${BOOT_AVAIL_MB} MiB available). Aborting." >&2
    exit 1
fi

echo "==> Installing ${TARGET_KVER} (${TARGET_PKGVER}) with fallback pinned to ${FALLBACK_KVER}"
echo "    /boot free space: ${BOOT_AVAIL_MB} MiB"

echo "==> 1. Checking custom kernel & headers package installation..."
CUR_IMG_VER="$(dpkg-query -W -f='${Status}|${Version}\n' "linux-image-${TARGET_KVER}" 2>/dev/null || true)"
CUR_HDR_VER="$(dpkg-query -W -f='${Status}|${Version}\n' "linux-headers-${TARGET_KVER}" 2>/dev/null || true)"

if [ "${FORCE_REINSTALL}" != "--reinstall" ] \
   && [ "${CUR_IMG_VER}" = "install ok installed|${TARGET_PKGVER}" ] \
   && [ "${CUR_HDR_VER}" = "install ok installed|${TARGET_PKGVER}" ] \
   && [ -f "${VMLINUZ}" ]; then
    echo "    linux-image-${TARGET_KVER} and linux-headers-${TARGET_KVER} (${TARGET_PKGVER}) already installed; skipping reinstall."
else
    echo "    Installing custom kernel & headers alongside ${FALLBACK_KVER}..."
    apt-get install -y --reinstall "${IMAGE_DEBS[0]}" "${HEADER_DEBS[0]}"
fi

if [ ! -f "${VMLINUZ}" ]; then
    echo "ERROR: Expected ${VMLINUZ} was not installed." >&2
    exit 1
fi

echo "==> 2. Pinning GRUB safely to fallback ${FALLBACK_KVER} + 5s visible menu BEFORE further checks..."
update-grub

GRUB_PARSED="$(parse_grub_entries /boot/grub/grub.cfg "${FALLBACK_KVER}" "${TARGET_KVER}")"
FALLBACK_ENTRY_ID="$(printf '%s\n' "${GRUB_PARSED}" | sed -n '1p')"
TARGET_ENTRY_ID="$(printf '%s\n' "${GRUB_PARSED}" | sed -n '2p')"

if [ -z "${FALLBACK_ENTRY_ID}" ] || [ -z "${TARGET_ENTRY_ID}" ]; then
    echo "ERROR: Failed to resolve GRUB menuentry IDs." >&2
    exit 1
fi

cat > "${GRUB_DROPIN}" <<EOF
# Managed by cachyos-kernel/scripts/install_and_sign.sh
# Keeps fallback ${FALLBACK_KVER} as persistent default until ${TARGET_KVER} is verified.
GRUB_TIMEOUT_STYLE=menu
GRUB_TIMEOUT=5
GRUB_DEFAULT="${FALLBACK_ENTRY_ID}"
EOF

update-grub

if ! grep -Fq "set default=\"${FALLBACK_ENTRY_ID}\"" /boot/grub/grub.cfg; then
    echo "ERROR: Expected 'set default=\"${FALLBACK_ENTRY_ID}\"' not found in /boot/grub/grub.cfg!" >&2
    exit 1
fi
echo "    OK: GRUB persistent default safely pinned to ${FALLBACK_KVER} (${FALLBACK_ENTRY_ID})."

echo "==> 3. Checking / signing ${VMLINUZ} for UEFI Secure Boot..."
mkdir -p "${MOK_DIR}"
chmod 700 "${MOK_DIR}"

if [ ! -f "${MOK_PRIV}" ] || [ ! -f "${MOK_PEM}" ] || [ ! -f "${MOK_DER}" ]; then
    echo "    Generating persistent 4096-bit RSA MOK keypair under ${MOK_DIR}..."
    openssl req -new -x509 -newkey rsa:4096 \
        -keyout "${MOK_PRIV}" \
        -outform DER -out "${MOK_DER}" \
        -nodes -days 36500 \
        -subj "/CN=Local Custom Kernel MOK/"
    openssl x509 -inform DER -in "${MOK_DER}" -outform PEM -out "${MOK_PEM}"
    chmod 600 "${MOK_PRIV}"
    chmod 644 "${MOK_DER}" "${MOK_PEM}"
else
    echo "    Reusing existing MOK keypair in ${MOK_DIR}."
fi

if sbverify --cert "${MOK_PEM}" "${VMLINUZ}" >/dev/null 2>&1; then
    echo "    ${VMLINUZ} is already signed and verified with ${MOK_PEM}."
else
    TMP_SIGNED="$(mktemp "/boot/vmlinuz-${TARGET_KVER}.signed.XXXXXX")"
    trap 'rm -f "${TMP_SIGNED}"' EXIT
    sbsign --key "${MOK_PRIV}" --cert "${MOK_PEM}" --output "${TMP_SIGNED}" "${VMLINUZ}"
    echo "    Verifying PE/COFF Secure Boot signature before replacing ${VMLINUZ}..."
    sbverify --cert "${MOK_PEM}" "${TMP_SIGNED}"
    chmod 600 "${TMP_SIGNED}"
    mv -f "${TMP_SIGNED}" "${VMLINUZ}"
    trap - EXIT
fi

MOK_ENROLL_NEEDED="no"
if mokutil --sb-state 2>/dev/null | grep -qi "SecureBoot enabled"; then
    MOK_FP="$(openssl x509 -inform DER -in "${MOK_DER}" -noout -fingerprint -sha1 | sed 's/.*=//')"
    MOK_ENROLLED_OUT="$(mokutil --list-enrolled 2>/dev/null || true)"
    MOK_NEW_OUT="$(mokutil --list-new 2>/dev/null || true)"
    if grep -Fiq "${MOK_FP}" <<< "${MOK_ENROLLED_OUT}"; then
        echo "    MOK key is already enrolled in UEFI Secure Boot (${MOK_FP})."
    elif grep -Fiq "${MOK_FP}" <<< "${MOK_NEW_OUT}"; then
        echo "    MOK key enrollment is ALREADY queued for next reboot (${MOK_FP})."
        MOK_ENROLL_NEEDED="yes"
    else
        echo ""
        echo "==> MOK key is NOT yet enrolled in UEFI Secure Boot."
        echo "    You will now be asked to enter a short one-time enrollment password."
        echo "    On next reboot, select: Enroll MOK -> Continue -> Yes -> enter password -> Reboot."
        echo ""
        mokutil --import "${MOK_DER}"
        MOK_ENROLL_NEEDED="yes"
    fi
else
    echo "    Note: Secure Boot is not currently enabled (kernel still signed with MOK)."
fi

echo "==> 4. Verifying initramfs (${INITRD}) against fallback (${FALLBACK_INITRD})..."
USE_DRACUT="no"
if command -v dracut >/dev/null 2>&1 && command -v lsinitrd >/dev/null 2>&1; then
    USE_DRACUT="yes"
fi

if [ ! -f "${INITRD}" ]; then
    if [ "${USE_DRACUT}" = "yes" ]; then
        echo "    initrd missing; running dracut --force..."
        dracut --force "${INITRD}" "${TARGET_KVER}"
    elif command -v update-initramfs >/dev/null 2>&1; then
        echo "    initrd missing; running update-initramfs -c -k ${TARGET_KVER}..."
        update-initramfs -c -k "${TARGET_KVER}"
    else
        echo "ERROR: ${INITRD} missing and neither dracut nor update-initramfs found." >&2
        exit 1
    fi
fi

if [ "${USE_DRACUT}" = "yes" ]; then
    get_dracut_mods() {
        lsinitrd -m "$1" 2>/dev/null \
            | awk '/^dracut modules:/{flag=1;next} /^=/{flag=0} flag && NF{print $1}' \
            | sort -u
    }

    FALLBACK_MODS="$(get_dracut_mods "${FALLBACK_INITRD}")"
    CUSTOM_MODS="$(get_dracut_mods "${INITRD}")"

    echo "    Fallback dracut modules: $(printf '%s' "${FALLBACK_MODS}" | tr '\n' ' ')"
    echo "    Custom dracut modules  : $(printf '%s' "${CUSTOM_MODS}" | tr '\n' ' ')"

    if [ -z "${FALLBACK_MODS}" ]; then
        echo "    WARNING: Could not parse dracut module list from ${FALLBACK_INITRD} (proceeding to file-level check)."
    else
        MISSING_DRACUT_MODS="$(comm -23 <(printf '%s\n' "${FALLBACK_MODS}") <(printf '%s\n' "${CUSTOM_MODS}") | tr '\n' ' ' | xargs || true)"
        if [ -n "${MISSING_DRACUT_MODS}" ]; then
            echo "    WARNING: Custom initrd is missing dracut modules present in fallback: ${MISSING_DRACUT_MODS}"
            echo "    Rebuilding ${INITRD} with --add \"${MISSING_DRACUT_MODS}\"..."
            dracut --force --add "${MISSING_DRACUT_MODS}" "${INITRD}" "${TARGET_KVER}"
            CUSTOM_MODS="$(get_dracut_mods "${INITRD}")"
            echo "    Updated custom dracut modules: $(printf '%s' "${CUSTOM_MODS}" | tr '\n' ' ')"
        fi
    fi
fi

INITRD_LIST_FILE="$(mktemp)"
FALLBACK_LIST_FILE="$(mktemp)"
trap 'rm -f "${INITRD_LIST_FILE}" "${FALLBACK_LIST_FILE}"' EXIT

if [ "${USE_DRACUT}" = "yes" ]; then
    lsinitrd "${INITRD}" > "${INITRD_LIST_FILE}"
    lsinitrd "${FALLBACK_INITRD}" > "${FALLBACK_LIST_FILE}"
elif command -v lsinitramfs >/dev/null 2>&1; then
    lsinitramfs "${INITRD}" > "${INITRD_LIST_FILE}"
    lsinitramfs "${FALLBACK_INITRD}" > "${FALLBACK_LIST_FILE}"
else
    echo "WARNING: Neither lsinitrd nor lsinitramfs available; skipping file-level initrd scan."
fi

BUILTIN_MODS="/lib/modules/${TARGET_KVER}/modules.builtin"
FALLBACK_BUILTIN_MODS="/lib/modules/${FALLBACK_KVER}/modules.builtin"

check_initrd_item() {
    local label="$1"
    local pattern="$2"
    if grep -Eq "${pattern}" "${INITRD_LIST_FILE}" || grep -Eq "${pattern}" "${BUILTIN_MODS}"; then
        echo "    OK: ${label} present"
    else
        echo "ERROR: Missing critical boot component '${label}' (pattern: ${pattern}) in initrd/builtin!" >&2
        echo "    (Your GRUB default is already safely pinned to ${FALLBACK_KVER}, so your system remains safe.)" >&2
        exit 1
    fi
}

# Check only the boot components present in this machine's fallback initrd/builtin (or root filesystem)
check_if_used_in_fallback() {
    local label="$1"
    local pattern="$2"
    if grep -Eq "${pattern}" "${FALLBACK_LIST_FILE}" || { [ -f "${FALLBACK_BUILTIN_MODS}" ] && grep -Eq "${pattern}" "${FALLBACK_BUILTIN_MODS}"; }; then
        check_initrd_item "${label}" "${pattern}"
    fi
}

if [ -s "${INITRD_LIST_FILE}" ]; then
    ROOT_FSTYPE="$(findmnt -no FSTYPE / 2>/dev/null || echo ext4)"
    check_initrd_item "Root filesystem (${ROOT_FSTYPE})" "${ROOT_FSTYPE}\.ko"
    check_if_used_in_fallback "LUKS crypt unlock support" "cryptsetup|dracut-crypt-generator|libcryptsetup"
    check_if_used_in_fallback "dm-crypt module" "dm[-_]crypt\.ko"
    check_if_used_in_fallback "LVM2 tools" "(^|/)lvm( |$)"
    check_if_used_in_fallback "dm-mod / BLK_DEV_DM" "dm[-_]mod\.ko"
    check_if_used_in_fallback "SATA AHCI" "ahci\.ko"
    check_if_used_in_fallback "NVMe storage" "nvme\.ko"
    check_if_used_in_fallback "Intel VMD" "vmd\.ko"
    check_if_used_in_fallback "AES-NI crypto" "aesni[-_]intel\.ko"
fi

echo ""
echo "========================================================================"
echo "Installation, MOK signing, initramfs verification, and GRUB setup DONE!"
echo "========================================================================"
echo "  Persistent GRUB default : ${FALLBACK_KVER} (${FALLBACK_ENTRY_ID})"
echo "  Custom test kernel      : ${TARGET_KVER} (${TARGET_ENTRY_ID})"
echo ""
if [ "${MOK_ENROLL_NEEDED}" = "yes" ]; then
    echo "Next steps (Secure Boot MOK enrollment required once):"
    echo "  1. Reboot now -> in blue UEFI MOK Manager: Enroll MOK -> Continue -> Yes -> enter password -> Reboot."
    echo "  2. Run a safe one-shot test boot:"
    echo "     sudo grub-reboot '${TARGET_ENTRY_ID}' && sudo reboot"
else
    echo "Next step (one-shot safe test boot — reverts to ${FALLBACK_KVER} automatically on next reboot):"
    echo "  sudo grub-reboot '${TARGET_ENTRY_ID}' && sudo reboot"
fi
echo ""
echo "After Checkpoint A health check passes, apply optional Phase B runtime tweaks, then promote with:"
echo "  sudo ${ROOT_DIR}/scripts/promote_default_kernel.sh ${TARGET_KVER}"
