#!/usr/bin/env bash
# Add the AVB footer and the chained vbmeta blob that the boot partition needs.
#
#   add_avb_footer.sh <in-boot.img> [out-boot.img]
#
# Why this step exists (measurements in docs/BOOT_FROM_PARTITION_ROOTCAUSE.md):
# the vbmeta_a of the Xiaomi 15 (dada) describes boot as a chain partition, so
# the bootloader reads the AVB footer ('AVBf', the last 64 bytes of the boot
# partition), follows it to the chained vbmeta blob and verifies the hash
# descriptor of the image.  A boot image whose tail is all zeroes has no footer:
# the chained verification fails and the device drops back to fastboot about ten
# seconds after the flash.  fastboot --disable-verity/--disable-verification is
# not a way out - it rewrites the in-memory vbmeta, invalidates the hash the
# top-level vbmeta covers and makes even the stock boot image unbootable.
#
# The chained vbmeta is unsigned (--algorithm NONE), which an unlocked device
# accepts, but it has to carry three build properties: os_version, fingerprint
# and security_patch.  Without any one of them the bootloader still refuses the
# image (the variant matrix in the root cause document shows each case).
#
# The input image is first truncated to the end of the boot header payload
# (aligned to 4096) so that a stale footer or vbmeta of a stock image is never
# carried over; avbtool then pads the file to the partition size, puts the
# vbmeta blob right behind the payload and writes the footer as the last 64
# bytes.  The result is verified with check_avb_footer.py before it is written
# to OUT.  A missing or failing avbtool is a hard error: an image without a
# footer does not boot, so there is nothing to degrade to.
#
# Environment (the defaults are the values verified on the device):
#   AVBTOOL              avbtool.py to use (default: scripts/vendor/avbtool.py)
#   BOOT_PARTITION_SIZE  boot_a partition size in bytes (default 100663296)
#   AVB_ROLLBACK_INDEX   rollback index (default 1790812800, 2026-10-01)
#   AVB_SALT             salt in hex (default: fixed, keeps the image reproducible)
#   AVB_OS_VERSION       com.android.build.boot.os_version (default 15)
#   AVB_FINGERPRINT      com.android.build.boot.fingerprint (default: the dada build)
#   AVB_SECURITY_PATCH   com.android.build.boot.security_patch (default 2026-10-01)
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
source "${HERE}/lib.sh"

IN="${1:?usage: add_avb_footer.sh <in-boot.img> [out-boot.img]}"
OUT="${2:-${IN}}"

# The boot_a partition of the Xiaomi 15 (dada).  The stock boot_a.img was pulled
# off that partition, so its file size is exactly this number.
BOOT_PARTITION_SIZE="${BOOT_PARTITION_SIZE:-100663296}"
AVB_ROLLBACK_INDEX="${AVB_ROLLBACK_INDEX:-1790812800}"
# A fixed salt keeps the image byte for byte reproducible (the verified image is
# sha256 888320a5d348f58f8c7b74da015690aae5a84799d4f5b9f7dda55e8704b7c3dc).
AVB_SALT="${AVB_SALT:-ce29c2b64a1420c757b802ddcf72544e007a11fba81da0e6e9b2b8a04f7a35b0}"

AVB_OS_VERSION="${AVB_OS_VERSION:-15}"
AVB_FINGERPRINT="${AVB_FINGERPRINT:-Xiaomi/dada/dada:15/AQ3A.250226.002/OS4.0.4.0.XOCCN:user/release-keys}"
AVB_SECURITY_PATCH="${AVB_SECURITY_PATCH:-2026-10-01}"

AVBTOOL="${AVBTOOL:-${HERE}/vendor/avbtool.py}"
CHECKER="${HERE}/check_avb_footer.py"

require_file "${IN}" "the boot image"
require_file "${AVBTOOL}" "avbtool.py (run from a full checkout, see scripts/vendor/README.md)"
require_file "${CHECKER}" "the AVB footer checker"
command -v python3 >/dev/null || die "python3 is needed to build the AVB footer"
python3 "${AVBTOOL}" version >/dev/null || die "${AVBTOOL} does not run, the AVB footer cannot be built"

WORK="$(mktemp -d)"
trap 'rm -rf "${WORK}"' EXIT
IMAGE="${WORK}/boot.img"
cp -f "${IN}" "${IMAGE}"

# Drop the tail of the input: it either holds nothing but padding (a freshly
# built image) or the vbmeta blob and footer of another kernel (a stock image
# dump).  Both have to go, the footer is rebuilt below for this exact content.
log "truncating ${IN} to the end of the boot header payload"
python3 - "${IMAGE}" "${HERE}" <<'PY' || die "the boot image header could not be parsed"
import sys

sys.path.insert(0, sys.argv[2])
from inspect_bootimg import BootImage

path = sys.argv[1]
with open(path, "rb") as fh:
    header = fh.read(4096)
    fh.seek(0, 2)
    file_size = fh.tell()
image = BootImage(header)
parts = image.payload()
# payload()["end"] points behind the last payload part, already padded to the
# page size; a boot signature (header v4) is not counted in it.
end = parts["end"][0] + image.signature_size
aligned = end + (-end % 4096)
if aligned > file_size:
    raise SystemExit(
        "the boot header describes %d bytes of payload but the file is only "
        "%d bytes: the header does not match the image" % (aligned, file_size)
    )
with open(path, "r+b") as fh:
    fh.truncate(aligned)
print(
    "payload ends at 0x%x (header v%d), image truncated to 0x%x"
    % (end, image.header_version, aligned)
)
PY

log "adding the AVB footer and the chained vbmeta (partition ${BOOT_PARTITION_SIZE} bytes)"
python3 "${AVBTOOL}" add_hash_footer \
	--image "${IMAGE}" \
	--partition_size "${BOOT_PARTITION_SIZE}" \
	--partition_name boot \
	--hash_alg sha256 \
	--algorithm NONE \
	--salt "${AVB_SALT}" \
	--rollback_index "${AVB_ROLLBACK_INDEX}" \
	--prop "com.android.build.boot.os_version:${AVB_OS_VERSION}" \
	--prop "com.android.build.boot.fingerprint:${AVB_FINGERPRINT}" \
	--prop "com.android.build.boot.security_patch:${AVB_SECURITY_PATCH}" \
	|| die "avbtool failed to add the AVB footer to ${IN}"

log "verifying the footer, the vbmeta blob and the build properties"
python3 "${CHECKER}" "${IMAGE}" \
	--partition-size "${BOOT_PARTITION_SIZE}" \
	--exact \
	--prop "com.android.build.boot.os_version=${AVB_OS_VERSION}" \
	--prop "com.android.build.boot.fingerprint=${AVB_FINGERPRINT}" \
	--prop "com.android.build.boot.security_patch=${AVB_SECURITY_PATCH}" \
	|| die "the boot image has no valid AVB footer (see above)"

# The same information again, as avbtool itself sees it.  It is not a check of
# its own (check_avb_footer.py does the verifying), but it is the report that
# makes a build log comparable with avbtool info_image on a device image.
python3 "${AVBTOOL}" info_image --image "${IMAGE}"

mv -f "${IMAGE}" "${OUT}"

SIZE="$(stat -c %s "${OUT}")"
SUM="$(sha256sum "${OUT}" | cut -d' ' -f1)"
log "wrote ${OUT}: ${SIZE} bytes, sha256 ${SUM}"
