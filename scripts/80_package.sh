#!/usr/bin/env bash
# Package the built kernel into flashable artifacts.
#
#   boot.img                  fastboot flash boot_a boot.img
#   AnyKernel3-<name>.zip     flash from recovery / SukiSU / KernelSU manager
#   Image-<name>              the raw kernel image
#
# Every boot image that leaves this script is a complete boot partition image:
# it is exactly as large as the boot_a partition and it ends with the AVB
# footer that the bootloader needs to verify the image.  The AnyKernel3 zip
# carries the same image, so both flashing routes write a boot partition that
# passes the chained verification of boot_a.  An image without the footer
# drops back to fastboot within ten seconds, see
# docs/BOOT_FROM_PARTITION_ROOTCAUSE.md.
#
# The boot image is normally built from scratch (header v3, kernel only).
#
# That is only correct when the boot partition of the device carries nothing
# but the kernel: on a GKI device the generic ramdisk is on init_boot and the
# vendor ramdisk on vendor_boot.
#
# When a stock boot image is available (STOCK_BOOT=/path/to/stock_boot.img)
# the packaging repacks it instead: the stock header is kept byte for byte and
# only the kernel payload is replaced.  That is the safe way to produce a
# bootable image, and scripts/inspect_bootimg.py shows what the stock image
# actually contains.
#
# Either way the image has to FIT into the boot partition.  An image that is
# larger is transferred by fastboot and then refused by the bootloader:
#
#   fastboot flash boot_a boot.img
#   Warning: skip copying boot_a image avb footer (boot_a partition size:
#             100663296, boot_a image size: 101617664)
#   Writing 'boot_a'   FAILED (remote: 'Error flashing partition : 0000000B')
#
# So every boot image that leaves this script is checked against the size of
# the boot partition, and the build fails when it does not fit.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
source "${HERE}/lib.sh"

WORK="${WORK:?WORK is not set}"
IMAGE="${IMAGE:?IMAGE is not set}"
OUTDIR="${OUTDIR:-${WORK}/artifacts}"
KERNEL_NAME="${KERNEL_NAME:-Mi15-Dada}"
RELEASE="${KERNEL_RELEASE:-$(kernel_release "${IMAGE}")}"
FORMATS="${FORMATS:-bootimg,anykernel,image}"
BOOT_CMDLINE="${BOOT_CMDLINE:-}"
# The Xiaomi 15 (dada) bootloader wants header v4 on the boot partition: a
# synthesised v3 image (kernel only, no ramdisk) is accepted by fastboot but
# the bootloader drops straight back to fastboot instead of booting it.  This
# was measured on the device: the v3 image from CI run 48203430774 did not
# boot, the same kernel repacked with the stock v4 header did.  v4 also needs
# the 4 byte trailing field, which mkbootimg.py writes as zero (no GKI
# signature) - an unlocked device does not verify it.
BOOT_HEADER_VERSION="${BOOT_HEADER_VERSION:-4}"
# Optional: the stock boot image of the device.  When it is given, the boot
# image is produced by replacing the kernel inside the stock image.
STOCK_BOOT="${STOCK_BOOT:-}"
# The size of the boot_a partition of the Xiaomi 15 (dada).  The stock
# boot_a.img was pulled off that partition, so its file size is exactly this
# number - the file size of the stock image and the size of the partition are
# the same fact, not an assumption.
BOOT_PARTITION_SIZE="${BOOT_PARTITION_SIZE:-100663296}"

require_file "${IMAGE}" "the kernel image"
mkdir -p "${OUTDIR}"

has() { case ",${FORMATS}," in *",$1,"*) return 0 ;; *) return 1 ;; esac; }

BASE="${KERNEL_NAME}-${RELEASE}"
log "kernel: ${RELEASE}"
log "formats: ${FORMATS}"

# ------------------------------------------------------------------ raw Image
if has image; then
	cp -f "${IMAGE}" "${OUTDIR}/Image-${BASE}"
	log "raw image: ${OUTDIR}/Image-${BASE}"
fi

# ------------------------------------------------------------------- boot.img
# The AnyKernel3 zip ships the same image, so it is needed for both formats.
if has bootimg || has anykernel; then
	if [ -n "${STOCK_BOOT}" ]; then
		[ -f "${STOCK_BOOT}" ] || die "the stock boot image ${STOCK_BOOT} does not exist"
		log "building boot.img from the stock image ${STOCK_BOOT}"
		python3 "${HERE}/mkbootimg.py" \
			--kernel "${IMAGE}" \
			--stock "${STOCK_BOOT}" \
			--out "${OUTDIR}/boot.img"
	else
		log "building boot.img"
		warn "no stock boot image given: the boot image is synthesised from scratch (header v${BOOT_HEADER_VERSION}, kernel only)."
		warn "The device requires header v4 (v3 is rejected by the bootloader); use STOCK_BOOT to keep the stock header byte for byte."
		python3 "${HERE}/mkbootimg.py" \
			--kernel "${IMAGE}" \
			--out "${OUTDIR}/boot.img" \
			--cmdline "${BOOT_CMDLINE}" \
			--header-version "${BOOT_HEADER_VERSION}"
	fi

	if [ -z "${STOCK_BOOT}" ]; then
	# The header has to follow the AOSP layout exactly, otherwise the
	# bootloader refuses the image.  Check it instead of trusting it.
	python3 - "${OUTDIR}/boot.img" "${IMAGE}" "${BOOT_HEADER_VERSION}" <<'PY' || die "the boot.img header is broken"
import struct, sys

boot, kernel_path, version = sys.argv[1], sys.argv[2], int(sys.argv[3])
data = open(boot, "rb").read(4096)
kernel_size = len(open(kernel_path, "rb").read())

magic = data[0:8]
if magic != b"ANDROID!":
    raise SystemExit("bad magic %r" % magic)
ksize = struct.unpack_from("<I", data, 0x08)[0]
if ksize != kernel_size:
    raise SystemExit("kernel_size %d does not match the image (%d)" % (ksize, kernel_size))
rsize = struct.unpack_from("<I", data, 0x0C)[0]
if rsize != 0:
    raise SystemExit("ramdisk_size is %d, expected 0" % rsize)
os_version = struct.unpack_from("<I", data, 0x10)[0]
hsize = struct.unpack_from("<I", data, 0x14)[0]
expected_hsize = 1584 if version >= 4 else 1580
if hsize != expected_hsize:
    raise SystemExit("header_size %d, expected %d" % (hsize, expected_hsize))
reserved = struct.unpack_from("<4I", data, 0x18)
if reserved != (0, 0, 0, 0):
    raise SystemExit("reserved is %r" % (reserved,))
hversion = struct.unpack_from("<I", data, 0x28)[0]
if hversion != version:
    raise SystemExit("header_version %d, expected %d" % (hversion, version))

# The kernel payload starts right after the header page and has to be the
# image we just built.
with open(boot, "rb") as fh:
    fh.seek(4096)
    payload = fh.read(kernel_size)
if payload != open(kernel_path, "rb").read():
    raise SystemExit("the kernel payload does not match the built image")

print("boot.img header: v%d, header_size %d, os_version 0x%08x, kernel %d bytes"
      % (hversion, hsize, os_version, ksize))
PY
	fi

	# The boot partition of the device is verified through the AVB footer at
	# its end: the vbmeta of the device chains to boot and the bootloader
	# hashes the payload before it runs it.  A zero filled tail fails that
	# verification and the device drops back to fastboot within ten seconds,
	# so the footer is part of the packaging, not an optional step.
	#
	# avbtool is vendored (scripts/vendor/avbtool.py, pin and license in
	# scripts/vendor/README.md): the image has to be reproducible and the
	# build has to fail loudly when the tool is missing.
	AVBTOOL="${AVBTOOL:-${HERE}/vendor/avbtool.py}"
	[ -f "${AVBTOOL}" ] \
		|| die "the vendored avbtool ${AVBTOOL} is missing (see scripts/vendor/README.md)"
	AVBTOOL="${AVBTOOL}" BOOT_PARTITION_SIZE="${BOOT_PARTITION_SIZE}" \
		bash "${HERE}/add_avb_footer.sh" "${OUTDIR}/boot.img" \
		|| die "the AVB footer could not be added to boot.img"
	log "boot.img: AVB footer added"

	python3 "${HERE}/inspect_bootimg.py" "${OUTDIR}/boot.img"

	# The image has to be exactly as large as the boot partition and the
	# footer has to describe the image that was just built.  Both are hard
	# errors: an image that misses either one does not boot.
	python3 "${HERE}/check_bootimg_size.py" "${OUTDIR}/boot.img" \
		--partition-size "${BOOT_PARTITION_SIZE}" --exact \
		|| die "the boot image does not fit into the boot partition (see above)"
	python3 "${HERE}/check_avb_footer.py" "${OUTDIR}/boot.img" \
		--partition-size "${BOOT_PARTITION_SIZE}" --exact \
		|| die "the boot image does not carry a valid AVB footer (see above)"
fi

# The repack path of mkbootimg.py needs a stock boot image, which the CI does
# not have.  The self test covers it with a synthetic one, so a regression
# there cannot reach the device unnoticed.
bash "${HERE}/selftest_bootimg.sh" || die "the boot image self tests failed"

# --------------------------------------------------------------- AnyKernel3
if has anykernel; then
	AK3_SRC="${AK3_SRC:-${WORK}/SukiSU_patch/AnyKernel3}"
	[ -d "${AK3_SRC}" ] || AK3_SRC="${WORK}/AnyKernel3"
	if [ ! -d "${AK3_SRC}" ]; then
		log "cloning AnyKernel3"
		git clone --depth=1 -q https://github.com/osm0sis/AnyKernel3 "${WORK}/AnyKernel3"
		AK3_SRC="${WORK}/AnyKernel3"
	fi

	AK3_WORK="$(mktemp -d)"
	trap 'rm -rf "${AK3_WORK}"' EXIT
	cp -a "${AK3_SRC}/." "${AK3_WORK}/"
	rm -rf "${AK3_WORK}/.git"
	# The zip ships the complete boot partition image, footer included: the
	# recovery script writes it to the boot partition as a whole.  Repacking
	# the kernel into the stock image on the device would leave the old footer
	# behind (it describes the stock kernel), and a boot image whose footer
	# does not match its payload does not boot.
	BOOT_IMAGE_SHA256="$(sha256sum "${OUTDIR}/boot.img" | cut -d' ' -f1)"
	cp -f "${OUTDIR}/boot.img" "${AK3_WORK}/boot.img"
	rm -f "${AK3_WORK}/Image"

	if [ "${KERNEL_SOURCE:-ack}" = "vendor" ]; then
		AK3_FEATURES="KernelSU + SUSFS, vendor base (KMI restrictions lifted)"
	else
		AK3_FEATURES="SukiSU + SUSFS + KPM, lz4kd zram"
	fi

	cat >"${AK3_WORK}/anykernel.sh" <<AKSH
### AnyKernel3 Ramdisk Mod Script
## ${KERNEL_NAME} for Xiaomi 15 (dada) - GKI android15-6.6 / KMI android15-8
##
## The payload is a complete boot partition image (${BOOT_PARTITION_SIZE} bytes,
## AVB footer and chained vbmeta included), not a kernel that gets repacked into
## the stock image.  It is written to the boot partition as a whole and read
## back afterwards.

properties() { '
kernel.string=${KERNEL_NAME} ${RELEASE} (${AK3_FEATURES})
do.devicecheck=0
do.modules=0
do.systemless=0
do.cleanup=1
do.cleanuponabort=0
do.check_boot_version=0
device.name1=dada
device.name2=Xiaomi 15
device.name3=23127PN0CC
supported.versions=
supported.patchlevels=
supported.vendorpatchlevels=
'; } # end properties

### AnyKernel install
BLOCK=boot;
IS_SLOT_DEVICE=auto;
RAMDISK_COMPRESSION=auto;
PATCH_VBMETA_FLAG=auto;
NO_MAGISK_CHECK=1;

. tools/ak3-core.sh;

sync;
sleep 0.5;
chmod -R 755 \$AKHOME/tools;

ui_print " Installing ${KERNEL_NAME} ${RELEASE}";
ui_print " Writing the complete boot partition image (AVB footer included)";

# flash_generic boot writes \$AKHOME/boot.img - this complete boot partition
# image - to the boot partition, and refuses an image that does not fit.
flash_generic boot;

ui_print " Verifying the written boot partition...";
EXPECTED_SIZE=${BOOT_PARTITION_SIZE};
EXPECTED_SHA256=${BOOT_IMAGE_SHA256};
SIZE=\$(wc -c < "\$BLOCK");
if [ "\$SIZE" != "\$EXPECTED_SIZE" ]; then
	abort "boot\$SLOT is \$SIZE bytes, expected \$EXPECTED_SIZE bytes. Aborting...";
fi;
if command -v sha256sum >/dev/null 2>&1; then
	set -- \$(sha256sum "\$BLOCK");
	if [ "\${1:-}" != "\$EXPECTED_SHA256" ]; then
		abort "boot\$SLOT does not match the flashed image. Aborting...";
	fi;
	ui_print " sha256 matches";
else
	MAGIC=\$(dd if="\$BLOCK" bs=1 skip=\$((EXPECTED_SIZE - 64)) count=4 2>/dev/null);
	if [ "\$MAGIC" != "AVBf" ]; then
		abort "boot\$SLOT does not end with an AVB footer. Aborting...";
	fi;
	ui_print " size and footer magic match";
fi;

ui_print " Done. Reboot.";
AKSH

	AKZIP="${OUTDIR}/AnyKernel3-${BASE}.zip"
	chmod +x "${AK3_WORK}/tools/"* "${AK3_WORK}/META-INF/com/google/android/update-binary" 2>/dev/null || true
	( cd "${AK3_WORK}" && zip -r9 -q "${AKZIP}" . -x '.git/*' )
	log "anykernel3: ${AKZIP}"

	# The zip has to carry the complete boot image we just built and a script
	# that writes it.  The extracted files go to disk first: `unzip -p ... |
	# grep -q` would make unzip die with SIGPIPE, and `set -o pipefail` would
	# then turn a healthy check into a failed build.
	CHECK_DIR="$(mktemp -d)"
	trap 'rm -rf "${AK3_WORK}" "${CHECK_DIR}"' EXIT
	unzip -p "${AKZIP}" anykernel.sh >"${CHECK_DIR}/anykernel.sh" 2>/dev/null || true
	grep -q 'BLOCK=boot' "${CHECK_DIR}/anykernel.sh" \
		|| die "the anykernel script is broken"
	grep -q 'flash_generic boot' "${CHECK_DIR}/anykernel.sh" \
		|| die "the anykernel script does not write the boot partition"
	grep -q "${BOOT_IMAGE_SHA256}" "${CHECK_DIR}/anykernel.sh" \
		|| die "the anykernel script does not embed the sha256 of the boot image"
	grep -q "${RELEASE}" "${CHECK_DIR}/anykernel.sh" \
		|| die "the anykernel script does not name this build"
	unzip -p "${AKZIP}" boot.img >"${CHECK_DIR}/boot.img" 2>/dev/null || true
	[ -s "${CHECK_DIR}/boot.img" ] || die "the zip does not contain boot.img"
	PACKED_SHA256="$(sha256sum "${CHECK_DIR}/boot.img" | cut -d' ' -f1)"
	[ "${PACKED_SHA256}" = "${BOOT_IMAGE_SHA256}" ] \
		|| die "the zip carries a different boot image (${PACKED_SHA256})"
	rm -rf "${CHECK_DIR}" "${AK3_WORK}"
	trap - EXIT
fi

# ------------------------------------------------------------- build info
# The effective configuration, so that a tester can prove which features are
# really in the image without having to rebuild it.
CONFIG_FILE="${WORK}/out/.config"
if [ -f "${CONFIG_FILE}" ]; then
	cp -f "${CONFIG_FILE}" "${OUTDIR}/kernel.config"
	log "config: ${OUTDIR}/kernel.config"
fi

# The feature list is built from what was actually enabled, so it never
# claims something that is not in the image.
KERNEL_SOURCE="${KERNEL_SOURCE:-ack}"
if [ "${KERNEL_SOURCE}" = "vendor" ]; then
	FEATURES="KernelSU (vendor tree) + SUSFS"
	[ "${USE_LZ4KD:-true}" = "true" ] && FEATURES="${FEATURES} + lz4kd zram"
	FEATURES="${FEATURES} + APEX_RELAX_GKI_MODULE_KMI (vendor modules load unmodified)"
	SOURCE_LINE="source: vendor tree ${VENDOR_REPO:-https://github.com/3aTup0k/android_kernel_qcom_sm8750.git} @ ${VENDOR_REF:-lineage-23.2}"
	KMI_LINE="KMI: android15-8 (vendor base, kernel 6.6.x)"
else
	FEATURES="SukiSU"
	[ "${USE_SUSFS:-true}" = "true" ] && FEATURES="${FEATURES} + SUSFS"
	[ "${USE_KPM:-true}" = "true" ] && FEATURES="${FEATURES} + KPM"
	[ "${USE_LZ4KD:-true}" = "true" ] && FEATURES="${FEATURES} + lz4kd zram"
	FEATURES="${FEATURES} + zstd negative levels"
	SOURCE_LINE="source tag: ${KERNEL_TAG:-unknown}"
	KMI_LINE="KMI: android15-8 (kernel 6.6.118)"
fi
if [ "${USE_WSF:-false}" = "true" ]; then
	# WSF is experimental, has no upstream and was never actually deployed.
	FEATURES="${FEATURES} + WSF anti-downgrade lock (EXPERIMENTAL, no upstream)"
else
	FEATURES="${FEATURES} (WSF anti-downgrade lock disabled)"
fi

{
	echo "kernel: ${KERNEL_NAME}"
	echo "release: ${RELEASE}"
	if [ -f "${OUTDIR}/boot.img" ]; then
		echo "boot: complete boot partition image, ${BOOT_PARTITION_SIZE} bytes with AVB footer"
		echo "boot sha256: $(sha256sum "${OUTDIR}/boot.img" | cut -d' ' -f1)"
	fi
	echo "${SOURCE_LINE}"
	echo "${KMI_LINE}"
	echo "root: ${KSU_SHA:-unknown}"
	echo "susfs: ${SUSFS_VERSION:-none}"
	echo "features: ${FEATURES}"
	echo "note: the WSF anti-downgrade lock is an experimental, repository-local"
	echo "      implementation without an upstream; it is disabled by default."
} >"${OUTDIR}/build-info.txt"

log "artifacts in ${OUTDIR}:"
ls -lh "${OUTDIR}"
