#!/usr/bin/env bash
set -euo pipefail

# shellcheck source=common.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/common.sh"

parse_target_entry() {
    local grub_cfg="$1"
    local target_ver="$2"
    python3 - "${grub_cfg}" "${target_ver}" <<'PYEOF'
import re, sys

grub_cfg, target_ver = sys.argv[1], sys.argv[2]
with open(grub_cfg) as f:
    lines = f.readlines()

submenu_id = None
id_pat = r"(?:\$menuentry_id_option|--id)\s+'([^']+)'"
sm_re = re.compile(r"^submenu\s+'([^']+)'[^\{]*" + id_pat)
me_re = re.compile(r"^(\s*)menuentry\s+'([^']+)'[^\{]*" + id_pat)

def matches_ver(title, mid, ver):
    # Exact version token match (never let a prefix like '-custom' match '-custom2')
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
    if submenu_id is not None and re.match(r"^\}\s*$", line):
        submenu_id = None
        continue
    me = me_re.match(line)
    if me:
        indent, title, mid = me.group(1), me.group(2), me.group(3)
        if "recovery mode" in title.lower() or "-recovery-" in mid:
            continue
        if matches_ver(title, mid, target_ver):
            print(f"{submenu_id}>{mid}" if (submenu_id and len(indent) > 0) else mid)
            sys.exit(0)

print(f"ERROR: Could not locate GRUB entry for {target_ver}", file=sys.stderr)
sys.exit(1)
PYEOF
}

if [ "${1:-}" = "--self-test-parser" ]; then
    if [ $# -ne 3 ]; then
        echo "Usage: $0 --self-test-parser <grub.cfg> <target_ver>" >&2
        exit 1
    fi
    parse_target_entry "$2" "$3"
    exit 0
fi

usage() {
    echo "Usage: sudo $0 <TARGET_KVER> [GRUB_TIMEOUT_SECS]" >&2
    echo "Example: sudo $0 ${TARGET_KVER_V2} ${PROMOTE_GRUB_TIMEOUT}" >&2
}

if [ $# -lt 1 ] || [ "${1:-}" = "-h" ] || [ "${1:-}" = "--help" ]; then
    usage
    exit 1
fi

if [ "$(id -u)" -ne 0 ]; then
    echo "ERROR: Run this script with sudo: sudo $0 $*" >&2
    exit 1
fi

TARGET_KVER="$1"
TIMEOUT_SECS="${2:-${PROMOTE_GRUB_TIMEOUT}}"
GRUB_DROPIN="/etc/default/grub.d/90-custom-kernel-safety.cfg"
GRUB_CMDLINE_FILE="/etc/default/grub.d/91-custom-cmdline.cfg"

if ! [[ "${TIMEOUT_SECS}" =~ ^[0-9]+$ ]]; then
    echo "ERROR: GRUB_TIMEOUT_SECS must be a non-negative integer, got '${TIMEOUT_SECS}'." >&2
    exit 1
fi

if [ ! -f "/boot/vmlinuz-${TARGET_KVER}" ] || [ ! -f "/boot/initrd.img-${TARGET_KVER}" ]; then
    echo "ERROR: /boot/vmlinuz-${TARGET_KVER} or /boot/initrd.img-${TARGET_KVER} is not installed." >&2
    exit 1
fi

if [ "$(uname -r)" != "${TARGET_KVER}" ]; then
    echo "WARNING: Currently running '$(uname -r)', not '${TARGET_KVER}'." >&2
    echo "         Recommended: test-boot ${TARGET_KVER} first before promoting it as default." >&2
fi

TARGET_ENTRY_ID="$(parse_target_entry /boot/grub/grub.cfg "${TARGET_KVER}")"
if [ -z "${TARGET_ENTRY_ID}" ]; then
    echo "ERROR: Empty GRUB entry ID for ${TARGET_KVER}" >&2
    exit 1
fi

cat > "${GRUB_DROPIN}" <<EOF
# Managed by cachyos-kernel/scripts/promote_default_kernel.sh
# Default set to verified custom kernel ${TARGET_KVER}; ${TIMEOUT_SECS}s menu (30s on distro recordfail).
GRUB_TIMEOUT_STYLE=menu
GRUB_TIMEOUT=${TIMEOUT_SECS}
GRUB_DEFAULT="${TARGET_ENTRY_ID}"
EOF

update-grub

if ! grep -Fq "set default=\"${TARGET_ENTRY_ID}\"" /boot/grub/grub.cfg; then
    echo "ERROR: Expected 'set default=\"${TARGET_ENTRY_ID}\"' not found in /boot/grub/grub.cfg!" >&2
    exit 1
fi
if ! grep -Eq "set timeout=${TIMEOUT_SECS}\b" /boot/grub/grub.cfg; then
    echo "ERROR: Expected 'set timeout=${TIMEOUT_SECS}' not found in /boot/grub/grub.cfg!" >&2
    exit 1
fi
if [ -f "${GRUB_CMDLINE_FILE}" ] && ! grep -Eq '^\s+linux\s+.*audit=0' /boot/grub/grub.cfg; then
    echo "ERROR: ${GRUB_CMDLINE_FILE} exists, but 'audit=0' missing from /boot/grub/grub.cfg!" >&2
    exit 1
fi

echo "==> Promoted ${TARGET_KVER} (${TARGET_ENTRY_ID}) as default GRUB kernel (timeout=${TIMEOUT_SECS}s, menu style, recordfail safety intact)."
