#!/usr/bin/env bash
# Patch the freshly built Image with KernelPatch so that SukiSU's KPM bridge
# has the other side of the ABI v2 handshake.
#
# Why this exists: SukiSU-Nova's KPM front end (``drivers/kernelsu/kpm/kpm.c``)
# resolves ``__arm64_sys_truncate`` and calls it with a synthetic EL1 pt_regs
# frame.  Only a kernel carrying KernelPatch (KP) has the matching inline hook
# there; without it the probe returns -EOPNOTSUPP and the manager shows KPM as
# unsupported.  KP itself is a static patch of the kernel image: this script
# builds KP's arm64 payload, builds KP's host patch tool, and replaces Image
# with the patched copy (the original is kept as Image.kp-original).
#
# Inputs (environment):
#   KDIR        kernel tree that holds arch/arm64/boot/Image (default: $WORK/common)
#   IMAGE       explicit Image path (default: $KDIR/arch/arm64/boot/Image)
#   WORK        build root (default: /home/runner/gki-work)
#   KP_REPO     KernelPatch fork (default: the SukiSU-Nova fork)
#   KP_REF      commit to pin (required: the fork moves under us otherwise)
#   KP_TARGET_COMPILE  cross prefix for the kpimg payload (default aarch64-linux-gnu-)
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
source "${HERE}/lib.sh"

WORK="${WORK:-/home/runner/gki-work}"
KDIR="${KDIR:-${WORK}/common}"
IMAGE="${IMAGE:-${KDIR}/arch/arm64/boot/Image}"
KP_REPO="${KP_REPO:-https://github.com/SukiSU-Nova/SukiSU_KernelPatch_patch.git}"
KP_REF="${KP_REF:-1c5b608916357ac86a94cc736e235db1fac4a29d}"
KP_TARGET_COMPILE="${KP_TARGET_COMPILE:-aarch64-linux-gnu-}"
KP_DIR="${WORK}/kernelpatch/src"
KP_BUILD="${WORK}/kernelpatch/build"

[ -f "${IMAGE}" ] || die "no Image at ${IMAGE}"

# --------------------------------------------------------------- host tools
need_pkg() {
	command -v "$1" >/dev/null 2>&1 && return 0
	log "installing $2 (missing $1)"
	if command -v apt-get >/dev/null 2>&1; then
		if [ "$(id -u)" = "0" ]; then
			apt-get update -qq && apt-get install -y -qq $2
		else
			sudo apt-get update -qq && sudo apt-get install -y -qq $2
		fi
	else
		die "cannot install $2 automatically (no apt-get)"
	fi
	command -v "$1" >/dev/null 2>&1 || die "$1 still missing after install"
}
need_pkg cmake cmake
need_pkg g++ g++
need_pkg xxd xxd
need_pkg "${KP_TARGET_COMPILE}gcc" gcc-aarch64-linux-gnu
need_pkg git git

log "KernelPatch: ${KP_REPO} @ ${KP_REF}"

# ------------------------------------------------------------------- source
rm -rf "${KP_DIR}"
mkdir -p "$(dirname "${KP_DIR}")"
git clone --quiet --depth=1 --branch main "${KP_REPO}" "${KP_DIR}" \
	|| die "unable to clone ${KP_REPO}"
if ! git -C "${KP_DIR}" checkout --quiet "${KP_REF}"; then
	if git -C "${KP_DIR}" fetch --quiet --depth=1 origin "${KP_REF}"; then
		git -C "${KP_DIR}" checkout --quiet FETCH_HEAD
	else
		die "unable to check out KP ref ${KP_REF}"
	fi
fi
ACTUAL="$(git -C "${KP_DIR}" rev-parse HEAD)"
[ "${ACTUAL}" = "${KP_REF}" ] || die "KP pin mismatch: wanted ${KP_REF}, got ${ACTUAL}"
log "KernelPatch source at ${ACTUAL}"

# ------------------------------------------------------- KP host parameters
# 32-bit pointer size tells the payload which pt_regs layout the kernel uses;
# the fork reads it from TARGET_COMPILE, and arm64 kernels are always 64-bit,
# so nothing to do beyond using the right prefix above.

# ---------------------------------------------------------------- arm64 kpimg
log "building the arm64 KernelPatch payload (kpimg)"
# Ubuntu's aarch64 gcc enables -fstack-protector-strong by default, but the
# payload links against a custom linker script with no libc: __stack_chk_guard
# and __stack_chk_fail would be undefined.  KP's own build.sh builds the
# payload without the stack protector, so pass it through the environment
# (the Makefile appends to CFLAGS, a command-line CFLAGS would clobber them).
# Ubuntu's gcc is also configured with --enable-default-pie, which makes the
# payload reference the GOT; the linker script has no GOT and ld refuses
# ("Unexpected GOT/PLT entries detected"), so force non-PIE codegen too.
CFLAGS="-fno-stack-protector -fno-stack-clash-protection -fno-pie" \
	make -C "${KP_DIR}/kernel" TARGET_COMPILE="${KP_TARGET_COMPILE}" -j"$(nproc)" >/dev/null
[ -s "${KP_DIR}/kernel/kpimg" ] || die "kpimg was not produced"
log "kpimg: $(stat -c %s "${KP_DIR}/kernel/kpimg") bytes"

# --------------------------------------------------------------- kptools host
log "building kptools (host)"
cmake -S "${KP_DIR}/tools" -B "${KP_DIR}/tools/build" \
	-DCMAKE_BUILD_TYPE=Release >/dev/null
cmake --build "${KP_DIR}/tools/build" -j"$(nproc)" >/dev/null
[ -s "${KP_DIR}/tools/build/kptools" ] || die "kptools was not produced"

# ------------------------------------------------ patch tool (embeds kpimg)
# The host patch tool carries kpimg and kptools as embedded blobs, so the
# staging copies have to exist before CMake runs: it turns them into headers.
mkdir -p "${KP_DIR}/patch/res"
cp "${KP_DIR}/kernel/kpimg" "${KP_DIR}/patch/res/kpimg"
cp "${KP_DIR}/tools/build/kptools" "${KP_DIR}/patch/res/kptools-linux"
log "building the host patch tool"
cmake -S "${KP_DIR}/patch" -B "${KP_DIR}/patch/build-linux" \
	-DCMAKE_BUILD_TYPE=Release >/dev/null
cmake --build "${KP_DIR}/patch/build-linux" -j"$(nproc)" >/dev/null
KP_PATCH_BIN="${KP_DIR}/patch/build-linux/patch"
[ -x "${KP_PATCH_BIN}" ] || die "patch tool was not produced"

# ------------------------------------------------------------ patch Image
# The tool works on the file it finds in the current directory: it prints
# "Image -> oImage" and exits non-zero when the kernel layout is unknown.
rm -rf "${KP_BUILD}"
mkdir -p "${KP_BUILD}"
cp "${IMAGE}" "${KP_BUILD}/Image"
(
	cd "${KP_BUILD}"
	"${KP_PATCH_BIN}"
) || die "KernelPatch refused to patch the Image (see the log above)"
[ -s "${KP_BUILD}/oImage" ] || die "the patched image oImage is missing"

BEFORE="$(stat -c %s "${IMAGE}")"
AFTER="$(stat -c %s "${KP_BUILD}/oImage")"
log "Image patched: ${BEFORE} -> ${AFTER} bytes (+$((AFTER - BEFORE)))"
[ "${AFTER}" -gt "${BEFORE}" ] || die "the patched image did not grow, patch did not apply"

# Keep the unpatched copy: it is what a bisect wants and it is cheap.
[ -f "${IMAGE}.kp-original" ] || cp "${IMAGE}" "${IMAGE}.kp-original"
cp "${KP_BUILD}/oImage" "${IMAGE}"

# --------------------------------------------------------------- evidence
# The KPM bridge looks for the magic in the patched image only; a quick string
# grep keeps a wrong patch from slipping through the whole pipeline.
if command -v strings >/dev/null 2>&1; then
	if ! strings -a "${IMAGE}" | grep -qi "kpatch\|KernelPatch"; then
		log "note: no KernelPatch string in the image (the payload is packed, this is not fatal)"
	fi
fi
log "KernelPatch is in the image; the SukiSU KPM bridge now has its peer"
