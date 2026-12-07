#!/usr/bin/env bash
# Fetch the LLVM toolchain used to build the GKI image.
#
# The kernel is built with the very same clang revision the AOSP tag was
# released with (CLANG_VERSION=r510928 in build.config.common).  Using a
# different compiler changes the code generation and therefore the symbol
# CRCs, which is one more reason the OEM modules would refuse to load.
#
# The archive is fetched from the official AOSP prebuilts; a public mirror of
# the same prebuilt is used as a fallback because the AOSP archive host is
# occasionally unreachable from CI networks.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
source "${HERE}/lib.sh"

WORK="${WORK:?WORK is not set}"
CLANG_VERSION="${CLANG_VERSION:-r510928}"

CLANG_DIR="${WORK}/clang"
DOWNLOADS="${WORK}/downloads"
mkdir -p "${DOWNLOADS}"
TARBALL="${DOWNLOADS}/clang-${CLANG_VERSION}.tar.gz"

# The AOSP prebuilts repository does not serve the "+archive" tarballs for
# the clang prebuilt, so the primary source is a public mirror of the very
# same official prebuilt (the release asset of a GKI build repository).  The
# official archive URL is kept as a fallback for the day it becomes
# available again.
OFFICIAL="https://android.googlesource.com/kernel/prebuilts/clang/host/linux-x86/+archive/refs/heads/main-kernel-build-2024.tar.gz"
MIRROR="https://github.com/midori01/gki_ksu_workflow/releases/download/source-6.6/clang-${CLANG_VERSION}.tar.gz"

if [ -x "${CLANG_DIR}/bin/clang" ]; then
	log "clang prebuilt already present"
elif [ -s "${TARBALL}" ]; then
	log "using the cached archive ${TARBALL}"
	rm -rf "${CLANG_DIR}" "${WORK}/clang-extract"
	mkdir -p "${WORK}/clang-extract"
	tar -xzf "${TARBALL}" -C "${WORK}/clang-extract"
	CANDIDATE="$(find "${WORK}/clang-extract" -maxdepth 3 -type f -path '*/bin/clang' -print -quit)"
	[ -n "${CANDIDATE}" ] || die "no clang binary inside the downloaded archive"
	CANDIDATE="${CANDIDATE%/bin/clang}"
	mv "${CANDIDATE}" "${CLANG_DIR}"
	rm -rf "${WORK}/clang-extract"
else
	mkdir -p "${WORK}"
	log "fetching clang ${CLANG_VERSION}"
	fetch_first "${TARBALL}" "${MIRROR}" "${OFFICIAL}" || die "unable to download the clang prebuilt"

	rm -rf "${CLANG_DIR}" "${WORK}/clang-extract"
	mkdir -p "${WORK}/clang-extract"
	tar -xzf "${TARBALL}" -C "${WORK}/clang-extract"

	# The AOSP archive contains the contents of the clang-<rev> directory
	# (bin/, lib/, ...); the mirror contains the same tree with the
	# directory itself on top.  Normalise both into ${CLANG_DIR}.
	CANDIDATE="$(find "${WORK}/clang-extract" -maxdepth 3 -type f -path '*/bin/clang' -print -quit)"
	[ -n "${CANDIDATE}" ] || die "no clang binary inside the downloaded archive"
	CANDIDATE="${CANDIDATE%/bin/clang}"
	mv "${CANDIDATE}" "${CLANG_DIR}"
	rm -rf "${WORK}/clang-extract"
fi

[ -x "${CLANG_DIR}/bin/clang" ] || die "clang is missing in ${CLANG_DIR}"

export PATH="${CLANG_DIR}/bin:${PATH}"
export LIBCLANG_PATH="${CLANG_DIR}/lib"

log "clang: $("${CLANG_DIR}/bin/clang" --version | head -n1)"
log "llvm-objcopy: $("${CLANG_DIR}/bin/llvm-objcopy" --version | head -n1)"

# Persist for the following steps (the build script puts the toolchain on the
# PATH itself).
{
	echo "CLANG_DIR=${CLANG_DIR}"
	echo "LIBCLANG_PATH=${CLANG_DIR}/lib"
} >>"${GITHUB_ENV:-/dev/null}"

log "toolchain ready"
