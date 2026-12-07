#!/usr/bin/env bash
# Integrate SukiSU (root) + SUSFS (root hiding) + KPM into the kernel tree.
#
# Upstream pins (do not chase the moving tips, they break the build):
#   SukiSU : https://github.com/SukiSU-Nova/SukiSU-Nova  branch "builtin"
#            6c5603f0 is the newest revision whose feature subsystem is
#            self-consistent (every KSU_FEATURE_* enum member and every
#            *_handler function it references actually exists).
#   SUSFS  : https://gitlab.com/simonpunk/susfs4ksu.git    branch
#            "gki-android15-6.6", commit 30b9dc7.
#
# The "builtin" branch of SukiSU is the one that carries the KSU_SUSFS*
# Kconfig symbols and the KPM implementation, so the upstream
# "10_enable_susfs_for_ksu.patch" (which targets the classic KernelSU tree
# layout) must NOT be applied here.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
source "${HERE}/lib.sh"

WORK="${WORK:?WORK is not set}"
KDIR="${WORK}/common"

USE_SUSFS="${USE_SUSFS:-true}"
USE_KPM="${USE_KPM:-true}"
KSU_REF="${KSU_REF:-6c5603f0}"
KSU_REPO="${KSU_REPO:-https://github.com/SukiSU-Nova/SukiSU-Nova.git}"
SUSFS_BRANCH="${SUSFS_BRANCH:-gki-android15-6.6}"
SUSFS_REF="${SUSFS_REF:-30b9dc7729381679e973bfd9b816e078532d6538}"
SUSFS_REPO="${SUSFS_REPO:-https://gitlab.com/simonpunk/susfs4ksu.git}"

[ -d "${KDIR}/drivers" ] || die "expected the kernel tree at ${KDIR}"
KSU_DIR="${WORK}/KernelSU"

# ------------------------------------------------------------------- SukiSU
if [ ! -d "${KSU_DIR}/.git" ]; then
	log "cloning SukiSU (${KSU_REPO})"
	rm -rf "${KSU_DIR}"
	git clone --filter=blob:none --no-tags "${KSU_REPO}" "${KSU_DIR}"
fi

log "checking out SukiSU ${KSU_REF}"
git -C "${KSU_DIR}" fetch --quiet --filter=blob:none origin "${KSU_REF}" 2>/dev/null \
	|| git -C "${KSU_DIR}" fetch --quiet origin
git -C "${KSU_DIR}" checkout --quiet --detach "${KSU_REF}"
KSU_SHA="$(git -C "${KSU_DIR}" rev-parse HEAD)"
log "SukiSU revision: ${KSU_SHA}"

[ -f "${KSU_DIR}/kernel/Kconfig" ] || die "SukiSU tree is broken: no kernel/Kconfig"

# Wire the driver into the kernel build system, exactly like the upstream
# kernel/setup.sh does (symlink + Makefile + Kconfig).
rm -rf "${KDIR}/drivers/kernelsu"
ln -sfn "${KSU_DIR}/kernel" "${KDIR}/drivers/kernelsu"
grep -q 'obj-$(CONFIG_KSU) += kernelsu/' "${KDIR}/drivers/Makefile" \
	|| printf '\nobj-$(CONFIG_KSU) += kernelsu/\n' >>"${KDIR}/drivers/Makefile"
grep -q 'source "drivers/kernelsu/Kconfig"' "${KDIR}/drivers/Kconfig" \
	|| sed -i '/^endmenu/i source "drivers/kernelsu/Kconfig"' "${KDIR}/drivers/Kconfig"

grep -q 'kernelsu' "${KDIR}/drivers/Makefile" || die "drivers/Makefile not wired"
grep -q 'drivers/kernelsu/Kconfig' "${KDIR}/drivers/Kconfig" || die "drivers/Kconfig not wired"
log "root driver wired: $(readlink "${KDIR}/drivers/kernelsu")"

# The SukiSU tree must provide the SUSFS symbols, otherwise kconfig silently
# drops every CONFIG_KSU_SUSFS* line we add later.
if [ "${USE_SUSFS}" = "true" ]; then
	grep -q 'KSU_SUSFS' "${KSU_DIR}/kernel/Kconfig" \
		|| die "the SukiSU revision has no KSU_SUSFS symbols (wrong branch?)"
	log "SukiSU provides the KSU_SUSFS symbols"
fi
grep -q 'config KPM' "${KSU_DIR}/kernel/Kconfig" \
	|| die "the SukiSU revision has no CONFIG_KPM"
log "KPM support present"

# -------------------------------------------------------------------- SUSFS
if [ "${USE_SUSFS}" = "true" ]; then
	SUS="${WORK}/susfs4ksu"
	if [ ! -d "${SUS}/.git" ]; then
		log "cloning SUSFS (${SUSFS_REPO})"
		rm -rf "${SUS}"
		git clone --filter=blob:none --no-tags -b "${SUSFS_BRANCH}" "${SUSFS_REPO}" "${SUS}"
	fi
	log "checking out SUSFS ${SUSFS_REF}"
	git -C "${SUS}" fetch --quiet --filter=blob:none origin "${SUSFS_BRANCH}" 2>/dev/null \
		|| git -C "${SUS}" fetch --quiet origin
	git -C "${SUS}" checkout --quiet --detach "${SUSFS_REF}"

	SUSFS_VER="$(grep -m1 'SUSFS_VERSION' "${SUS}/kernel_patches/include/linux/susfs.h" | cut -d'"' -f2)"
	log "SUSFS version: ${SUSFS_VER}"

	# The kernel side of SUSFS: the new files first, then the patch that
	# hooks them into the VFS.
	log "copying the SUSFS kernel files"
	cp -r "${SUS}/kernel_patches/fs/." "${KDIR}/fs/"
	cp -r "${SUS}/kernel_patches/include/linux/." "${KDIR}/include/linux/"

	KPATCH="${SUS}/kernel_patches/50_add_susfs_in_${SUSFS_BRANCH}.patch"
	require_file "${KPATCH}" "the SUSFS kernel patch"
	log "applying ${KPATCH##*/}"
	patch -p1 -d "${KDIR}" --no-backup-if-mismatch -F 3 <"${KPATCH}"
else
	log "SUSFS disabled"
fi

{
	echo "KSU_SHA=${KSU_SHA}"
	echo "SUSFS_VERSION=${SUSFS_VER:-none}"
} >>"${GITHUB_ENV:-/dev/null}"

log "root integration done (KSU=${KSU_SHA}, susfs=${USE_SUSFS}, kpm=${USE_KPM})"
