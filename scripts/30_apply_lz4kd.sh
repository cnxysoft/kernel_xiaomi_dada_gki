#!/usr/bin/env bash
# Integrate the lz4kd compressor into the kernel tree.
#
# lz4kd is the "lz4 kernel data" compressor from the SukiSU patch collection.
# The patch adds:
#   - lib/lz4k, lib/lz4kd      : the compressor and decompressor
#   - crypto/lz4k.o, crypto/lz4kd.o : the crypto API wrappers used by zram
#   - a new "lz4kd" zram compressor and makes it the default one
#
# "Pure lz4kd" simply means that only the lz4kd backends are enabled: there
# is no SDDC/LZ4KDS implementation in this ecosystem at all (SDDC lives in a
# private tree), so nothing has to be removed - it just never gets enabled.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
source "${HERE}/lib.sh"

WORK="${WORK:?WORK is not set}"
KDIR="${WORK}/common"

USE_LZ4KD="${USE_LZ4KD:-true}"
PATCH_REPO="${PATCH_REPO:-https://github.com/SukiSU-Nova/SukiSU_patch.git}"
PATCH_REF="${PATCH_REF:-main}"

[ -d "${KDIR}/crypto" ] || die "expected the kernel tree at ${KDIR}"

if [ "${USE_LZ4KD}" != "true" ]; then
	log "lz4kd disabled"
	exit 0
fi

PATCH_DIR="${WORK}/SukiSU_patch"
if [ ! -d "${PATCH_DIR}/.git" ]; then
	log "cloning the SukiSU patch collection"
	rm -rf "${PATCH_DIR}"
	git clone --filter=blob:none --no-tags "${PATCH_REPO}" "${PATCH_DIR}"
fi
git -C "${PATCH_DIR}" fetch --quiet --filter=blob:none origin "${PATCH_REF}" 2>/dev/null \
	|| git -C "${PATCH_DIR}" fetch --quiet origin
git -C "${PATCH_DIR}" checkout --quiet --detach "${PATCH_REF}"
log "SukiSU_patch revision: $(git -C "${PATCH_DIR}" rev-parse HEAD)"

LZ4K="${PATCH_DIR}/other/zram/lz4k"
require_file "${LZ4K}/crypto/lz4kd.c" "the lz4kd sources"

log "copying the lz4k/lz4kd sources"
mkdir -p "${KDIR}/lib/lz4k" "${KDIR}/lib/lz4kd"
cp -r "${LZ4K}/include/linux/." "${KDIR}/include/linux/"
cp -r "${LZ4K}/lib/lz4k/." "${KDIR}/lib/lz4k/"
cp -r "${LZ4K}/lib/lz4kd/." "${KDIR}/lib/lz4kd/"
cp -r "${LZ4K}/crypto/." "${KDIR}/crypto/"

LPATCH="${PATCH_DIR}/other/zram/zram_patch/6.6/lz4kd.patch"
require_file "${LPATCH}" "the lz4kd kernel patch"
log "applying ${LPATCH##*/}"
patch -p1 -d "${KDIR}" --no-backup-if-mismatch -F 3 <"${LPATCH}"

# Sanity: the Kconfig options and the crypto implementations must be there.
for f in lib/Kconfig lib/Makefile crypto/Kconfig crypto/Makefile \
	drivers/block/zram/Kconfig drivers/block/zram/zcomp.c kernel/module/main.c; do
	require_file "${KDIR}/${f}" "the patched file ${f}"
done
grep -q 'config CRYPTO_LZ4KD' "${KDIR}/crypto/Kconfig" || die "CRYPTO_LZ4KD missing from crypto/Kconfig"
grep -q 'config ZRAM_DEF_COMP_LZ4KD' "${KDIR}/drivers/block/zram/Kconfig" || die "ZRAM_DEF_COMP_LZ4KD missing"

log "lz4kd integrated"
