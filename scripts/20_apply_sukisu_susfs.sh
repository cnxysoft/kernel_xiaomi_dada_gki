#!/usr/bin/env bash
# Integrate SukiSU (root) + SUSFS (root hiding) + KPM into the kernel tree.
#
# Upstream pins (do not chase the moving tips, they break the build):
#   SukiSU : https://github.com/SukiSU-Nova/SukiSU-Nova  branch "builtin"
#            6c5603f0 is the newest revision whose feature subsystem is
#            self-consistent (every KSU_FEATURE_* enum member and every
#            *_handler function it references actually exists).
#   SUSFS  : https://gitlab.com/simonpunk/susfs4ksu.git    branch
#            "gki-android15-6.6", commit 8224c73 (pairs with 6c5603f0).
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
# A bare ACK build (no root, no SUSFS, no KPM) is the reference point when a
# boot failure has to be bisected.
USE_SUKISU="${USE_SUKISU:-true}"
KSU_REF="${KSU_REF:-6c5603f0}"
KSU_REPOS=(
	"${KSU_REPO:-https://github.com/SukiSU-Nova/SukiSU-Nova.git}"
	"https://github.com/SukiSU-Ultra/SukiSU-Ultra.git"
)
SUSFS_BRANCH="${SUSFS_BRANCH:-gki-android15-6.6}"
# The SUSFS revision and the SukiSU revision have to be a matching pair: a
# newer SUSFS patch calls KSU hooks (ksu_preinit_handle_post_execveat,
# ksu_handle_post_execveat_sucompat, ksu_setup_preinit_file) that the pinned
# SukiSU tree does not provide, and the link step fails with "undefined
# symbol".  8224c73 is the newest revision that matches SukiSU 6c5603f0.
SUSFS_REF="${SUSFS_REF:-8224c73}"
SUSFS_REPOS=(
	"${SUSFS_REPO:-https://gitlab.com/simonpunk/susfs4ksu.git}"
	"https://github.com/dev-sm8350/susfs4ksu.git"
	"https://github.com/Star-Seven/susfs4ksu.git"
)

[ -d "${KDIR}/drivers" ] || die "expected the kernel tree at ${KDIR}"
KSU_DIR="${WORK}/KernelSU"

if [ "${KERNEL_SOURCE:-ack}" = "vendor" ]; then
	# The vendor tree already vendors KernelSU (tiann) with SUSFS grafted
	# in.  Grafting SukiSU on top of it would collide with that tree, so
	# the vendor base keeps the root implementation it ships with.
	log "vendor base: the tree already ships KernelSU with SUSFS, skipping SukiSU"
	echo "KSU_SHA=vendor-tree" >>"${GITHUB_ENV:-/dev/null}"
	echo "SUSFS_VERSION=vendor-tree" >>"${GITHUB_ENV:-/dev/null}"
	exit 0
fi

if [ "${USE_SUKISU}" != "true" ]; then
	log "SukiSU disabled: building a bare ACK kernel (no root, no SUSFS, no KPM)"
	echo "KSU_SHA=none" >>"${GITHUB_ENV:-/dev/null}"
	echo "SUSFS_VERSION=none" >>"${GITHUB_ENV:-/dev/null}"
	exit 0
fi

# ------------------------------------------------------------------- SukiSU
if [ ! -d "${KSU_DIR}/.git" ]; then
	cloned=0
	for repo in "${KSU_REPOS[@]}"; do
		log "cloning SukiSU from ${repo}"
		rm -rf "${KSU_DIR}.tmp"
		if git clone --quiet --filter=blob:none --no-tags "${repo}" "${KSU_DIR}.tmp"; then
			rm -rf "${KSU_DIR}"
			mv "${KSU_DIR}.tmp" "${KSU_DIR}"
			cloned=1
			break
		fi
		warn "clone failed: ${repo}"
		rm -rf "${KSU_DIR}.tmp"
	done
	[ "${cloned}" = "1" ] || die "unable to clone SukiSU from any mirror"
fi

log "checking out SukiSU ${KSU_REF}"
git -C "${KSU_DIR}" fetch --quiet --filter=blob:none origin "${KSU_REF}" 2>/dev/null \
	|| git -C "${KSU_DIR}" fetch --quiet origin
git -C "${KSU_DIR}" cat-file -e "${KSU_REF}^{commit}" 2>/dev/null \
	|| die "the pinned SukiSU revision ${KSU_REF} is not in this clone"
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
		cloned=0
		for repo in "${SUSFS_REPOS[@]}"; do
			log "cloning SUSFS from ${repo}"
			rm -rf "${SUS}.tmp"
			if git clone --quiet --filter=blob:none --no-tags -b "${SUSFS_BRANCH}" "${repo}" "${SUS}.tmp"; then
				rm -rf "${SUS}"
				mv "${SUS}.tmp" "${SUS}"
				cloned=1
				break
			fi
			warn "clone failed: ${repo}"
			rm -rf "${SUS}.tmp"
		done
		[ "${cloned}" = "1" ] || die "unable to clone SUSFS from any mirror"
	fi
	if git -C "${SUS}" cat-file -e "${SUSFS_REF}^{commit}" 2>/dev/null; then
		log "checking out SUSFS ${SUSFS_REF}"
		git -C "${SUS}" checkout --quiet --detach "${SUSFS_REF}"
	else
		warn "the pinned SUSFS revision ${SUSFS_REF} is not in this clone,"
		warn "using the tip of ${SUSFS_BRANCH} instead"
	fi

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
