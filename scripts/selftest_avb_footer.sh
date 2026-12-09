#!/usr/bin/env bash
# Self test for the AVB footer step.
#
#   selftest_avb_footer.sh
#
# The CI has no boot partition and no device, so the footer has to be tested on
# synthetic images.  The cases below are the ones that actually broke (or would
# have broken) the device:
#
#   * a header v3 image - the bootfix prototype truncated with the v0..v2
#     offsets and produced a 500 MB file for exactly this header;
#   * a header v4 stock image that is repacked (the path the device-verified
#     image went through) - the footer has to be rebuilt for the new kernel;
#   * an image without a footer - the checker has to reject it, because that is
#     the image that comes back to fastboot;
#   * an image whose content no longer matches the footer (a stale or corrupt
#     footer);
#   * a chained vbmeta with only two of the three build properties;
#   * a missing or failing avbtool - the packaging must fail, never ship an
#     image without a footer.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# A small partition keeps the test fast; the real boot_a is 100663296 bytes.
PARTITION_SIZE=8388608
# The same salt the build uses, so the images here are reproducible too.
SALT=ce29c2b64a1420c757b802ddcf72544e007a11fba81da0e6e9b2b8a04f7a35b0

log() { printf '==> %s\n' "$*"; }
ok() { printf '  ok   %s\n' "$*"; }
fail() { printf '  FAIL %s\n' "$*" >&2; exit 1; }

TMP="$(mktemp -d)"
trap 'rm -rf "${TMP}"' EXIT

# zero_file <path> <bytes> - write a file of NUL bytes.  (printf/head reading
# /dev/zero is not portable to every environment this runs in.)
zero_file() {
	python3 - "$1" "$2" <<'PY'
import sys

with open(sys.argv[1], "wb") as fh:
    fh.write(b"\x00" * int(sys.argv[2]))
PY
}

# footer_magic_is_avbf <image> - true when the last 64 bytes start with 'AVBf'.
footer_magic_is_avbf() {
	python3 - "$1" <<'PY'
import sys

data = open(sys.argv[1], "rb").read()
sys.exit(0 if data[-64:-60] == b"AVBf" else 1)
PY
}

# check_fails <log> <args...> - run check_avb_footer.py, it has to fail.
check_fails() {
	local log="$1"
	shift
	if python3 "${HERE}/check_avb_footer.py" "$@" >"${log}" 2>&1; then
		cat "${log}" >&2
		return 1
	fi
	return 0
}

zero_file "${TMP}/Image" 1048576
# ---------------------------------------------------------------- header v3
log "a header v3 image gets a footer (the v0..v2 offsets would corrupt it)"
python3 "${HERE}/mkbootimg.py" --kernel "${TMP}/Image" \
	--out "${TMP}/boot-v3.img" --header-version 3 >/dev/null \
	|| fail "mkbootimg.py could not build the v3 test image"

if ! BOOT_PARTITION_SIZE="${PARTITION_SIZE}" bash "${HERE}/add_avb_footer.sh" \
	"${TMP}/boot-v3.img" "${TMP}/boot-v3-avb.img" >"${TMP}/add-v3.log" 2>&1; then
	cat "${TMP}/add-v3.log" >&2
	fail "add_avb_footer.sh failed on the v3 image"
fi
SIZE="$(stat -c %s "${TMP}/boot-v3-avb.img")"
[ "${SIZE}" = "${PARTITION_SIZE}" ] \
	|| fail "the v3 image is ${SIZE} bytes, expected the partition size ${PARTITION_SIZE}"
ok "the v3 image is exactly ${PARTITION_SIZE} bytes"
footer_magic_is_avbf "${TMP}/boot-v3-avb.img" \
	|| fail "the v3 image does not end with an 'AVBf' footer"
ok "the v3 image ends with an 'AVBf' footer"
python3 "${HERE}/check_avb_footer.py" "${TMP}/boot-v3-avb.img" \
	--partition-size "${PARTITION_SIZE}" --exact >"${TMP}/check-v3.log" 2>&1 \
	|| { cat "${TMP}/check-v3.log" >&2; fail "the checker rejected the v3 image"; }
ok "the checker accepts the v3 image"

# ------------------------------------------------- header v4 stock repack path
log "a repacked header v4 stock image gets a fresh footer"
python3 - "${TMP}" "${HERE}" <<'PY'
import os
import sys

tmp, here = sys.argv[1], sys.argv[2]
sys.path.insert(0, here)
import selftest_mkbootimg  # reuse the synthetic stock image of the repack test

selftest_mkbootimg.build_stock(os.path.join(tmp, "stock.img"))
PY

python3 "${HERE}/mkbootimg.py" --kernel "${TMP}/Image" \
	--stock "${TMP}/stock.img" --out "${TMP}/stock-repacked.img" \
	--partition-size "${PARTITION_SIZE}" >"${TMP}/repack.log" 2>&1 \
	|| fail "mkbootimg.py could not repack the synthetic stock image"
if footer_magic_is_avbf "${TMP}/stock-repacked.img"; then
	fail "the repacked stock image still carries the stock footer"
fi
ok "the repack drops the stock footer (it describes the stock kernel)"

if ! BOOT_PARTITION_SIZE="${PARTITION_SIZE}" bash "${HERE}/add_avb_footer.sh" \
	"${TMP}/stock-repacked.img" "${TMP}/stock-avb.img" >"${TMP}/add-stock.log" 2>&1; then
	cat "${TMP}/add-stock.log" >&2
	fail "add_avb_footer.sh failed on the repacked stock image"
fi
python3 "${HERE}/check_avb_footer.py" "${TMP}/stock-avb.img" \
	--partition-size "${PARTITION_SIZE}" --exact >"${TMP}/check-stock.log" 2>&1 \
	|| { cat "${TMP}/check-stock.log" >&2; fail "the checker rejected the repacked stock image"; }
ok "the checker accepts the repacked stock image"

# Adding the footer a second time replaces it instead of stacking another one.
cp -f "${TMP}/stock-avb.img" "${TMP}/stock-avb-twice.img"
BOOT_PARTITION_SIZE="${PARTITION_SIZE}" bash "${HERE}/add_avb_footer.sh" \
	"${TMP}/stock-avb-twice.img" >"${TMP}/add-twice.log" 2>&1 \
	|| { cat "${TMP}/add-twice.log" >&2; fail "add_avb_footer.sh failed on an image that already had a footer"; }
SUM_ONE="$(sha256sum "${TMP}/stock-avb.img" | cut -d' ' -f1)"
SUM_TWO="$(sha256sum "${TMP}/stock-avb-twice.img" | cut -d' ' -f1)"
[ "${SUM_ONE}" = "${SUM_TWO}" ] \
	|| fail "adding the footer twice changed the image (${SUM_ONE} vs ${SUM_TWO})"
ok "adding the footer twice gives the same image"

# ------------------------------------------------------------- negative cases
log "an image without a footer is rejected"
check_fails "${TMP}/check-nofooter.log" "${TMP}/stock-repacked.img" \
	--partition-size "${PARTITION_SIZE}" \
	|| fail "the checker accepted an image without an AVB footer"
ok "the checker rejects an image without a footer"

log "an image whose content does not match the footer is rejected"
cp -f "${TMP}/stock-avb.img" "${TMP}/corrupt.img"
printf '\xaa' | dd of="${TMP}/corrupt.img" bs=1 seek=4096 count=1 conv=notrunc 2>/dev/null
check_fails "${TMP}/check-corrupt.log" "${TMP}/corrupt.img" \
	--partition-size "${PARTITION_SIZE}" --exact \
	|| fail "the checker accepted an image that no longer matches its footer"
ok "the checker rejects an image that no longer matches its footer"

log "a chained vbmeta without all three build properties is rejected"
cp -f "${TMP}/boot-v3.img" "${TMP}/two-props.img"
python3 "${HERE}/vendor/avbtool.py" add_hash_footer \
	--image "${TMP}/two-props.img" \
	--partition_size "${PARTITION_SIZE}" \
	--partition_name boot \
	--hash_alg sha256 \
	--algorithm NONE \
	--salt "${SALT}" \
	--rollback_index 1790812800 \
	--prop "com.android.build.boot.os_version:15" \
	--prop "com.android.build.boot.fingerprint:Xiaomi/dada/dada:15/AQ3A.250226.002/OS4.0.4.0.XOCCN:user/release-keys" \
	>"${TMP}/two-props.log" 2>&1 \
	|| { cat "${TMP}/two-props.log" >&2; fail "avbtool could not build the two-property sample"; }
check_fails "${TMP}/check-two-props.log" "${TMP}/two-props.img" \
	--partition-size "${PARTITION_SIZE}" --exact \
	|| fail "the checker accepted a vbmeta without the security_patch property"
ok "the checker rejects a vbmeta without the security_patch property"

log "a missing or failing avbtool fails the build instead of shipping a boot image"
if BOOT_PARTITION_SIZE="${PARTITION_SIZE}" AVBTOOL="${TMP}/no-such-avbtool.py" \
	bash "${HERE}/add_avb_footer.sh" "${TMP}/boot-v3.img" "${TMP}/missing.img" \
	>"${TMP}/add-missing.log" 2>&1; then
	fail "add_avb_footer.sh succeeded without an avbtool"
fi
[ ! -e "${TMP}/missing.img" ] || fail "add_avb_footer.sh wrote an image although avbtool is missing"
ok "a missing avbtool fails the build and writes no image"

printf '#!/usr/bin/env python3\nimport sys\nsys.exit(3)\n' >"${TMP}/broken-avbtool.py"
if BOOT_PARTITION_SIZE="${PARTITION_SIZE}" AVBTOOL="${TMP}/broken-avbtool.py" \
	bash "${HERE}/add_avb_footer.sh" "${TMP}/boot-v3.img" "${TMP}/broken.img" \
	>"${TMP}/add-broken.log" 2>&1; then
	fail "add_avb_footer.sh succeeded with an avbtool that fails"
fi
[ ! -e "${TMP}/broken.img" ] || fail "add_avb_footer.sh wrote an image although avbtool failed"
ok "a failing avbtool fails the build and writes no image"

log "all AVB footer self tests passed"
