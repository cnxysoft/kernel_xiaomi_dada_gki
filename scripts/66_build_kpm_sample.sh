#!/usr/bin/env bash
# Build a minimal KernelPatch Module (KPM) sample: the `.kpm` file that
# `ksud kpm load <file>` feeds to KernelPatch's KPM loader.
#
# What a `.kpm` is: an ELF64 / AArch64 **relocatable** object (ET_REL), not a
# kernel module and not a custom container.  KernelPatch maps it in kernel
# space, resolves the kernel symbols it imports against kallsyms, and calls the
# function pointers stored in the `.kpm.init` / `.kpm.ctl0` / `.kpm.exit`
# sections.  The upstream build recipe is `kpms/demo-hello/Makefile`: an
# aarch64 cross gcc compiles the sample against KernelPatch's stub headers and
# links it with `-r`.
#
# This script reuses that upstream sample (`kpms/demo-hello/hello.c`) instead of
# vendoring a copy: it is exactly the "printk one line in KPM_INIT, one line in
# KPM_EXIT" module this repository needs for the end-to-end load test, and
# keeping it at the pinned upstream revision makes the provenance obvious.
#
# It also fetches and builds `kptools` from the same pinned KernelPatch
# revision and uses `kptools -l -M` to self-check the produced file.  `-l -M` is
# the KPM metadata parser of the upstream tools (the same `.kpm.info` walk the
# loader does); `-d` only applies to kernel images (kallsyms), not to a `.kpm`.
#
# Inputs (environment):
#   WORK             build root            (default: <repo>/work)
#   KP_REPO          KernelPatch repo      (default: bmax121 upstream)
#   KP_REF           commit to pin         (default: 48c21d793958...)
#   KPM_OUT          output directory      (default: <repo>/artifacts/kpm-sample)
#   KPM_SAMPLE_SRC   sample source file    (default: <KP clone>/kpms/demo-hello/hello.c)
#   CROSS_COMPILE    cross tool prefix     (default: aarch64-linux-gnu-)
#   BUILD_JOBS       parallel build jobs   (default: nproc)
#
# Outputs:
#   <KPM_OUT>/kpm_hello.kpm
#   <KPM_OUT>/kpm_hello.txt   (KP revision, size, sha256, readelf header and
#                              section list, kptools KPM metadata dump)
#   KPM_SAMPLE_ARTIFACT, KPM_SAMPLE_SHA256, KPM_SAMPLE_SIZE, KPM_SAMPLE_KP_REF
#                             (written to $GITHUB_ENV when set)
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
source "${HERE}/lib.sh"
REPO_ROOT="$(cd "${HERE}/.." && pwd)"

WORK="${WORK:-${REPO_ROOT}/work}"
KP_REPO="${KP_REPO:-https://github.com/bmax121/KernelPatch.git}"
# The same pin as scripts/65_build_kp_lkm.sh and docs/KPM-LKM.md: the KPM the
# device loads has to come from the KernelPatch revision the LKM was built
# from, otherwise the two sides can disagree on `.kpm.*` section semantics.
KP_REF="${KP_REF:-48c21d793958d9f026c85ef815283718fc5cacdd}"
KP_REF_SHORT="${KP_REF:0:12}"
KP_SRC="${WORK}/kpm-sample/kernelpatch"
KP_BUILD="${WORK}/kpm-sample/kptools-build"
KPM_BUILD="${WORK}/kpm-sample/build"
KPM_OUT="${KPM_OUT:-${REPO_ROOT}/artifacts/kpm-sample}"
KPM_NAME="kpm_hello"
CROSS_COMPILE="${CROSS_COMPILE:-aarch64-linux-gnu-}"
BUILD_JOBS="${BUILD_JOBS:-$(nproc)}"

# ------------------------------------------------------- preconditions
command -v git >/dev/null 2>&1 || die "git is required to fetch KernelPatch"
command -v cmake >/dev/null 2>&1 \
	|| die "cmake is required to build kptools (apt-get install cmake)"
command -v sha256sum >/dev/null 2>&1 || die "sha256sum is required to hash the artifact"
CROSS_CC="${CROSS_COMPILE}gcc"
CROSS_READELF="${CROSS_COMPILE}readelf"
command -v "${CROSS_CC}" >/dev/null 2>&1 \
	|| die "no ${CROSS_CC} on PATH (apt-get install gcc-aarch64-linux-gnu)"
command -v "${CROSS_READELF}" >/dev/null 2>&1 \
	|| die "no ${CROSS_READELF} on PATH (apt-get install binutils-aarch64-linux-gnu)"
[ -f /usr/include/zlib.h ] || [ -n "${ZLIB_ROOT:-}" ] \
	|| die "zlib headers not found (apt-get install zlib1g-dev): kptools links -lz"

log "KPM sample: ${KP_REPO} @ ${KP_REF}"

# ---------------------------------------------------------------- source
fetch_kp_source() {
	local attempt
	for attempt in 1 2 3; do
		rm -rf "${KP_SRC}"
		if git clone --quiet --depth=1 --branch main "${KP_REPO}" "${KP_SRC}"; then
			return 0
		fi
		warn "clone of ${KP_REPO} failed (attempt ${attempt}/3)"
		sleep 5
	done
	return 1
}

mkdir -p "${WORK}/kpm-sample"
rm -rf "${KP_SRC}"
fetch_kp_source || die "unable to clone ${KP_REPO}"
if [ "$(git -C "${KP_SRC}" rev-parse HEAD)" != "${KP_REF}" ]; then
	log "fetching the pinned commit ${KP_REF}"
	git -C "${KP_SRC}" fetch --quiet --depth=1 origin "${KP_REF}" \
		|| die "unable to fetch KernelPatch commit ${KP_REF}"
	git -C "${KP_SRC}" checkout --quiet --detach FETCH_HEAD \
		|| die "unable to check out KernelPatch commit ${KP_REF}"
fi
ACTUAL="$(git -C "${KP_SRC}" rev-parse HEAD)"
[ "${ACTUAL}" = "${KP_REF}" ] \
	|| die "KernelPatch pin mismatch: wanted ${KP_REF}, got ${ACTUAL}"

KPM_SAMPLE_SRC="${KPM_SAMPLE_SRC:-${KP_SRC}/kpms/demo-hello/hello.c}"
KPM_SAMPLE_LDS="${KPM_SAMPLE_LDS:-$(dirname "${KPM_SAMPLE_SRC}")/hello.lds}"
require_file "${KPM_SAMPLE_SRC}" "the upstream KPM sample source"
require_file "${KPM_SAMPLE_LDS}" "the upstream KPM linker script"
require_file "${KP_SRC}/kernel/include/kpmodule.h" "the KernelPatch KPM ABI header"
require_file "${KP_SRC}/tools/CMakeLists.txt" "the kptools build description"
log "KernelPatch source at ${ACTUAL} (version $(sed -n 's/^[[:space:]]*#define[[:space:]]*PATCH[[:space:]]*//p' "${KP_SRC}/version" | head -n1 | tr -d '\r'))"

# --------------------------------------------------------------- kptools
# kptools is the upstream host tool (C, cmake, zlib).  It is not needed to
# *link* a .kpm -- that is plain `gcc -r` -- but it is the reference parser for
# the KPM metadata, so the sample is checked with the same code the kernel side
# is based on.
#
# Several kptools sources include "preset.h", which lives in the kernel tree and
# is copied next to them by upstream's own build: `kernel/Makefile:149` does
# `cp -f include/preset.h ../tools/` and `.github/workflows/build.yml:162` does
# the same.  Without that copy cmake fails with
# `fatal error: preset.h: No such file or directory`.
require_file "${KP_SRC}/kernel/include/preset.h" "the KernelPatch preset header"
cp -f "${KP_SRC}/kernel/include/preset.h" "${KP_SRC}/tools/preset.h"
log "building kptools from ${KP_SRC}/tools"
rm -rf "${KP_BUILD}"
cmake -S "${KP_SRC}/tools" -B "${KP_BUILD}" \
	-DCMAKE_BUILD_TYPE=Release >/dev/null
cmake --build "${KP_BUILD}" --parallel "${BUILD_JOBS}"
KPTOOLS="${KP_BUILD}/kptools"
[ -x "${KPTOOLS}" ] || die "kptools was not built at ${KPTOOLS}"
log "kptools: ${KPTOOLS} (version $("${KPTOOLS}" -v))"

# ------------------------------------------------------------------- kpm
mkdir -p "${KPM_BUILD}" "${KPM_OUT}"
KPM_OBJ="${KPM_BUILD}/${KPM_NAME}.o"
KPM_FILE="${KPM_OUT}/${KPM_NAME}.kpm"

# Compiler flags and include paths are copied from kpms/demo-hello/Makefile.
# -nostdinc: the KPM only sees KernelPatch's stub headers, no libc.
# -fno-pic/-fno-pie/-fno-stack-protector: there is no loader doing dynamic
# relocations or stack canary setup for us; KP's relocator handles rela entries.
KP_INCLUDES=(
	-I"${KP_SRC}/kernel"
	-I"${KP_SRC}/kernel/include"
	-I"${KP_SRC}/kernel/patch/include"
	-I"${KP_SRC}/kernel/linux/include"
	-I"${KP_SRC}/kernel/linux/arch/arm64/include"
	-I"${KP_SRC}/kernel/linux/tools/arch/arm64/include"
)
log "compiling ${KPM_SAMPLE_SRC##*/} for aarch64"
"${CROSS_CC}" \
	-nostdinc \
	-fno-pic -fno-PIC -fno-pie -fno-stack-protector \
	-fno-asynchronous-unwind-tables -fno-unwind-tables -fno-exceptions \
	"${KP_INCLUDES[@]}" \
	-T"${KPM_SAMPLE_LDS}" \
	-c -O2 -o "${KPM_OBJ}" "${KPM_SAMPLE_SRC}"
log "linking ${KPM_NAME}.kpm (ELF relocatable)"
"${CROSS_CC}" -r -o "${KPM_FILE}" "${KPM_OBJ}"

[ -s "${KPM_FILE}" ] || die "the produced .kpm is empty: ${KPM_FILE}"

# -------------------------------------------------------------- self-check
KPM_SIZE="$(wc -c <"${KPM_FILE}" | tr -d ' ')"
KPM_SHA256="$(sha256sum "${KPM_FILE}" | cut -d' ' -f1)"

ELF_HEADER="$("${CROSS_READELF}" -h "${KPM_FILE}")"
printf '%s\n' "${ELF_HEADER}" | grep -q 'Type:[[:space:]]*REL' \
	|| die "not a relocatable ELF: ${KPM_FILE}"
printf '%s\n' "${ELF_HEADER}" | grep -q 'Machine:[[:space:]]*AArch64' \
	|| die "not an AArch64 ELF: ${KPM_FILE}"

SECTION_HEADERS="$("${CROSS_READELF}" -S "${KPM_FILE}")"
for section in .kpm.info .kpm.init .kpm.exit; do
	printf '%s\n' "${SECTION_HEADERS}" | grep -q "[[:space:]]${section}[[:space:]]" \
		|| die "missing ${section} section in ${KPM_FILE}"
done

# `kptools -l -M <file>` is the KPM metadata dump (the `-l` command plus the
# `-M` embed-extra path, which kptools reuses for KPM info).  It returns
# non-zero when the ELF is not a KPM.
KPM_INFO="$("${KPTOOLS}" -l -M "${KPM_FILE}")" \
	|| die "kptools rejected ${KPM_FILE}: not a valid KPM"
printf '%s\n' "${KPM_INFO}"
printf '%s\n' "${KPM_INFO}" | grep -q '^name=kpm-hello-demo$' \
	|| die "kptools did not report the expected module name"

# --------------------------------------------------------------- metadata
KPM_META="${KPM_OUT}/${KPM_NAME}.txt"
{
	echo "kpm sample"
	echo "  kernelpatch: ${KP_REPO} @ ${ACTUAL}"
	echo "  source:      ${KPM_SAMPLE_SRC#"${KP_SRC}/"}"
	echo "  toolchain:   $("${CROSS_CC}" --version | head -n1)"
	echo "  kptools:     $("${KPTOOLS}" -v) (${KPTOOLS#"${KP_SRC}/"})"
	echo "  file:        ${KPM_FILE}"
	echo "  size:        ${KPM_SIZE} bytes"
	echo "  sha256:      ${KPM_SHA256}"
	echo
	echo "-- kptools -l -M --"
	printf '%s\n' "${KPM_INFO}"
	echo
	echo "-- readelf -h --"
	printf '%s\n' "${ELF_HEADER}"
	echo
	echo "-- readelf -S --"
	printf '%s\n' "${SECTION_HEADERS}"
} >"${KPM_META}"

log "KPM sample: ${KPM_FILE}"
log "  size:   ${KPM_SIZE} bytes"
log "  sha256: ${KPM_SHA256}"
log "  module: kpm-hello-demo (KernelPatch ${KP_REF_SHORT} kpms/demo-hello)"
log "  check:  kptools -l -M ${KPM_FILE}"

if [ -n "${GITHUB_ENV:-}" ]; then
	{
		echo "KPM_SAMPLE_ARTIFACT=${KPM_FILE}"
		echo "KPM_SAMPLE_SHA256=${KPM_SHA256}"
		echo "KPM_SAMPLE_SIZE=${KPM_SIZE}"
		echo "KPM_SAMPLE_KP_REF=${ACTUAL}"
	} >>"${GITHUB_ENV}"
fi
if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
	{
		echo "### KPM sample"
		echo
		echo "| | |"
		echo "|---|---|"
		echo "| file | \`${KPM_FILE#"${REPO_ROOT}/"}\` |"
		echo "| module | \`kpm-hello-demo\` |"
		echo "| KernelPatch | \`${KP_REF_SHORT}\` |"
		echo "| size | ${KPM_SIZE} bytes |"
		echo "| sha256 | \`${KPM_SHA256}\` |"
	} >>"${GITHUB_STEP_SUMMARY}"
fi
