#!/usr/bin/env bash
set -euo pipefail

# shellcheck source=common.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/common.sh"

UPDATE_REPOS="no"
POS_ARGS=()
for arg in "$@"; do
    case "${arg}" in
        --update) UPDATE_REPOS="yes" ;;
        -h|--help)
            cat >&2 <<EOF
Usage: $0 [--update] [KERNEL_TAG] [KERNEL_MAJOR]

Clones (or with --update, fetches) CachyOS/linux, CachyOS/linux-cachyos, and
CachyOS/kernel-patches, applies BORE + dkms-clang patches, and commits them on
LOCAL_BRANCH so scripts/setlocalversion never appends '+'.
Defaults come from config.env / config.local.env.
EOF
            exit 0
            ;;
        *) POS_ARGS+=("${arg}") ;;
    esac
done

if [ ${#POS_ARGS[@]} -ge 1 ]; then
    KERNEL_TAG="${POS_ARGS[0]}"
fi
if [ ${#POS_ARGS[@]} -ge 2 ]; then
    KERNEL_MAJOR="${POS_ARGS[1]}"
fi

mkdir -p "${ROOT_DIR}" "${OUT_DIR}"

clone_or_update() {
    local url="$1"
    local dir="$2"
    local ref="${3:-}"

    if [ ! -d "${dir}/.git" ]; then
        echo "==> Cloning ${url} into ${dir} (${ref:-default branch})..."
        if [ -n "${ref}" ]; then
            git clone --depth 1 --branch "${ref}" "${url}" "${dir}"
        else
            git clone --depth 1 "${url}" "${dir}"
        fi
    elif [ "${UPDATE_REPOS}" = "yes" ]; then
        if [ -n "$(git -C "${dir}" status --porcelain --untracked-files=no)" ]; then
            echo "ERROR: ${dir} has uncommitted tracked changes; clean or commit before --update." >&2
            exit 1
        fi
        if [ -n "${ref}" ]; then
            echo "==> Fetching tag ${ref} in ${dir}..."
            git -C "${dir}" fetch --depth 1 origin "refs/tags/${ref}:refs/tags/${ref}"
            git -C "${dir}" checkout --detach "${ref}"
        else
            echo "==> Updating ${dir}..."
            git -C "${dir}" pull --ff-only
        fi
    else
        echo "==> Repo already exists at ${dir}, verifying clean state..."
        git -C "${dir}" status --short
    fi
}

clone_or_update "https://github.com/CachyOS/linux.git" "${LINUX_DIR}" "${KERNEL_TAG}"
clone_or_update "https://github.com/CachyOS/linux-cachyos.git" "${CACHY_CFG_DIR}"
clone_or_update "https://github.com/CachyOS/kernel-patches.git" "${PATCHES_DIR}"

apply_patch_if_needed() {
    local patch_file="$1"
    local marker_check="$2"
    local label="$3"

    if [ ! -f "${patch_file}" ]; then
        echo "ERROR: Expected patch not found: ${patch_file}" >&2
        exit 1
    fi

    if eval "${marker_check}"; then
        echo "==> Patch '${label}' already present in ${LINUX_DIR}; skipping."
        return 0
    fi

    echo "==> Checking patch '${label}': ${patch_file}"
    git -C "${LINUX_DIR}" apply --check "${patch_file}"
    echo "==> Applying patch '${label}'..."
    git -C "${LINUX_DIR}" apply "${patch_file}"
}

BORE_PATCH="${PATCHES_DIR}/${KERNEL_MAJOR}/sched/0001-bore-cachy.patch"
DKMS_CLANG_PATCH="${PATCHES_DIR}/${KERNEL_MAJOR}/misc/dkms-clang.patch"

apply_patch_if_needed \
    "${BORE_PATCH}" \
    "[ -f '${LINUX_DIR}/kernel/sched/bore.c' ]" \
    "0001-bore-cachy.patch"

# Apply dkms-clang.patch only if reverse check fails (meaning not yet applied)
if [ -f "${DKMS_CLANG_PATCH}" ]; then
    if git -C "${LINUX_DIR}" apply --reverse --check "${DKMS_CLANG_PATCH}" >/dev/null 2>&1; then
        echo "==> Patch 'dkms-clang.patch' already applied; skipping."
    else
        echo "==> Checking patch 'dkms-clang.patch'..."
        git -C "${LINUX_DIR}" apply --check "${DKMS_CLANG_PATCH}"
        echo "==> Applying patch 'dkms-clang.patch'..."
        git -C "${LINUX_DIR}" apply "${DKMS_CLANG_PATCH}"
    fi
else
    echo "==> Note: ${DKMS_CLANG_PATCH} not present for ${KERNEL_MAJOR}; skipping."
fi

# Commit applied patches on a local branch so scripts/setlocalversion never appends '+'
if [ -n "$(git -C "${LINUX_DIR}" status --porcelain)" ]; then
    git -C "${LINUX_DIR}" checkout -B "${LOCAL_BRANCH}"
    git -C "${LINUX_DIR}" add -A
    git -C "${LINUX_DIR}" -c user.name="${DEBFULLNAME}" -c user.email="${DEBEMAIL}" \
        commit -m "Apply CachyOS ${KERNEL_MAJOR} BORE + dkms-clang patches"
fi

{
    echo "Synced at: $(date -Is)"
    echo "CachyOS/linux (${KERNEL_TAG}): $(git -C "${LINUX_DIR}" rev-parse HEAD)"
    echo "CachyOS/linux-cachyos: $(git -C "${CACHY_CFG_DIR}" rev-parse HEAD)"
    echo "CachyOS/kernel-patches: $(git -C "${PATCHES_DIR}" rev-parse HEAD)"
    echo "Local branch: ${LOCAL_BRANCH}"
    echo "Applied patches:"
    echo "  - ${BORE_PATCH}"
    [ -f "${DKMS_CLANG_PATCH}" ] && echo "  - ${DKMS_CLANG_PATCH}"
    echo "Working tree diffstat:"
    git -C "${LINUX_DIR}" diff --stat
} | tee "${OUT_DIR}/sources.txt"

echo "==> Sync & patch complete."
