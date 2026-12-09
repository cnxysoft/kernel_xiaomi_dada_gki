#!/usr/bin/env bash
# Build KernelPatch as a loadable kernel module (kernelpatch-host.ko), keeping
# the pinned upstream ``lkm/`` as close to pristine as the vendor tree allows.
#
# Why this script exists: scripts/65_build_kp_lkm.sh builds our integrated
# variant (SukiSU supercall shim + 0002-kpm-only-init).  On the device that
# module insmods, but `ksud kpm load` hangs between stage 7 and 8, i.e. while
# kp_call_init() runs the .kpm.init of a trivial noop KPM.  The two candidates
# are the shim and the KPM-only patch, so this script builds the control group:
# the same KernelPatch pin, the same kernel tree/.config/toolchain, but with
# neither patch applied.  If this .ko can run a KPM init, the regression is in
# our integration patches; if it hangs the same way, the LKM's KPM init path
# itself is incompatible with this kernel.
#
# Applied to the KernelPatch clone (and nothing else):
#   patches/kernelpatch/0001-vendor-symbol-compat.patch
#     only when this kernel does not export a symbol lkm/ links directly
#     (kallsyms_lookup_name, __set_fixmap, copy_to_kernel_nofault,
#     find_get_task_by_vpid).  It is a link-time necessity, not a behaviour
#     change: the module gets its own definitions that forward to the real
#     functions resolved by name.
# NOT applied (on purpose):
#   patches/kernelpatch-lkm/sukisu_shim.patch       the SukiSU magic bridge
#   patches/kernelpatch-lkm/0002-kpm-only-init.patch the su-takeover cut-out
#   patches/kernelpatch-lkm/0002-stage-panic.patch   the debug probe
# The built module therefore installs the upstream init: APatch supercall on
# sys_call_table[45], execve/sucompat hooks, /data manager scan and the
# security_inode_rename hook.  On a device whose Image already ships SukiSU
# those hooks contend with the built-in manager - treat this .ko as a lab
# artifact for one controlled insmod, not as something to ship.
#
# The module is still built by the kernel's own kbuild from the same tree, the
# same .config and the same compiler as the Image of this run, so its vermagic
# matches by construction (see docs/KPM-LKM.md for the reasoning).
#
# Inputs (environment):
#   WORK        build root                  (default: /home/runner/gki-work)
#   KDIR        kernel source tree          (default: $WORK/common)
#   KOUT        the kernel O= dir           (default: $WORK/out)
#   CLANG_DIR   LLVM toolchain              (default: $WORK/clang)
#   KP_REPO     KernelPatch repository      (default: bmax121 upstream)
#   KP_REF      commit to pin               (default: 48c21d793958...)
#   KP_HOST_OUT output directory            (default: <workspace>/artifacts/kernelpatch-host/<tag>)
#   KP_TAG      build tag used in the path  (default: <kernel release>-kphost<sha12>)
#
# Outputs:
#   <KP_HOST_OUT>/kernelpatch-host.ko
#   <KP_HOST_OUT>/kernelpatch-host.txt      (vermagic/size/sha256/modinfo metadata)
#   <KP_HOST_OUT>/modinfo.txt               (full modinfo of the .ko)
#   KP_HOST_ARTIFACT, KP_HOST_ARTIFACT_DIR, KP_HOST_SHA256, KP_HOST_VERMAGIC,
#   KP_HOST_MODULE_NAME                     (written to $GITHUB_ENV when set)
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
# The same pin as scripts/65_build_kp_lkm.sh: a different revision would make
# the comparison between the two modules meaningless.  Refuse anything else
# instead of silently building a different KernelPatch.
KP_REF="${KP_REF:-48c21d793958d9f026c85ef815283718fc5cacdd}"
KP_REF_SHORT="${KP_REF:0:12}"
# A private clone/output dir: a host build and the integrated build can be run
# from the same WORK without racing on the same fetched tree.
KP_SRC="${WORK}/kernelpatch-host/src"
KP_SCAN="${WORK}/kernelpatch-host/scan"

# Same toolchain/environment as scripts/60_build.sh: LLVM=1 (the kernel is
# built with clang and LLVM_IAS), the same ARCH and the same CROSS_COMPILE.
# Building the module with anything else would change the vermagic and produce
# a module whose code the Image was not built against.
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

# pick_tool <candidate...> - first tool found on PATH.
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

log "KernelPatch LKM (upstream as-is): ${KP_REPO} @ ${KP_REF}"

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

mkdir -p "$(dirname "${KP_SRC}")"
rm -rf "${KP_SRC}"
fetch_kp_source || die "unable to clone ${KP_REPO}"

# A shallow clone of main is usually already the pin; when it is not (main has
# moved on) fetch the pinned commit explicitly.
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
grep -q 'static inline hook_err_t hook_wrap1' "${KP_SRC}/kernel/include/hook.h" \
	|| die "hook_wrap1 is missing from ${KP_SRC}/kernel/include/hook.h"

# The host build must be the upstream tree, not a patched one.  Assert the two
# integration markers are absent before compiling, so a future edit to this
# script cannot quietly make the control group meaningless.
if grep -q 'KP_LKM_KPM_ONLY' "${KP_SRC}/lkm/core/init.c"; then
	die "${KP_SRC}/lkm/core/init.c already carries the KPM-only patch; this build must stay upstream"
fi
[ ! -e "${KP_SRC}/lkm/kpm/sukisu_shim.c" ] \
	|| die "${KP_SRC}/lkm/kpm/sukisu_shim.c exists: the SukiSU shim patch was applied, refusing to build the host variant"
if grep -q 'sukisu_shim.o' "${KP_SRC}/lkm/Kbuild"; then
	die "${KP_SRC}/lkm/Kbuild references sukisu_shim.o: the SukiSU shim patch was applied"
fi
log "KernelPatch source at ${ACTUAL} (version $(sed -n 's/^[[:space:]]*#define[[:space:]]*VERSION[[:space:]]*//p' "${KP_SRC}/version" | head -n1 | tr -d '\r'))"
log "  no SukiSU shim, no KPM-only init patch (upstream init is kept)"
if git -C "${KP_SRC}" status --porcelain --untracked-files=no | grep -q .; then
	log "  WARNING: the KernelPatch tree is not pristine before the symbol compat patch:"
	git -C "${KP_SRC}" status --porcelain --untracked-files=no | sed 's/^/    /'
fi

# --------------------------------------------------- kernel module support
# modpost needs the kernel's Module.symvers to link an external module.
if [ ! -s "${KOUT}/Module.symvers" ]; then
	log "no Module.symvers in ${KOUT}, building the kernel modules once to create it"
	make -C "${KDIR}" O="${KOUT}" ARCH=arm64 LLVM=1 -j"${BUILD_JOBS}" modules \
		|| die "the kernel module build failed; Module.symvers is required to link kernelpatch-host.ko"
fi
require_file "${KOUT}/Module.symvers" "the kernel Module.symvers"

# ------------------------------------------------- vendor symbol exports
# lkm/ is developed against Android GKI (ACK), which exports internals this
# vendor tree does not; the patch gives the module its own forwarding
# definitions so the kernel itself stays untouched.  Identical logic to
# scripts/65_build_kp_lkm.sh: apply only when a linked symbol is missing.
KP_COMPAT_SYMS="kallsyms_lookup_name __set_fixmap copy_to_kernel_nofault find_get_task_by_vpid"
KP_COMPAT_PATCH="${KP_COMPAT_PATCH:-${REPO_ROOT}/patches/kernelpatch/0001-vendor-symbol-compat.patch}"
COMPAT_APPLIED=0
KP_MISSING=""
for sym in ${KP_COMPAT_SYMS}; do
	if ! awk -F'\t' -v s="${sym}" '$2 == s { found = 1 } END { exit !found }' "${KOUT}/Module.symvers"; then
		KP_MISSING="${KP_MISSING} ${sym}"
	fi
done
if [ -n "${KP_MISSING}" ]; then
	require_file "${KP_COMPAT_PATCH}" "the vendor symbol compatibility patch"
	grep -q '^CONFIG_KPROBES=y' "${KOUT}/.config" \
		|| die "the kernel does not export:${KP_MISSING} and CONFIG_KPROBES is off, so the module cannot resolve them"
	log "the kernel does not export:${KP_MISSING}"
	log "applying ${KP_COMPAT_PATCH##*/} (link-time compatibility only)"
	git -C "${KP_SRC}" apply "${KP_COMPAT_PATCH}" \
		|| die "cannot apply ${KP_COMPAT_PATCH} to ${KP_SRC}"
	for obj in kallsyms_compat.o export_compat.o; do
		grep -q "${obj}" "${KP_SRC}/lkm/Kbuild" \
			|| die "the compatibility patch did not add ${obj} to lkm/Kbuild"
	done
	COMPAT_APPLIED=1
else
	log "the kernel exports every symbol lkm/ links (no compatibility patch needed)"
fi

# ------------------------------------------------------------- the module
# Drive kbuild directly instead of lkm/Makefile: that Makefile calls
# `make -C $(KDIR) M=...` without O=, which would look at a pristine source
# tree instead of this build's output directory (the kernel is configured out
# of tree, O=<KOUT>).  Everything else matches upstream: the module is built
# from lkm/ with src= so its relative include paths resolve, and
# CONFIG_KP_LKM=m selects the single kernelpatch.o object list.
log "building kernelpatch.ko (upstream as-is, -j${BUILD_JOBS})"
make -C "${KDIR}" O="${KOUT}" \
	ARCH=arm64 LLVM=1 LLVM_IAS=1 \
	M="${KP_SRC}/lkm" src="${KP_SRC}/lkm" \
	CONFIG_KP_LKM=m \
	-j"${BUILD_JOBS}" modules

KO_SRC="${KP_SRC}/lkm/kernelpatch.ko"
[ -s "${KO_SRC}" ] || die "the module build produced no ${KO_SRC}"

# The kernel builds .altinstructions against its own cpufeature numbering; a
# foreign entry can be taken for an unconditional callback and the loader then
# branches into module code before it is executable.  Upstream lkm/Makefile
# strips the section after the build for the same reason - do it here because
# this script drives kbuild directly.
log "removing .altinstructions from the module"
"${OBJCOPY}" --remove-section .altinstructions "${KO_SRC}" 2>/dev/null || true
"${OBJCOPY}" --remove-section .rela.altinstructions "${KO_SRC}" 2>/dev/null || true

# ------------------------------------------------------------ assertions
log "verifying the module"
SIZE="$(stat -c %s "${KO_SRC}")"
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

VERMAGIC="$(modinfo -F vermagic "${KO_SRC}" 2>/dev/null | head -n1 || true)"
[ -n "${VERMAGIC}" ] || die "modinfo could not read the vermagic of ${KO_SRC}"
MODULE_NAME="$(modinfo -F name "${KO_SRC}" 2>/dev/null | head -n1 || true)"
MODULE_VERSION="$(modinfo -F version "${KO_SRC}" 2>/dev/null | head -n1 || true)"
MODULE_DESC="$(modinfo -F description "${KO_SRC}" 2>/dev/null | head -n1 || true)"
log "  kernel release: ${KREL}"
log "  vermagic:       ${VERMAGIC}"
log "  module name:    ${MODULE_NAME} ${MODULE_VERSION} (${MODULE_DESC})"
log "  note:           the loaded module name is '${MODULE_NAME}', not the file name"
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
"${NM}" "${KO_SRC}" >"${NM_OUT}" || die "${NM} failed on ${KO_SRC}"
SYMS="$(awk '{print $NF}' "${NM_OUT}")"
# Positive checks: the KPM loader, the hook engine and the upstream su takeover
# entry all have to be in the binary.  kp_supercall_install is the important
# one here: it proves this is not the KPM-only build.
REQUIRED_SYMS="hook_wrap hook_install kp_kpm_load_sc kp_kpm_init kp_bypass_kcfi kp_resolve_symbol kp_patch_text kp_supercall_install kernelpatch_init"
for sym in ${REQUIRED_SYMS}; do
	if printf '%s\n' "${SYMS}" | grep -Fxq "${sym}"; then
		log "  symbol present: ${sym}"
	else
		die "symbol '${sym}' is missing from ${KO_SRC} (nm output: ${NM_OUT})"
	fi
done
# Negative checks: the SukiSU shim must not be part of this build.
for sym in sukisu_shim_init sukisu_shim_exit; do
	if printf '%s\n' "${SYMS}" | grep -Fxq "${sym}"; then
		die "symbol '${sym}' is present: this is the shim build, not the upstream-as-is one"
	fi
done
log "  $(printf '%s\n' "${SYMS}" | wc -l) symbols in total, no sukisu shim symbols"

# Every compatibility definition has to end up in the module as a defined
# symbol (not an undefined one); modpost would otherwise have failed the link.
if [ "${COMPAT_APPLIED}" = "1" ]; then
	for sym in ${KP_MISSING}; do
		grep -Eq "^[0-9a-f]+ [Tt] ${sym}$" "${NM_OUT}" \
			|| die "the compatibility definition of ${sym} is not in ${KO_SRC}"
		log "  symbol present: ${sym} (compatibility definition)"
	done
fi

# --- no .altinstructions left
if "${READELF}" -S "${KO_SRC}" | grep -q '\.altinstructions'; then
	die "${KO_SRC} still carries .altinstructions (foreign alternatives can panic the loader)"
fi
log "  no .altinstructions section"

# --- it really is the upstream KernelPatch
STRINGS_OUT="${KP_SCAN}/strings.txt"
strings_dump "${KO_SRC}" "${STRINGS_OUT}"
grep -q 'KernelPatch LKM' "${STRINGS_OUT}" \
	|| die "${KO_SRC} has no 'KernelPatch LKM' module description"
grep -q 'kernelpatch-lkm' "${STRINGS_OUT}" \
	|| die "${KO_SRC} has no 'kernelpatch-lkm' log tag"
grep -q 'kpm loader init failed' "${STRINGS_OUT}" \
	|| die "${KO_SRC} is missing the upstream KPM init log line"
# The KPM-only patch leaves this marker in the binary; it must NOT be here.
if grep -q 'kpm-only: su hooks skipped' "${STRINGS_OUT}"; then
	die "${KO_SRC} contains the KPM-only init marker: the 0002-kpm-only-init patch was applied"
fi
log "  upstream KernelPatch strings present, KPM-only marker absent"

# ------------------------------------------------------------ collect it
if [ -z "${KP_TAG:-}" ]; then
	KP_TAG="${KREL}-kphost${KP_REF_SHORT}"
	KP_TAG="$(printf '%s' "${KP_TAG}" | tr -c 'A-Za-z0-9._-' '-' | cut -c1-120)"
fi
KP_HOST_OUT="${KP_HOST_OUT:-${GITHUB_WORKSPACE:-${PWD}}/artifacts/kernelpatch-host/${KP_TAG}}"
mkdir -p "${KP_HOST_OUT}"
HOST_KO="${KP_HOST_OUT}/kernelpatch-host.ko"
install -m 0644 "${KO_SRC}" "${HOST_KO}"
SHA256="$(sha256sum "${HOST_KO}" | cut -d' ' -f1)"
CLANG_VER="$("${CLANG_DIR}/bin/clang" --version | head -n1)"
if [ "${COMPAT_APPLIED}" = "1" ]; then
	COMPAT_NOTE="yes (module-side definitions for:${KP_MISSING})"
else
	COMPAT_NOTE="no (the kernel exports everything lkm/ links)"
fi
MODINFO_OUT="${KP_HOST_OUT}/modinfo.txt"
modinfo "${HOST_KO}" >"${MODINFO_OUT}" 2>&1 || true
PARMS="$(modinfo -F parm "${HOST_KO}" 2>/dev/null | head -n20 || true)"
if [ -n "${PARMS}" ]; then
	log "  module parameters: ${PARMS}"
else
	log "  module parameters: none (the upstream lkm defines no module_param)"
fi

{
	echo "KernelPatch LKM build (host variant: upstream as-is)"
	echo "date:            $(date -u '+%Y-%m-%dT%H:%M:%SZ')"
	echo "repo:            ${KP_REPO}"
	echo "ref:             ${ACTUAL}"
	echo "kernel release:  ${KREL}"
	echo "vermagic:        ${VERMAGIC}"
	echo "module name:     ${MODULE_NAME}"
	echo "module version:  ${MODULE_VERSION}"
	echo "description:     ${MODULE_DESC}"
	echo "compiler:        ${CLANG_VER}"
	echo "size:            ${SIZE}"
	echo "sha256:          ${SHA256}"
	echo "symbols:         $(printf '%s' "${REQUIRED_SYMS}" | tr ' ' ',')"
	echo "altinstructions: none"
	echo "symbol compat:   ${COMPAT_NOTE}"
	echo "sukisu shim:     no"
	echo "kpm-only init:   no (upstream supercall/su/manager/rename init is kept)"
	echo "module params:   ${PARMS:-none}"
} >"${KP_HOST_OUT}/kernelpatch-host.txt"

log "kernelpatch-host.ko: ${HOST_KO}"
log "  size:   ${SIZE} bytes"
log "  sha256: ${SHA256}"
log "  metadata: ${KP_HOST_OUT}/kernelpatch-host.txt"
log "  modinfo:  ${MODINFO_OUT}"

if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
	{
		echo "### KernelPatch LKM (host variant, upstream as-is)"
		echo ""
		echo "| | |"
		echo "|---|---|"
		echo "| KernelPatch | \`${KP_REPO##*/} @ ${KP_REF_SHORT}\` |"
		echo "| Kernel release | \`${KREL}\` |"
		echo "| vermagic | \`${VERMAGIC}\` |"
		echo "| size | ${SIZE} bytes |"
		echo "| sha256 | \`${SHA256}\` |"
		echo "| symbol compat | ${COMPAT_NOTE} |"
		echo "| SukiSU shim | no |"
		echo "| KPM-only init | no (upstream su takeover kept) |"
	} >>"${GITHUB_STEP_SUMMARY}"
fi

{
	echo "KP_HOST_ARTIFACT=${HOST_KO}"
	echo "KP_HOST_ARTIFACT_DIR=${KP_HOST_OUT}"
	echo "KP_HOST_SHA256=${SHA256}"
	echo "KP_HOST_VERMAGIC=${VERMAGIC}"
	echo "KP_HOST_MODULE_NAME=${MODULE_NAME}"
} >>"${GITHUB_ENV:-/dev/null}"

log "KernelPatch LKM host build finished"
