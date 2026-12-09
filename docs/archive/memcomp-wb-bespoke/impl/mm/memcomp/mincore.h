/* SPDX-License-Identifier: GPL-2.0-only */
#ifndef _MM_MEMCOMP_MINCORE_H
#define _MM_MEMCOMP_MINCORE_H

#include <linux/pagemap.h>
#include <linux/swap.h>

/* Process context only: the caller pins its PTE/XA owner across this query. */
static inline bool mc16_mincore(unsigned long token)
{
	struct memcomp_ref ref;
	struct mc16_view view;
	unsigned int state;
	bool present = false;

	might_sleep();
	if (!token)
		return true;
	if (!mc16_get(token, &ref))
		return false;
	mutex_lock(memcomp_lock_of(token));
	if (!mc16_view_locked(&ref, &view) || !mc16_flags_valid(*view.flags))
		goto unlock;
	state = mc16_flags_state(*view.flags);
	/*
	 * Everything but an empty slot still maps to a page the fault path can
	 * produce: SWAPPED included, since the payload only moved to the
	 * writeback device and can always be read back.
	 */
	if ((*view.flags & MC16_F_RESIDENT) || state == MC16_PENDING ||
	    state == MC16_STORED || state == MC16_WRITEBACK ||
	    state == MC16_SWAPPED || state == MC16_SAMEFILL)
		present = true;
unlock:
	mutex_unlock(memcomp_lock_of(token));
	mc16_ref_put(&ref);
	return present;
}
#endif /* _MM_MEMCOMP_MINCORE_H */
