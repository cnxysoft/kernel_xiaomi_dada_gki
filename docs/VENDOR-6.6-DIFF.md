# Vendor 6.6.144 memcomp Parity Diff: A4 (`0011`) & A2 (`0012`)

> Branch: `fix/memcomp-a4-a2` (off `origin/main@c09685f`).  
> Semantic upstream baseline: `nakixii/memcomp` (`memcomp-v1-rfc`, `patches/v1/v1-0003-mm-memcomp-compress-reclaimed-anonymous-pages-in-mem.patch`).  
> Target vendor tree: `3aTup0k/android_kernel_qcom_sm8750` (`lineage-23.2`, Linux 6.6.144).

---

## 0. Summary

| Parity ID | Patch | Target Function / Vendor Line | Severity & Practical Reachability |
| --- | --- | --- | --- |
| **A4** | `0011-mm-memcomp-release-stored-folios-on-sync-path.patch` | `shrink_folio_list()` (`mm/vmscan.c:2220-2222`, post-0003/0007 line `2544-2546`) | **High-impact real bug on software `zstd`**: `memcomp_async_init()` requests `CRYPTO_ALG_ASYNC`, so software `zstd` leaves `memcomp_async_pool.tfm == NULL` and **100% of anon evictions** take the synchronous path, hitting `!mapping -> goto keep_locked -> memcomp_finish_fail()` with `nr_reclaimed == 0`. |
| **A2** | `0012-mm-memcomp-retry-dirty-swapcache-folios.patch` | `shrink_folio_list()` (`mm/vmscan.c:1975`, post-0003/0007 line `2231`) | **Coexistence correctness / efficiency parity**: `memcomp_folio_dirty()` (`0001:3154`) had zero callers; folios swapped to `zram0` (e.g. after `0007` incompressible fallback) that were faulted back and overwritten with compressible data stayed stuck in swapcache and bypassed memcomp on subsequent reclaims. |

---

## 1. A4 (`0011`): Release Stored Folios on Synchronous Reclaim Path

### 1.1 Root Cause & Software-`zstd` Impact (Source-Verified)

1. In `0001` (`mm/memcomp.c:3517-3520`), `memcomp_async_init()` allocates the async batch pool strictly with `CRYPTO_ALG_ASYNC`:
   ```c
   tfm = crypto_alloc_acomp(compressor, CRYPTO_ALG_ASYNC,
                            CRYPTO_ALG_ASYNC | CRYPTO_NOLOAD);
   if (IS_ERR(tfm))
       return;
   ```
   On SM8750 and QEMU with software `zstd`, `memcomp_async_pool.tfm` stays `NULL`. Consequently, `memcomp_may_defer()` returns `false` on **every** anonymous folio (not just large folios `> MEMCOMP_ASYNC_PAGES` or contended async pools).
2. In `shrink_folio_list()` (`0003`), synchronous storage runs `memcomp_store_after_unmap(folio, &memcomp_ctx)` → sets `memcomp_stored = true`, clears `PG_dirty`, and consumes/NULLs `memcomp_ctx` inside `__memcomp_store_after_unmap()`.
3. Execution then reaches vendor `mm/vmscan.c:2219-2222`:
   ```c
   } else if (!mapping || !__remove_mapping(mapping, folio, true,
                                            sc->target_mem_cgroup))
       goto keep_locked;
   ```
   Because a memcomp-compressed anonymous folio is never inserted into swapcache (`folio_mapping(folio) == NULL` is enforced by `memcomp_reserve_eligible()`), `!mapping` is **unconditionally true**.
4. Without A4, **100% of synchronous memcomp stores** jump to `keep_locked:`, where `0003` executes:
   - `memcomp_finish_fail(folio, nr_pages)` → increments `memcomp_anon_finish_fail_pages` and calls `mc16_invalidate_folio(folio)` (detaching the owner **without** `folio_ref_freeze(folio, 1)` speculative-pin rejection);
   - unlocks the folio and adds it to `ret_folios` instead of freeing it through `free_it:`;
   - **never increments `nr_reclaimed`** in `shrink_folio_list()`, forcing `kswapd`/direct reclaim/`MADV_PAGEOUT` to see `nr_reclaimed == 0` for synchronously compressed anonymous pages and bounce every folio back through `move_folios_to_lru()`.

### 1.2 Minimal Change & Safety Invariants

Mirror upstream `v1-0003` `mm/vmscan.c` hunk `@@ -1472,8 +1734,16 @@`:

- **Non-memcomp folios with `mapping == NULL`** (e.g., truncated file folios): `mc16_release_folio()` (`0001:6292`) immediately checks `if (!folio_test_locked(folio) || !folio_memcomp_reserved(folio)) return false;`, preserving the exact `goto keep_locked;` path.
- **Memcomp-stored folios (`mapping == NULL`, `memcomp_stored == true`)**: `memcomp_release_folio(folio)` freezes `folio` at refcount `0` (rejecting concurrent speculative pins), detaches owner state, clears `folio->swap.val = 0`, and returns `true`, allowing `shrink_folio_list()` to fall through to `folio_unlock(folio); free_it:` (`nr_reclaimed += nr_pages`, `destroy_large_folio()` for large folios or `list_add(&folio->lru, &free_folios)` for order-0).
- **No `memcomp_ctx` leak**: `__memcomp_store_after_unmap()` (`0001:3229-3234`) unconditionally puts and NULLs `*ctxp` before returning.
- **Pin failure fallback**: if `memcomp_release_folio(folio)` returns `false` (e.g., transient pin), control still jumps to `keep_locked:` where `memcomp_finish_fail()` cleans up `memcomp_stored`.

### 1.3 Verified `git apply --check` Hunk Shape (`0011`)

```diff
--- a/mm/vmscan.c
+++ b/mm/vmscan.c
@@ -2541,8 +2541,16 @@
 			count_vm_events(PGLAZYFREED, nr_pages);
 			count_memcg_folio_events(folio, PGLAZYFREED, nr_pages);
 		} else if (!mapping || !__remove_mapping(mapping, folio, true,
+#ifdef CONFIG_MEMCOMP
+							 sc->target_mem_cgroup)) {
+			if (mapping || !memcomp_release_folio(folio))
+#else
 							 sc->target_mem_cgroup))
+#endif
 			goto keep_locked;
+#ifdef CONFIG_MEMCOMP
+		}
+#endif
 
 		folio_unlock(folio);
 free_it:
```

---

## 2. A2 (`0012`): Re-compress Dirty Swapcache Anonymous Folios

### 2.1 Root Cause

1. `0001` defines `memcomp_folio_dirty(struct folio *folio)` (`mm/memcomp.c:3154`), which checks `folio_test_dirty(folio)` and performs a non-destructive `rmap_walk()` to detect dirty PTEs/PMDs on a locked anonymous folio, yet `0003` never wired any caller.
2. In `memcomp + zram0` coexistence (especially after `0007`), an incompressible folio is skipped by memcomp and swapped to `zram0`. If the task faults that page back in (remaining in swapcache) and overwrites it with new compressible content, `folio_test_swapcache(folio)` remains `true` on the next reclaim pass, so `if (!folio_test_swapcache(folio) && memcomp_available() ...)` skips memcomp permanently.

### 2.2 Minimal Change & Safety Invariants

Mirror upstream `v1-0003` `mm/vmscan.c` hunk `@@ -1233,9 +1318,108 @@`:

- Placed inside `if (folio_test_anon(folio) && folio_test_swapbacked(folio))` immediately before `if (!folio_test_swapcache(folio) && memcomp_available() ...)`.
- `folio` is already locked here (`folio_trylock` succeeded at loop entry); `!folio_test_writeback(folio)` avoids interfering with in-flight swap writeback.
- Vendor 6.6 `folio_free_swap(folio)` (`mm/swapfile.c:1901`) checks `folio_swapcache_freeable(folio)` (locked, swapcache, `!writeback`, `!pm_suspended_storage()`) and `folio_swapped(folio)`:
  - If another process still holds a swap PTE (`folio_swapped(folio)`), it returns `false` and leaves the folio safely in swapcache.
  - Otherwise it calls `delete_from_swap_cache(folio)` + `folio_set_dirty(folio)`, clearing `PG_swapcache` so the immediately following `if (!folio_test_swapcache(folio) && memcomp_available() ...)` branch evaluates `memcomp_folio_incompressible()` (which sees the content hash changed and clears the mark) and attempts fresh memcomp compression.

### 2.3 Verified `git apply --check` Hunk Shape (`0012`)

Trailing context intentionally stops at `(sc->gfp_mask & __GFP_IO) &&` (identical both with and without `0007`), so `0012` applies cleanly regardless of whether `0007` is skipped:

```diff
--- a/mm/vmscan.c
+++ b/mm/vmscan.c
@@ -2229,5 +2229,10 @@
 		 */
 		if (folio_test_anon(folio) && folio_test_swapbacked(folio)) {
 #ifdef CONFIG_MEMCOMP
+			/* New dirty contents must get another compression attempt. */
+			if (memcomp_available() && folio_test_swapcache(folio) &&
+			    !folio_test_writeback(folio) &&
+			    memcomp_folio_dirty(folio))
+				folio_free_swap(folio);
 			if (!folio_test_swapcache(folio) && memcomp_available() &&
 			    (sc->gfp_mask & __GFP_IO) &&
```

---

## 3. Local `git apply --check` Verification Matrix

Tested against pristine `3aTup0k/android_kernel_qcom_sm8750@lineage-23.2` `mm/vmscan.c`:

| Subset Applied | Result |
| --- | --- |
| `0003 + 0007 + 0009 + 0011` | `git apply --check` PASS (0 fuzz) |
| `0003 + 0007 + 0009 + 0012` | `git apply --check` PASS (0 fuzz) |
| `0003 + 0009 + 0011 + 0012` (`0007` skipped) | `git apply --check` PASS (0 fuzz) |
| `0003 + 0007 + 0009 + 0011 + 0012` | `git apply --check` PASS (0 fuzz) |

---

## 4. `scripts/35_apply_memcomp.sh` Guard Specification

1. **Dependency skip when `0003` is skipped**: extend the `0003` dependency case from `0007-*|0009-*` to `0007-*|0009-*|0011-*|0012-*`.
2. **Post-apply structural guards** (scoped strictly to `shrink_folio_list()` so `memcomp_store_deferred()`'s existing `memcomp_release_folio()` call cannot falsely satisfy A4):
   ```bash
   if [ "${LIMIT_N}" -ge 11 ] && ! skipped 0011 && ! skipped 0003; then
       shrink_fn="$(sed -n '/^static unsigned int shrink_folio_list(/,/^}/p' "${KDIR}/mm/vmscan.c")"
       printf '%s\n' "${shrink_fn}" \
           | grep -A4 -F '!__remove_mapping(mapping, folio, true,' \
           | grep -qF 'if (mapping || !memcomp_release_folio(folio))' \
           || die "the sync-path release hook (0011/A4) missing from shrink_folio_list()"
   fi

   if [ "${LIMIT_N}" -ge 12 ] && ! skipped 0012 && ! skipped 0003; then
       shrink_fn="$(sed -n '/^static unsigned int shrink_folio_list(/,/^}/p' "${KDIR}/mm/vmscan.c")"
       printf '%s\n' "${shrink_fn}" | grep -qF 'memcomp_folio_dirty(folio)' \
           || die "the dirty swapcache hook (0012/A2) missing from shrink_folio_list()"
       printf '%s\n' "${shrink_fn}" \
           | awk '/memcomp_folio_dirty\(folio\)/ { dirty = NR }
                  /if \(!folio_test_swapcache\(folio\) && memcomp_available\(\)/ { reserve = NR }
                  END { exit !(dirty && reserve && dirty < reserve) }' \
           || die "the dirty swapcache hook (0012/A2) is not placed before memcomp reserve"
   fi
   ```

---

## 5. Discriminating Verification Arm Designs

### 5.1 A4 (`0011`) Discriminating Arm (`full` vs `use_memcomp_patch_skip=0011`)

- **Setup**: software `zstd` (already the default in QEMU/device, where `memcomp_async_pool.tfm == NULL` guarantees 100% synchronous store path), allocate 1024 compressible anonymous pages (`4 MiB`), sample `/proc/vmstat` (`pgsteal_direct`, `pgsteal_anon`) and `/sys/kernel/mm/memcomp/stat` (+ `anon_finish_fail_pages` if `CONFIG_MEMCOMP_DEBUG_STATS=y`), then invoke `madvise(base, 4 MiB, MADV_PAGEOUT)`.
- **Expected discrimination**:
  - **Skip `0011`**: `stored_pages` increases by `~1024`, yet `shrink_folio_list()` returns `nr_reclaimed == 0` on every sync-stored page (`delta(pgsteal_direct) == 0` / `delta(pgsteal_anon) == 0`; `anon_finish_fail_pages += ~1024`), and pages only free lazily on `move_folios_to_lru()`.
  - **With `0011`**: `stored_pages` increases by `~1024`, `memcomp_release_folio()` succeeds on every page → `free_it:` runs directly → `delta(pgsteal_direct) >= ~1024` (and `anon_finish_fail_pages == 0`).
- **Secondary integrity check**: fault all 1024 pages back and verify every byte matches the original pattern, with 0 kernel `WARNING`/`BUG`.

### 5.2 A2 (`0012`) Discriminating Arm (`full` vs `use_memcomp_patch_skip=0012`)

- **Setup** (`memcomp + zram0` coexistence, `swapon /dev/zram0`):
  1. Allocate 512 anonymous pages (`2 MiB`), fill with incompressible PRNG data, call `MADV_PAGEOUT` twice (pass 1 marks incompressible in memcomp, pass 2 falls back via `0007` to `zram0`; verify `zram0` `orig_data_size` increases by `~2 MiB` and `memcomp` `stored_pages` delta `~0`).
  2. Read-fault all 512 pages first (loading them into swapcache cleanly via `do_swap_page()` without dropping swapcache), or keep a shared child reference briefly across read-fault and exit the child so the parent holds a writable/reusable swapcache folio (`folio_test_swapcache(folio) == true`), then overwrite all 512 pages with the 64-byte repeating compressible template (marking PTEs dirty while `folio_test_swapcache(folio)` stays `true`).
  3. Sample `memcomp/stat` and `zram0/mm_stat`, then invoke `MADV_PAGEOUT` on the 512 pages.
- **Expected discrimination**:
  - **Skip `0012`**: `folio_test_swapcache(folio)` stays `true` → memcomp is bypassed → pages are written back to `zram0` (`memcomp` `stored_pages` delta `~0`, `zram0` `orig_data_size` stays `~2 MiB`).
  - **With `0012`**: `memcomp_folio_dirty(folio)` detects dirty PTEs → `folio_free_swap(folio)` clears swapcache and frees `zram0` slots → `memcomp_folio_incompressible()` detects hash change and clears the incompressible mark → memcomp compresses all 512 pages (`memcomp` `stored_pages` delta `~512`, `zram0` `orig_data_size` drops by `~2 MiB`).
- **Integrity check**: read all 512 pages back and verify exact compressible pattern match, 0 kernel `WARNING`/`BUG`.
