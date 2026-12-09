/* SPDX-License-Identifier: GPL-2.0-or-later */
/*
 * SukiSU KPM magic bridge for the KernelPatch LKM build - protocol header.
 *
 * SukiSU's kernel extension (drivers/kernelsu/kpm/kpm.c, added by
 * patches/vendor/0008-kernelsu-kpm-extension-and-uapi6.patch) reaches
 * KernelPatch's KPM loader through a synthetic syscall: it resolves
 * __arm64_sys_truncate in kallsyms and calls it with a struct pt_regs whose
 * pstate is PSR_MODE_EL1h, the KPM bridge magic in x0..x8 and the operation
 * in x1..x5.  The image-patched KernelPatch answers that call from an inline
 * hook installed by kernel/patch/sukisu/sukisu.c.  bmax121's LKM port keeps
 * the KPM loader (lkm/kpm/) and the inline-hook engine (lkm/hook/) but has no
 * patch/sukisu/ directory, so the synthetic call falls through to the real
 * truncate handler and every KPM ioctl returns -EOPNOTSUPP (-95).
 *
 * This header defines the wire ABI that sukisu_shim.c implements.  It is a
 * verbatim mirror of the following two files; keep the three in sync:
 *
 *   - SukiSU-Nova/SukiSU_KernelPatch_patch @ 1c5b608:
 *       kernel/patch/sukisu/supercall.h
 *   - this repository, patch 0008:
 *       drivers/kernelsu/kpm/bridge.h
 *
 * The bridge is *not* a security boundary: the magic tags are public and any
 * in-kernel caller can forge them.  It is a state machine so that the real
 * truncate() and the KPM control plane cannot be confused with each other.
 * Privilege is whatever the caller already had: only a caller that can invoke
 * __arm64_sys_truncate() in kernel mode can speak this protocol, and the KSU
 * ioctl in front of it is manager_or_root.
 */
#ifndef _KP_LKM_SUKISU_SHIM_H_
#define _KP_LKM_SUKISU_SHIM_H_

#include <linux/types.h>

/* --- Framing tags ------------------------------------------------------ */
/* x0: "SUKPM" in the low bytes, ABI version 2 in the high bytes. */
#define SUKISU_SHIM_SUPERCALL_MAGIC 0x53554b504d000002UL
/* x6: "KPMBRIDG" */
#define SUKISU_SHIM_SUPERCALL_MAGIC2 0x4b504d4252494447UL
/* x7: "SUKINTER" */
#define SUKISU_SHIM_SUPERCALL_MAGIC3 0x53554b494e544552UL

/* x8.  This is also the PROBE answer (see SUKISU_SHIM_PROBE_ANSWER below). */
#define SUKISU_SHIM_ABI_VERSION 2

/* Largest kernel buffer either side accepts for LIST/VERSION (x2) and INFO
 * (x3), and the largest CONTROL output length (x4).  The KSU side rejects a
 * request above this before the bridge is entered; the shim re-checks. */
#define SUKISU_SHIM_OUTPUT_MAX 4096

/* --- Operations (x1) --------------------------------------------------- */
enum sukisu_shim_op {
	SUKISU_SHIM_OP_PROBE = 0,
	SUKISU_SHIM_OP_LOAD = 1,
	SUKISU_SHIM_OP_UNLOAD = 2,
	SUKISU_SHIM_OP_NUM = 3,
	SUKISU_SHIM_OP_LIST = 4,
	SUKISU_SHIM_OP_INFO = 5,
	SUKISU_SHIM_OP_CONTROL = 6,
	SUKISU_SHIM_OP_VERSION = 7,
	/* Optional in ABI v2: load a file and pass an explicit event name to the
	 * KPM's init().  Newer ksud falls back to OP_LOAD when this returns
	 * -EOPNOTSUPP; this shim implements it. */
	SUKISU_SHIM_OP_LOAD_EVENT = 8,
};

/* x9..x30 inclusive are reserved and must be zero on entry. */
#define SUKISU_SHIM_RESERVED_FIRST 9
#define SUKISU_SHIM_RESERVED_LAST 30

/*
 * PROBE (op 0) answer.
 *
 * Both ends compare against the ABI version, i.e. 2, not against a boolean
 * "bridge present".  SukiSU-Nova's kernel/patch/sukisu/README.md still says
 * the probe returns 1; that document is stale - its own dispatch() returns
 * SUKISU_KPM_ABI_VERSION and drivers/kernelsu/kpm/kpm.c rejects anything
 * other than the ABI version.  See README.md on why the probe answer is 2, not 1.
 */
#define SUKISU_SHIM_PROBE_ANSWER SUKISU_SHIM_ABI_VERSION

/*
 * Install the __arm64_sys_truncate() inline hook.  @kpm_available is the
 * result of kp_kpm_init() from lkm/core/init.c: PROBE always answers the ABI
 * version so that ksud can tell "no KernelPatch" (-EOPNOTSUPP, -95) from
 * "KernelPatch present but its KPM loader failed to initialise" (-ENOSYS),
 * which is also what the APatch supercall channel does on this LKM.
 *
 * Returns 0 when the hook is installed (or already was), a negative errno
 * otherwise.  Failure is not fatal for the LKM: the KSU bridge then reports
 * -EOPNOTSUPP exactly as before this shim existed.
 */
int sukisu_shim_init(bool kpm_available);

/* Remove the inline hook (idempotent, no-op if never installed). */
void sukisu_shim_exit(void);

/* --- Diagnostics (used by patches/kernelpatch-lkm/selftest_shim.md) ---- */
bool sukisu_shim_installed(void);
void *sukisu_shim_entry(void);

#endif /* _KP_LKM_SUKISU_SHIM_H_ */
