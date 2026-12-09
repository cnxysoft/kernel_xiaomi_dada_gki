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
#
# The vendor base does not use SukiSU-Nova at all: it keeps the root
# implementation the vendor tree ships (it carries the SELinux glue that the
# tree's security/selinux code calls) and gets the KPM feature from
# patches/vendor/0008-kernelsu-kpm-extension-and-uapi6.patch.  The pin below
# is only used when KERNEL_SOURCE is forced to something else.
KSU_REF_ACK="${KSU_REF_ACK:-6c5603f0}"
KSU_REF_VENDOR="${KSU_REF_VENDOR:-fbc67d004b3b68723e91dd86d50dead1120b4a9a}"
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

	# The driver is wired into the kernel tree as a symlink, so the version
	# lookups in the SukiSU Makefile (git rev-parse inside the driver dir)
	# cannot find .git and the image reports "SukiSU-Ultra-unknown@unknown".
	# Feed the values in: the manager shows them on the home screen, and
	# "unknown@unknown" reads like a broken build.
	export KSU_GIT_SHA="${KSU_GIT_SHA:-$(git -C "$(dirname "${HERE}")" rev-parse --short=8 HEAD 2>/dev/null || echo unknown)}"
	export KSU_GIT_BRANCH="${KSU_GIT_BRANCH:-${GITHUB_REF_NAME:-dada-6.6}}"
	log "  version metadata: v${KSU_BUILD_SHA}@${KSU_BUILD_BRANCH} (the Kbuild puts the numeric version in front)"
	KSU_MK="${KSU_DIR}/kernel/Makefile"
	[ -f "${KSU_MK}" ] || die "the SukiSU tree has no kernel/Makefile"
	sed -i \
		-e 's|^\(git_short_sha *\)= .*|\1= $(or $(KSU_GIT_SHA),$(shell cd $(KSU_SRC) \&\& $(GIT_BIN) rev-parse --short=8 HEAD 2>/dev/null))|' \
		-e 's|^\(git_branch *\)= .*|\1= $(or $(KSU_GIT_BRANCH),$(shell cd $(KSU_SRC) \&\& $(GIT_BIN) rev-parse --abbrev-ref HEAD 2>/dev/null))|' \
		"${KSU_MK}"
	grep -q '$(or $(KSU_GIT_SHA)' "${KSU_MK}" || die "could not inject the version metadata into the SukiSU Makefile"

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
	# The vendor tree ships its own root implementation: the official
	# KernelSU core with the SukiSU supercall layout, SUSFS v2.3.0 and the
	# Xiaomi specific "selinux hide".
	#
	# It cannot simply be replaced with an upstream SukiSU-Nova: the tree's
	# security/selinux code calls security_context_to_sid_with_policy() and
	# friends, and those functions live in the tree's KernelSU (they were
	# moved out of security/selinux/ss/services.c so that the root
	# implementation can hide the policy).  Upstream SukiSU carries its own,
	# newer copy of them, so a wholesale replacement does not link:
	#     undefined symbol: security_context_to_sid_with_policy
	#
	# So the tree's root implementation stays and the KPM feature is ported
	# into it, together with the unified extension ioctl (KSU_IOCTL_EXTENSION)
	# that the current manager uses to reach KPM.
	if [ "${USE_KPM:-true}" != "true" ]; then
		log "vendor base: the tree's KernelSU is kept as it is (KPM disabled)"
		echo "KSU_SHA=vendor-tree" >>"${GITHUB_ENV:-/dev/null}"
		echo "SUSFS_VERSION=vendor-tree" >>"${GITHUB_ENV:-/dev/null}"
		exit 0
	fi

	log "vendor base: porting the KPM feature into the tree's KernelSU"
	KPM_PATCH="${HERE}/../patches/vendor/0008-kernelsu-kpm-extension-and-uapi6.patch"
	require_file "${KPM_PATCH}" "the KPM port patch"
	patch -p1 -d "${KDIR}" --dry-run -F 3 <"${KPM_PATCH}" >/dev/null \
		|| die "the KPM port patch does not apply to the vendor tree"
	patch -p1 -d "${KDIR}" --no-backup-if-mismatch -F 3 <"${KPM_PATCH}" >/dev/null \
		|| die "the KPM port patch failed to apply"
	log "  the KPM feature, the extension ioctl and UAPI 6 are in"

	# The tree crowns the manager by package name, and the name it was told
	# (com.sukisu.ultra) is not the one the released manager uses.  The
	# patch points it at com.sukisu.nova and adds the signature fallback
	# that upstream SukiSU-Nova carries, so a manager whose certificate is
	# in the known table is crowned whatever its package name is.
	MANAGER_PATCH="${HERE}/../patches/vendor/0009-kernelsu-manager-signature-fallback.patch"
	require_file "${MANAGER_PATCH}" "the manager crown patch"
	patch -p1 -d "${KDIR}" --dry-run -F 3 <"${MANAGER_PATCH}" >/dev/null \
		|| die "the manager crown patch does not apply to the vendor tree"
	patch -p1 -d "${KDIR}" --no-backup-if-mismatch -F 3 <"${MANAGER_PATCH}" >/dev/null \
		|| die "the manager crown patch failed to apply"
	grep -q 'KSU_PACKAGE_NAME ?= com.sukisu.nova' "${KDIR}/drivers/kernelsu/Kbuild" \
		|| die "the manager crown patch did not set the manager package name"
	grep -q 'search_manager_by_signature' "${KDIR}/drivers/kernelsu/manager/throne_tracker.c" \
		|| die "the manager crown patch did not add the signature fallback"
	log "  the manager is crowned by package name or by signature"

	# The manager drives every optional feature through the unified
	# extension ioctl, so the tree's static one-entry table is replaced with
	# the registry SukiSU-Nova uses and the handlers the tree can back are
	# registered: KPM (from 0008), susfs, umount_paths (list only, the
	# legacy ioctl keeps adding and removing) and version_spoof (including
	# the KSU_IOCTL_GET_FULL_VERSION answer).  cpu_spoof and
	# dynamic_manager stay unregistered in this patch; 0011 adds them.
	EXT_PATCH="${HERE}/../patches/vendor/0010-kernelsu-extension-handlers.patch"
	require_file "${EXT_PATCH}" "the extension handlers patch"
	patch -p1 -d "${KDIR}" --dry-run -F 3 <"${EXT_PATCH}" >/dev/null \
		|| die "the extension handlers patch does not apply to the vendor tree"
	patch -p1 -d "${KDIR}" --no-backup-if-mismatch -F 3 <"${EXT_PATCH}" >/dev/null \
		|| die "the extension handlers patch failed to apply"
	grep -q 'ksu_extension_susfs_handler' \
		"${KDIR}/drivers/kernelsu/extension/extension.c" \
		|| die "the extension handlers patch did not register the susfs handler"
	grep -q 'ksu_version_spoof_apply_info' \
		"${KDIR}/drivers/kernelsu/supercall/dispatch.c" \
		|| die "the extension handlers patch did not wire version_spoof into get_info"
	log "  the extension registry, susfs, umount_paths and version_spoof are in"

	# The two ids 0010 left out.  cpu_spoof rewrites the CPU identity the
	# kernel reports (MIDR, BogoMIPS, ELF hwcap, vDSO clock mode) through
	# kallsyms - the vendor gki_defconfig sets CONFIG_KALLSYMS_ALL, which the
	# data symbol half needs.  dynamic_manager persists the extra manager
	# list to /data/adb/ksu/.dynamic_managers and lets manager_identity.h
	# accept a manager whose APK signature userspace registered there.
	FULL_EXT_PATCH="${HERE}/../patches/vendor/0011-kernelsu-cpu-spoof-and-dynamic-manager.patch"
	require_file "${FULL_EXT_PATCH}" "the cpu_spoof/dynamic_manager patch"
	patch -p1 -d "${KDIR}" --dry-run -F 3 <"${FULL_EXT_PATCH}" >/dev/null \
		|| die "the cpu_spoof/dynamic_manager patch does not apply to the vendor tree"
	patch -p1 -d "${KDIR}" --no-backup-if-mismatch -F 3 <"${FULL_EXT_PATCH}" >/dev/null \
		|| die "the cpu_spoof/dynamic_manager patch failed to apply"
	grep -q 'ksu_extension_cpu_spoof_handler' \
		"${KDIR}/drivers/kernelsu/extension/extension.c" \
		|| die "the cpu_spoof/dynamic_manager patch did not register cpu_spoof"
	grep -q 'ksu_extension_dynamic_manager_handler' \
		"${KDIR}/drivers/kernelsu/extension/extension.c" \
		|| die "the cpu_spoof/dynamic_manager patch did not register dynamic_manager"
	grep -q 'ksu_dynamic_manager_load' \
		"${KDIR}/drivers/kernelsu/runtime/boot_event.c" \
		|| die "the cpu_spoof/dynamic_manager patch did not load the manager list"
	grep -q 'ksu_check_apk_signature' \
		"${KDIR}/drivers/kernelsu/manager/apk_sign.c" \
		|| die "the cpu_spoof/dynamic_manager patch did not add the signature helper"
	log "  cpu_spoof and dynamic_manager are in"
	# The manager prints KSU_VERSION_FULL on its home screen.  The extension
	# patch derives it inside the vendor Kbuild, which has no access to this
	# repository, so every build fell back to "v32680-unknown@unknown".  Hand
	# the Kbuild the identity of the commit that produced the image instead.
	KSU_BUILD_SHA="${KSU_BUILD_SHA:-$(git -C "$(dirname "${HERE}")" rev-parse --short=8 HEAD 2>/dev/null || echo unknown)}"
	KSU_BUILD_BRANCH="${KSU_BUILD_BRANCH:-${GITHUB_REF_NAME:-dada-6.6}}"
	export KSU_BUILD_SHA KSU_BUILD_BRANCH
	# The build runs in a later CI step, so the values also have to go through
	# GITHUB_ENV or the Kbuild sees nothing and prints "v32680-@".
	{
		echo "KSU_BUILD_SHA=${KSU_BUILD_SHA}"
		echo "KSU_BUILD_BRANCH=${KSU_BUILD_BRANCH}"
	} >>"${GITHUB_ENV:-/dev/null}"
	KSU_KB="${KDIR}/drivers/kernelsu/Kbuild"
	if grep -q '^KSU_VERSION_FULL ?=' "${KSU_KB}" 2>/dev/null; then
		sed -i 's|^KSU_VERSION_FULL ?= .*|KSU_VERSION_FULL ?= v$(KSU_VERSION)-$(KSU_BUILD_SHA)@$(KSU_BUILD_BRANCH)|' "${KSU_KB}"
		grep -q 'KSU_BUILD_SHA' "${KSU_KB}" || die "could not inject the version metadata into the vendor Kbuild"
	else
		warn "the vendor Kbuild has no KSU_VERSION_FULL line; the manager will show unknown@unknown"
	fi
	log "  version metadata: v${KSU_BUILD_SHA}@${KSU_BUILD_BRANCH} (the Kbuild puts the numeric version in front)"

	# The tree brings its own SUSFS; there is nothing to fetch for it.
	SUSFS_VER="$(sed -n -E 's/^#define SUSFS_VERSION[[:space:]]+"(.*)"/\1/p' \
		"${KDIR}/include/linux/susfs.h" | head -n1 || true)"
	log "SUSFS version (from the tree): ${SUSFS_VER:-unknown}"

	{
		echo "KSU_SHA=vendor-tree+kpm"
		echo "SUSFS_VERSION=${SUSFS_VER:-vendor-tree}"
	} >>"${GITHUB_ENV:-/dev/null}"

	log "root integration done (KSU=vendor-tree+kpm, susfs=${SUSFS_VER:-vendor-tree}, kpm=true)"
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
