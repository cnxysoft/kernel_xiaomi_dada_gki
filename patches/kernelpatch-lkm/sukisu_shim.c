// SPDX-License-Identifier: GPL-2.0-or-later
/*
 * SukiSU KPM magic bridge for the KernelPatch LKM build.
 *
 * Why this file exists
 * --------------------
 * SukiSU reaches KernelPatch's KPM loader through a synthetic syscall: its
 * kernel extension (drivers/kernelsu/kpm/kpm.c, added by
 * patches/vendor/0008-kernelsu-kpm-extension-and-uapi6.patch) resolves
 * __arm64_sys_truncate() in kallsyms, builds a struct pt_regs whose pstate is
 * PSR_MODE_EL1h (i.e. "saved kernel mode", not a real syscall frame), puts
 * the KPM bridge magic in x0..x8, the operation in x1 and its arguments in
 * x2..x5, and calls the function as if it were a syscall handler.  The
 * image-patched KernelPatch answers that call from an inline hook installed by
 * kernel/patch/sukisu/sukisu.c (sukisu_kpm_supercall_install()).
 *
 * bmax121's LKM port keeps the KPM loader (lkm/kpm/) and the inline-hook
 * engine (lkm/hook/) but has no patch/sukisu/ directory: syscall 45 is
 * replaced with the APatch-style kp_supercall_handler() instead, and that
 * handler only recognises the APatch framing.  So the synthetic call above
 * falls through to the real truncate() and every KPM ioctl reports
 * -EOPNOTSUPP (-95) even though the loader itself is present.
 *
 * This file is the missing half: it installs the same inline hook from
 * inside the LKM and dispatches ABI v2 onto the in-kernel KPM API declared in
 * lkm/kpm/module.h.  It deliberately does not touch sys_call_table[]: the KSU
 * extension hooks its own syscalls through ni_syscall slots, and the LKM
 * already owns slot 45 for the APatch protocol - an inline hook on the real
 * function composes with both.
 *
 * Pointer conventions (see README.md)
 * -----------------------------------
 * The KSU ioctl handler copies every user string into kernel memory before
 * entering the bridge, so x2..x5 are *kernel* pointers here.  They must go to
 * module.h's kernel API (kp_load_module_path() & friends), never to
 * lkm/kpm/kpm.c's *_sc wrappers: those call strncpy_from_user() and would
 * return -EFAULT for a kernel address.  The two exceptions that stay user
 * pointers by protocol are the LOAD/UNLOAD/LOAD_EVENT "reserved" argument
 * (x4/x3/x5) and CONTROL's out_msg (x4 byte count, x3 user pointer); the
 * current KSU front end passes NULL/0 for all of them.
 *
 * Userspace strings cannot be read from here for a second reason: this code
 * runs in an inline hook, on whatever stack the caller had; sleeping on a
 * faulting page is not acceptable, and copy_from_user() may sleep.
 */
#include <linux/err.h>
#include <linux/errno.h>
#include <linux/fs.h>
#include <linux/kernel.h>
#include <linux/ptrace.h>
#include <linux/slab.h>
#include <linux/string.h>
#include <linux/types.h>
#include <linux/uaccess.h>
#include <linux/vmalloc.h>
#include <asm/ptrace.h>

#include "../include/kp_lkm.h"
#include "../infra/symbol_resolver.h"
#include "module.h"
#include "sukisu_shim.h"

#include <hook.h>

/*
 * Longest values the KSU bridge can hand down.  These mirror the buffers in
 * patches/vendor/0008's drivers/kernelsu/kpm/kpm.c (LOAD path 1024, CONTROL
 * name 32, INFO name 32, ...) and in lkm/kpm/kpm.c.  All of them arrive as
 * NUL-terminated kernel strings.
 */
#define SUKISU_SHIM_PATH_LEN 1024
#define SUKISU_SHIM_ARGS_LEN KPM_ARGS_LEN
#define SUKISU_SHIM_CTL_ARGS_LEN KPM_ARGS_LEN
#define SUKISU_SHIM_EVENT_LEN 64
#define SUKISU_SHIM_NAME_LEN KPM_NAME_LEN

/*
 * kp_get_module_info() writes info[sz - 1] = '\0' with sz = the length the
 * record *would* have, so the buffer has to be large enough for the longest
 * possible record even when the caller asked for less.  A record is
 * "name=" KPM_NAME_LEN + "version=" KPM_VERSION_LEN + "license="
 * KPM_LICENSE_LEN + "author=" KPM_AUTHOR_LEN + "description="
 * KPM_DESCRIPTION_LEN + "args=" KPM_ARGS_LEN; 8192 bounds it comfortably.
 */
#define SUKISU_SHIM_INFO_SCRATCH 8192

/* Refuse to vmalloc() something obviously bogus for LOAD_EVENT.  The KSU
 * front end loads .kpm images from /data/adb; the loader itself has no cap. */
#define SUKISU_SHIM_MAX_MODULE_SIZE (64UL << 20)

/* Hook state.  sukisu_shim_target is only valid while hooked is true; both
 * are written once from kernelpatch_init()/exit(), READ_ONCE() elsewhere
 * because the inline hook can run on any CPU. */
static void *sukisu_shim_target;
static bool sukisu_shim_hooked;
static bool sukisu_shim_kpm_ready;

bool sukisu_shim_installed(void)
{
	return READ_ONCE(sukisu_shim_hooked);
}

void *sukisu_shim_entry(void)
{
	return READ_ONCE(sukisu_shim_target);
}

/*
 * Validate a string argument the KSU bridge passed down.  @ptr is a kernel
 * pointer (see the file comment), @max the largest length the corresponding
 * KSU buffer can have, @optional whether NULL/"" is acceptable.
 *
 * strnlen() is used rather than strlen() so that a caller that forgets the
 * NUL gets -ENAMETOOLONG instead of running off the end of its buffer.  The
 * buffer itself is the KSU ioctl's kzalloc()ed copy, so it stays valid for
 * the whole call.
 */
static int sukisu_shim_check_string(unsigned long ptr, unsigned int max,
				    bool optional)
{
	size_t len;

	if (!ptr)
		return optional ? 0 : -EINVAL;

	len = strnlen((const char *)ptr, max);
	if (len >= max)
		return -ENAMETOOLONG;
	if (!optional && !len)
		return -EINVAL;

	return 0;
}

/*
 * LIST (op 4): a1 = kernel buffer, a2 = capacity, 1..SUKISU_SHIM_OUTPUT_MAX.
 *
 * kp_list_modules() has no output-length parameter that it honours while
 * formatting: it appends every module name with
 * snprintf(out + off, size - 1 - off, ...) and stops only when the list ends,
 * so once off >= size - 1 the third argument wraps to a huge size_t and the
 * next snprintf() writes past the buffer.  This is an upstream bug that a KPM
 * controls through its .kpm.info name (see docs/KPM-LKM-SHIM.md, upstream hazards).
 *
 * We therefore format into a private scratch buffer of exactly the caller's
 * capacity and copy out the truncated result afterwards.  The overflow still
 * writes past the scratch buffer in that pathological case, but it no longer
 * lands in the KSU ioctl's buffer; sukisu_shim.patch's optional clamp hunk
 * fixes the root cause.  A .kpm with a sane name (<= 31 chars) never triggers
 * it: a 4096 byte buffer holds ~120 modules.
 */
static long sukisu_shim_do_list(unsigned long out, unsigned long capacity)
{
	char *scratch;
	long len;

	if (!out || !capacity || capacity > SUKISU_SHIM_OUTPUT_MAX)
		return -EINVAL;

	scratch = kzalloc(capacity, GFP_KERNEL);
	if (!scratch)
		return -ENOMEM;

	*(char *)out = '\0';

	len = kp_list_modules(scratch, (int)capacity);
	if (len < 0) {
		kfree(scratch);
		return len;
	}
	if (len >= (long)capacity)
		len = capacity - 1;

	memcpy((char *)out, scratch, len);
	((char *)out)[len] = '\0';
	kfree(scratch);

	return len;
}

/*
 * INFO (op 5): a1 = name, a2 = kernel buffer, a3 = capacity, a4 must be 0.
 *
 * kp_get_module_info() has the same trailing-store problem as
 * kp_list_modules() (out_info[sz - 1] = '\0' where sz is the untruncated
 * length), so give it a scratch buffer big enough for any record and then
 * truncate the answer to the caller's capacity ourselves.
 */
static long sukisu_shim_do_info(unsigned long name, unsigned long out,
				unsigned long capacity)
{
	char *scratch;
	long rc, len;

	rc = sukisu_shim_check_string(name, SUKISU_SHIM_NAME_LEN, false);
	if (rc)
		return rc;
	if (!out || !capacity || capacity > SUKISU_SHIM_OUTPUT_MAX)
		return -EINVAL;

	scratch = kzalloc(SUKISU_SHIM_INFO_SCRATCH, GFP_KERNEL);
	if (!scratch)
		return -ENOMEM;

	*(char *)out = '\0';

	rc = kp_get_module_info((const char *)name, scratch,
				SUKISU_SHIM_INFO_SCRATCH);
	if (rc < 0) {
		kfree(scratch);
		return rc;
	}

	len = strnlen(scratch, SUKISU_SHIM_INFO_SCRATCH - 1);
	if (len >= (long)capacity)
		len = capacity - 1;

	memcpy((char *)out, scratch, len);
	((char *)out)[len] = '\0';
	kfree(scratch);

	return len;
}

/*
 * VERSION (op 7): a1 = kernel buffer, a2 = capacity, a3/a4 must be 0.
 *
 * The image-patched KernelPatch answers "%u (%s)" with the numeric kpver (a
 * build-time constant) and the build timestamp.  The LKM has no per-build
 * timestamp exported, so the human readable half is the compile-time version
 * string; kpver itself is identical in shape (major << 16 | minor << 8 |
 * patch), which is what callers parse.
 */
static long sukisu_shim_do_version(unsigned long out, unsigned long capacity)
{
	int len;

	if (!out || !capacity || capacity > SUKISU_SHIM_OUTPUT_MAX)
		return -EINVAL;

	*(char *)out = '\0';

	len = snprintf((char *)out, capacity, "%u (%s)",
		       (unsigned int)KP_LKM_VERSION_CODE,
		       KP_LKM_VERSION_STRING);
	if (len < 0)
		return -EINVAL;
	if (len >= (long)capacity)
		return -ENOBUFS;

	return len;
}

/*
 * LOAD_EVENT (op 8): a1 = path, a2 = optional args, a3 = event, a4 = 0.
 *
 * The image-patched loader has load_module_path_event(); the LKM only exposes
 * the event through kp_load_module(data, len, args, event, reserved), i.e.
 * the caller has to have the image in memory.  We read the file here (the
 * same way lkm/kpm/module.c's kp_load_module_path() does, so error codes and
 * the "load-file" semantics stay consistent) and hand the bytes over with the
 * requested event name.
 *
 * The 64 MiB cap below is ours: vmalloc()ing an arbitrary caller-supplied
 * size from inside an inline hook is a DoS vector, and every real .kpm is a
 * few KiB.  Callers that hit it get -EFBIG and can fall back to OP_LOAD.
 */
static long sukisu_shim_do_load_event(unsigned long path, unsigned long args,
				      unsigned long event)
{
	struct file *filp;
	loff_t size, pos = 0;
	void *data;
	ssize_t rd;
	long rc;

	rc = sukisu_shim_check_string(path, SUKISU_SHIM_PATH_LEN, false);
	if (rc)
		return rc;
	rc = sukisu_shim_check_string(args, SUKISU_SHIM_ARGS_LEN, true);
	if (rc)
		return rc;
	rc = sukisu_shim_check_string(event, SUKISU_SHIM_EVENT_LEN, false);
	if (rc)
		return rc;

	filp = filp_open((const char *)path, O_RDONLY, 0);
	if (IS_ERR(filp))
		return PTR_ERR(filp);
	if (!filp)
		return -ENOENT;

	size = vfs_llseek(filp, 0, SEEK_END);
	if (size <= 0) {
		filp_close(filp, 0);
		return size < 0 ? size : -EINVAL;
	}
	if (size > SUKISU_SHIM_MAX_MODULE_SIZE) {
		filp_close(filp, 0);
		return -EFBIG;
	}
	vfs_llseek(filp, 0, SEEK_SET);

	data = vmalloc((size_t)size);
	if (!data) {
		filp_close(filp, 0);
		return -ENOMEM;
	}
	memset(data, 0, (size_t)size);

	rd = kernel_read(filp, data, (size_t)size, &pos);
	filp_close(filp, 0);

	if (rd < 0) {
		rc = rd;
		goto out_free;
	}
	if (pos != size) {
		rc = -EIO;
		goto out_free;
	}

	rc = kp_load_module(data, (int)size, (const char *)args,
			    (const char *)event, NULL);
out_free:
	kvfree(data);
	return rc;
}

/*
 * Dispatch one fully validated magic frame.  All arguments are the raw x2..x5
 * values; string arguments are kernel pointers.
 *
 * Return values follow the ABI: a non-negative result for success (NUM is the
 * count, LIST/INFO/VERSION the bytes written), -EINVAL for "argument must be
 * zero but was not" or a missing mandatory argument, -EPROTO never appears
 * here (the framing check owns it), -ENOSYS when the LKM's KPM loader failed
 * to initialise, and the loader's own negative errno otherwise.
 */
static long sukisu_shim_dispatch(unsigned long op, unsigned long a1,
				 unsigned long a2, unsigned long a3,
				 unsigned long a4)
{
	int rc;

	/*
	 * PROBE must answer even when the loader is unavailable: that is how
	 * ksud tells "no KernelPatch" (-EOPNOTSUPP) from "KernelPatch present,
	 * loader broken" (-ENOSYS).
	 */
	if (op != SUKISU_SHIM_OP_PROBE && !READ_ONCE(sukisu_shim_kpm_ready))
		return -ENOSYS;

	switch (op) {
	case SUKISU_SHIM_OP_PROBE:
		if (a1 || a2 || a3 || a4)
			return -EINVAL;
		return SUKISU_SHIM_PROBE_ANSWER;

	case SUKISU_SHIM_OP_LOAD:
		if (a4)
			return -EINVAL;
		rc = sukisu_shim_check_string(a1, SUKISU_SHIM_PATH_LEN, false);
		if (rc)
			return rc;
		rc = sukisu_shim_check_string(a2, SUKISU_SHIM_ARGS_LEN, true);
		if (rc)
			return rc;
		return kp_load_module_path((const char *)a1,
					   a2 ? (const char *)a2 : NULL,
					   (void __user *)a3);

	case SUKISU_SHIM_OP_UNLOAD:
		if (a3 || a4)
			return -EINVAL;
		rc = sukisu_shim_check_string(a1, SUKISU_SHIM_NAME_LEN, false);
		if (rc)
			return rc;
		return kp_unload_module((const char *)a1, (void __user *)a2);

	case SUKISU_SHIM_OP_NUM:
		if (a1 || a2 || a3 || a4)
			return -EINVAL;
		return kp_get_module_nums();

	case SUKISU_SHIM_OP_LIST:
		if (a3 || a4)
			return -EINVAL;
		return sukisu_shim_do_list(a1, a2);

	case SUKISU_SHIM_OP_INFO:
		if (a4)
			return -EINVAL;
		return sukisu_shim_do_info(a1, a2, a3);

	case SUKISU_SHIM_OP_CONTROL:
		/* a4 == 0 with a3 == 0 means "no output message wanted"; a4
		 * without a3 is a framing error, not an empty message. */
		if (!a1 || !a2 || a4 > SUKISU_SHIM_OUTPUT_MAX || (a4 && !a3))
			return -EINVAL;
		rc = sukisu_shim_check_string(a1, SUKISU_SHIM_NAME_LEN, false);
		if (rc)
			return rc;
		rc = sukisu_shim_check_string(a2, SUKISU_SHIM_CTL_ARGS_LEN,
					      false);
		if (rc)
			return rc;
		return kp_module_control0((const char *)a1, (const char *)a2,
					  (char __user *)a3, (int)a4);

	case SUKISU_SHIM_OP_VERSION:
		if (a3 || a4)
			return -EINVAL;
		return sukisu_shim_do_version(a1, a2);

	case SUKISU_SHIM_OP_LOAD_EVENT:
		if (a4)
			return -EINVAL;
		if (!a1 || !a3)
			return -EINVAL;
		return sukisu_shim_do_load_event(a1, a2, a3);

	default:
		return -EOPNOTSUPP;
	}
}

/*
 * Inline hook callback for __arm64_sys_truncate().
 *
 * Called for every truncate/truncate64/ftruncate/ftruncate64 syscall, from
 * two very different paths:
 *
 *  - a real EL0 syscall, either directly from sys_call_table[45] or via the
 *    LKM's kp_supercall_handler() -> kp_orig_truncate() when its uid check
 *    fails.  pt_regs holds user registers; x0 is a file descriptor, never the
 *    magic, and the EL1h test rejects it first thing.
 *
 *  - the synthetic kernel-mode call from SukiSU's kernel extension, with
 *    pstate == PSR_MODE_EL1h.
 *
 * The checks below are ordered cheapest-first and fail closed:
 *   EL1h -> magic -> take ownership (-EPROTO until proven otherwise) ->
 *   x6/x7/x8 -> x9..x30 zero -> dispatch.
 *
 * Note that the "take ownership" step must happen as soon as the framing
 * tags match.  If it did not, a malformed frame would fall through to the
 * real truncate() and truncate whatever file x0 named as a file descriptor.
 */
static void sukisu_shim_before_truncate(hook_fargs1_t *fargs, void *udata)
{
	struct pt_regs *regs = (struct pt_regs *)fargs->arg0;
	long ret;
	int i;

	(void)udata;

	if (!regs || processor_mode(regs) != PSR_MODE_EL1h)
		return;

	if (regs->regs[0] != SUKISU_SHIM_SUPERCALL_MAGIC)
		return;

	/* Ours.  Suppress the real truncate() and default to EPROTO: a frame
	 * that fails any of the checks below must never execute anything. */
	fargs->skip_origin = 1;
	fargs->ret = (uint64_t)(long)-EPROTO;

	if (regs->regs[6] != SUKISU_SHIM_SUPERCALL_MAGIC2 ||
	    regs->regs[7] != SUKISU_SHIM_SUPERCALL_MAGIC3 ||
	    regs->regs[8] != (unsigned long)SUKISU_SHIM_ABI_VERSION) {
		logkd("sukisu_kpm: bad frame magic (x6=%lx x7=%lx x8=%lx)\n",
		      (unsigned long)regs->regs[6],
		      (unsigned long)regs->regs[7],
		      (unsigned long)regs->regs[8]);
		return;
	}

	for (i = SUKISU_SHIM_RESERVED_FIRST; i <= SUKISU_SHIM_RESERVED_LAST; i++) {
		if (regs->regs[i]) {
			logkd("sukisu_kpm: reserved x%d = %lx\n", i,
			      (unsigned long)regs->regs[i]);
			return;
		}
	}

	ret = sukisu_shim_dispatch(regs->regs[1], regs->regs[2],
				   regs->regs[3], regs->regs[4],
				   regs->regs[5]);
	if (ret < 0 && ret != -ENOSYS)
		logkd("sukisu_kpm: op %lu -> %ld\n",
		      (unsigned long)regs->regs[1], ret);

	fargs->ret = (uint64_t)ret;
}

/*
 * Resolve __arm64_sys_truncate() the same way the KSU extension does, so that
 * both ends agree on the entry point even when the plain symbol is renamed by
 * CFI (".cfi_jt", ".cfi", "name.llvm.<hash>"): kp_resolve_symbol_variant()
 * tries the exact name first, then those variants.
 *
 * Should the two resolvers ever disagree (e.g. KSU finds the plain symbol and
 * we the .cfi_jt thunk), ksud reports -EOPNOTSUPP; bump the debug log in
 * selftest_shim.md then.
 *
 * @kpm_available is the rc of kp_kpm_init() from lkm/core/init.c.
 */
int sukisu_shim_init(bool kpm_available)
{
	void *target;
	hook_err_t herr;

	WRITE_ONCE(sukisu_shim_kpm_ready, kpm_available);

	if (READ_ONCE(sukisu_shim_hooked))
		return 0;

	target = kp_resolve_symbol_variant("__arm64_sys_truncate");
	if (!target) {
		logke("sukisu_kpm_supercall_install done: -ENOENT "
		      "(__arm64_sys_truncate not found)\n");
		return -ENOENT;
	}

	herr = hook_wrap1(target, sukisu_shim_before_truncate, NULL, NULL);
	if (herr != HOOK_NO_ERR) {
		logke("sukisu_kpm_supercall_install done: %d (hook_wrap1 %px)\n",
		      (int)herr, target);
		return -EIO;
	}

	WRITE_ONCE(sukisu_shim_target, target);
	WRITE_ONCE(sukisu_shim_hooked, true);

	logki("sukisu_kpm_supercall_install done: 0 (target=%px abi=%u kpm=%d)\n",
	      target, SUKISU_SHIM_ABI_VERSION, kpm_available);
	return 0;
}

void sukisu_shim_exit(void)
{
	void *target = READ_ONCE(sukisu_shim_target);

	if (!READ_ONCE(sukisu_shim_hooked))
		return;

	/* hook_unwrap() takes void * for the callbacks, hook_wrap1() a typed
	 * one; cast only here so the call site stays warning-free. */
	hook_unwrap(target, (void *)sukisu_shim_before_truncate, NULL);
	WRITE_ONCE(sukisu_shim_hooked, false);
	WRITE_ONCE(sukisu_shim_kpm_ready, false);
	WRITE_ONCE(sukisu_shim_target, NULL);

	logki("sukisu_kpm_supercall_uninstall done\n");
}
