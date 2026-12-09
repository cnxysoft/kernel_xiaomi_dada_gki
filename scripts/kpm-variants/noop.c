/* SPDX-License-Identifier: GPL-2.0-or-later */
/*
 * M4 bisect probe 2/4: empty init and empty exit.
 *
 * init/exit bodies do nothing at all.  The image still has .kpm.info,
 * .kpm.init and .kpm.exit, and it references no external kernel symbol, so
 * simplify_symbols() has nothing to resolve and apply_relocations() only fixes
 * up the internal pointer stored in .kpm.init / .kpm.exit.
 *
 * If loading this file already freezes the kernel, the hang is in the loader
 * plumbing that runs before any module code: module_alloc/memcpy, relocation,
 * set_memory_x, the BTI clear, the icache flush, or the indirect call into an
 * empty function.  If it loads and unloads fine, the plumbing is healthy and
 * the freeze depends on what init actually does (printk / symbol use).
 */
#include <kpmodule.h>

KPM_NAME("kpm-noop");
KPM_VERSION("1.0.0");
KPM_LICENSE("GPL v2");
KPM_AUTHOR("dada-gki M4 bisect");
KPM_DESCRIPTION("M4 probe: empty init and exit, no external symbols");

static long noop_init(const char *args, const char *event, void *reserved)
{
    (void)args;
    (void)event;
    (void)reserved;
    return 0;
}

static long noop_exit(void *reserved)
{
    (void)reserved;
    return 0;
}

KPM_INIT(noop_init);
KPM_EXIT(noop_exit);
