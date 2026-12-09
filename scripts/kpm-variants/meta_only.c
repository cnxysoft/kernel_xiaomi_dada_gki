/* SPDX-License-Identifier: GPL-2.0-or-later */
/*
 * M4 bisect probe 1/4: metadata only, no init and no exit.
 *
 * This file produces a KPM with a full .kpm.info block and no .kpm.init /
 * .kpm.exit sections.  It separates "the module loader itself" from "running
 * module init code": if loading it returns an error instead of hanging, the
 * ELF header/section/metadata path is fine and the freeze happens later
 * (memory allocation, symbol resolution, relocation, or the init call).
 *
 * Expected outcome from the LKM loader source: lkm/kpm/module.c
 * setup_load_info() rejects any image that does not have both sections
 * ("no .kpm.init or .kpm.exit section", -ENOEXEC), so a clean error is the
 * expected result.  A hang here would point at elf_header_check() /
 * setup_load_info() or at the ksud side, before any module code runs.
 */
#include <kpmodule.h>

KPM_NAME("kpm-meta-only");
KPM_VERSION("1.0.0");
KPM_LICENSE("GPL v2");
KPM_AUTHOR("dada-gki M4 bisect");
KPM_DESCRIPTION("M4 probe: metadata only, no init and no exit");
