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
# everything lkm/ links: lkm/ calls several kernel internals directly because
# ACK/GKI exports them for vendor modules (kallsyms_lookup_name, __set_fixmap,
# copy_to_kernel_nofault, find_get_task_by_vpid), and this vendor tree does
# not.  See patches/kernelpatch/0001-vendor-symbol-compat.patch.
#
# Three patches are always applied to that clone, in this order:
#   patches/kernelpatch-lkm/sukisu_shim.patch      the SukiSU supercall bridge
#   patches/kernelpatch-lkm/0002-kpm-only-init.patch
#   patches/kernelpatch/0002-stage-panic.patch     the M4 load abort probe
# The second one is not optional on a device with a built-in root manager: the
# upstream LKM entry also takes over su (sys_call_table[45] -> APatch
# supercall, sys_call_table[__NR_execve] -> sucompat, /data manager scan,
# security_inode_rename hook).  On a device that already has SukiSU built in,
# those hooks replace the working su channel instead of composing with it, so
# this .ko ships the KPM loader and hook engine only.
#
# The third one is the M4 debugging aid: it adds two module parameters and a
# numbered mark per step of kp_load_module(), so a hang inside the KPM loader can
# be attributed to one stage.  The device boots with console=ttynull, has no
# pstore/ramoops, and does not record panics on /dev/block/by-name/oops either
# (a real sysrq-trigger panic left no new oops record), so "hung" and "panicked"
# cannot be told apart.  The probe therefore returns instead of dying:
# kp_abort_stage=N with kp_abort_action=2 makes the load fail with -EINTR and
# "aborted at stage N" right after stage N (action 1 keeps the panic() variant,
# the default 0 leaves the loader untouched).  Every stage leaves through the
# cleanup label that owns its resources, and scripts/66_check_kpm_stage_probe.py
# verifies that statically while this script runs.
#
# The same patch also adds kp_probe_mode: with 1 the KPM init is called on a
# "kpm-probe" kthread and the loader waits 10 s for it, so an init that never
# returns fails with -ETIMEDOUT instead of freezing the device, and the stuck
# thread's pid/state/saved pc+sp/stack/thread_info flags plus its first stack
# words are printed (dmesg is the only evidence left on a frozen device).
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
#   KP_STAGE_PATCH  the M4 load abort + init probe patch (default: patches/kernelpatch/0002-stage-panic.patch)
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

# ------------------------------------------------------------- SukiSU shim
# The upstream module exposes the KernelPatch supercall, but drivers/kernelsu
# talks to SukiSU's bridge instead: magic 0x53554b504d000002, op 0 = probe
# (must answer 2), file loads for the KPM ops.  The shim patch adds that
# translation layer inside the module, so the front end needs no change.  It is
# applied to the pinned KernelPatch tree, which stays pristine in the checkout.
KP_SHIM_PATCH="${KP_SHIM_PATCH:-${REPO_ROOT}/patches/kernelpatch-lkm/sukisu_shim.patch}"
require_file "${KP_SHIM_PATCH}" "the SukiSU shim patch"
log "applying ${KP_SHIM_PATCH##*/}"
git -C "${KP_SRC}" apply "${KP_SHIM_PATCH}" \
	|| die "cannot apply ${KP_SHIM_PATCH} to ${KP_SRC}"
grep -q 'sukisu_shim.o' "${KP_SRC}/lkm/Kbuild" \
	|| die "the shim patch did not add sukisu_shim.o to lkm/Kbuild"
require_file "${KP_SRC}/lkm/kpm/sukisu_shim.c" "the shim source"
log "  the shim registers the SukiSU supercall on top of the KernelPatch one"

# ------------------------------------------------------------ KPM-only init
# Applied after the shim patch because it edits the same function the shim
# extends.  Upstream's kernelpatch_init() also installs the APatch supercall on
# sys_call_table[45] (truncate), replaces sys_call_table[__NR_execve] with its
# sucompat handler (which grants root by redirecting the su binary to
# /system/bin/kp), reads /data/adb/ap for the su path, scans /data for the
# trusted APatch manager and hooks security_inode_rename.  On a device with
# SukiSU built into the Image none of that composes: slot 45 and execve are
# already owned, and the first insmod on real hardware dropped `su` to uid 2000
# and made ksud unreachable until reboot.  The patch compiles those stages out
# behind KP_LKM_KPM_ONLY (default 1 in the patched source) so the .ko is
# additive: KPM loader + inline-hook engine + symbol infra, nothing else.
KP_KPM_ONLY_PATCH="${KP_KPM_ONLY_PATCH:-${REPO_ROOT}/patches/kernelpatch-lkm/0002-kpm-only-init.patch}"
require_file "${KP_KPM_ONLY_PATCH}" "the KPM-only init patch"
log "applying ${KP_KPM_ONLY_PATCH##*/}"
git -C "${KP_SRC}" apply "${KP_KPM_ONLY_PATCH}" \
	|| die "cannot apply ${KP_KPM_ONLY_PATCH} to ${KP_SRC}"
grep -q 'define KP_LKM_KPM_ONLY 1' "${KP_SRC}/lkm/core/init.c" \
	|| die "the KPM-only patch did not set the KP_LKM_KPM_ONLY default"
grep -q 'kpm-only: su hooks skipped' "${KP_SRC}/lkm/core/init.c" \
	|| die "the KPM-only patch did not add its skip log line"
# The takeover stages must be inside the #if !KP_LKM_KPM_ONLY block, i.e. the
# only remaining call to kp_supercall_install() is the one after the #else.
[ "$(grep -c 'kp_supercall_install();' "${KP_SRC}/lkm/core/init.c")" = "1" ] \
	|| die "unexpected number of kp_supercall_install() calls in lkm/core/init.c"
for sym in kp_sucompat_hook_init hook_rename_lsm kp_manager_init kp_su_load_config; do
	grep -q "${sym}(" "${KP_SRC}/lkm/core/init.c" \
		|| die "the KPM-only patch removed ${sym} entirely (it must stay under #if)"
done
log "  KPM-only init: supercall/su/manager/rename stages compiled out"

# ---------------------------------------------------- M4 load abort probe
# A hang inside kp_load_module() cannot be observed from the outside on this
# device: console=ttynull, no pstore/ramoops, and /dev/block/by-name/oops gets no
# record even for a real sysrq-trigger panic (panic=-1 hangs instead of dumping),
# so a freeze and a panic end the same way, with a watchdog reboot and no log.
#
# The patch makes the loader return on request instead of dying: kp_abort_stage=N
# picks a stage, kp_abort_action says what to do when that stage completes
# (0 = nothing, 1 = panic(), 2 = return -EINTR with "aborted at stage N" in the
# load error and a pr_emerg line).  Both are 0644 module parameters, so a bisect
# run needs two sysfs writes and no re-insmod.
#
# Stage numbers, names and the cleanup label each stage must leave through live
# in one X-macro table in lkm/kpm/module.c; the checker below verifies the call
# sites against that table (and compiles the table with the host compiler), which
# is what keeps a stage from freeing on its own and double freeing.  The patch
# only touches lkm/kpm/module.c, so it is independent of the optional vendor
# symbol patch further down.
KP_STAGE_PATCH="${KP_STAGE_PATCH:-${REPO_ROOT}/patches/kernelpatch/0002-stage-panic.patch}"
require_file "${KP_STAGE_PATCH}" "the M4 load abort probe patch"
log "applying ${KP_STAGE_PATCH##*/}"
git -C "${KP_SRC}" apply "${KP_STAGE_PATCH}" \
	|| die "cannot apply ${KP_STAGE_PATCH} to ${KP_SRC}"
grep -q 'module_param_named(kp_abort_stage, kp_abort_stage, int, 0644)' "${KP_SRC}/lkm/kpm/module.c" \
	|| die "the stage probe patch did not add the kp_abort_stage module parameter"
grep -q 'module_param_named(kp_abort_action, kp_abort_action, int, 0644)' "${KP_SRC}/lkm/kpm/module.c" \
	|| die "the stage probe patch did not add the kp_abort_action module parameter"
grep -q 'KPLKM_STAGE_%d_%s' "${KP_SRC}/lkm/kpm/module.c" \
	|| die "the stage probe patch did not keep the panic() formatter"
grep -q 'module_param_named(kp_probe_mode, kp_probe_mode, int, 0644)' "${KP_SRC}/lkm/kpm/module.c" \
	|| die "the stage probe patch did not add the kp_probe_mode module parameter"
grep -q 'kthread_run(kp_init_probe_thread, probe, "kpm-probe")' "${KP_SRC}/lkm/kpm/module.c" \
	|| die "the stage probe patch did not add the kpm-probe thread"
grep -q 'wait_for_completion_timeout(&probe->done, 10 \* HZ)' "${KP_SRC}/lkm/kpm/module.c" \
	|| die "the stage probe patch did not add the 10 s probe timeout"
grep -q 'set_load_error(info, "init call did not return within 10 s")' "${KP_SRC}/lkm/kpm/module.c" \
	|| die "the stage probe patch did not report the probe timeout as a load error"
# One definition plus the nine call sites (stage 0..8).
[ "$(grep -c 'kp_stage_mark(' "${KP_SRC}/lkm/kpm/module.c")" = "10" ] \
	|| die "unexpected number of kp_stage_mark() sites in lkm/kpm/module.c"
# The real check: table <-> call site <-> cleanup label agreement, stage order,
# stage 7 before kp_loading_mod is published, stage 8 in the init-exit path, and
# exactly one cleanup site (so no stage can double free or leak module_alloc).
STAGE_CHECK="${REPO_ROOT}/scripts/66_check_kpm_stage_probe.py"
require_file "${STAGE_CHECK}" "the KPM stage probe checker"
if command -v gcc >/dev/null 2>&1; then
	python3 "${STAGE_CHECK}" --cc gcc "${KP_SRC}/lkm/kpm/module.c" \
		|| die "the KPM stage probe is inconsistent (see the checker output above)"
else
	python3 "${STAGE_CHECK}" "${KP_SRC}/lkm/kpm/module.c" \
		|| die "the KPM stage probe is inconsistent (see the checker output above)"
fi
log "  M4 abort probe: kp_abort_stage 0=off/1..8, kp_abort_action 0=off 1=panic 2=-EINTR"
log "  M4 abort probe: stage -> cleanup checked (out 0..2, free 3..7, exit 8)"
log "  M4 init probe: kp_probe_mode=1 runs the init on a kpm-probe kthread, 10 s timeout"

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

# ------------------------------------------------- vendor symbol exports
# lkm/ is developed against Android GKI (ACK), which exports a large set of
# kernel internals for vendor modules, and it links the ones it needs directly.
# This vendor tree exports only part of that set: a link then stops at
# "modpost: ... undefined!" and a module forced past that would fail to load
# with "Unknown symbol ...".  The patch gives the module its own definitions
# that forward to the real functions resolved by name, so the kernel itself
# stays untouched.  A tree that exports everything (the ACK source) is built
# without the patch.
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
	log "applying ${KP_COMPAT_PATCH##*/}"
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
REQUIRED_SYMS="hook_wrap hook_install kp_kpm_load_sc kp_bypass_kcfi kernelpatch_init kp_resolve_symbol kp_patch_text sukisu_shim_init sukisu_shim_exit"
for sym in ${REQUIRED_SYMS}; do
	if printf '%s\n' "${SYMS}" | grep -Fxq "${sym}"; then
		log "  symbol present: ${sym}"
	else
		die "symbol '${sym}' is missing from ${KO} (nm output: ${NM_OUT})"
	fi
done
log "  $(printf '%s\n' "${SYMS}" | wc -l) symbols in total"

# Every compatibility definition has to end up in the module as a defined
# symbol (not an undefined one); modpost would otherwise have failed the link.
if [ "${COMPAT_APPLIED}" = "1" ]; then
	for sym in ${KP_MISSING}; do
		grep -Eq "^[0-9a-f]+ [Tt] ${sym}$" "${NM_OUT}" \
			|| die "the compatibility definition of ${sym} is not in ${KO}"
		log "  symbol present: ${sym} (compatibility definition)"
	done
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
# The KPM-only mode has to be visible in the binary, not just in the tree: the
# patched kernelpatch_init() logs this when it skips the su takeover, and an
# unpatched build cannot contain the string.
grep -q 'kpm-only: su hooks skipped' "${STRINGS_OUT}" \
	|| die "${KO} is missing the KPM-only init marker (0002-kpm-only-init.patch not applied?)"
log "  KernelPatch strings/module description present"
log "  KPM-only init marker present (su/supercall/manager hooks compiled out)"
# The stage probe has to be loadable on the device, i.e. its parameters have to
# be in .modinfo (that is what `modinfo kernelpatch.ko` prints), not just in the
# source tree.  MODULE_PARM_DESC emits the "parm=<name>:<desc>" string.
grep -q 'parm=kp_abort_stage' "${STRINGS_OUT}" \
	|| die "${KO} has no kp_abort_stage module parameter (0002-stage-panic.patch not applied?)"
grep -q 'parm=kp_abort_action' "${STRINGS_OUT}" \
	|| die "${KO} has no kp_abort_action module parameter (0002-stage-panic.patch not applied?)"
# -EINTR action: both the log line and the userspace message have to be there,
# otherwise the abort is not distinguishable from a real load error.
grep -q 'aborted at stage %d (simulated)' "${STRINGS_OUT}" \
	|| die "${KO} has no 'aborted at stage N (simulated)' log line"
grep -q 'aborted at stage %d' "${STRINGS_OUT}" \
	|| die "${KO} has no 'aborted at stage N' load error message"
log "  M4 abort probe parameters present (kp_abort_stage, kp_abort_action, -EINTR path)"
# The init probe reports a timeout instead of hanging, both in dmesg (task dump)
# and to ksud (load error string).
grep -q 'parm=kp_probe_mode' "${STRINGS_OUT}" \
	|| die "${KO} has no kp_probe_mode module parameter (0002-stage-panic.patch not applied?)"
grep -q 'init call did not return within 10 s' "${STRINGS_OUT}" \
	|| die "${KO} has no 'init call did not return within 10 s' load error"
grep -q 'kpm-probe stuck' "${STRINGS_OUT}" \
	|| die "${KO} has no 'kpm-probe stuck' task dump"
log "  M4 init probe present (kpm-probe kthread, 10 s timeout, -ETIMEDOUT)"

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
if [ "${COMPAT_APPLIED}" = "1" ]; then
	COMPAT_NOTE="yes (module-side definitions for:${KP_MISSING})"
else
	COMPAT_NOTE="no (the kernel exports everything lkm/ links)"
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
	echo "symbol compat:   ${COMPAT_NOTE}"
	echo "kpm only:        yes (supercall/su/manager/rename init skipped; KP_LKM_KPM_ONLY=1)"
	echo "abort probe:     kp_abort_stage=1..8 + kp_abort_action=0/1/2 (action 2 = return -EINTR after that stage)"
	echo "init probe:      kp_probe_mode=1 (init on a kpm-probe kthread, 10 s timeout -> -ETIMEDOUT + task dump)"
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
		echo "| symbol compat | ${COMPAT_NOTE} |"
		echo "| KPM-only init | yes (no supercall/su/manager/rename hooks) |"
		echo "| M4 abort probe | \`kp_abort_stage\` + \`kp_abort_action\` (stage 1..8; action 0=off, 1=panic, 2=-EINTR) |"
		echo "| M4 init probe | \`kp_probe_mode\` (1 = init on a \`kpm-probe\` kthread, 10 s timeout) |"
	} >>"${GITHUB_STEP_SUMMARY}"
fi

{
	echo "KP_LKM_ARTIFACT=${KP_LKM_OUT}/kernelpatch.ko"
	echo "KP_LKM_ARTIFACT_DIR=${KP_LKM_OUT}"
	echo "KP_LKM_SHA256=${SHA256}"
	echo "KP_LKM_VERMAGIC=${VERMAGIC}"
} >>"${GITHUB_ENV:-/dev/null}"

log "KernelPatch LKM build finished"
