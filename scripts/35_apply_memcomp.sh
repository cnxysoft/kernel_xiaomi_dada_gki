#!/usr/bin/env bash
# Integrate memcomp (in-memory compression of anonymous memory) into the tree.
#
# memcomp compresses anonymous pages into zsmalloc and leaves the compressed
# page described by a swap entry in the PTE, so it replaces the zram+lz4kd
# stack instead of adding to it.  The patches in patches/memcomp/ are the
# 6.6 port derived from walunt236/oppo_oplus_realme_sm8750 (branch
# memcomp-6.6), three-way merged against this vendor tree; see
# docs/MEMCOMP-6.6-BACKPORT.md.
#
# MEMCOMP=true enables it.  Plain memcomp is mutually exclusive with USE_LZ4KD
# and VENDOR_ZRAM_BUILTIN: it replaces the zram stack, and its Kconfig requires
# !ZSWAP.  MEMCOMP=true MEMCOMP_WITH_ZRAM=true is the coexistence variant: the
# memcomp code is still applied, but the configuration keeps a built-in zram so
# the vendor userspace still finds /dev/zram0 (see
# config/vendor-memcomp-zram.config and docs/MEMCOMP-6.6-BACKPORT.md).
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
source "${HERE}/lib.sh"

WORK="${WORK:?WORK is not set}"
KDIR="${WORK}/common"
REPO_ROOT="$(cd "${HERE}/.." && pwd)"

MEMCOMP="${MEMCOMP:-false}"
PATCH_DIR="${MEMCOMP_PATCH_DIR:-${REPO_ROOT}/patches/memcomp}"

[ -d "${KDIR}/mm" ] || die "expected the kernel tree at ${KDIR}"

if [ "${MEMCOMP}" != "true" ]; then
	log "memcomp disabled"
	exit 0
fi

# The zram stack and memcomp describe compressed pages with the same swap entry
# space.  Plain memcomp therefore hard-depends on "!ZSWAP" and the default
# fragment turns zram off; building both is a configuration error, not a merge
# to attempt.  MEMCOMP_WITH_ZRAM=true is the one deliberate exception: memcomp
# keeps its own swap entry type above MAX_SWAPFILES and a built-in zram keeps
# providing /dev/zram0, which the vendor userspace requires (without zram0
# Android hangs before adbd even on a kernel with no other backend).
if [ "${MEMCOMP_WITH_ZRAM:-false}" = "true" ]; then
	[ "${USE_LZ4KD:-false}" = "true" ] \
		|| die "MEMCOMP_WITH_ZRAM=true needs USE_LZ4KD=true: the coexistence fragment keeps CONFIG_ZRAM_DEF_COMP_LZ4KD"
	log "memcomp coexistence variant: built-in zram stays enabled"
elif [ "${USE_LZ4KD:-true}" = "true" ]; then
	die "MEMCOMP=true conflicts with USE_LZ4KD=true: set USE_LZ4KD=false (memcomp replaces zram+lz4kd), or MEMCOMP_WITH_ZRAM=true for the coexistence variant"
fi
if [ "${VENDOR_ZRAM_BUILTIN:-false}" = "true" ]; then
	die "MEMCOMP=true conflicts with VENDOR_ZRAM_BUILTIN=true (memcomp replaces zram)"
fi
if grep -q '^CONFIG_ZRAM=y' "${KDIR}/arch/arm64/configs/gki_defconfig"; then
	log "note: gki_defconfig still enables ZRAM, config/vendor-memcomp.config turns it off"
fi

if [ "${MEMCOMP_CONTROL:-false}" = "true" ]; then
	# Diagnostic build: the configuration fragment is applied by 50_config.sh,
	# but the code series is deliberately left out, so the image has neither
	# memcomp nor zram/zswap as an anonymous-swap backend.  It only exists to
	# find out whether a boot hang comes from the memcomp code or from the
	# surrounding configuration (LRU_GEN, zsmalloc chain size, ...).
	log "memcomp control build: the code series is skipped on purpose"
	exit 0
fi

[ -d "${PATCH_DIR}" ] || die "the memcomp patch series not found: ${PATCH_DIR}"

PATCHES=()
while IFS= read -r p; do
	PATCHES+=("${p}")
done < <(find "${PATCH_DIR}" -maxdepth 1 -name '[0-9][0-9][0-9][0-9]-*.patch' | sort)
[ "${#PATCHES[@]}" -gt 0 ] || die "no patches found in ${PATCH_DIR}"

log "memcomp series: ${#PATCHES[@]} patches from ${PATCH_DIR}"

# Diagnostic only: apply just the first N patches of the series, so a boot hang
# can be bisected to a part of the series instead of the whole backport.
if [ -n "${MEMCOMP_PATCH_LIMIT:-}" ]; then
	LIMITED=()
	for p in "${PATCHES[@]}"; do
		n="$(basename "${p}")"
		n="${n%%-*}"
		if [ "$((10#${n}))" -le "$((10#${MEMCOMP_PATCH_LIMIT}))" ]; then
			LIMITED+=("${p}")
		fi
	done
	[ "${#LIMITED[@]}" -gt 0 ] || die "MEMCOMP_PATCH_LIMIT=${MEMCOMP_PATCH_LIMIT} selects no patch"
	PATCHES=("${LIMITED[@]}")
	log "diagnostic: patch limit ${MEMCOMP_PATCH_LIMIT}, ${#PATCHES[@]} patches selected"
fi

# Diagnostic only: apply the whole series except the listed patches (comma
# separated 4-digit numbers, e.g. "0006").  The prefixes above cannot compile on
# their own because the later patches fill in symbols the core calls, so a
# "series minus one patch" build is the practical bisect axis.
MEMCOMP_SKIPPED=()
if [ -n "${MEMCOMP_PATCH_SKIP:-}" ]; then
	KEPT=()
	for p in "${PATCHES[@]}"; do
		n="$(basename "${p}")"
		n="${n%%-*}"
		if [[ ",${MEMCOMP_PATCH_SKIP}," == *",${n},"* ]]; then
			MEMCOMP_SKIPPED+=("${n}")
			log "diagnostic: skipping ${p##*/}"
			continue
		fi
		KEPT+=("${p}")
	done
	[ "${#KEPT[@]}" -gt 0 ] || die "MEMCOMP_PATCH_SKIP=${MEMCOMP_PATCH_SKIP} skips every patch"
	PATCHES=("${KEPT[@]}")
fi

# 0007, 0009, 0011, and 0012 all touch mm/vmscan.c on top of code or includes
# 0003 adds, so a diagnostic subset that leaves 0003 out (MEMCOMP_PATCH_SKIP=0003)
# cannot carry any of them.  0008 edits the zap branch 0004 adds, and 0010 hooks
# migrate_folio_extra() through the <linux/memcomp.h> include 0004 adds to
# mm/migrate.c.
if ! printf '%s\n' "${PATCHES[@]}" | grep -q '/0003-'; then
	KEPT=()
	for p in "${PATCHES[@]}"; do
		case "${p##*/}" in
		0007-*|0009-*|0011-*|0012-*) log "diagnostic: skipping ${p##*/} (it patches code 0003 adds)" ;;
		*) KEPT+=("${p}") ;;
		esac
	done
	PATCHES=("${KEPT[@]}")
fi
if ! printf '%s\n' "${PATCHES[@]}" | grep -q '/0004-'; then
	KEPT=()
	for p in "${PATCHES[@]}"; do
		case "${p##*/}" in
		0008-*) log "diagnostic: skipping ${p##*/} (it patches code 0004 adds)" ;;
		0010-*) log "diagnostic: skipping ${p##*/} (it needs the include 0004 adds)" ;;
		*) KEPT+=("${p}") ;;
		esac
	done
	PATCHES=("${KEPT[@]}")
fi
# The parity fixes on top of the port carry the same kind of soft dependency:
# 0013 retries the memcomp store from shmem_writepage(), which only has the
# try_memcomp/try_swap labels and the memcomp_attempted flag once 0005 is in;
# 0015 extends the reserve branch 0007 rewrote on top of 0003 (a missing 0003
# drops 0007 first and therefore 0015 through the check below); 0016 needs
# is_memcomp_entry() from 0002.  0014 (UFFDIO_MOVE PageAnonExclusive) touches
# no memcomp code and survives any subset of the port.
if ! printf '%s\n' "${PATCHES[@]}" | grep -q '/0005-'; then
	KEPT=()
	for p in "${PATCHES[@]}"; do
		case "${p##*/}" in
		0013-*) log "diagnostic: skipping ${p##*/} (it patches the shmem code 0005 adds)" ;;
		*) KEPT+=("${p}") ;;
		esac
	done
	PATCHES=("${KEPT[@]}")
fi
if ! printf '%s\n' "${PATCHES[@]}" | grep -q '/0007-'; then
	KEPT=()
	for p in "${PATCHES[@]}"; do
		case "${p##*/}" in
		0015-*) log "diagnostic: skipping ${p##*/} (it patches the reserve branch 0007 rewrites)" ;;
		*) KEPT+=("${p}") ;;
		esac
	done
	PATCHES=("${KEPT[@]}")
fi
if ! printf '%s\n' "${PATCHES[@]}" | grep -q '/0002-'; then
	KEPT=()
	for p in "${PATCHES[@]}"; do
		case "${p##*/}" in
		0016-*) log "diagnostic: skipping ${p##*/} (it needs is_memcomp_entry() from 0002)" ;;
		*) KEPT+=("${p}") ;;
		esac
	done
	PATCHES=("${KEPT[@]}")
fi
[ "${#PATCHES[@]}" -gt 0 ] || die "no patch left after dropping the patches that depend on a skipped one"

# mm/memcomp/ is a new directory: git apply creates the missing directories,
# plain patch(1) does not.  The fetched tree is a git clone, so prefer git
# apply and fall back to mkdir + patch for a non-git source tree.
if git -C "${KDIR}" rev-parse --git-dir >/dev/null 2>&1; then
	APPLY=(git -C "${KDIR}" apply -p1 --whitespace=nowarn)
	APPLY_CHECK=(git -C "${KDIR}" apply -p1 --check --whitespace=nowarn)
else
	log "the source tree is not a git clone, using patch(1)"
	mkdir -p "${KDIR}/mm/memcomp/tests"
	APPLY=(patch -p1 -d "${KDIR}" --no-backup-if-mismatch -F 3)
	APPLY_CHECK=(patch -p1 --dry-run -d "${KDIR}" -F 3)
fi

# Check and apply one patch at a time.  A later patch may edit code that an
# earlier patch of the series added (0007 extends the memcomp branch in
# shrink_folio_list() that 0003 introduces, 0008 the zap branch 0004
# introduces, 0009 calls into the include 0003 adds), so checking the whole
# series against the pristine tree before applying any of it would reject
# those patches.
for p in "${PATCHES[@]}"; do
	log "checking ${p##*/}"
	"${APPLY_CHECK[@]}" <"${p}" \
		|| die "${p##*/} does not apply: the tree is not the expected vendor 6.6.144 base"
	log "applying ${p##*/}"
	"${APPLY[@]}" <"${p}" || die "cannot apply ${p##*/}"
done

# Sanity: the core, the Kconfig entry, the swap entry type and the build hook
# all have to be in place, otherwise the follow-up build produces a kernel
# without memcomp (or fails late in the build with a confusing error).
for f in mm/memcomp.c include/linux/memcomp.h mm/memcomp_rmap.h \
	mm/memcomp/anon_folio.h mm/memcomp/format.h; do
	require_file "${KDIR}/${f}" "the memcomp source ${f}"
done
grep -qF 'config MEMCOMP' "${KDIR}/mm/Kconfig" || die "config MEMCOMP missing from mm/Kconfig"
if [ "${MEMCOMP_WITH_ZRAM:-false}" = "true" ]; then
	# The series' mm/Kconfig must allow ZRAM=y in this variant; if it still
	# says ZRAM=n, kconfig would silently drop MEMCOMP and the build would
	# not be the coexistence variant at all.
	if sed -n '/^config MEMCOMP$/,/^config /p' "${KDIR}/mm/Kconfig" | grep -q 'ZRAM=n'; then
		die "the applied memcomp Kconfig still requires ZRAM=n: patches/memcomp/0001 is the plain variant, not the coexistence one"
	fi
	log "memcomp Kconfig permits CONFIG_ZRAM=y (coexistence variant)"
fi
grep -qF 'obj-$(CONFIG_MEMCOMP)' "${KDIR}/mm/Makefile" || die "mm/memcomp.o missing from mm/Makefile"
NHEADERS="$(find "${KDIR}/mm/memcomp" -maxdepth 1 -name '*.h' | wc -l | tr -d ' ')"
[ "${NHEADERS}" -ge 27 ] || die "expected 27 memcomp headers, found ${NHEADERS}"

# A bisect build only carries part of the series, so the checks that belong to
# the later patches are gated on the limit (default: the whole series).
LIMIT_N="${MEMCOMP_PATCH_LIMIT:-99}"
skip_checks=",${MEMCOMP_PATCH_SKIP:-},"
skipped() { [[ "${skip_checks}" == *",$1,"* ]]; }
if [ "${LIMIT_N}" -ge 2 ] && ! skipped 0002; then
	grep -qF 'SWP_MEMCOMP' "${KDIR}/include/linux/swap.h" || die "SWP_MEMCOMP missing from include/linux/swap.h"
	grep -qF 'is_memcomp_entry' "${KDIR}/include/linux/swapops.h" || die "is_memcomp_entry missing from include/linux/swapops.h"
	grep -qF 'is_memcomp_entry' "${KDIR}/mm/swapfile.c" || die "memcomp handling missing from mm/swapfile.c"
fi
if [ "${LIMIT_N}" -ge 3 ] && ! skipped 0003; then
	grep -qF 'memcomp_available' "${KDIR}/mm/vmscan.c" || die "memcomp hook missing from mm/vmscan.c"
fi
if [ "${LIMIT_N}" -ge 4 ] && ! skipped 0004; then
	grep -qF 'is_memcomp_entry' "${KDIR}/mm/memory.c" || die "memcomp handling missing from mm/memory.c"
fi
if [ "${LIMIT_N}" -ge 8 ] && ! skipped 0008 && ! skipped 0004; then
	# The guard has to sit inside the memcomp branch; grep from the batch call
	# down so the guard of the swap branch next to it cannot satisfy this.
	grep -A3 -F 'nr = memcomp_pte_batch(pte, max_nr);' "${KDIR}/mm/memory.c" \
		| grep -qF 'should_zap_cows' || die "the zap COW guard (0008) missing from mm/memory.c"
fi
if [ "${LIMIT_N}" -ge 9 ] && ! skipped 0009 && ! skipped 0003; then
	sed -n '/^static bool can_age_anon_pages/,/^}/p' "${KDIR}/mm/vmscan.c" \
		| grep -qF 'memcomp_available' || die "the MGLRU anon aging hook (0009) missing from mm/vmscan.c"
fi

if [ "${LIMIT_N}" -ge 10 ] && ! skipped 0010 && ! skipped 0004; then
	# Look inside migrate_folio_extra() only, and require the hook before the
	# mapping call: a mention anywhere else in the file cannot satisfy this.
	migrate_extra="$(sed -n '/^int migrate_folio_extra(/,/^}/p' "${KDIR}/mm/migrate.c")"
	printf '%s\n' "${migrate_extra}" | grep -qF 'memcomp_migrate_folio(dst, src);' \
		|| die "the migration hook (0010) missing from migrate_folio_extra()"
	printf '%s\n' "${migrate_extra}" | grep -qF 'memcomp_migrate_folio_rollback(dst, src);' \
		|| die "the migration rollback (0010) missing from migrate_folio_extra()"
	printf '%s\n' "${migrate_extra}" \
		| awk '/memcomp_migrate_folio\(dst, src\);/ { hook = NR }
		       /rc = folio_migrate_mapping\(mapping, dst, src, extra_count\);/ { map = NR }
		       END { exit !(hook && map && hook < map) }' \
		|| die "the migration hook (0010) is not wired before folio_migrate_mapping()"
fi

if [ "${LIMIT_N}" -ge 11 ] && ! skipped 0011 && ! skipped 0003; then
	# Look inside shrink_folio_list() only: memcomp_store_deferred() already
	# calls memcomp_release_folio(), so only the inline __remove_mapping()
	# fallback satisfies A4 (0011).
	shrink_fn="$(sed -n '/^static unsigned int shrink_folio_list(/,/^}/p' "${KDIR}/mm/vmscan.c")"
	printf '%s\n' "${shrink_fn}" \
		| grep -A4 -F '!__remove_mapping(mapping, folio, true,' \
		| grep -qF 'if (mapping || !memcomp_release_folio(folio))' \
		|| die "the sync-path release hook (0011/A4) missing from shrink_folio_list()"
fi

if [ "${LIMIT_N}" -ge 12 ] && ! skipped 0012 && ! skipped 0003; then
	# Require memcomp_folio_dirty() + folio_free_swap() inside
	# shrink_folio_list() before the !folio_test_swapcache() memcomp entry.
	shrink_fn="$(sed -n '/^static unsigned int shrink_folio_list(/,/^}/p' "${KDIR}/mm/vmscan.c")"
	printf '%s\n' "${shrink_fn}" | grep -qF 'memcomp_folio_dirty(folio)' \
		|| die "the dirty swapcache hook (0012/A2) missing from shrink_folio_list()"
	printf '%s\n' "${shrink_fn}" \
		| awk '/memcomp_folio_dirty\(folio\)/ { dirty = NR }
		       /if \(!folio_test_swapcache\(folio\) && memcomp_available\(\)/ { reserve = NR }
		       END { exit !(dirty && reserve && dirty < reserve) }' \
		|| die "the dirty swapcache hook (0012/A2) is not placed before memcomp reserve"
fi

if [ "${LIMIT_N}" -ge 13 ] && ! skipped 0013 && ! skipped 0005; then
	# The retry has to be reachable from both shmem store failures: the fresh
	# swap allocation and the add_to_swap_cache() failure after put_swap_folio().
	shmem_fn="$(sed -n '/^static int shmem_writepage(/,/^}/p' "${KDIR}/mm/shmem.c")"
	[ -n "${shmem_fn}" ] || die "shmem_writepage() not found in mm/shmem.c"
	printf '%s\n' "${shmem_fn}" \
		| awk '/swap = folio_alloc_swap\(folio\);/ { alloc = NR }
		       /put_swap_folio\(folio, swap\);/ { put = NR }
		       /if \(!memcomp_attempted && memcomp_available\(\) &&/ { retry[++n] = NR }
		       END { exit !(n == 2 && alloc && put && retry[1] > alloc && retry[2] > put) }' \
		|| die "the shmem memcomp store retry (0013/A10) is missing or misplaced in shmem_writepage()"
fi

if [ "${LIMIT_N}" -ge 14 ] && ! skipped 0014; then
	# The exclusivity test has to be on the page: &folio->page of a large folio
	# is its tail page, so it reads as exclusive while a subpage is not.
	grep -qF 'page = vm_normal_page(src_vma, src_addr, orig_src_pte);' "${KDIR}/mm/userfaultfd.c" \
		|| die "the UFFDIO_MOVE page lookup (0014/A7) missing from mm/userfaultfd.c"
	grep -qF 'folio = page ? page_folio(page) : NULL;' "${KDIR}/mm/userfaultfd.c" \
		|| die "the UFFDIO_MOVE folio derivation (0014/A7) missing from mm/userfaultfd.c"
	# 6.6 still calls the helper move_pages_ptes() (plural); 6.12 upstream,
	# where the fix comes from, renamed it move_pages_pte().
	move_fn="$(sed -n '/^static long move_pages_ptes(/,/^}/p' "${KDIR}/mm/userfaultfd.c")"
	printf '%s\n' "${move_fn}" | grep -qF 'if (!folio || !PageAnonExclusive(page)) {' \
		|| die "the UFFDIO_MOVE exclusivity test (0014/A7) missing from move_pages_pte()"
fi

if [ "${LIMIT_N}" -ge 15 ] && ! skipped 0015 && ! skipped 0003 && ! skipped 0007; then
	grep -qF 'static bool memcomp_fresh_reservation(struct folio *folio)' "${KDIR}/mm/vmscan.c" \
		|| die "the fresh-reservation helper (0015/A9) missing from mm/vmscan.c"
	shrink_fn="$(sed -n '/^static unsigned int shrink_folio_list(/,/^}/p' "${KDIR}/mm/vmscan.c")"
	# The call wraps over two lines, so look at the precheck line and the one
	# after it rather than for a single-line expression.
	printf '%s\n' "${shrink_fn}" \
		| grep -A3 -F 'memcomp_precheck_fresh_ctx(folio, nr_pages,' \
		| grep -qF 'memcomp_reserve(folio)' \
		|| die "the fresh-reservation precheck (0015/A9) is not wired before memcomp_reserve()"
fi

if [ "${LIMIT_N}" -ge 16 ] && ! skipped 0016 && ! skipped 0002; then
	# hmm_vma_handle_pte() must fault on a memcomp entry before it falls through
	# to the migration-entry handling, exactly like the device-exclusive entry.
	hmm_fn="$(sed -n '/^static int hmm_vma_handle_pte(/,/^}/p' "${KDIR}/mm/hmm.c")"
	[ -n "${hmm_fn}" ] || die "hmm_vma_handle_pte() not found in mm/hmm.c"
	printf '%s\n' "${hmm_fn}" \
		| awk '/if \(is_memcomp_entry\(entry\)\)/ { mc = NR }
		       /if \(is_migration_entry\(entry\)\)/ { mig = NR }
		       END { exit !(mc && mig && mc < mig) }' \
		|| die "the memcomp swap-entry fault (0016/A11) is missing or misplaced in hmm_vma_handle_pte()"
fi

log "memcomp integrated"
if [ "${MEMCOMP_WITH_ZRAM:-false}" = "true" ]; then
	log "  remember to build with MEMCOMP=true MEMCOMP_WITH_ZRAM=true so config/vendor-memcomp-zram.config is used"
else
	log "  remember to build with MEMCOMP=true so config/vendor-memcomp.config is used"
fi
