#!/usr/bin/env bash
# Apply the patches that are maintained in this repository.
#
#   0001  skip the symbol CRC comparison for OEM modules
#   0002  zstd: runtime tunable compression level, negative levels supported
#   0003  WSF sysctl lock: pin vm.watermark_scale_factor and vm.swappiness
#         (optional, controlled by USE_WSF)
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
	grep -q '^config WSF_LOCK' "${KDIR}/init/Kconfig" \
		|| die "0003 did not add the WSF_LOCK Kconfig entry"
	[ -f "${KDIR}/kernel/wsf_lock.c" ] \
		|| die "0003 did not add kernel/wsf_lock.c"
	[ -f "${KDIR}/include/linux/wsf_lock.h" ] \
		|| die "0003 did not add include/linux/wsf_lock.h"
	grep -q 'wsf_lock_write_intercept' "${KDIR}/fs/proc/proc_sysctl.c" \
		|| die "0003 did not hook the sysctl write path"
fi

log "local patches applied"
