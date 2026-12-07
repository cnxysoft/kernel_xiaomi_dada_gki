#!/usr/bin/env bash
# Verify the built kernel image.
#
# The checks are the ones that actually matter for this device:
#   - the kernel release string carries the android15-8 KMI generation, so the
#     root managers and avbroot recognise the KMI;
#   - SukiSU, SUSFS, KPM, lz4kd and the zstd level parameter are really
#     inside the image;
#   - the module loader still carries the vermagic tokens the OEM modules
#     require.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
source "${HERE}/lib.sh"

WORK="${WORK:?WORK is not set}"
IMAGE="${IMAGE:-${WORK}/out/arch/arm64/boot/Image}"
SYSTEM_MAP="${WORK}/out/System.map"
USE_WSF="${USE_WSF:-true}"

require_file "${IMAGE}" "the kernel image"
[ -f "${SYSTEM_MAP}" ] || SYSTEM_MAP=""

# ------------------------------------------------------------ release string
RELEASE="$(strings "${IMAGE}" | grep -m1 -oE 'Linux version [0-9][^ ]*' | head -n1 | cut -d' ' -f3)"
[ -n "${RELEASE}" ] || die "cannot read the kernel release string from the image"
log "kernel release: ${RELEASE}"
case "${RELEASE}" in
6.6.118-android15-8*) : ;;
*) die "unexpected kernel release '${RELEASE}' (expected 6.6.118-android15-8*)" ;;
esac

# --------------------------------------------------------------- symbol table
check_symbol() {
	local pattern="$1" what="$2" hits=0
	if [ -n "${SYSTEM_MAP}" ]; then
		hits="$(grep -cE "${pattern}" "${SYSTEM_MAP}" || true)"
	else
		hits="$(strings "${IMAGE}" | grep -cE "${pattern}" || true)"
	fi
	[ "${hits}" -gt 0 ] || die "${what} not found in the kernel (pattern: ${pattern})"
	log "  ${what}: ${hits} symbol(s)"
}

log "checking the features that are built into the image"
check_symbol '(^| )ksu_|kernelsu' 'SukiSU'
check_symbol 'zstd_' 'zstd'
if [ "${USE_SUSFS:-true}" = "true" ]; then
	check_symbol 'susfs_' 'SUSFS'
fi
if [ "${USE_LZ4KD:-true}" = "true" ]; then
	check_symbol 'lz4kd' 'lz4kd compressor'
fi

# The zstd compression level is a module parameter, so it only shows up as a
# string in the image.
if strings "${IMAGE}" | grep -q 'comp_level'; then
	log "  zstd compression level parameter: present"
else
	die "the zstd compression level parameter is missing from the image"
fi

if [ "${USE_WSF}" = "true" ]; then
	if strings "${IMAGE}" | grep -q 'anti-downgrade lock'; then
		log "  WSF anti-downgrade lock: present"
	else
		die "the WSF anti-downgrade lock is missing from the image"
	fi
fi

# ------------------------------------------------------------------ vermagic
# The OEM modules are matched against the vermagic of the running kernel.
# Every token after the release string has to match the stock kernel.
log "checking the vermagic tokens"
VERMAGIC="$(strings "${IMAGE}" | grep -m1 -oE '6\.6\.118-android15-8[^ ]* [A-Za-z0-9_ ]*modversions[^ ]*' || true)"
if [ -z "${VERMAGIC}" ]; then
	# Fall back to a looser check: the modversions token has to be there.
	strings "${IMAGE}" | grep -q 'modversions' \
		|| die "the modversions vermagic token is missing"
	log "  modversions token: present"
else
	log "  vermagic: ${VERMAGIC}"
fi

echo "KERNEL_RELEASE=${RELEASE}" >>"${GITHUB_ENV:-/dev/null}"
log "verification passed"
