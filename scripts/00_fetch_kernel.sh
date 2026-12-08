#!/usr/bin/env bash
# Fetch the ACK GKI source tree.
#
# The tree is the only thing that has to match the device exactly: the OEM
# modules of a Xiaomi 15 (dada) are built against the android15-6.6 KMI
# generation 8, i.e. kernel 6.6.118.
#
# Sources are tried in this order:
#   1. the official AOSP tag archive   (android.googlesource.com)
#   2. the matching release asset of a public GKI build repository (mirror)
#   3. the official branch head archive (same sublevel, more backports)
#
# The script always verifies SUBLEVEL and KMI_GENERATION afterwards, so a
# wrong or drifted download can never be built silently.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
source "${HERE}/lib.sh"

WORK="${WORK:?WORK is not set}"
KERNEL_TAG="${KERNEL_TAG:?KERNEL_TAG is not set}"
KERNEL_BRANCH="${KERNEL_BRANCH:-android15-6.6-2026-01}"
# The sublevel the device runs (6.6.118).  Leave it empty to accept any
# sublevel of the same KMI generation - the stock kernel of the device was
# built in 2026-08 and a newer android15-6.6 tag can match it better.
# Note: ${VAR-default} and not ${VAR:-default}: an explicitly empty value
# has to stay empty.
EXPECTED_SUBLEVEL="${EXPECTED_SUBLEVEL-118}"
EXPECTED_KMI="${EXPECTED_KMI:-8}"

# ---------------------------------------------------------------- base tree
#
#   ack     the pure AOSP common tree (android15-6.6).  It is the "official"
#           GKI, but it does not contain the vendor implementations that the
#           OEM modules of the device import, so a large part of them cannot
#           be loaded at all (see docs/KMI.md).
#   vendor  a full vendor tree (Qualcomm/Lineage) that carries those
#           implementations.  This is the base that actually boots.
KERNEL_SOURCE="${KERNEL_SOURCE:-ack}"
VENDOR_REPO="${VENDOR_REPO:-https://github.com/3aTup0k/android_kernel_qcom_sm8750.git}"
VENDOR_REF="${VENDOR_REF:-lineage-23.2}"

KDIR="${WORK}/common"
EXTRACT="${WORK}/extract"
DOWNLOADS="${WORK}/downloads"
mkdir -p "${DOWNLOADS}"
TARBALL="${DOWNLOADS}/kernel-${KERNEL_TAG}.tar.gz"

mkdir -p "${WORK}"
rm -rf "${KDIR}" "${EXTRACT}"
mkdir -p "${EXTRACT}"

# ------------------------------------------------------------- vendor tree
if [ "${KERNEL_SOURCE}" = "vendor" ]; then
	log "fetching the vendor tree: ${VENDOR_REPO} @ ${VENDOR_REF}"
	git clone --quiet --depth=1 --single-branch --branch "${VENDOR_REF}" \
		"${VENDOR_REPO}" "${KDIR}" \
		|| die "unable to clone the vendor tree ${VENDOR_REPO} (branch ${VENDOR_REF})"
	SUBLEVEL="$(sed -n 's/^SUBLEVEL = //p' "${KDIR}/Makefile" | head -n1 || true)"
	[ -n "${SUBLEVEL}" ] || die "cannot read SUBLEVEL from the vendor Makefile"
	log "vendor tree ready: ${KDIR} (sublevel ${SUBLEVEL})"
	require_file "${KDIR}/arch/arm64/configs/gki_defconfig" "the vendor gki_defconfig"
	# The vendor tree is a git checkout, so the release string gets the usual
	# "-g<hash>" suffix.  That is also what the kleaf build of the OEM does.
	log "vendor commit: $(git -C "${KDIR}" rev-parse --short=12 HEAD)"
	echo "KERNEL_SOURCE=vendor" >>"${GITHUB_ENV:-/dev/null}"
	exit 0
fi

OFFICIAL_TAG="https://android.googlesource.com/kernel/common/+archive/refs/tags/${KERNEL_TAG}.tar.gz"
MIRROR_TAG="https://github.com/midori01/gki_ksu_workflow/releases/download/source-6.6/${KERNEL_TAG}.tar.gz"
OFFICIAL_BRANCH="https://android.googlesource.com/kernel/common/+archive/refs/heads/${KERNEL_BRANCH}.tar.gz"
# Public mirrors of the very same branch.  They are not tagged, but the
# sublevel is verified below, so a mirror can never silently change the
# kernel version.
MIRROR_BRANCH="https://github.com/midori01/gki_ksu_workflow/releases/download/source-6.6/android15-6.6-2026-01_r35.tar.gz"

log "fetching kernel source: ${KERNEL_TAG}"
if [ -s "${TARBALL}" ]; then
	log "using the cached archive ${TARBALL}"
elif ! fetch_first "${TARBALL}" "${OFFICIAL_TAG}" "${MIRROR_TAG}" "${OFFICIAL_BRANCH}"; then
	log "the official archives are not reachable, trying the public mirror"
	fetch_first "${TARBALL}" "${MIRROR_BRANCH}" \
		|| die "unable to download the kernel source"
	warn "using a mirror of ${KERNEL_BRANCH} instead of the exact tag ${KERNEL_TAG}"
fi

log "extracting"
tar -xzf "${TARBALL}" -C "${EXTRACT}"

ROOT="$(tree_root "${EXTRACT}")" || die "the archive does not contain arch/arm64/configs/gki_defconfig"
log "tree root: ${ROOT}"
mv "${ROOT}" "${KDIR}"
rm -rf "${EXTRACT}"

# ------------------------------------------------------------------ verify
SUBLEVEL="$(sed -n 's/^SUBLEVEL = //p' "${KDIR}/Makefile" | head -n1 || true)"
[ -n "${SUBLEVEL}" ] || die "cannot read SUBLEVEL from ${KDIR}/Makefile"
KMI="$(sed -n 's/^KMI_GENERATION=//p' "${KDIR}/build.config.common" | head -n1 || true)"
[ -n "${KMI}" ] || die "cannot read KMI_GENERATION from ${KDIR}/build.config.common"

log "kernel sublevel: ${SUBLEVEL}   KMI generation: ${KMI}"
# The KMI generation is the property that actually decides whether the OEM
# modules of the device keep working, so it is always enforced.  The sublevel
# is only enforced when the caller knows it (the device runs 6.6.118); a newer
# android15-6.6 tag has a higher sublevel but the same KMI generation, and the
# stock kernel of the device was built in 2026-08, i.e. from a much newer
# source snapshot than the 2026-01 tag.
[ "${KMI}" = "${EXPECTED_KMI}" ] \
	|| die "expected KMI generation ${EXPECTED_KMI}, got ${KMI}"
if [ -n "${EXPECTED_SUBLEVEL}" ]; then
	[ "${SUBLEVEL}" = "${EXPECTED_SUBLEVEL}" ] \
		|| die "expected sublevel ${EXPECTED_SUBLEVEL} (android15-6.6 KMI gen ${EXPECTED_KMI}), got ${SUBLEVEL}"
else
	warn "no expected sublevel given: accepting ${SUBLEVEL} as long as the KMI generation is ${EXPECTED_KMI}"
fi

require_file "${KDIR}/arch/arm64/configs/gki_defconfig" "gki_defconfig"
require_file "${KDIR}/android/abi_gki_aarch64" "the KMI symbol list"

log "kernel source ready: ${KDIR}"
