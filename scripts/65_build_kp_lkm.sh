#!/usr/bin/env bash
# Build KernelPatch as a loadable kernel module (kernelpatch.ko) for the
# kernel that this same CI run just built.
#
# Why a module and not the static Image patch: see docs/KPM-LKM.md.  The short
# version is that the external module is compiled by the kernel's own kbuild
# with the same tree, the same .config and the same compiler as the Image, so
# its vermagic matches by construction, and a bad module is an `insmod` failure
# instead of an unbootable boot.img.
#
# KernelPatch is cloned at a pinned commit and only its ``lkm/`` directory is
# built: that is the upstream maintained out-of-tree form (KPM loader, inline
# hook engine, offsetof()-based task/pt_regs offsets), not the image-patching
# kpimg route.
#
# One local patch is applied to that clone when the kernel does not export
# kallsyms_lookup_name(): lkm/ links the name directly because ACK/GKI exports
# it for vendor modules, and this vendor tree does not.  See
# patches/kernelpatch/0001-kallsyms-lookup-name-compat.patch.
#
# Inputs (environment):
#   WORK        build root                  (default: /home/runner/gki-work)
#   KDIR        kernel source tree          (default: $WORK/common)
#   KOUT        the kernel O= dir           (default: $WORK/out)
#   CLANG_DIR   LLVM toolchain              (default: $WORK/clang)
#   KP_REPO     KernelPatch repository      (default: bmax121 upstream)
#   KP_REF      commit to pin               (default: 48c21d793958...)
#   KP_LKM_OUT  output directory            (default: <workspace>/artifacts/kernelpatch/<tag>)
#   KP_TAG      build tag used in the path  (default: <kernel release>-kp<sha8>)
#
# Outputs:
#   <KP_LKM_OUT>/kernelpatch.ko
#   <KP_LKM_OUT>/kernelpatch.txt            (vermagic/symbols/sha256 metadata)
#   KP_LKM_ARTIFACT, KP_LKM_ARTIFACT_DIR, KP_LKM_SHA256, KP_LKM_VERMAGIC
#                                           (written to $GITHUB_ENV when set)
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
source "${HERE}/lib.sh"
REPO_ROOT="$(cd "${HERE}/.." && pwd)"

WORK="${WORK:-/home/runner/gki-work}"
KDIR="${KDIR:-${WORK}/common}"
KOUT="${KOUT:-${WORK}/out}"
CLANG_DIR="${CLANG_DIR:-${WORK}/clang}"
BUILD_JOBS="${BUILD_JOBS:-$(nproc)}"
KP_REPO="${KP_REPO:-https://github.com/bmax121/KernelPatch.git}"
# The only revision this script accepts.  It is the KernelPatch main that
# carries lkm/ with the KPM loader and the inline hook engine; the script dies
# on anything else instead of silently building a different KernelPatch.
KP_REF="${KP_REF:-48c21d793958d9f026c85ef815283718fc5cacdd}"
KP_REF_SHORT="${KP_REF:0:12}"
KP_SRC="${WORK}/kernelpatch/src"
KP_SCAN="${WORK}/kernelpatch/scan"

# Same toolchain/environment as scripts/60_build.sh: LLVM=1 (the kernel is
# built with clang and LLVM_IAS), the same ARCH and the same CROSS_COMPILE.
# Building the module with anything else would change the vermagic contents
# and, worse, produce a module whose code the Image was not built against.
CLANG_DIR="${CLANG_DIR:-${WORK}/clang}"
[ -x "${CLANG_DIR}/bin/clang" ] || die "no clang at ${CLANG_DIR}/bin/clang (run scripts/10_toolchain.sh first)"
export PATH="${CLANG_DIR}/bin:${PATH}"
export LIBCLANG_PATH="${CLANG_DIR}/lib"
export ARCH=arm64
export LLVM=1
export LLVM_IAS=1
export CROSS_COMPILE="${CROSS_COMPILE:-aarch64-linux-gnu-}"
export KBUILD_BUILD_TIMESTAMP="${KBUILD_BUILD_TIMESTAMP:-$(date -u '+%a %b %e %T UTC %Y')}"
export KBUILD_BUILD_USER="${KBUILD_BUILD_USER:-cnxysoft}"
export KBUILD_BUILD_HOST="${KBUILD_BUILD_HOST:-github-actions}"

# pick_tool <candidate...> - first tool found on PATH.  The LLVM prebuilt ships
# llvm-nm/llvm-readelf/llvm-objcopy next to clang; the binutils fallbacks keep
# the script usable on a plain distro.
pick_tool() {
	local candidate
	for candidate in "$@"; do
		if command -v "${candidate}" >/dev/null 2>&1; then
			command -v "${candidate}"
			return 0
		fi
	done
	return 1
}

NM="$(pick_tool llvm-nm nm)" || die "no llvm-nm/nm on PATH"
READELF="$(pick_tool llvm-readelf readelf)" || die "no llvm-readelf/readelf on PATH"
OBJCOPY="$(pick_tool llvm-objcopy objcopy)" || die "no llvm-objcopy/objcopy on PATH"
command -v modinfo >/dev/null 2>&1 || die "modinfo (kmod) is required to verify the vermagic"
command -v sha256sum >/dev/null 2>&1 || die "sha256sum is required"

log "KernelPatch LKM: ${KP_REPO} @ ${KP_REF}"

# ------------------------------------------------------- preconditions
require_file "${KOUT}/.config" "the kernel config of this build"
grep -q '^CONFIG_MODULES=y' "${KOUT}/.config" \
	|| die "CONFIG_MODULES is not enabled in ${KOUT}/.config: an external module cannot be built"
if grep -q '^CONFIG_MODULE_SIG_FORCE=y' "${KOUT}/.config"; then
	warn "CONFIG_MODULE_SIG_FORCE=y: the device will refuse this .ko unless it is signed with the kernel key"
else
	log "  CONFIG_MODULE_SIG_FORCE is not set (unsigned modules can be loaded)"
fi
if grep -q '^CONFIG_KALLSYMS=y' "${KOUT}/.config"; then
	log "  CONFIG_KALLSYMS=y (KernelPatch resolves symbols at runtime)"
else
	warn "CONFIG_KALLSYMS=n: KernelPatch cannot resolve the kernel symbols it hooks"
fi
if grep -q '^CONFIG_KALLSYMS_ALL=y' "${KOUT}/.config"; then
	log "  CONFIG_KALLSYMS_ALL=y (non-exported data symbols are resolvable)"
fi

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

mkdir -p "${WORK}/kernelpatch"
rm -rf "${KP_SRC}"
fetch_kp_source || die "unable to clone ${KP_REPO}"

# A shallow clone of main is usually already the pin; when it is not (main has
# moved on) fetch the pinned commit explicitly.  GitHub serves arbitrary commit
# ids over the smart protocol, so this keeps the clone cheap.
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
[ -f "${KP_SRC}/lkm/Kbuild" ] \
	|| die "the pinned KernelPatch has no lkm/Kbuild: ${KP_SRC}"
[ -f "${KP_SRC}/kernel/include/hook.h" ] \
	|| die "the pinned KernelPatch has no kernel/include/hook.h"
# The M2 shim has to call the inline-hook wrappers, which are static inline in
# this header (not linkable symbols).  Check that the pinned tree still has the
# one the shim needs, so a pin bump cannot silently lose the API.
grep -q 'static inline hook_err_t hook_wrap1' "${KP_SRC}/kernel/include/hook.h" \
	|| die "hook_wrap1 is missing from ${KP_SRC}/kernel/include/hook.h"
log "KernelPatch source at ${ACTUAL} (version $(sed -n 's/^[[:space:]]*#define[[:space:]]*VERSION[[:space:]]*//p' "${KP_SRC}/version" | head -n1 | tr -d '\r'))"

# --------------------------------------------------- kernel module support
# modpost needs the kernel's Module.symvers to link an external module.  It is
# produced by `make modules`, which the CI does for the vendor tree; build it
# here when a configuration skipped that step so the failure is not a cryptic
# modpost error.
if [ ! -s "${KOUT}/Module.symvers" ]; then
	log "no Module.symvers in ${KOUT}, building the kernel modules once to create it"
	make -C "${KDIR}" O="${KOUT}" ARCH=arm64 LLVM=1 -j"${BUILD_JOBS}" modules \
		|| die "the kernel module build failed; Module.symvers is required to link kernelpatch.ko"
fi
require_file "${KOUT}/Module.symvers" "the kernel Module.symvers"

# ------------------------------------------------- kallsyms_lookup_name
# KernelPatch links kallsyms_lookup_name() directly, which Android GKI exports
# for vendor modules.  This vendor tree exports only sprint_symbol*(): the
# symbol exists in the kernel but is not available to modules, so modpost would
# stop the link with "undefined!" and a module forced past that point would
# fail to load with "Unknown symbol kallsyms_lookup_name".  The patch adds an
# in-module definition that bootstraps the real function through a kprobe, so
# the kernel itself stays untouched.  A tree that does export the symbol (the
# ACK/GKI source) is built without the patch.
KALLSYMS_COMPAT=0
KP_COMPAT_PATCH="${KP_COMPAT_PATCH:-${REPO_ROOT}/patches/kernelpatch/0001-kallsyms-lookup-name-compat.patch}"
if awk -F'\t' '$2 == "kallsyms_lookup_name" { found = 1 } END { exit !found }' "${KOUT}/Module.symvers"; then
	log "kallsyms_lookup_name is exported to modules (no compatibility patch needed)"
else
	require_file "${KP_COMPAT_PATCH}" "the kallsyms_lookup_name compatibility patch"
	grep -q '^CONFIG_KPROBES=y' "${KOUT}/.config" \
		|| die "kallsyms_lookup_name is not exported and CONFIG_KPROBES is off: the module cannot resolve it"
	log "kallsyms_lookup_name is not exported by this kernel"
	log "applying ${KP_COMPAT_PATCH##*/}"
	git -C "${KP_SRC}" apply "${KP_COMPAT_PATCH}" \
		|| die "cannot apply ${KP_COMPAT_PATCH} to ${KP_SRC}"
	grep -q 'kallsyms_compat.o' "${KP_SRC}/lkm/Kbuild" \
		|| die "the compatibility patch did not add the kallsyms_compat object"
	KALLSYMS_COMPAT=1
fi

# ------------------------------------------------------------- the module
# Directly against the kernel's kbuild instead of lkm/Makefile: that Makefile
# calls `make -C $(KDIR) M=...` without O=, which would look at a pristine
# source tree instead of this build's output directory (the kernel here is
# configured out of tree, O=<KOUT>).  Everything else matches upstream: the
# module is built from lkm/ with src= so its relative include paths resolve,
# and CONFIG_KP_LKM=m selects the single kernelpatch.o object list.
log "building kernelpatch.ko (-j${BUILD_JOBS})"
make -C "${KDIR}" O="${KOUT}" \
	ARCH=arm64 LLVM=1 LLVM_IAS=1 \
	M="${KP_SRC}/lkm" src="${KP_SRC}/lkm" \
	CONFIG_KP_LKM=m \
	-j"${BUILD_JOBS}" modules

KO="${KP_SRC}/lkm/kernelpatch.ko"
[ -s "${KO}" ] || die "the module build produced no ${KO}"

# The kernel builds .altinstructions against its own cpufeature numbering; a
# foreign entry can be taken for an unconditional callback and the loader then
# branches into module code before it is executable.  Upstream lkm/Makefile
# strips the section after the build for the same reason - do it here because
# this script drives kbuild directly.
log "removing .altinstructions from the module"
"${OBJCOPY}" --remove-section .altinstructions "${KO}" 2>/dev/null || true
"${OBJCOPY}" --remove-section .rela.altinstructions "${KO}" 2>/dev/null || true

# ------------------------------------------------------------ assertions
log "verifying the module"
SIZE="$(stat -c %s "${KO}")"
log "  kernelpatch.ko: ${SIZE} bytes"

# --- vermagic: the kernel release must be the one this Image was built from
KREL_FILE=""
for candidate in "${KOUT}/include/config/kernel.release" "${KDIR}/include/config/kernel.release"; do
	if [ -s "${candidate}" ]; then
		KREL_FILE="${candidate}"
		break
	fi
done
[ -n "${KREL_FILE}" ] || die "no include/config/kernel.release in ${KOUT} or ${KDIR}"
KREL="$(head -n1 "${KREL_FILE}" | tr -d '\r\n')"
[ -n "${KREL}" ] || die "empty kernel release in ${KREL_FILE}"

VERMAGIC="$(modinfo -F vermagic "${KO}" 2>/dev/null | head -n1 || true)"
[ -n "${VERMAGIC}" ] || die "modinfo could not read the vermagic of ${KO}"
log "  kernel release: ${KREL}"
log "  vermagic:       ${VERMAGIC}"
case "${VERMAGIC}" in
	"${KREL}"*) ;;
	*) die "vermagic mismatch: the module says '${VERMAGIC}', the kernel is '${KREL}'" ;;
esac
case "${VERMAGIC}" in
	*aarch64*) ;;
	*) die "the vermagic does not name aarch64: '${VERMAGIC}'" ;;
esac
log "  vermagic matches the kernel release"

# --- symbol table
NM_OUT="${KP_SCAN}/nm.txt"
mkdir -p "${KP_SCAN}"
"${NM}" "${KO}" >"${NM_OUT}" || die "${NM} failed on ${KO}"
SYMS="$(awk '{print $NF}' "${NM_OUT}")"
# hook_wrap1/hook_wrap3/... are ``static inline`` helpers in
# kernel/include/hook.h (the M2 shim calls them); the linkable entry point that
# ends up in the module is hook_wrap.  Assert both halves: the source helper
# (checked above) and the compiled symbol list below.
REQUIRED_SYMS="hook_wrap hook_install kp_kpm_load_sc kp_bypass_kcfi kernelpatch_init kp_resolve_symbol kp_patch_text"
for sym in ${REQUIRED_SYMS}; do
	if printf '%s\n' "${SYMS}" | grep -Fxq "${sym}"; then
		log "  symbol present: ${sym}"
	else
		die "symbol '${sym}' is missing from ${KO} (nm output: ${NM_OUT})"
	fi
done
log "  $(printf '%s\n' "${SYMS}" | wc -l) symbols in total"

# The compatibility definition has to end up in the module (a defined symbol,
# not an undefined one); modpost would otherwise have failed the link already.
if [ "${KALLSYMS_COMPAT}" = "1" ]; then
	grep -Eq '^[0-9a-f]+ [Tt] kallsyms_lookup_name$' "${NM_OUT}" \
		|| die "the compatibility definition of kallsyms_lookup_name is not in ${KO}"
	log "  symbol present: kallsyms_lookup_name (compatibility definition)"
fi

# --- no .altinstructions left
if "${READELF}" -S "${KO}" | grep -q '\.altinstructions'; then
	die "${KO} still carries .altinstructions (foreign alternatives can panic the loader)"
fi
log "  no .altinstructions section"

# --- it really is KernelPatch
STRINGS_OUT="${KP_SCAN}/strings.txt"
strings_dump "${KO}" "${STRINGS_OUT}"
grep -q 'KernelPatch LKM' "${STRINGS_OUT}" \
	|| die "${KO} has no 'KernelPatch LKM' module description"
grep -q 'kernelpatch-lkm' "${STRINGS_OUT}" \
	|| die "${KO} has no 'kernelpatch-lkm' log tag"
log "  KernelPatch strings/module description present"

# ------------------------------------------------------------ collect it
if [ -z "${KP_TAG:-}" ]; then
	KP_TAG="${KREL}-kp${KP_REF_SHORT}"
	KP_TAG="$(printf '%s' "${KP_TAG}" | tr -c 'A-Za-z0-9._-' '-' | cut -c1-120)"
fi
KP_LKM_OUT="${KP_LKM_OUT:-${GITHUB_WORKSPACE:-${PWD}}/artifacts/kernelpatch/${KP_TAG}}"
mkdir -p "${KP_LKM_OUT}"
install -m 0644 "${KO}" "${KP_LKM_OUT}/kernelpatch.ko"
SHA256="$(sha256sum "${KP_LKM_OUT}/kernelpatch.ko" | cut -d' ' -f1)"
CLANG_VER="$("${CLANG_DIR}/bin/clang" --version | head -n1)"
if [ "${KALLSYMS_COMPAT}" = "1" ]; then
	COMPAT_NOTE="yes (kprobe definition of kallsyms_lookup_name)"
else
	COMPAT_NOTE="no (kallsyms_lookup_name is exported)"
fi

{
	echo "KernelPatch LKM build"
	echo "date:            $(date -u '+%Y-%m-%dT%H:%M:%SZ')"
	echo "repo:            ${KP_REPO}"
	echo "ref:             ${ACTUAL}"
	echo "kernel release:  ${KREL}"
	echo "vermagic:        ${VERMAGIC}"
	echo "compiler:        ${CLANG_VER}"
	echo "size:            ${SIZE}"
	echo "sha256:          ${SHA256}"
	echo "symbols:         $(printf '%s' "${REQUIRED_SYMS}" | tr ' ' ',')"
	echo "altinstructions: none"
	echo "kallsyms compat: ${COMPAT_NOTE}"
} >"${KP_LKM_OUT}/kernelpatch.txt"

log "kernelpatch.ko: ${KP_LKM_OUT}/kernelpatch.ko"
log "  size:   ${SIZE} bytes"
log "  sha256: ${SHA256}"
log "  metadata: ${KP_LKM_OUT}/kernelpatch.txt"

if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
	{
		echo "### KernelPatch LKM (M1)"
		echo ""
		echo "| | |"
		echo "|---|---|"
		echo "| KernelPatch | \`${KP_REPO##*/} @ ${KP_REF_SHORT}\` |"
		echo "| Kernel release | \`${KREL}\` |"
		echo "| vermagic | \`${VERMAGIC}\` |"
		echo "| size | ${SIZE} bytes |"
		echo "| sha256 | \`${SHA256}\` |"
		echo "| kallsyms compat | ${COMPAT_NOTE} |"
	} >>"${GITHUB_STEP_SUMMARY}"
fi

{
	echo "KP_LKM_ARTIFACT=${KP_LKM_OUT}/kernelpatch.ko"
	echo "KP_LKM_ARTIFACT_DIR=${KP_LKM_OUT}"
	echo "KP_LKM_SHA256=${SHA256}"
	echo "KP_LKM_VERMAGIC=${VERMAGIC}"
} >>"${GITHUB_ENV:-/dev/null}"

log "KernelPatch LKM build finished"
