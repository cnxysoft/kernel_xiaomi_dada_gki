#!/usr/bin/env bash
# Run the self tests of the boot image tooling.
#
#   selftest_bootimg.sh
#
# The CI has no stock boot image, so the "repack the stock image" path of
# mkbootimg.py is covered by a synthetic stock image instead.  Without this
# the repack path would never run in CI and a regression there would only
# show up on the device, as an image that does not fit into the partition.
#
# The AVB footer step has its own self test, because a boot image without a
# footer does not boot at all (docs/BOOT_FROM_PARTITION_ROOTCAUSE.md).
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

log() { printf '==> %s\n' "$*"; }

# zero_file <path> <bytes> - write a file of NUL bytes.  (head/printf reading
# /dev/zero is not portable to every environment this runs in.)
zero_file() {
	python3 - "$1" "$2" <<'PY'
import sys

with open(sys.argv[1], "wb") as fh:
    fh.write(b"\x00" * int(sys.argv[2]))
PY
}

log "the stock repack path of mkbootimg.py"
python3 "${HERE}/selftest_mkbootimg.py" "${HERE}/mkbootimg.py"

log "the boot image size checker"
TMP="$(mktemp -d)"
trap 'rm -rf "${TMP}"' EXIT
zero_file "${TMP}/small.img" 1024
python3 "${HERE}/check_bootimg_size.py" "${TMP}/small.img"
# one byte more than the partition: this is the case that used to break the
# flashing, so the checker has to catch it
zero_file "${TMP}/big.img" 100663297
if python3 "${HERE}/check_bootimg_size.py" "${TMP}/big.img"; then
	echo "the size checker accepted an image that is too big" >&2
	exit 1
fi
log "the size checker rejects an oversized image"

log "the AVB footer step"
bash "${HERE}/selftest_avb_footer.sh"

log "all boot image self tests passed"
