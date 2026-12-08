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
# The two bases need different SukiSU revisions:
#
#   ACK    6c5603f0 pairs with susfs4ksu 8224c73 (both pinned, the ACK tree
#          has no SUSFS of its own, so the susfs4ksu patch is applied to it).
#   vendor 4bec532 is the "builtin" branch head of 2026-11-15.  The vendor
#          tree already ships SUSFS v2.3.0, and that SUSFS calls
#          ksu_handle_post_execveat_sucompat(), which only the newer SukiSU
#          provides (kernel/feature/sucompat.c).  The older 6c5603f0 does not
#          have it, so the link step fails with "undefined symbol".
KSU_REF_ACK="${KSU_REF_ACK:-6c5603f0}"
KSU_REF_VENDOR="${KSU_REF_VENDOR:-4bec532dd447e2852aa8932afa768255350c103a}"
KSU_REF="${KSU_REF:-}"
if [ -z "${KSU_REF}" ]; then
	if [ "${KERNEL_SOURCE:-ack}" = "vendor" ]; then
		KSU_REF="${KSU_REF_VENDOR}"
	else
		KSU_REF="${KSU_REF_ACK}"
	fi
fi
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

# ------------------------------------------------------------------- SukiSU
#
# Clone the pinned SukiSU revision and wire its driver into the kernel build
# system, exactly like the upstream kernel/setup.sh does (symlink + Makefile
# + Kconfig).
clone_sukisu() {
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

	# Wire the driver into the kernel build system.
	rm -rf "${KDIR}/drivers/kernelsu"
	ln -sfn "${KSU_DIR}/kernel" "${KDIR}/drivers/kernelsu"
	grep -q 'obj-$(CONFIG_KSU) += kernelsu/' "${KDIR}/drivers/Makefile" \
		|| printf '\nobj-$(CONFIG_KSU) += kernelsu/\n' >>"${KDIR}/drivers/Makefile"
	grep -q 'source "drivers/kernelsu/Kconfig"' "${KDIR}/drivers/Kconfig" \
		|| sed -i '/^endmenu/i source "drivers/kernelsu/Kconfig"' "${KDIR}/drivers/Kconfig"

	grep -q 'kernelsu' "${KDIR}/drivers/Makefile" || die "drivers/Makefile not wired"
	grep -q 'drivers/kernelsu/Kconfig' "${KDIR}/drivers/Kconfig" || die "drivers/Kconfig not wired"
	log "root driver wired: $(readlink "${KDIR}/drivers/kernelsu")"

	# The SukiSU tree must provide the SUSFS symbols, otherwise kconfig
	# silently drops every CONFIG_KSU_SUSFS* line we add later.
	if [ "${USE_SUSFS}" = "true" ]; then
		grep -q 'KSU_SUSFS' "${KSU_DIR}/kernel/Kconfig" \
			|| die "the SukiSU revision has no KSU_SUSFS symbols (wrong branch?)"
		log "SukiSU provides the KSU_SUSFS symbols"
	fi
	grep -q 'config KPM' "${KSU_DIR}/kernel/Kconfig" \
		|| die "the SukiSU revision has no CONFIG_KPM"
	log "KPM support present"
}

# -------------------------------------------------------------------- SUSFS
#
# The SUSFS file system side: the new files plus the patch that hooks them
# into the VFS.  When the tree already carries SUSFS (the vendor tree ships it
# grafted in), the patch is not applied a second time.
apply_susfs() {
	if [ -f "${KDIR}/include/linux/susfs.h" ]; then
		log "the tree already carries SUSFS, not applying the SUSFS patch again"
		SUSFS_VER="$(sed -n -E 's/^#define SUSFS_VERSION[[:space:]]+"(.*)"/\1/p' \
			"${KDIR}/include/linux/susfs.h" | head -n1 || true)"
		log "SUSFS version (from the tree): ${SUSFS_VER:-unknown}"
		return 0
	fi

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

	log "copying the SUSFS kernel files"
	cp -r "${SUS}/kernel_patches/fs/." "${KDIR}/fs/"
	cp -r "${SUS}/kernel_patches/include/linux/." "${KDIR}/include/linux/"

	KPATCH="${SUS}/kernel_patches/50_add_susfs_in_${SUSFS_BRANCH}.patch"
	require_file "${KPATCH}" "the SUSFS kernel patch"
	log "applying ${KPATCH##*/}"
	patch -p1 -d "${KDIR}" --no-backup-if-mismatch -F 3 <"${KPATCH}"
}

# --------------------------------------------------------------- vendor base
if [ "${KERNEL_SOURCE:-ack}" = "vendor" ]; then
	if [ "${USE_KPM:-true}" != "true" ]; then
		# The vendor tree ships the official KernelSU (tiann) with SUSFS
		# grafted in.  The official KernelSU has no KPM support and the
		# manager that matters here needs it, so the tree's root
		# implementation is only kept when KPM is not wanted.
		log "vendor base: the tree ships KernelSU with SUSFS, keeping it (KPM disabled)"
		echo "KSU_SHA=vendor-tree" >>"${GITHUB_ENV:-/dev/null}"
		echo "SUSFS_VERSION=vendor-tree" >>"${GITHUB_ENV:-/dev/null}"
		exit 0
	fi

	# Replace the tree's root implementation with SukiSU-Nova: it carries
	# the KPM implementation (the KPM command structure lives in its
	# supercall.h, the official KernelSU does not have it).
	log "vendor base: replacing the tree's KernelSU with SukiSU-Nova (KPM support)"
	clone_sukisu

	# The local patches for the SukiSU tree itself (they are kept out of
	# the kernel tree patch directory, because they patch the SukiSU
	# sources and not the kernel).
	SUKISU_PATCHES="${HERE}/../patches/sukisu"
	if [ -d "${SUKISU_PATCHES}" ]; then
		for p in "${SUKISU_PATCHES}"/*.patch; do
			[ -f "${p}" ] || continue
			log "applying the SukiSU patch ${p##*/}"
			patch -p1 -d "${KSU_DIR}" --dry-run -F 3 <"${p}" >/dev/null \
				|| die "the SukiSU patch ${p##*/} does not apply"
			patch -p1 -d "${KSU_DIR}" --no-backup-if-mismatch -F 3 <"${p}" >/dev/null \
				|| die "the SukiSU patch ${p##*/} failed to apply"
		done
	fi

	if [ "${USE_SUSFS}" = "true" ]; then
		apply_susfs
	else
		log "SUSFS disabled"
	fi

	{
		echo "KSU_SHA=${KSU_SHA}"
		echo "SUSFS_VERSION=${SUSFS_VER:-vendor-tree}"
	} >>"${GITHUB_ENV:-/dev/null}"

	log "root integration done (KSU=${KSU_SHA}, susfs=${USE_SUSFS}, kpm=${USE_KPM})"
	exit 0
fi

# ----------------------------------------------------------------- ACK base
if [ "${USE_SUKISU}" != "true" ]; then
	log "SukiSU disabled: building a bare ACK kernel (no root, no SUSFS, no KPM)"
	echo "KSU_SHA=none" >>"${GITHUB_ENV:-/dev/null}"
	echo "SUSFS_VERSION=none" >>"${GITHUB_ENV:-/dev/null}"
	exit 0
fi

clone_sukisu

if [ "${USE_SUSFS}" = "true" ]; then
	apply_susfs
else
	log "SUSFS disabled"
fi

{
	echo "KSU_SHA=${KSU_SHA}"
	echo "SUSFS_VERSION=${SUSFS_VER:-none}"
} >>"${GITHUB_ENV:-/dev/null}"

log "root integration done (KSU=${KSU_SHA}, susfs=${USE_SUSFS}, kpm=${USE_KPM})"
