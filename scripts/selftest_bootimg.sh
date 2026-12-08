#!/usr/bin/env bash
# Run the self tests of the boot image tooling.
#
#   selftest_bootimg.sh
#
# The CI has no stock boot image, so the "repack the stock image" path of
# mkbootimg.py is covered by a synthetic stock image instead.  Without this
# the repack path would never run in CI and a regression there would only
# show up on the device, as an image that does not fit into the partition.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

log() { printf '==> %s\n' "$*"; }

log "the stock repack path of mkbootimg.py"
python3 "${HERE}/selftest_mkbootimg.py" "${HERE}/mkbootimg.py"

log "the boot image size checker"
TMP="$(mktemp -d)"
trap 'rm -rf "${TMP}"' EXIT
head -c 1024 /dev/zero >"${TMP}/small.img"
python3 "${HERE}/check_bootimg_size.py" "${TMP}/small.img"
# one byte more than the partition: this is the case that used to break the
# flashing, so the checker has to catch it
head -c 100663297 /dev/zero >"${TMP}/big.img"
if python3 "${HERE}/check_bootimg_size.py" "${TMP}/big.img"; then
	echo "the size checker accepted an image that is too big" >&2
	exit 1
fi
log "the size checker rejects an oversized image"

log "all boot image self tests passed"
