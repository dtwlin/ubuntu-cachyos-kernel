#!/usr/bin/env bash
set -euo pipefail

# shellcheck source=common.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/common.sh"

mkdir -p "${OUT_DIR}"
cd "${LINUX_DIR}"

if [ ! -f .config ]; then
    echo "ERROR: ${LINUX_DIR}/.config not found. Run configure_kernel.sh or configure_kernel_v2.sh first." >&2
    exit 1
fi

export CC=clang
export LD=ld.lld
export LLVM=1
export LLVM_IAS=1
export LOCALVERSION=""

# Ensure include/config/kernel.release matches current .config
make CC=clang LD=ld.lld LLVM=1 LLVM_IAS=1 LOCALVERSION="" include/config/kernel.release >/dev/null
TARGET_KVER="$(cat include/config/kernel.release)"
if [ -z "${TARGET_KVER}" ]; then
    echo "ERROR: Could not determine TARGET_KVER from include/config/kernel.release" >&2
    exit 1
fi

BUILD_LOG="${OUT_DIR}/build-${TARGET_KVER}.log"

if [ "${CLEAN_BUILD}" = "1" ]; then
    echo "==> Cleaning prior build artifacts (preserving .config) before building ${TARGET_KVER}..."
    make CC=clang LD=ld.lld LLVM=1 LLVM_IAS=1 LOCALVERSION="" clean
    rm -rf "${LINUX_DIR}/debian"
fi

# Clean any leftover .deb / .buildinfo / .changes for this exact TARGET_KVER in parent dir
rm -f "${ROOT_DIR}"/linux-image-"${TARGET_KVER}"_"${TARGET_KVER}"-*.deb \
      "${ROOT_DIR}"/linux-headers-"${TARGET_KVER}"_"${TARGET_KVER}"-*.deb \
      "${ROOT_DIR}"/linux-libc-dev_"${TARGET_KVER}"-*.deb \
      "${ROOT_DIR}"/linux-upstream_"${TARGET_KVER}"-*.buildinfo \
      "${ROOT_DIR}"/linux-upstream_"${TARGET_KVER}"-*.changes

export KDEB_COMPRESS=zstd
export KDEB_CHANGELOG_DIST
export KDEB_PKGVERSION="${TARGET_KVER}-${PKG_REV}"
export DEBFULLNAME
export DEBEMAIL
# Skip libdw-dev:native check (only needed for Rust gendwarfksyms) and skip multi-GB -dbg .deb
export DEB_BUILD_PROFILES="pkg.linux-upstream.nokerneldbg"
export DPKG_FLAGS="-d -Ppkg.linux-upstream.nokerneldbg"
# Do NOT put parallel=N in DEB_BUILD_OPTIONS when using dpkg-buildpackage -jN (avoids GNU Make 4.4 MAKEFLAGS clash)
export DEB_BUILD_OPTIONS="terse"

JOBS="$(nproc)"
START_TS="$(date +%s)"
echo "==> Starting Clang ThinLTO kernel build for ${TARGET_KVER} (${KDEB_PKGVERSION}, dist=${KDEB_CHANGELOG_DIST}) with ${JOBS} threads..."
echo "==> Logging full build output to ${BUILD_LOG}"

# Step A: ensure include/config/auto.conf is synced and generate debian/ via Kbuild mkdebian
make \
    CC=clang \
    LD=ld.lld \
    LLVM=1 \
    LLVM_IAS=1 \
    LOCALVERSION="" \
    syncconfig include/config/kernel.release 2>&1 | tee "${BUILD_LOG}"

srctree="${LINUX_DIR}" \
ARCH=x86 \
SRCARCH=x86 \
UTS_MACHINE=x86_64 \
KERNELRELEASE="${TARGET_KVER}" \
KCONFIG_CONFIG=.config \
    ./scripts/package/mkdebian 2>&1 | tee -a "${BUILD_LOG}"

# Step B: invoke dpkg-buildpackage with clean MAKEFLAGS to avoid dpkg-buildpackage >= 1.23
# appending '--no-print-directory' after Kbuild's '--' separator in MAKEFLAGS.
env -u MAKEFLAGS -u MAKELEVEL \
    dpkg-buildpackage \
    --build=binary \
    --no-pre-clean \
    --unsigned-changes \
    -d \
    -Ppkg.linux-upstream.nokerneldbg \
    -j"${JOBS}" \
    -a"$(cat debian/arch)" 2>&1 | tee -a "${BUILD_LOG}"

END_TS="$(date +%s)"
ELAPSED=$((END_TS - START_TS))
echo "==> Build for ${TARGET_KVER} finished in ${ELAPSED}s ($((ELAPSED / 60))m $((ELAPSED % 60))s)."

echo "==> Moving generated .deb packages for ${TARGET_KVER} into ${OUT_DIR}..."
shopt -s nullglob
for f in "${ROOT_DIR}"/linux-image-"${TARGET_KVER}"_"${TARGET_KVER}"-*.deb \
         "${ROOT_DIR}"/linux-headers-"${TARGET_KVER}"_"${TARGET_KVER}"-*.deb \
         "${ROOT_DIR}"/linux-libc-dev_"${TARGET_KVER}"-*.deb \
         "${ROOT_DIR}"/linux-upstream_"${TARGET_KVER}"-*.buildinfo \
         "${ROOT_DIR}"/linux-upstream_"${TARGET_KVER}"-*.changes; do
    mv -f "$f" "${OUT_DIR}/"
done

ls -lh "${OUT_DIR}"/linux-*"${TARGET_KVER}"*.deb
