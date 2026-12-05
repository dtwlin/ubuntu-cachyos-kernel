#!/usr/bin/env bash
# Common environment loader sourced by scripts/*.sh.

# Resolve repository root dynamically regardless of clone location or sudo HOME.
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
LINUX_DIR="${ROOT_DIR}/linux"
CACHY_CFG_DIR="${ROOT_DIR}/linux-cachyos"
PATCHES_DIR="${ROOT_DIR}/kernel-patches"
OUT_DIR="${ROOT_DIR}/out"
CACHY_REF_CFG="${CACHY_CFG_DIR}/linux-cachyos/config"

# Preserve caller-supplied env overrides across config.env sourcing.
_CALLER_PKG_REV="${PKG_REV-}"
_CALLER_CLEAN_BUILD="${CLEAN_BUILD-}"
_CALLER_KERNEL_TAG="${KERNEL_TAG-}"
_CALLER_KERNEL_MAJOR="${KERNEL_MAJOR-}"
_CALLER_KERNEL_VERSION="${KERNEL_VERSION-}"

if [ -f "${ROOT_DIR}/config.env" ]; then
    # shellcheck source=../config.env
    source "${ROOT_DIR}/config.env"
fi
if [ -f "${ROOT_DIR}/config.local.env" ]; then
    # shellcheck source=../config.local.env
    source "${ROOT_DIR}/config.local.env"
fi

[ -n "${_CALLER_PKG_REV}" ]        && PKG_REV="${_CALLER_PKG_REV}"
[ -n "${_CALLER_CLEAN_BUILD}" ]    && CLEAN_BUILD="${_CALLER_CLEAN_BUILD}"
[ -n "${_CALLER_KERNEL_TAG}" ]     && KERNEL_TAG="${_CALLER_KERNEL_TAG}"
[ -n "${_CALLER_KERNEL_MAJOR}" ]   && KERNEL_MAJOR="${_CALLER_KERNEL_MAJOR}"
[ -n "${_CALLER_KERNEL_VERSION}" ] && KERNEL_VERSION="${_CALLER_KERNEL_VERSION}"

# Derived defaults
KERNEL_TAG="${KERNEL_TAG:-cachyos-7.3.6-3}"
KERNEL_MAJOR="${KERNEL_MAJOR:-7.3}"
KERNEL_VERSION="${KERNEL_VERSION:-7.3.6}"
LOCAL_BRANCH="${LOCAL_BRANCH:-cachyos-${KERNEL_VERSION}-custom}"
LOCALVERSION_V1="${LOCALVERSION_V1:--cachyos-custom}"
LOCALVERSION_V2="${LOCALVERSION_V2:--cachyos-custom2}"
TARGET_KVER_V1="${KERNEL_VERSION}${LOCALVERSION_V1}"
TARGET_KVER_V2="${KERNEL_VERSION}${LOCALVERSION_V2}"
ENABLE_NUMA="${ENABLE_NUMA:-no}"
NR_CPUS="${NR_CPUS:-64}"
BARE_METAL="${BARE_METAL:-yes}"
V2_MITIGATION_MODE="${V2_MITIGATION_MODE:-auto}"
V2_DISABLE_SLS="${V2_DISABLE_SLS:-yes}"
PKG_REV="${PKG_REV:-1}"
CLEAN_BUILD="${CLEAN_BUILD:-1}"
ALLOW_STOCK_ONLY_MODULES="${ALLOW_STOCK_ONLY_MODULES:-mfd_aaeon}"
MIN_BOOT_FREE_MB="${MIN_BOOT_FREE_MB:-200}"
PROMOTE_GRUB_TIMEOUT="${PROMOTE_GRUB_TIMEOUT:-1}"
DEBFULLNAME="${DEBFULLNAME:-Local Kernel Builder}"
DEBEMAIL="${DEBEMAIL:-builder@localhost.localdomain}"

if [ -z "${KDEB_CHANGELOG_DIST:-}" ]; then
    if [ -r /etc/os-release ]; then
        KDEB_CHANGELOG_DIST="$(awk -F= '/^VERSION_CODENAME=/{gsub(/"/,"",$2); print $2; exit}' /etc/os-release)"
    fi
    KDEB_CHANGELOG_DIST="${KDEB_CHANGELOG_DIST:-unstable}"
fi

detect_latest_stock_kver() {
    local files=() f
    shopt -s nullglob
    files=(/boot/vmlinuz-*-generic /boot/vmlinuz-*-amd64)
    shopt -u nullglob
    [ ${#files[@]} -eq 0 ] && return 0
    for f in "${files[@]}"; do
        printf '%s\n' "${f#/boot/vmlinuz-}"
    done | sort -V | tail -n1
}

if [ -z "${DISTRO_BASE_CFG:-}" ]; then
    DISTRO_BASE_CFG="/boot/config-$(uname -r)"
fi

if [ -z "${STOCK_REF_CFG:-}" ]; then
    _STOCK_KVER="$(detect_latest_stock_kver)"
    if [ -n "${_STOCK_KVER}" ] && [ -f "/boot/config-${_STOCK_KVER}" ]; then
        STOCK_REF_CFG="/boot/config-${_STOCK_KVER}"
    else
        STOCK_REF_CFG="${DISTRO_BASE_CFG}"
    fi
fi

detect_cpu_vendor() {
    awk -F': ' '/^vendor_id/{print $2; exit}' /proc/cpuinfo 2>/dev/null || true
}
