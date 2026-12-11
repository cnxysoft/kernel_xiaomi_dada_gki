#!/usr/bin/env bash
# Apply the patches that are maintained in this repository.
#
#   0001  skip the symbol CRC comparison for OEM modules
#   0002  zstd: runtime tunable compression level, negative levels supported
#   0003  WSF anti-downgrade lock (optional, controlled by USE_WSF)
#   0004  memfd ashmem compatibility shim (only needed when the ACK tree
#         dropped it, i.e. from 6.6.139 on)
#
# Every patch is dry-run first, so a patch that does not apply is a hard
# error instead of a half patched tree.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
source "${HERE}/lib.sh"

WORK="${WORK:?WORK is not set}"
KDIR="${WORK}/common"
PATCH_DIR="${PATCH_DIR:?PATCH_DIR is not set}"
USE_WSF="${USE_WSF:-true}"
KERNEL_SOURCE="${KERNEL_SOURCE:-ack}"

if [ "${KERNEL_SOURCE}" = "vendor" ]; then
	# Ported to the vendor tree:
	#   0001  skip the symbol CRC comparison - it patches
	#         kernel/module/version.c, and the vendor tree carries the very
	#         same function, so it applies cleanly there.
	#   0002  zstd: runtime tunable compression level - it patches
	#         crypto/zstd.c, which is generic and applies as well.
	#         Optional, because the vendor tree is the baseline that is known
	#         to boot on the device (2026-12-08: the faithful reproduction
	#         booted into the system).
	#
	# Not ported:
	#   0003  the experimental WSF lock - separate work.
	#   0004  the memfd ashmem shim - the vendor tree does not need it.
	log "vendor base: applying the CRC skip (0001)"
	for p in "${PATCH_DIR}"/0001-*.patch; do
		require_file "${p}" "the CRC skip patch"
		patch -p1 -d "${KDIR}" --dry-run -F 3 <"${p}" >/dev/null \
			|| die "the CRC skip patch does not apply to the vendor tree"
		patch -p1 -d "${KDIR}" --no-backup-if-mismatch -F 3 <"${p}" >/dev/null \
			|| die "the CRC skip patch failed to apply"
		log "  ${p##*/} applied"
	done
	grep -q 'vendor-module CRC parity\|skip the symbol CRC comparison' "${KDIR}/kernel/module/version.c" \
		|| die "the CRC skip patch did not stub check_version()"

	log "vendor base: removing unguarded NEON loop from arch/arm64/lib/memcmp.S (0012)"
	MEMCMP_PATCH="${PATCH_DIR}/vendor/0012-arm64-lib-do-not-use-the-user-space-memcmp.patch"
	require_file "${MEMCMP_PATCH}" "the arm64 memcmp no-NEON patch (0012)"
	patch -p1 -d "${KDIR}" --dry-run -F 3 <"${MEMCMP_PATCH}" >/dev/null \
		|| die "the arm64 memcmp patch (0012) does not apply to the vendor tree"
	patch -p1 -d "${KDIR}" --no-backup-if-mismatch -F 3 <"${MEMCMP_PATCH}" >/dev/null \
		|| die "the arm64 memcmp patch (0012) failed to apply"
	if grep -qE '\b(v[0-9]+\.16b|q[0-9]+|L\(loop64\))\b' "${KDIR}/arch/arm64/lib/memcmp.S"; then
		die "arch/arm64/lib/memcmp.S still contains NEON instructions after 0012"
	fi
	log "  ${MEMCMP_PATCH##*/} applied (arch/arm64/lib/memcmp.S is scalar-only)"

	if [ "${VENDOR_ZSTD_NEG:-false}" = "true" ]; then
		log "vendor base: applying the zstd negative level patch (0002)"
		for p in "${PATCH_DIR}"/0002-*.patch; do
			require_file "${p}" "the zstd patch"
			patch -p1 -d "${KDIR}" --dry-run -F 3 <"${p}" >/dev/null \
				|| die "the zstd patch does not apply to the vendor tree"
			patch -p1 -d "${KDIR}" --no-backup-if-mismatch -F 3 <"${p}" >/dev/null \
				|| die "the zstd patch failed to apply"
			log "  ${p##*/} applied"
		done
		grep -q 'zstd_comp_level' "${KDIR}/crypto/zstd.c" \
			|| die "the zstd patch did not add the compression level parameter"
	fi
	if [ "${USE_WSF:-false}" = "true" ]; then
		log "vendor base: adding the WSF anti-downgrade lock (0003)"
		WSF_PATCH="$(ls "${PATCH_DIR}"/0003-*.patch | head -n1)"
		require_file "${WSF_PATCH}" "the WSF patch"
		# The patch touches drivers/misc/Makefile and drivers/misc/Kconfig
		# with the context of the ACK tree; the vendor tree does not have
		# the same context.  So the new driver file is taken out of the
		# patch and the two build system lines are added directly.
		python3 "${HERE}/extract_new_file.py" "${WSF_PATCH}" "${KDIR}/drivers/misc" \
			|| die "cannot take the WSF driver out of ${WSF_PATCH##*/}"
		require_file "${KDIR}/drivers/misc/wsf_antidowngrade.c" "the WSF driver"
		# The runtime unlock (patch 0006) is a follow-up on the file that
		# 0003 creates, so it is applied right after it.
		WSF_UNLOCK_PATCH="$(ls "${PATCH_DIR}"/0006-*.patch | head -n1)"
		require_file "${WSF_UNLOCK_PATCH}" "the WSF runtime unlock patch"
		patch -p1 -d "${KDIR}" --dry-run -F 3 <"${WSF_UNLOCK_PATCH}" >/dev/null \
			|| die "the WSF runtime unlock patch does not apply"
		patch -p1 -d "${KDIR}" --no-backup-if-mismatch -F 3 <"${WSF_UNLOCK_PATCH}" >/dev/null \
			|| die "the WSF runtime unlock patch failed to apply"
		grep -q 'wsf_antidowngrade_unlock' "${KDIR}/drivers/misc/wsf_antidowngrade.c" \
			|| die "the WSF runtime unlock function is missing"
		log "  0006 applied"
		if ! grep -q 'wsf_antidowngrade.o' "${KDIR}/drivers/misc/Makefile"; then
			printf '\nobj-$(CONFIG_WSF_ANTIDOWNGRADE)\t+= wsf_antidowngrade.o\n' \
				>>"${KDIR}/drivers/misc/Makefile"
			log "  drivers/misc/Makefile wired"
		fi
		if ! grep -q '^config WSF_ANTIDOWNGRADE' "${KDIR}/drivers/misc/Kconfig"; then
			cat >>"${KDIR}/drivers/misc/Kconfig" <<'WSFKCONFIG'

config WSF_ANTIDOWNGRADE
	bool "WSF anti-downgrade lock (built-in version guard)"
	help
	  Keeps a version lock on a persistent block device and refuses to boot a
	  kernel that is older than the one that wrote the lock.  See
	  docs/WSF.md.  The lock device is set with "wsf.lock_dev=" on the kernel
	  command line or with CONFIG_WSF_LOCK_DEVICE below.

config WSF_LOCK_DEVICE
	string "Default block device for the WSF anti-downgrade lock"
	default ""
	help
	  Path of the block device that stores the lock record, for example
	  /dev/block/by-name/metadata.  Leave empty to keep the feature disabled
	  until "wsf.lock_dev=" is given on the kernel command line.
WSFKCONFIG
			log "  drivers/misc/Kconfig wired"
		fi
		grep -q '^config WSF_ANTIDOWNGRADE' "${KDIR}/drivers/misc/Kconfig" \
			|| die "the WSF Kconfig entry is missing"
		grep -q 'wsf_antidowngrade.o' "${KDIR}/drivers/misc/Makefile" \
			|| die "the WSF driver is not wired into drivers/misc/Makefile"
		log "  WSF anti-downgrade lock added"
	fi

	exit 0
fi

for p in "${PATCH_DIR}"/0*.patch; do
	[ -f "${p}" ] || continue
	base="$(basename "${p}")"
	case "${base}" in
	0003-*|0006-*)
		# 0003 creates the WSF driver, 0006 adds the runtime unlock to
		# it.  Both belong together: without 0003 there is nothing for
		# 0006 to patch.
		if [ "${USE_WSF}" != "true" ]; then
			log "skipping ${base} (WSF disabled)"
			continue
		fi
		;;
	0004-*)
		# The ACK tree carried the shim up to 6.6.118 and dropped it
		# afterwards.  Only add it when the tree does not have it yet.
		if [ -f "${KDIR}/mm/memfd-ashmem-shim.c" ]; then
			log "skipping ${base} (the tree already has the ashmem shim)"
			continue
		fi
		;;
	esac
	log "applying ${base}"
	patch -p1 -d "${KDIR}" --dry-run -F 3 <"${p}" >/dev/null \
		|| die "${base} does not apply cleanly to the kernel tree"
	patch -p1 -d "${KDIR}" --no-backup-if-mismatch -F 3 <"${p}" >/dev/null \
		|| die "${base} failed to apply"
	log "  ${base} applied"
done

# Quick sanity checks on the result of the patches.
grep -q 'vendor-module CRC parity\|skip the symbol CRC comparison' "${KDIR}/kernel/module/version.c" \
	|| die "0001 did not stub check_version()"
grep -q 'zstd_comp_level' "${KDIR}/crypto/zstd.c" \
	|| die "0002 did not add the zstd compression level parameter"
if [ "${USE_WSF}" = "true" ]; then
	grep -q '^config WSF_ANTIDOWNGRADE' "${KDIR}/drivers/misc/Kconfig" \
		|| die "0003 did not add the WSF Kconfig entry"
	[ -f "${KDIR}/drivers/misc/wsf_antidowngrade.c" ] \
		|| die "0003 did not add drivers/misc/wsf_antidowngrade.c"
fi
# The ashmem shim has to be there in every case: the stock kernel of the
# device has it and the Android V runtime needs it.
if [ ! -f "${KDIR}/mm/memfd-ashmem-shim.c" ]; then
	die "the memfd ashmem compatibility shim is missing from the tree"
fi
grep -q 'memfd_ashmem_shim_ioctl' "${KDIR}/mm/shmem.c" \
	|| die "the ashmem shim is not hooked into shmem_file_operations"

log "local patches applied"
