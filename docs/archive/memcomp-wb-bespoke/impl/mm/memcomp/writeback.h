/* SPDX-License-Identifier: GPL-2.0-only */
#ifndef _MM_MEMCOMP_WRITEBACK_H
#define _MM_MEMCOMP_WRITEBACK_H

/*
 * Writeback of cold compressed payloads to a block device.
 *
 * A payload in MC16_STORED lives in zsmalloc.  Under pressure (or on an
 * explicit sysfs request) memcomp moves it to one 4 KiB block on a backing
 * block device and turns the slot into MC16_SWAPPED, freeing the zsmalloc
 * handle and the memory cgroup charge.  A fault reads the block back,
 * verifies it and decompresses.  The swap entry in the PTE never changes:
 * the device location lives in the slot word only (see format.h's SWAPPED
 * layout, where type 0 names this device and the offset field holds the
 * block number).
 *
 * Failure never loses data: every I/O or verification failure reverts the
 * slot to MC16_STORED and releases the block.
 *
 * The backing device defaults to the zram backing device Android memory
 * extension installs (/dev/block/loop46).  A region at the tail of the
 * device is claimed; anything that does not look like ours or like fresh
 * zeroes is refused instead of being overwritten (memcomp.wb_force=).
 *
 * Locking: every slot word/flag update happens under T =
 * memcomp_lock_of(token).  A block read holds T for its whole duration, so a
 * slot that names a block pins it; the block is released either by the
 * refs-zero finalizer (bitmap only, no I/O) or by the outside-T half of a
 * refresh.  A writeback step holds T across claim, block write and settle,
 * which is what keeps the slot from ever being stranded in MC16_WRITEBACK;
 * reclaim takes T with mutex_trylock and skips the entry when it fails, so a
 * reclaim stack inside a backing-device write cannot deadlock against us.
 */

#if IS_ENABLED(CONFIG_MEMCOMP) && IS_ENABLED(CONFIG_BLOCK)

#include <linux/bio.h>
#include <linux/blkdev.h>

#define MEMCOMP_WB_MAGIC		0x4d435742u	/* "MCWB" */
#define MEMCOMP_WB_DATA_MAGIC		0x4d435744u	/* "MCWD" */
#define MEMCOMP_WB_VERSION		1
#define MEMCOMP_WB_HEADER_SIZE		32
#define MEMCOMP_WB_PAYLOAD_MAX		(PAGE_SIZE - MEMCOMP_WB_HEADER_SIZE)
#define MEMCOMP_WB_RESERVED_BLOCKS	2
#define MEMCOMP_WB_MIN_BLOCKS		16
#define MEMCOMP_WB_PATH_LEN		64
#define MEMCOMP_WB_DEFAULT_PATH		"/dev/block/loop46"
#define MEMCOMP_WB_DEFAULT_MB		128
#define MEMCOMP_WB_MIN_MB		4
#define MEMCOMP_WB_PROBE_MS		20000
#define MEMCOMP_WB_SCAN_MAX		64
#define MEMCOMP_WB_TRIGGER_MAX		4096
#define MEMCOMP_WB_INFLIGHT_MAX		8
#define MEMCOMP_WB_AUTO_FREE_PCT	20

/* On-device format.  Native endian: writer and reader are this kernel. */
struct memcomp_wb_region_header {
	u32 magic;
	u16 version;
	u16 header_size;
	u64 nr_blocks;
	u64 generation;
	u32 checksum;		/* xxh32 over the bytes before this field */
	u32 flags;
};

struct memcomp_wb_block_header {
	u32 magic;
	u32 token;
	u16 length;
	u16 flags;
	u32 checksum;		/* xxh32 over the payload */
	u64 block;
	u64 reserved;
};

/* A payload claimed from the FIFO and staged towards the device. */
struct memcomp_wb_staged {
	unsigned long payload;
	u64 block;
	u32 token;
	u32 bytes;
	u32 charge;
	u16 length;
	struct obj_cgroup *objcg;
	bool member;
};

struct memcomp_wb {
	struct block_device *bdev;
	u64 start_sector;
	u64 nr_blocks;
	unsigned long *bitmap;
	spinlock_t bitmap_lock;
	struct mutex trigger_lock;	/* opens, formats and serializes drains */
	struct delayed_work probe_work;
	struct shrinker shrinker_storage;
	struct shrinker *shrinker;
	atomic_t inflight;
	bool ready;
	bool refused;
	/* Statistics; always compiled, independent of DEBUG_STATS. */
	atomic64_t blocks_used;
	atomic64_t written_bytes;
	atomic64_t written_entries;
	atomic64_t read_io;
	atomic64_t read_errors;
	atomic64_t write_errors;
	atomic64_t skipped;
	atomic64_t reverted;
	atomic64_t no_space;
};

static char memcomp_wb_path[MEMCOMP_WB_PATH_LEN] = MEMCOMP_WB_DEFAULT_PATH;
static unsigned int memcomp_wb_region_mb = MEMCOMP_WB_DEFAULT_MB;
static int memcomp_wb_start_mb = -1;
static bool memcomp_wb_auto = true;
static bool memcomp_wb_force;
static unsigned int memcomp_wb_auto_free_pct = MEMCOMP_WB_AUTO_FREE_PCT;
static struct memcomp_wb memcomp_wb;

static void memcomp_wb_copy_path(const char *src)
{
	size_t i;

	for (i = 0; i + 1 < sizeof(memcomp_wb_path) && src && src[i]; i++)
		memcomp_wb_path[i] = src[i];
	memcomp_wb_path[i] = '\0';
}

static int __init memcomp_wb_dev_setup(char *str)
{
	if (!str || !*str)
		return 0;
	memcomp_wb_copy_path(str);
	return 1;
}
__setup("memcomp.wb_dev=", memcomp_wb_dev_setup);

static int __init memcomp_wb_region_mb_setup(char *str)
{
	unsigned int mb;

	if (!str || kstrtouint(str, 0, &mb))
		return 0;
	if (mb >= MEMCOMP_WB_MIN_MB)
		memcomp_wb_region_mb = mb;
	return 1;
}
__setup("memcomp.wb_region_mb=", memcomp_wb_region_mb_setup);

static int __init memcomp_wb_start_mb_setup(char *str)
{
	int mb;

	if (!str || kstrtoint(str, 0, &mb))
		return 0;
	memcomp_wb_start_mb = mb;
	return 1;
}
__setup("memcomp.wb_start_mb=", memcomp_wb_start_mb_setup);

static int __init memcomp_wb_auto_setup(char *str)
{
	unsigned int on;

	if (!str || kstrtouint(str, 0, &on))
		return 0;
	memcomp_wb_auto = !!on;
	return 1;
}
__setup("memcomp.wb_auto=", memcomp_wb_auto_setup);

static int __init memcomp_wb_force_setup(char *str)
{
	unsigned int on;

	if (!str || kstrtouint(str, 0, &on))
		return 0;
	memcomp_wb_force = !!on;
	return 1;
}
__setup("memcomp.wb_force=", memcomp_wb_force_setup);

static int __init memcomp_wb_free_pct_setup(char *str)
{
	unsigned int pct;

	if (!str || kstrtouint(str, 0, &pct) || !pct || pct > 100)
		return 0;
	memcomp_wb_auto_free_pct = pct;
	return 1;
}
__setup("memcomp.wb_auto_free_pct=", memcomp_wb_free_pct_setup);

static bool memcomp_wb_ready(void)
{
	return READ_ONCE(memcomp_wb.ready);
}

/*
 * One 4 KiB block I/O.  The bio is on the stack: staging a payload must not
 * allocate when reclaim sent us here.
 */
static int memcomp_wb_bio(u64 block, struct page *page, bool write)
{
	struct block_device *bdev = READ_ONCE(memcomp_wb.bdev);
	struct bio_vec bvec;
	struct bio bio;
	sector_t sector;
	int ret;

	if (!bdev)
		return -ENODEV;
	if (atomic_inc_return(&memcomp_wb.inflight) > MEMCOMP_WB_INFLIGHT_MAX) {
		atomic_dec(&memcomp_wb.inflight);
		return -EBUSY;
	}

	sector = memcomp_wb.start_sector +
		 block * (PAGE_SIZE >> SECTOR_SHIFT);
	bio_init(&bio, bdev, &bvec, 1,
		 write ? (REQ_OP_WRITE | REQ_SYNC) : REQ_OP_READ);
	bio.bi_iter.bi_sector = sector;
	if (bio_add_page(&bio, page, PAGE_SIZE, 0) != PAGE_SIZE) {
		atomic_dec(&memcomp_wb.inflight);
		bio_uninit(&bio);
		return -EIO;
	}
	ret = submit_bio_wait(&bio);
	atomic_dec(&memcomp_wb.inflight);
	bio_uninit(&bio);
	return ret;
}

/* Bitmap only: safe from the refs-zero finalizer in atomic context. */
static void memcomp_wb_free_block(u64 block)
{
	unsigned long flags;

	if (!memcomp_wb_ready())
		return;
	if (block < MEMCOMP_WB_RESERVED_BLOCKS ||
	    block >= READ_ONCE(memcomp_wb.nr_blocks))
		return;

	spin_lock_irqsave(&memcomp_wb.bitmap_lock, flags);
	if (test_and_clear_bit(block, memcomp_wb.bitmap))
		atomic64_dec(&memcomp_wb.blocks_used);
	spin_unlock_irqrestore(&memcomp_wb.bitmap_lock, flags);
}

static bool memcomp_wb_alloc_block(u64 *blockp)
{
	unsigned long flags, block;

	if (!memcomp_wb_ready() || !blockp)
		return false;

	spin_lock_irqsave(&memcomp_wb.bitmap_lock, flags);
	block = find_next_zero_bit(memcomp_wb.bitmap, memcomp_wb.nr_blocks,
				   MEMCOMP_WB_RESERVED_BLOCKS);
	if (block >= memcomp_wb.nr_blocks) {
		spin_unlock_irqrestore(&memcomp_wb.bitmap_lock, flags);
		atomic64_inc(&memcomp_wb.no_space);
		return false;
	}
	__set_bit(block, memcomp_wb.bitmap);
	atomic64_inc(&memcomp_wb.blocks_used);
	spin_unlock_irqrestore(&memcomp_wb.bitmap_lock, flags);
	*blockp = block;
	return true;
}

/*
 * Release the block an entry named in its SWAPPED word.  Replaces
 * swap_free()/free_swap_and_cache() of the swap-backed original; the type
 * field is 0 for every block this driver writes.
 */
static void memcomp_wb_slot_put(swp_entry_t swap)
{
	if (swp_type(swap) != 0)
		return;
	memcomp_wb_free_block((u64)swp_offset(swap));
}

static void memcomp_wb_fill_block_header(struct page *page, u32 token,
					 u64 block, u32 bytes)
{
	struct memcomp_wb_block_header *hdr = page_address(page);

	memset(hdr, 0, MEMCOMP_WB_HEADER_SIZE);
	hdr->magic = MEMCOMP_WB_DATA_MAGIC;
	hdr->token = token;
	hdr->length = (u16)bytes;
	hdr->block = block;
	hdr->checksum = xxh32((void *)hdr + MEMCOMP_WB_HEADER_SIZE, bytes, 0);
}

static bool memcomp_wb_block_valid(struct page *page, u32 token, u64 block,
				   u32 bytes)
{
	struct memcomp_wb_block_header *hdr = page_address(page);

	if (hdr->magic != MEMCOMP_WB_DATA_MAGIC ||
	    hdr->token != token || hdr->length != bytes || hdr->block != block)
		return false;
	return hdr->checksum ==
	       xxh32((void *)hdr + MEMCOMP_WB_HEADER_SIZE, bytes, 0);
}

/*
 * Read one payload back.  Runs with T held (see the file comment), so the
 * slot cannot be released and the block cannot be recycled underneath us.
 */
static int memcomp_wb_read_page(u32 token, u64 word, u32 bytes,
				struct page *page)
{
	u64 block;
	int ret;

	if (!memcomp_wb_ready()) {
		atomic64_inc(&memcomp_wb.read_errors);
		return -ENODEV;
	}
	block = word >> MC16_SWAP_OFFSET_SHIFT;
	if (word != (block << MC16_SWAP_OFFSET_SHIFT) ||
	    block < MEMCOMP_WB_RESERVED_BLOCKS ||
	    block >= READ_ONCE(memcomp_wb.nr_blocks) ||
	    !bytes || bytes > MEMCOMP_WB_PAYLOAD_MAX) {
		atomic64_inc(&memcomp_wb.read_errors);
		return -EIO;
	}

	atomic64_inc(&memcomp_wb.read_io);
	memcomp_debug_inc(&memcomp_swapped_read_io);
	ret = memcomp_wb_bio(block, page, false);
	if (!ret)
		ret = memcomp_wb_block_valid(page, token, block, bytes) ? 0 : -EIO;
	if (ret) {
		atomic64_inc(&memcomp_wb.read_errors);
		memcomp_debug_inc(&memcomp_swapped_read_error);
		return ret;
	}
	return 0;
}

/*
 * Claim one STORED payload.  T is held, so nothing else can move this slot;
 * the payload keeps living in zsmalloc until the block write succeeds, which
 * makes every failure below a plain revert.
 */
static int memcomp_wb_claim_locked(struct memcomp_ref *ref,
				   struct memcomp_wb_staged *staged)
{
	struct mc16_view view;
	unsigned int state;
	u32 bytes;

	if (!mc16_view_locked(ref, &view) || !mc16_flags_valid(*view.flags))
		return -EIO;
	state = mc16_flags_state(*view.flags);
	if (state != MC16_STORED)
		return -EBUSY;
	/* A resident owner folio already has a page; moving it buys nothing. */
	if (*view.flags & MC16_F_RESIDENT)
		return -EBUSY;
	if (!*view.word ||
	    !mc16_payload_length_decode(state, *view.length, &bytes))
		return -EIO;
	if (bytes > MEMCOMP_WB_PAYLOAD_MAX) {
		atomic64_inc(&memcomp_wb.skipped);
		return -E2BIG;
	}
	if (!memcomp_wb_alloc_block(&staged->block))
		return -ENOSPC;

	*staged = (struct memcomp_wb_staged) {
		.payload = *view.word,
		.token = ref->token,
		.bytes = bytes,
		.objcg = view.record ? view.record->objcg :
				      ref->cluster->key->objcg,
		.charge = view.member ? view.member->payload_charge :
			  (ref->cluster->key->objcg ? (u32)bytes : 0),
	};
	*view.flags = (*view.flags & ~MC16_STATE_MASK) | MC16_WRITEBACK;
	mc16_fifo_transition(ref, state, MC16_WRITEBACK);
	return 0;
}

/*
 * Assemble header + payload and write the block.  T is held: the payload
 * cannot move underneath the copy, the block cannot be released, and a
 * fault on this token simply waits.  The staging page is the only allocation
 * and GFP_NOFS keeps it out of the filesystem; every other T user is in
 * process context and the FIFO selector never blocks under T, so a reclaim
 * stack that ends here can still make progress on other pages.
 */
static int memcomp_wb_stage(struct memcomp_wb_staged *staged)
{
	struct page *page;
	void *dst, *src;
	int ret;

	page = alloc_page(GFP_NOFS | __GFP_NOWARN);
	if (!page)
		return -ENOMEM;
	dst = page_address(page) + MEMCOMP_WB_HEADER_SIZE;

	src = zs_map_object(memcomp_pools[0], staged->payload, ZS_MM_RO);
	if (!src) {
		__free_page(page);
		return -EIO;
	}
	memcpy(dst, src, staged->bytes);
	zs_unmap_object(memcomp_pools[0], staged->payload);
	memcomp_wb_fill_block_header(page, staged->token, staged->block,
				     staged->bytes);

	ret = memcomp_wb_bio(staged->block, page, true);
	__free_page(page);
	if (ret)
		atomic64_inc(&memcomp_wb.write_errors);
	return ret;
}

/* Publish MC16_SWAPPED; the block is on the device.  T is held. */
static bool memcomp_wb_settle_locked(struct memcomp_ref *ref,
				     struct memcomp_wb_staged *staged)
{
	struct mc16_view view;
	u64 word;
	u16 length;

	if (!mc16_view_locked(ref, &view) || !mc16_flags_valid(*view.flags) ||
	    mc16_flags_state(*view.flags) != MC16_WRITEBACK ||
	    *view.word != staged->payload ||
	    !mc16_swap_encode(0, staged->block, 0, staged->bytes, false,
			      &word, &length))
		return false;
	*view.word = word;
	*view.length = length;
	*view.flags = (*view.flags & ~MC16_STATE_MASK) | MC16_SWAPPED;
	if (view.member)
		view.member->payload_charge = 0;
	mc16_fifo_transition(ref, MC16_WRITEBACK, MC16_SWAPPED);
	return true;
}

/* Undo a claim: the slot is selectable again, its payload untouched. */
static void memcomp_wb_revert_locked(struct memcomp_ref *ref,
				     struct memcomp_wb_staged *staged)
{
	struct mc16_view view;

	if (mc16_view_locked(ref, &view) && mc16_flags_valid(*view.flags) &&
	    mc16_flags_state(*view.flags) == MC16_WRITEBACK &&
	    *view.word == staged->payload) {
		*view.flags = (*view.flags & ~MC16_STATE_MASK) | MC16_STORED;
		mc16_fifo_transition(ref, MC16_WRITEBACK, MC16_STORED);
	}
	atomic64_inc(&memcomp_wb.reverted);
}

/*
 * Move one payload out.  T is held across claim, I/O and settle, so the slot
 * is never left half-moved: a concurrent reader finds either the zsmalloc
 * payload or the block, never a state with no owner.  @trylock makes the
 * acquisition non-blocking for reclaim stacks; those skip the entry instead.
 */
static int memcomp_wb_drain_one(struct memcomp_lru *fifo, unsigned int *budget,
				bool trylock)
{
	struct memcomp_ref ref;
	struct memcomp_wb_staged staged = { };
	bool claimed = false;
	int ret;

	if (!mc16_fifo_select(fifo, budget, &ref))
		return -ENOENT;

	if (trylock) {
		if (!mutex_trylock(memcomp_lock_of(ref.token))) {
			mc16_ref_put(&ref);
			return -EAGAIN;
		}
	} else {
		mutex_lock(memcomp_lock_of(ref.token));
	}

	/* A page faulted since it became eligible stays in memory. */
	if (mc16_fifo_second_chance_locked(&ref)) {
		ret = -EAGAIN;
		goto unlock;
	}
	ret = memcomp_wb_claim_locked(&ref, &staged);
	if (ret)
		goto unlock;
	claimed = true;

	ret = memcomp_wb_stage(&staged);
	if (!ret && !memcomp_wb_settle_locked(&ref, &staged))
		ret = -EIO;
	if (ret)
		memcomp_wb_revert_locked(&ref, &staged);
unlock:
	mutex_unlock(memcomp_lock_of(ref.token));
	mc16_ref_put(&ref);

	if (ret) {
		if (claimed)
			memcomp_wb_free_block(staged.block);
		return ret;
	}

	/* The slot names the block now; drop the in-memory copy and charge. */
	memcomp_zs_free(0, staged.payload);
	memcomp_objcg_uncharge(staged.objcg, staged.charge);
	atomic64_add(staged.bytes, &memcomp_wb.written_bytes);
	atomic64_inc(&memcomp_wb.written_entries);
	memcomp_debug_long_inc(&memcomp_swapped_entries);
	return 0;
}

static void memcomp_wb_drain(unsigned int limit, bool trylock,
			     unsigned long *written)
{
	unsigned int scanned = 0;
	int nid;

	if (!limit || !memcomp_wb_ready())
		return;

	for_each_node_state(nid, N_MEMORY) {
		struct memcomp_lru *fifo = &memcomp_lrus[nid];

		if (scanned >= limit)
			break;
		if (!atomic_long_read(&fifo->nr_entries))
			continue;
		while (scanned < limit) {
			unsigned int budget = limit - scanned;
			int ret;

			ret = memcomp_wb_drain_one(fifo, &budget, trylock);
			scanned += (limit - scanned) - budget;
			if (ret == 0 && written)
				(*written)++;
			if (ret == -ENOENT)
				break;
			if (ret == -ENOSPC)
				return;
			if (ret == -EBUSY || ret == -EAGAIN || ret == -E2BIG)
				continue;
			if (ret)
				break;
			cond_resched();
		}
	}
}

static bool memcomp_wb_under_pressure(void)
{
	long available = si_mem_available();
	unsigned long total = totalram_pages();

	if (!total)
		return false;
	if (available <= 0)
		return true;
	return (u64)available * 100 <=
	       (u64)total * memcomp_wb_auto_free_pct;
}

static unsigned long memcomp_wb_shrinker_count(struct shrinker *shrinker,
					       struct shrink_control *sc)
{
	unsigned long count = 0;
	int nid;

	if (!memcomp_wb_ready() || !memcomp_wb_auto)
		return SHRINK_EMPTY;
	/*
	 * Only answer reclaim passes that may do I/O and filesystem work: the
	 * backing device can be a loop file and needs the latter to write.
	 */
	if (!(sc->gfp_mask & __GFP_IO) || !(sc->gfp_mask & __GFP_FS))
		return SHRINK_EMPTY;
	if (!memcomp_wb_under_pressure())
		return SHRINK_EMPTY;
	for_each_node_state(nid, N_MEMORY)
		count += atomic_long_read(&memcomp_lrus[nid].nr_entries);
	return count ? count : SHRINK_EMPTY;
}

static unsigned long memcomp_wb_shrinker_scan(struct shrinker *shrinker,
					      struct shrink_control *sc)
{
	unsigned int limit = min_t(unsigned int, sc->nr_to_scan,
				   MEMCOMP_WB_SCAN_MAX);
	unsigned long written = 0;

	if (!limit)
		return SHRINK_STOP;
	memcomp_wb_drain(limit, true, &written);
	sc->nr_scanned = limit;
	if (!written)
		return SHRINK_STOP;
	return written;
}

static void memcomp_wb_fill_region_header(struct page *page, u64 generation)
{
	struct memcomp_wb_region_header *hdr = page_address(page);

	memset(hdr, 0, PAGE_SIZE);
	hdr->magic = MEMCOMP_WB_MAGIC;
	hdr->version = MEMCOMP_WB_VERSION;
	hdr->header_size = MEMCOMP_WB_HEADER_SIZE;
	hdr->nr_blocks = memcomp_wb.nr_blocks;
	hdr->generation = generation;
	hdr->checksum = xxh32(hdr, offsetof(struct memcomp_wb_region_header,
					    checksum), 0);
}

static bool memcomp_wb_page_zero(struct page *page)
{
	unsigned long *words = page_address(page);
	unsigned int i;

	for (i = 0; i < PAGE_SIZE / sizeof(unsigned long); i++)
		if (words[i])
			return false;
	return true;
}

/*
 * Decide whether the region may be formatted.  Ours (magic matches) is
 * always fine; fresh zeroes are fine; anything else is somebody else's
 * data, most likely zram's own writeback, and is refused unless forced.
 */
static bool memcomp_wb_region_is_ours(struct page *page)
{
	struct memcomp_wb_region_header *hdr = page_address(page);

	if (hdr->magic == MEMCOMP_WB_MAGIC &&
	    hdr->version == MEMCOMP_WB_VERSION)
		return true;
	if (memcomp_wb_force)
		return true;
	if (memcomp_wb_page_zero(page))
		return true;
	return false;
}

static void memcomp_wb_format(void)
{
	struct page *page;
	int copy;
	bool ours;

	page = alloc_page(GFP_KERNEL);
	if (!page)
		return;

	ours = false;
	/* A failed read leaves the page untouched: start from zeroes so the
	 * "fresh device" test can never see stale slab contents. */
	memset(page_address(page), 0, PAGE_SIZE);
	if (!memcomp_wb_bio(0, page, false))
		ours = memcomp_wb_region_is_ours(page);
	if (!ours) {
		memset(page_address(page), 0, PAGE_SIZE);
		if (!memcomp_wb_bio(memcomp_wb.nr_blocks - 1, page, false))
			ours = memcomp_wb_page_zero(page);
	}

	if (!ours) {
		__free_page(page);
		WRITE_ONCE(memcomp_wb.refused, true);
		pr_warn("writeback region on %s holds foreign data; refusing (use memcomp.wb_force=1 or memcomp.wb_start_mb=)\n",
			memcomp_wb_path);
		return;
	}

	for (copy = 0; copy < MEMCOMP_WB_RESERVED_BLOCKS; copy++) {
		memcomp_wb_fill_region_header(page, get_jiffies_64());
		if (memcomp_wb_bio(copy, page, true))
			pr_warn("writeback region header write failed on %s\n",
				memcomp_wb_path);
	}
	__free_page(page);
}

static void memcomp_wb_try_open_locked(void)
{
	struct block_device *bdev;
	u64 bytes, region_bytes, start_bytes;
	unsigned int blocks;
	unsigned long *bitmap;
	int ret;

	if (memcomp_wb_ready() || READ_ONCE(memcomp_wb.refused))
		return;

	bdev = blkdev_get_by_path(memcomp_wb_path,
				  BLK_OPEN_READ | BLK_OPEN_WRITE,
				  &memcomp_wb);
	if (IS_ERR(bdev)) {
		ret = PTR_ERR(bdev);
		if (ret != -ENOENT && ret != -ENODEV)
			pr_info("writeback device %s unavailable: %d\n",
				memcomp_wb_path, ret);
		return;
	}

	bytes = (u64)bdev_nr_bytes(bdev);
	region_bytes = (u64)memcomp_wb_region_mb << 20;
	if (bytes < region_bytes + (2ULL << 20)) {
		pr_warn("writeback device %s too small: %llu bytes\n",
			memcomp_wb_path, bytes);
		goto err_put;
	}
	if (memcomp_wb_start_mb >= 0)
		start_bytes = (u64)memcomp_wb_start_mb << 20;
	else
		start_bytes = bytes - region_bytes;
	if (start_bytes + region_bytes > bytes) {
		pr_warn("writeback region does not fit on %s\n",
			memcomp_wb_path);
		goto err_put;
	}
	blocks = (unsigned int)(region_bytes >> PAGE_SHIFT);
	if (blocks < MEMCOMP_WB_MIN_BLOCKS) {
		pr_warn("writeback region too small\n");
		goto err_put;
	}

	bitmap = bitmap_zalloc(blocks, GFP_KERNEL);
	if (!bitmap)
		goto err_put;

	memcomp_wb.bdev = bdev;
	memcomp_wb.start_sector = start_bytes >> SECTOR_SHIFT;
	memcomp_wb.nr_blocks = blocks;
	memcomp_wb.bitmap = bitmap;
	__set_bit(0, bitmap);
	__set_bit(1, bitmap);

	/*
	 * Format before publishing: a region that turns out to be somebody
	 * else's must not have had a single block written into it.  While
	 * !ready nothing allocates from the bitmap, and the format I/Os only
	 * need @bdev.
	 */
	memcomp_wb_format();
	if (READ_ONCE(memcomp_wb.refused))
		goto err_free;

	atomic64_set(&memcomp_wb.blocks_used, MEMCOMP_WB_RESERVED_BLOCKS);
	WRITE_ONCE(memcomp_wb.ready, true);
	pr_info("writeback ready: %s region %u MiB at %llu MiB, %u blocks\n",
		memcomp_wb_path, memcomp_wb_region_mb,
		start_bytes >> 20, blocks);
	return;

err_free:
	bitmap_free(bitmap);
	memcomp_wb.bitmap = NULL;
	memcomp_wb.bdev = NULL;
err_put:
	blkdev_put(bdev, &memcomp_wb);
}

static void memcomp_wb_try_open(void)
{
	mutex_lock(&memcomp_wb.trigger_lock);
	memcomp_wb_try_open_locked();
	mutex_unlock(&memcomp_wb.trigger_lock);
}

static void memcomp_wb_probe_workfn(struct work_struct *work)
{
	if (!memcomp_wb_ready() && !READ_ONCE(memcomp_wb.refused))
		memcomp_wb_try_open();
	if (!memcomp_wb_ready() && !READ_ONCE(memcomp_wb.refused))
		schedule_delayed_work(&memcomp_wb.probe_work,
				      msecs_to_jiffies(MEMCOMP_WB_PROBE_MS));
}

static ssize_t memcomp_wb_show(char *buf)
{
	bool ready = READ_ONCE(memcomp_wb.ready);
	const char *state;

	if (ready)
		state = "ready";
	else if (READ_ONCE(memcomp_wb.refused))
		state = "refused";
	else
		state = "unavailable";

	return sysfs_emit(buf,
			  "device %s\n"
			  "state %s\n"
			  "region_start_mb %llu\n"
			  "region_blocks %llu\n"
			  "blocks_used %llu\n"
			  "written_bytes %llu\n"
			  "written_entries %llu\n"
			  "read_io %llu\n"
			  "read_errors %llu\n"
			  "write_errors %llu\n"
			  "skipped %llu\n"
			  "reverted %llu\n"
			  "no_space %llu\n"
			  "auto %u\n"
			  "inflight %d\n",
			  memcomp_wb_path, state,
			  ready ? (memcomp_wb.start_sector << SECTOR_SHIFT) >> 20 : 0,
			  ready ? memcomp_wb.nr_blocks : 0,
			  (u64)atomic64_read(&memcomp_wb.blocks_used),
			  (u64)atomic64_read(&memcomp_wb.written_bytes),
			  (u64)atomic64_read(&memcomp_wb.written_entries),
			  (u64)atomic64_read(&memcomp_wb.read_io),
			  (u64)atomic64_read(&memcomp_wb.read_errors),
			  (u64)atomic64_read(&memcomp_wb.write_errors),
			  (u64)atomic64_read(&memcomp_wb.skipped),
			  (u64)atomic64_read(&memcomp_wb.reverted),
			  (u64)atomic64_read(&memcomp_wb.no_space),
			  memcomp_wb_auto,
			  atomic_read(&memcomp_wb.inflight));
}

static ssize_t memcomp_wb_store(const char *buf, size_t count)
{
	unsigned long written = 0;
	unsigned int nr;

	if (kstrtouint(buf, 0, &nr))
		return -EINVAL;
	if (!memcomp_wb_ready())
		memcomp_wb_try_open();
	if (!memcomp_wb_ready())
		return -ENODEV;
	if (nr > MEMCOMP_WB_TRIGGER_MAX)
		nr = MEMCOMP_WB_TRIGGER_MAX;

	mutex_lock(&memcomp_wb.trigger_lock);
	memcomp_wb_drain(nr, false, &written);
	mutex_unlock(&memcomp_wb.trigger_lock);
	return count;
}

static ssize_t writeback_show(struct kobject *kobj, struct kobj_attribute *attr,
			      char *buf)
{
	return memcomp_wb_show(buf);
}

static ssize_t writeback_store(struct kobject *kobj,
			       struct kobj_attribute *attr, const char *buf,
			       size_t count)
{
	return memcomp_wb_store(buf, count);
}
static struct kobj_attribute writeback_attr = __ATTR_RW(writeback);

/* Wired from memcomp_start() once pools and compressor contexts exist. */
static void memcomp_wb_init(void)
{
	spin_lock_init(&memcomp_wb.bitmap_lock);
	mutex_init(&memcomp_wb.trigger_lock);
	atomic_set(&memcomp_wb.inflight, 0);
	INIT_DELAYED_WORK(&memcomp_wb.probe_work, memcomp_wb_probe_workfn);

	memcomp_wb.shrinker = &memcomp_wb.shrinker_storage;
	memcomp_wb.shrinker->flags = SHRINKER_NONSLAB;
	memcomp_wb.shrinker->count_objects = memcomp_wb_shrinker_count;
	memcomp_wb.shrinker->scan_objects = memcomp_wb_shrinker_scan;
	if (register_shrinker(memcomp_wb.shrinker, "memcomp-wb")) {
		pr_warn("writeback shrinker registration failed\n");
		memcomp_wb.shrinker = NULL;
	}
	schedule_delayed_work(&memcomp_wb.probe_work,
			      msecs_to_jiffies(1000));
}

#else /* !IS_ENABLED(CONFIG_BLOCK) */

/*
 * Without the block layer a payload can never leave memory, so MC16_SWAPPED
 * cannot be produced.  Keep the call sites building and inert.
 */
static void memcomp_wb_slot_put(swp_entry_t swap)
{
}

static int memcomp_wb_read_page(u32 token, u64 word, u32 bytes,
				struct page *page)
{
	return -EOPNOTSUPP;
}

static void memcomp_wb_init(void)
{
}

static ssize_t memcomp_wb_show(char *buf)
{
	return sysfs_emit(buf, "state disabled\n");
}

static ssize_t memcomp_wb_store(const char *buf, size_t count)
{
	return -EOPNOTSUPP;
}

static ssize_t writeback_show(struct kobject *kobj, struct kobj_attribute *attr,
			      char *buf)
{
	return memcomp_wb_show(buf);
}

static ssize_t writeback_store(struct kobject *kobj,
			       struct kobj_attribute *attr, const char *buf,
			       size_t count)
{
	return memcomp_wb_store(buf, count);
}
static struct kobj_attribute writeback_attr = __ATTR_RW(writeback);

#endif /* CONFIG_BLOCK */

#endif /* _MM_MEMCOMP_WRITEBACK_H */
