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
USE_WSF="${USE_WSF:-false}"
KERNEL_SOURCE="${KERNEL_SOURCE:-ack}"

require_file "${IMAGE}" "the kernel image"
[ -f "${SYSTEM_MAP}" ] || SYSTEM_MAP=""

# Every check below reads the printable strings of the image.  They are dumped
# to a file once: piping `strings` into an early exiting grep would kill
# `strings` with SIGPIPE and, with `set -o pipefail`, abort this script.
STRINGS="$(mktemp)"
trap 'rm -f "${STRINGS}"' EXIT
strings_dump "${IMAGE}" "${STRINGS}"

# ------------------------------------------------------------ release string
RELEASE="$(grep -m1 -oE 'Linux version [0-9][^ ]*' "${STRINGS}" | head -n1 | cut -d' ' -f3 || true)"
[ -n "${RELEASE}" ] || die "cannot read the kernel release string from the image"
log "kernel release: ${RELEASE}"
if [ "${KERNEL_SOURCE}" = "vendor" ]; then
	case "${RELEASE}" in
	6.6.*-android15-8*) : ;;
	*) die "unexpected kernel release '${RELEASE}' (expected 6.6.*-android15-8*)" ;;
	esac
else
	case "${RELEASE}" in
	6.6.118-android15-8*) : ;;
	*) die "unexpected kernel release '${RELEASE}' (expected 6.6.118-android15-8*)" ;;
	esac
fi

# --------------------------------------------------------------- symbol table
check_symbol() {
	local pattern="$1" what="$2" hits=0
	if [ -n "${SYSTEM_MAP}" ]; then
		hits="$(grep -cE "${pattern}" "${SYSTEM_MAP}" || true)"
	else
		hits="$(grep -cE "${pattern}" "${STRINGS}" || true)"
	fi
	[ "${hits}" -gt 0 ] || die "${what} not found in the kernel (pattern: ${pattern})"
	log "  ${what}: ${hits} symbol(s)"
}

log "checking the features that are built into the image"

# Is there a root implementation in this kernel at all?  A plain build
# (plain=true) has none: the root driver is neither fetched nor configured.
ROOT_BUILT=true
if [ "${USE_SUKISU:-true}" != "true" ]; then
	ROOT_BUILT=false
fi
if [ "${KSU_SHA:-}" = "none" ]; then
	ROOT_BUILT=false
fi

if [ "${ROOT_BUILT}" = "true" ]; then
	if [ "${KERNEL_SOURCE}" = "vendor" ]; then
		# The vendor tree always carries a root implementation: the KernelSU
		# it ships with, with the KPM feature ported into it.
		check_symbol '(^| )ksu_|kernelsu' 'KernelSU'
	else
		check_symbol '(^| )ksu_|kernelsu' 'SukiSU'
	fi
else
	log "  no root implementation in this kernel (plain build)"
fi
check_symbol 'zstd_' 'zstd'
if [ "${USE_SUSFS:-true}" = "true" ]; then
	check_symbol 'susfs_' 'SUSFS'
fi
if [ "${USE_KPM:-true}" = "true" ]; then
	# The manager reaches KPM through the unified extension ioctl of
	# SukiSU-Nova, so both the dispatcher and the KPM implementation have to
	# be in the image.
	check_symbol 'ksu_extension_ioctl' 'the extension ioctl'
	check_symbol 'do_kpm|sukisu_kpm_bridge' 'the KPM implementation'
	if [ "${KERNEL_SOURCE}" = "vendor" ]; then
		# The manager crown: the tree only crowns the package it was told
		# about, so the signature fallback has to be in the image or the
		# manager app reports "not installed".
		check_symbol 'search_manager_by_signature' 'the manager signature fallback'
	fi
fi
if [ "${KERNEL_SOURCE}" = "vendor" ] && [ "${ROOT_BUILT}" = "true" ]; then
	# The extension registry (0010) and the two handlers 0011 adds.  The
	# manager paints an extension as supported only when its handler is
	# registered, so all six ids have to be in the image.
	check_symbol 'ksu_extension_ioctl' 'the extension ioctl'
	check_symbol 'ksu_extension_cpu_spoof_io' 'the cpu_spoof handler'
	check_symbol 'ksu_extension_dynamic_manager_io' 'the dynamic_manager handler'
	check_symbol 'ksu_dynamic_manager_load' 'the dynamic manager list loader'
	check_symbol 'ksu_check_apk_signature' 'the per-package signature check'
fi
if [ "${USE_LZ4KD:-true}" = "true" ]; then
	check_symbol 'lz4kd' 'lz4kd compressor'
fi

# Guard against regression of the vendor arch/arm64/lib/memcmp.S unguarded NEON
# loop (patches/vendor/0012): memcmp.o must contain zero FPSIMD/NEON opcodes.
MEMCMP_OBJ="${WORK}/out/arch/arm64/lib/memcmp.o"
if [ -f "${MEMCMP_OBJ}" ]; then
	OBJDUMP_BIN=""
	if [ -n "${CLANG_DIR:-}" ] && [ -x "${CLANG_DIR}/bin/llvm-objdump" ]; then
		OBJDUMP_BIN="${CLANG_DIR}/bin/llvm-objdump"
	elif [ -x "${WORK}/clang/bin/llvm-objdump" ]; then
		OBJDUMP_BIN="${WORK}/clang/bin/llvm-objdump"
	elif command -v llvm-objdump >/dev/null 2>&1; then
		OBJDUMP_BIN="$(command -v llvm-objdump)"
	elif command -v aarch64-linux-gnu-objdump >/dev/null 2>&1; then
		OBJDUMP_BIN="$(command -v aarch64-linux-gnu-objdump)"
	fi
	if [ -z "${OBJDUMP_BIN}" ]; then
		die "cannot verify arch/arm64/lib/memcmp.o: no llvm-objdump or aarch64-linux-gnu-objdump found"
	fi
	MEMCMP_SIMD_CNT="$("${OBJDUMP_BIN}" -d "${MEMCMP_OBJ}" \
		| grep -cE '\bv[0-9]+\.16b|ldr[[:space:]]+q[0-9]|stp[[:space:]]+q[0-9]|ldp[[:space:]]+q[0-9]|str[[:space:]]+q[0-9]' || true)"
	log "  arch/arm64/lib/memcmp.o SIMD instruction count: ${MEMCMP_SIMD_CNT} (via ${OBJDUMP_BIN})"
	[ "${MEMCMP_SIMD_CNT}" -eq 0 ] \
		|| die "arch/arm64/lib/memcmp.o still contains ${MEMCMP_SIMD_CNT} unguarded SIMD instruction(s)"
fi

# The zstd compression level is a module parameter, so it only shows up as a
# string in the image.  It comes from the local patch 0002, which only
# applies to the ACK tree.
if [ "${KERNEL_SOURCE}" = "vendor" ]; then
	if grep -q 'comp_level' "${STRINGS}"; then
		log "  zstd compression level parameter: present"
	else
		warn "the zstd compression level parameter is missing (expected: the vendor tree has no patch 0002)"
	fi
elif grep -q 'comp_level' "${STRINGS}"; then
	log "  zstd compression level parameter: present"
else
	die "the zstd compression level parameter is missing from the image"
fi

if [ "${USE_WSF}" = "true" ]; then
	if grep -q 'anti-downgrade lock' "${STRINGS}"; then
		log "  WSF anti-downgrade lock: present"
	else
		die "the WSF anti-downgrade lock is missing from the image"
	fi
fi

# ------------------------------------------------------------------ vermagic
# The OEM modules are matched against the vermagic of the running kernel.
# Every token after the release string has to match the stock kernel.
log "checking the vermagic tokens"
if [ "${KERNEL_SOURCE}" = "vendor" ]; then
	VERMAGIC="$(grep -m1 -oE '6\.6\.[0-9]+-android15-8[^ ]* [A-Za-z0-9_ ]*modversions[^ ]*' "${STRINGS}" || true)"
else
	VERMAGIC="$(grep -m1 -oE '6\.6\.118-android15-8[^ ]* [A-Za-z0-9_ ]*modversions[^ ]*' "${STRINGS}" || true)"
fi
if [ -z "${VERMAGIC}" ]; then
	# Fall back to a looser check: the modversions token has to be there.
	grep -q 'modversions' "${STRINGS}" \
		|| die "the modversions vermagic token is missing"
	log "  modversions token: present"
else
	log "  vermagic: ${VERMAGIC}"
fi

echo "KERNEL_RELEASE=${RELEASE}" >>"${GITHUB_ENV:-/dev/null}"
log "verification passed"
