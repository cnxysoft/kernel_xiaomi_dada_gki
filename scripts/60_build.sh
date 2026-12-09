#!/usr/bin/env bash
# Build the GKI kernel image.
#
# Native make build (no Bazel/Kleaf): the tree is the upstream ACK tree with
# the GKI defconfig, so "make gki_defconfig && make Image" is all that is
# needed and the build is a few minutes instead of half an hour.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
source "${HERE}/lib.sh"

WORK="${WORK:?WORK is not set}"
KDIR="${WORK}/common"
# The toolchain script exports CLANG_DIR through $GITHUB_ENV; fall back to the
# default location so the script also works when it is run on its own.
CLANG_DIR="${CLANG_DIR:-${WORK}/clang}"
BUILD_JOBS="${BUILD_JOBS:-$(nproc)}"

export PATH="${CLANG_DIR}/bin:${PATH}"
export LIBCLANG_PATH="${CLANG_DIR}/lib"
# LLVM=1 selects the clang/LLVM toolchain; LLVM_IAS=1 makes the assembler
# use the integrated one.  CROSS_COMPILE is set because a few Makefiles
# still reference the aarch64 prefixed tools even with LLVM=1.
export ARCH=arm64
export LLVM=1
export LLVM_IAS=1
export CROSS_COMPILE="${CROSS_COMPILE:-aarch64-linux-gnu-}"
# Keep the build reproducible and quiet.
export KBUILD_BUILD_TIMESTAMP="${KBUILD_BUILD_TIMESTAMP:-$(date -u '+%a %b %e %T UTC %Y')}"
export KBUILD_BUILD_USER="${KBUILD_BUILD_USER:-cnxysoft}"
export KBUILD_BUILD_HOST="${KBUILD_BUILD_HOST:-github-actions}"

DEFCONFIG="${KDIR}/arch/arm64/configs/gki_defconfig"

# ---------------------------------------------------------------- BTF / pahole
# CONFIG_DEBUG_INFO_BTF needs pahole (dwarves).  If the runner does not have
# a usable one, BTF is switched off instead of failing the whole build.
if grep -q '^CONFIG_DEBUG_INFO_BTF=y' "${DEFCONFIG}"; then
	if ! command -v pahole >/dev/null 2>&1; then
		warn "pahole is not available, disabling BTF"
		sed -i '/^CONFIG_DEBUG_INFO_BTF=y$/d' "${DEFCONFIG}"
		printf '\n# CONFIG_DEBUG_INFO_BTF is not set\nCONFIG_DEBUG_INFO_BTF_NONE=y\n' >>"${DEFCONFIG}"
	else
		PAHOLE_VER="$(pahole --version | sed -E 's/v([0-9]+)\.([0-9]+)/\1\2/')"
		log "pahole: $(pahole --version)"
		if [ "${PAHOLE_VER}" -lt 120 ]; then
			warn "pahole is older than v1.20, disabling BTF to avoid a broken build"
			sed -i '/^CONFIG_DEBUG_INFO_BTF=y$/d' "${DEFCONFIG}"
			printf '\n# CONFIG_DEBUG_INFO_BTF is not set\nCONFIG_DEBUG_INFO_BTF_NONE=y\n' >>"${DEFCONFIG}"
		fi
	fi
fi

log "generating the configuration"
make -C "${KDIR}" O="${WORK}/out" ARCH=arm64 LLVM=1 gki_defconfig
make -C "${KDIR}" O="${WORK}/out" ARCH=arm64 LLVM=1 olddefconfig

CONFIG="${WORK}/out/.config"
require_file "${CONFIG}" "the generated .config"

# ------------------------------------------------- assert the critical values
assert_config() {
	local expr="$1" want="$2" got
	got="$(sed -n -E "s/^# ${expr} is not set\$/n/p;s/^${expr}=(.*)\$/\1/p" "${CONFIG}" | head -n1 || true)"
	if [ -z "${got}" ]; then
		# A symbol that is not mentioned in .config at all is not enabled.
		got="n"
	fi
	if [ "${got}" != "${want}" ]; then
		die "${expr} is '${got}', expected '${want}'"
	fi
	log "  ${expr}=${got}"
}

# Same as assert_config, but accepts any of the listed values.  The vendor
# tree ships zram as a module (CONFIG_ZRAM=m) on the stock configuration, so
# "there is a way to reclaim anonymous memory" has to accept both y and m.
assert_config_one_of() {
	local expr="$1" got want
	shift
	got="$(sed -n -E "s/^# ${expr} is not set\$/n/p;s/^${expr}=(.*)\$/\1/p" "${CONFIG}" | head -n1 || true)"
	if [ -z "${got}" ]; then
		got="n"
	fi
	for want in "$@"; do
		if [ "${got}" = "${want}" ]; then
			log "  ${expr}=${got}"
			return 0
		fi
	done
	die "${expr} is '${got}', expected one of: $*"
}

log "checking the effective configuration"
assert_config CONFIG_MODVERSIONS y
assert_config CONFIG_MODULE_SIG y
assert_config CONFIG_TRIM_UNUSED_KSYMS n
assert_config CONFIG_RANDSTRUCT n
if [ "${KERNEL_SOURCE:-ack}" = "vendor" ]; then
	# The vendor tree keeps the module handling of the OEM build:
	# CONFIG_APEX_RELAX_GKI_MODULE_KMI relaxes the KMI restrictions so the
	# vendor modules load unmodified, and CONFIG_MODULE_SIG_PROTECT stays
	# on.  Do not force the ACK settings here.
	assert_config CONFIG_KSU y
	assert_config CONFIG_APEX_RELAX_GKI_MODULE_KMI y
	if [ "${MEMCOMP:-false}" = "true" ] && [ "${MEMCOMP_CONTROL:-false}" = "true" ]; then
		# Diagnostic build: memcomp must stay out.  In the coexistence variant
		# zram is the only anonymous-swap backend left; plain memcomp has none.
		assert_config CONFIG_MEMCOMP n
		assert_config CONFIG_SWAP y
		assert_config CONFIG_CRYPTO_ZSTD y
		if [ "${MEMCOMP_WITH_ZRAM:-false}" = "true" ]; then
			assert_config CONFIG_ZRAM y
			assert_config CONFIG_ZSMALLOC y
		else
			assert_config CONFIG_ZRAM n
		fi
		assert_config CONFIG_ZSWAP n
	elif [ "${MEMCOMP:-false}" = "true" ] && [ "${MEMCOMP_WITH_ZRAM:-false}" = "true" ]; then
		# Coexistence variant: memcomp compresses reclaimed anon pages and a
		# built-in zram still provides /dev/zram0 for the vendor userspace.
		# Both use zsmalloc, and zswap must stay out (it hooks the same path).
		assert_config CONFIG_MEMCOMP y
		assert_config CONFIG_SWAP y
		assert_config CONFIG_ZSMALLOC y
		assert_config CONFIG_ZSMALLOC_CHAIN_SIZE 16
		assert_config CONFIG_CRYPTO_ZSTD y
		assert_config CONFIG_ZRAM y
		assert_config CONFIG_ZRAM_MULTI_COMP y
		assert_config CONFIG_ZSWAP n
	elif [ "${MEMCOMP:-false}" = "true" ]; then
		# memcomp is the only compression path in this build: zram and zswap
		# have to be off (its Kconfig says ZRAM=n and !ZSWAP) and the
		# synchronous zstd backend plus zsmalloc have to be really in.
		assert_config CONFIG_MEMCOMP y
		assert_config CONFIG_SWAP y
		assert_config CONFIG_ZSMALLOC y
		assert_config CONFIG_CRYPTO_ZSTD y
		assert_config CONFIG_ZRAM n
		assert_config CONFIG_ZSWAP n
	elif [ "${USE_LZ4KD:-true}" != "true" ] && [ "${VENDOR_ZRAM_BUILTIN:-false}" != "true" ]; then
		# Every build needs at least one way to reclaim anonymous memory.
		# Without zram (and without memcomp) the phone has no swap at all.
		# The vendor tree builds zram as a module on its stock configuration,
		# which is a perfectly good swap backend, so accept m as well as y.
		assert_config_one_of CONFIG_ZRAM y m
	fi
	if [ "${USE_LZ4KD:-true}" = "true" ]; then
		# The lz4kd compressor has to be really compiled in, otherwise the
		# build would be an exact copy of the baseline and the test on the
		# device would prove nothing.
		assert_config CONFIG_CRYPTO_LZ4KD y
		assert_config CONFIG_ZRAM_DEF_COMP_LZ4KD y
		assert_config CONFIG_ZRAM y
	fi
	if [ "${VENDOR_ZRAM_BUILTIN:-false}" = "true" ]; then
		assert_config CONFIG_ZRAM y
		assert_config CONFIG_ZSMALLOC y
		assert_config CONFIG_ZRAM_DEF_COMP_LZORLE y
	fi
	if [ "${USE_WSF:-false}" = "true" ]; then
		assert_config CONFIG_WSF_ANTIDOWNGRADE y
	fi
	if [ "${USE_KPM:-true}" = "true" ]; then
		# SukiSU-Nova carries the KPM implementation; without this the
		# manager cannot load any KPM module.
		assert_config CONFIG_KPM y
	fi
else
	assert_config CONFIG_MODULE_SIG_PROTECT n
	assert_config CONFIG_ZRAM y
	assert_config CONFIG_CRYPTO_ZSTD y
	if [ "${USE_SUKISU:-true}" = "true" ]; then
		assert_config CONFIG_KSU y
	fi
	if [ "${USE_KPM:-true}" = "true" ]; then
		assert_config CONFIG_KPM y
	fi
	if [ "${USE_SUSFS:-true}" = "true" ]; then
		assert_config CONFIG_KSU_SUSFS y
	fi
	if [ "${USE_LZ4KD:-true}" = "true" ]; then
		assert_config CONFIG_CRYPTO_LZ4KD y
		assert_config CONFIG_ZRAM_DEF_COMP_LZ4KD y
	fi
	if [ "${USE_WSF:-true}" = "true" ]; then
		assert_config CONFIG_WSF_ANTIDOWNGRADE y
	fi
fi

log "building the kernel image (-j${BUILD_JOBS})"
make -C "${KDIR}" O="${WORK}/out" ARCH=arm64 LLVM=1 -j"${BUILD_JOBS}" Image

IMAGE="${WORK}/out/arch/arm64/boot/Image"
require_file "${IMAGE}" "the built kernel image"

log "kernel image: ${IMAGE}"
ls -lh "${IMAGE}"

if [ "${BUILD_MODULES:-false}" = "true" ]; then
	log "building the modules"
	# The module build is only used for the symbol audit.  A driver that
	# does not build must not fail the whole kernel build.
	make -C "${KDIR}" O="${WORK}/out" ARCH=arm64 LLVM=1 -j"${BUILD_JOBS}" modules \
		|| warn "the module build failed - the symbol report will be incomplete"
fi

echo "IMAGE=${IMAGE}" >>"${GITHUB_ENV:-/dev/null}"
log "build finished"
