#!/usr/bin/env bash
set -euo pipefail

# shellcheck source=common.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/common.sh"

SYSCTL_FILE="/etc/sysctl.d/99-custom-performance.conf"
UDEV_FILE="/etc/udev/rules.d/60-ioschedulers.rules"
GRUB_CMDLINE_FILE="/etc/default/grub.d/91-custom-cmdline.cfg"

MODE="apply"
DRY_RUN="no"

usage() {
    cat >&2 <<EOF
Usage: sudo $0 [--dry-run] [--undo]

Options:
  --dry-run   Print every file and command without modifying the system (can run unprivileged)
  --undo      Remove managed sysctl, udev, and GRUB cmdline files and restore defaults
  -h, --help  Show this help
EOF
}

for arg in "$@"; do
    case "${arg}" in
        --dry-run) DRY_RUN="yes" ;;
        --undo)    MODE="undo" ;;
        -h|--help) usage; exit 0 ;;
        *)         echo "ERROR: Unknown option: ${arg}" >&2; usage; exit 1 ;;
    esac
done

if [ "${DRY_RUN}" = "no" ] && [ "$(id -u)" -ne 0 ]; then
    echo "ERROR: Run with sudo (or pass --dry-run to preview unprivileged): sudo $0 $*" >&2
    exit 1
fi

run_cmd() {
    if [ "${DRY_RUN}" = "yes" ]; then
        printf '[dry-run] %s\n' "$*"
    else
        "$@"
    fi
}

refresh_qdiscs() {
    local target_qdisc="$1"
    local iface root_qdisc
    for devpath in /sys/class/net/*; do
        [ -e "${devpath}" ] || continue
        iface="$(basename "${devpath}")"
        [ "${iface}" = "lo" ] && continue
        root_qdisc="$(tc qdisc show dev "${iface}" 2>/dev/null | awk '$1=="qdisc" && /root/ {print $2; exit}' || true)"
        case "${root_qdisc}" in
            "")
                continue
                ;;
            noqueue)
                echo "    Skipping ${iface} (root qdisc is noqueue — driver-managed TXQ)"
                ;;
            mq)
                # Re-instantiating mq keeps multiqueue parallelism and attaches current net.core.default_qdisc to all TX queues
                echo "    Refreshing multiqueue root on ${iface} (mq -> per-TXQ ${target_qdisc})"
                run_cmd tc qdisc replace dev "${iface}" root mq
                ;;
            *)
                echo "    Setting root qdisc on ${iface} (${root_qdisc} -> ${target_qdisc})"
                run_cmd tc qdisc replace dev "${iface}" root "${target_qdisc}"
                ;;
        esac
    done
}

SYSCTL_CONTENT="$(cat <<'EOF'
# Managed by cachyos-kernel/scripts/apply_runtime_tweaks.sh
# BBRv3 pacing (overrides distro default fq_codel)
net.core.default_qdisc = fq
# CachyOS writeback & VFS cache tuning (defaults: 20 / 10 / 100)
vm.dirty_ratio = 10
vm.dirty_background_ratio = 3
vm.vfs_cache_pressure = 50
# Frees a PMU counter on kernels with watchdogs; "-" ignores absent key when compiled out
-kernel.nmi_watchdog = 0
EOF
)"

UDEV_CONTENT="$(cat <<'EOF'
# Managed by cachyos-kernel/scripts/apply_runtime_tweaks.sh
# Matches CachyOS-Settings: whole disks only (ENV{DEVTYPE}=="disk")
ACTION=="add|change", SUBSYSTEM=="block", ENV{DEVTYPE}=="disk", KERNEL=="sd[a-z]*|mmcblk[0-9]*", ATTR{queue/rotational}=="0", ATTR{queue/scheduler}="mq-deadline"
ACTION=="add|change", SUBSYSTEM=="block", ENV{DEVTYPE}=="disk", KERNEL=="sd[a-z]*", ATTR{queue/rotational}=="1", ATTR{queue/scheduler}="bfq"
EOF
)"

GRUB_CMDLINE_CONTENT="$(cat <<'EOF'
# Managed by cachyos-kernel/scripts/apply_runtime_tweaks.sh
# Appends audit=0 idempotently to normal GRUB boot entries (recovery entries unaffected).
case " ${GRUB_CMDLINE_LINUX_DEFAULT:-} " in
    *" audit=0 "*) ;;
    *) GRUB_CMDLINE_LINUX_DEFAULT="${GRUB_CMDLINE_LINUX_DEFAULT:+${GRUB_CMDLINE_LINUX_DEFAULT} }audit=0" ;;
esac
EOF
)"

write_managed_file() {
    local path="$1"
    local content="$2"
    if [ "${DRY_RUN}" = "yes" ]; then
        echo "[dry-run] Write ${path}:"
        printf '%s\n' "${content}" | sed 's/^/    | /'
    else
        printf '%s\n' "${content}" > "${path}"
        chmod 644 "${path}"
        echo "    Wrote ${path}"
    fi
}

if [ "${MODE}" = "apply" ]; then
    echo "==> Phase B: Applying runtime performance tweaks (dry-run=${DRY_RUN})"

    echo "==> 1. Sysctl tuning (${SYSCTL_FILE})..."
    write_managed_file "${SYSCTL_FILE}" "${SYSCTL_CONTENT}"
    run_cmd sysctl --system
    refresh_qdiscs "fq"

    if [ "${DRY_RUN}" = "no" ]; then
        check_sysctl() {
            local key="$1" want="$2" got
            got="$(sysctl -n "${key}")"
            if [ "${got}" != "${want}" ]; then
                echo "ERROR: sysctl ${key} expected '${want}', got '${got}'" >&2
                exit 1
            fi
            echo "    OK: ${key} = ${got}"
        }
        check_sysctl net.core.default_qdisc fq
        check_sysctl vm.dirty_ratio 10
        check_sysctl vm.dirty_background_ratio 3
        check_sysctl vm.vfs_cache_pressure 50
        if [ -e /proc/sys/kernel/nmi_watchdog ]; then
            check_sysctl kernel.nmi_watchdog 0
        else
            echo "    OK: kernel.nmi_watchdog absent (compiled out in current kernel)"
        fi
        echo "    Active qdiscs:"
        tc qdisc show | sed 's/^/      /'
    fi

    echo "==> 2. Block I/O scheduler udev rule (${UDEV_FILE})..."
    write_managed_file "${UDEV_FILE}" "${UDEV_CONTENT}"
    run_cmd udevadm control --reload
    run_cmd udevadm trigger --action=change --subsystem-match=block
    if [ "${DRY_RUN}" = "no" ]; then
        udevadm settle --timeout=10
        for bdev in /sys/block/sd* /sys/block/mmcblk* /sys/block/nvme*; do
            [ -r "${bdev}/queue/scheduler" ] || continue
            [ -r "${bdev}/queue/rotational" ] || continue
            name="$(basename "${bdev}")"
            rota="$(cat "${bdev}/queue/rotational")"
            sched="$(cat "${bdev}/queue/scheduler")"
            echo "    /dev/${name} (rotational=${rota}): ${sched}"
            case "${name}" in
                sd*|mmcblk*)
                    if [ "${rota}" = "0" ] && ! grep -Fq '[mq-deadline]' <<< "${sched}"; then
                        echo "ERROR: Expected [mq-deadline] active on /dev/${name}, got: ${sched}" >&2
                        exit 1
                    elif [ "${rota}" = "1" ] && [[ "${name}" == sd* ]] && ! grep -Fq '[bfq]' <<< "${sched}"; then
                        echo "ERROR: Expected [bfq] active on rotational /dev/${name}, got: ${sched}" >&2
                        exit 1
                    fi
                    ;;
            esac
        done
    fi

    echo "==> 3. GRUB kernel cmdline drop-in (${GRUB_CMDLINE_FILE})..."
    write_managed_file "${GRUB_CMDLINE_FILE}" "${GRUB_CMDLINE_CONTENT}"
    run_cmd update-grub
    if [ "${DRY_RUN}" = "no" ]; then
        if ! grep -Eq '^\s+linux\s+.*audit=0' /boot/grub/grub.cfg; then
            echo "ERROR: Expected 'audit=0' on normal linux lines in /boot/grub/grub.cfg!" >&2
            exit 1
        fi
        if grep -Eq '^\s+linux\s+.*(recovery.*audit=0|audit=0.*recovery)' /boot/grub/grub.cfg; then
            echo "ERROR: Unexpected 'audit=0' on recovery linux line in /boot/grub/grub.cfg!" >&2
            exit 1
        fi
        echo "    OK: audit=0 verified on normal GRUB entries (recovery entries untouched)."
    fi

    echo ""
    echo "==> Phase B runtime tweaks complete (dry-run=${DRY_RUN})."
    echo "    Reboot into your target kernel for audit=0 to take effect, then verify Checkpoint B."
    echo "    To revert everything cleanly at any time: sudo $0 --undo"
else
    echo "==> Phase B UNDO: Removing managed runtime tweaks (dry-run=${DRY_RUN})"

    run_cmd rm -f "${SYSCTL_FILE}" "${UDEV_FILE}" "${GRUB_CMDLINE_FILE}"

    echo "==> 1. Restoring sysctl defaults & qdiscs..."
    run_cmd sysctl --system
    run_cmd sysctl -w vm.dirty_ratio=20 vm.dirty_background_ratio=10 vm.vfs_cache_pressure=100
    if [ -e /proc/sys/kernel/nmi_watchdog ]; then
        run_cmd sysctl -w kernel.nmi_watchdog=1
    fi
    refresh_qdiscs "fq_codel"

    echo "==> 2. Reloading udev rules..."
    run_cmd udevadm control --reload
    run_cmd udevadm trigger --action=change --subsystem-match=block

    echo "==> 3. Regenerating GRUB config without ${GRUB_CMDLINE_FILE}..."
    run_cmd update-grub
    if [ "${DRY_RUN}" = "no" ]; then
        if grep -Eq '^\s+linux\s+.*audit=0' /boot/grub/grub.cfg; then
            echo "WARNING: audit=0 is still present in /boot/grub/grub.cfg (check /etc/default/grub)." >&2
        else
            echo "    OK: audit=0 removed from /boot/grub/grub.cfg."
        fi
    fi

    echo ""
    echo "==> Phase B UNDO complete (dry-run=${DRY_RUN}). Reboot to finish reverting /proc/cmdline and default disk scheduler."
fi
