/* SPDX-License-Identifier: GPL-2.0-only */
#ifndef _MM_MEMCOMP_LOAD_H
#define _MM_MEMCOMP_LOAD_H

/* A slot guard protects lifetime; T separately protects mutable payloads. */
static inline int mc16_load_page(struct memcomp_ref *ref, void *dst)
{
	struct mc16_view view;
	struct page *page = NULL;
	unsigned long word;
	unsigned int retries = 0;
	unsigned int state;
	u32 bytes;
	void *src;
	int ret;

	if (!ref->slot || !dst)
		return -EINVAL;
restart:
	mutex_lock(memcomp_lock_of(ref->token));
	if (!mc16_view_locked(ref, &view) || !mc16_flags_valid(*view.flags)) {
		ret = -EIO;
		goto out;
	}
	if (*view.flags & MC16_F_REFRESH_PENDING) {
		ret = -EAGAIN;
		goto out;
	}
	state = mc16_flags_state(*view.flags);
	if (state == MC16_PENDING) {
		ret = -EAGAIN;
		goto out;
	}
	if (!mc16_payload_length_decode(state, *view.length, &bytes)) {
		ret = -EIO;
		goto out;
	}
	/* Reuse this T scope for the FIFO second-chance hint. */
	*view.flags |= MC16_F_REFERENCED;
	word = *view.word;
	if (state == MC16_SAMEFILL) {
		mutex_unlock(memcomp_lock_of(ref->token));
		memset_l(dst, word, PAGE_SIZE / sizeof(unsigned long));
		ret = 0;
		goto out_free;
	}
	if ((state != MC16_STORED && state != MC16_WRITEBACK &&
	     state != MC16_SWAPPED) || !word) {
		ret = -EIO;
		goto out;
	}

	if (state == MC16_SWAPPED) {
		/*
		 * The block read must not allocate, so its buffer is prepared
		 * with T dropped.  Our ref keeps the slot alive, but a refresh
		 * may have moved the payload back to memory meanwhile, hence
		 * the restart (bounded: the second pass always does the I/O).
		 */
		if (!page) {
			mutex_unlock(memcomp_lock_of(ref->token));
			if (++retries > 3) {
				ret = -EAGAIN;
				goto out_free;
			}
			page = alloc_page(GFP_NOFS | __GFP_NOWARN);
			if (!page)
				return -ENOMEM;
			goto restart;
		}
		/* T held: the block cannot be released while we read it. */
		ret = memcomp_wb_read_page(ref->token, word, bytes, page);
		if (!ret)
			ret = memcomp_decompress_payload(
				page_address(page) + MEMCOMP_WB_HEADER_SIZE,
				bytes, dst);
		goto out;
	}

	/* Refresh and writeback cannot free this handle while T is held. */
	src = zs_map_object(memcomp_pools[0], word, ZS_MM_RO);
	if (!src) {
		ret = -EIO;
		goto out;
	}
	ret = memcomp_decompress_payload(src, bytes, dst);
	zs_unmap_object(memcomp_pools[0], word);
out:
	mutex_unlock(memcomp_lock_of(ref->token));
out_free:
	if (page)
		__free_page(page);
	return ret;
}
#endif /* _MM_MEMCOMP_LOAD_H */
