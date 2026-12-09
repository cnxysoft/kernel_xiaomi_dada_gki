/* SPDX-License-Identifier: GPL-2.0-or-later */
/*
 * M4 bisect probe 3/4: init returns -EINVAL immediately.
 *
 * The init body is a single `return -EINVAL;` as its first statement.  It does
 * not print anything and does not touch any kernel symbol, so the only code
 * that executes after the loader's plumbing is a function prologue and an
 * immediate return.  The loader then takes its error path and calls exit (also
 * empty).
 *
 * If this freezes while kpm_noop.kpm loads fine, the freeze is tied to the
 * "init returns an error -> exit cleanup" path rather than to executing module
 * code.  If both freeze, the hang is in the loader plumbing shared by both.
 */
#include <kpmodule.h>
#include <linux/errno.h>

KPM_NAME("kpm-init-err");
KPM_VERSION("1.0.0");
KPM_LICENSE("GPL v2");
KPM_AUTHOR("dada-gki M4 bisect");
KPM_DESCRIPTION("M4 probe: init returns -EINVAL immediately");

static long err_init(const char *args, const char *event, void *reserved)
{
    return -EINVAL;
}

static long err_exit(void *reserved)
{
    return 0;
}

KPM_INIT(err_init);
KPM_EXIT(err_exit);
