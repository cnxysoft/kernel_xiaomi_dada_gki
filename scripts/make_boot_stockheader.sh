#!/usr/bin/env bash
# Build the "stock header" boot image: the stock boot header of the device
# with our kernel in it, and a fresh AVB footer.
#
#   make_boot_stockheader.sh <stock boot_a.img> <Image> [output]
#
# The stock boot image has to be a dump of the boot partition: its file size
# is the size of the partition (100663296 bytes for boot_a of the Xiaomi 15
# (dada)), and the result is exactly that size as well - an image that is
# larger cannot be flashed, fastboot transfers it and the bootloader refuses
# the write.
#
# The stock tail (the padding, the vbmeta blob and the AVB footer) is dropped
# by mkbootimg.py: it describes the stock kernel, and the vbmeta blob even sits
# at an offset that the larger new kernel overlaps.  scripts/add_avb_footer.sh
# then writes a fresh footer and vbmeta for the new kernel, exactly like the
# packaging does (scripts/80_package.sh), so the image can be flashed with the
# AVB verification enabled - see docs/BOOT_FROM_PARTITION_ROOTCAUSE.md.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

STOCK="${1:?usage: make_boot_stockheader.sh <stock boot_a.img> <Image> [output]}"
IMAGE="${2:?usage: make_boot_stockheader.sh <stock boot_a.img> <Image> [output]}"
OUT="${3:-boot-stockheader.img}"

# The size of the boot_a partition of the Xiaomi 15 (dada).  The stock
# boot_a.img was pulled off that partition, so its file size is exactly this
# number - the file size of the stock image and the size of the partition are
# the same fact.
BOOT_PARTITION_SIZE="${BOOT_PARTITION_SIZE:-100663296}"

[ -f "${STOCK}" ] || { echo "the stock boot image ${STOCK} does not exist" >&2; exit 1; }
[ -f "${IMAGE}" ] || { echo "the kernel image ${IMAGE} does not exist" >&2; exit 1; }

STOCK_SIZE="$(stat -c %s "${STOCK}")"
if [ "${STOCK_SIZE}" != "${BOOT_PARTITION_SIZE}" ]; then
	echo "warning: the stock boot image is ${STOCK_SIZE} bytes but the boot_a" \
		"partition is ${BOOT_PARTITION_SIZE} bytes; the stock image is probably" \
		"not a full dump of the partition" >&2
fi

python3 "${HERE}/mkbootimg.py" \
	--kernel "${IMAGE}" \
	--stock "${STOCK}" \
	--out "${OUT}" \
	--partition-size "${BOOT_PARTITION_SIZE}"

# The bootloader verifies boot through the AVB footer at the end of the
# partition; the repack zero fills the tail and drops the stock footer, so a
# fresh one for this kernel has to be added before the image can be flashed.
AVBTOOL="${AVBTOOL:-${HERE}/vendor/avbtool.py}" \
	BOOT_PARTITION_SIZE="${BOOT_PARTITION_SIZE}" \
	bash "${HERE}/add_avb_footer.sh" "${OUT}"

python3 "${HERE}/inspect_bootimg.py" "${OUT}"
python3 "${HERE}/check_bootimg_size.py" "${OUT}" --partition-size "${BOOT_PARTITION_SIZE}" --exact
python3 "${HERE}/check_avb_footer.py" "${OUT}" --partition-size "${BOOT_PARTITION_SIZE}" --exact

echo "boot-stockheader: ${OUT}"
