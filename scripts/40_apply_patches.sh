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
	exit 0
fi

for p in "${PATCH_DIR}"/0*.patch; do
	[ -f "${p}" ] || continue
	base="$(basename "${p}")"
	case "${base}" in
	0003-*)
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
