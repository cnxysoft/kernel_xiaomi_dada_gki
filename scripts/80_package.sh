#!/usr/bin/env bash
# Package the built kernel into flashable artifacts.
#
#   boot.img                  fastboot flash boot   (after the vbmeta dance)
#   AnyKernel3-<name>.zip     flash from recovery / SukiSU / KernelSU manager
#   Image-<name>              the raw kernel image
#   vbmeta_disabled.img       optional, lets an unlocked bootloader accept
#                             the unsigned boot image
#
# The boot image is built from scratch (header v4, kernel only) because the
# boot partition of the Xiaomi 15 carries nothing but the kernel: the generic
# ramdisk is on init_boot and the vendor ramdisk on vendor_boot.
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
PAGE_SIZE="${PAGE_SIZE:-4096}"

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
if has bootimg; then
	log "building boot.img"
	python3 "${HERE}/mkbootimg.py" \
		--kernel "${IMAGE}" \
		--out "${OUTDIR}/boot.img" \
		--cmdline "${BOOT_CMDLINE}" \
		--name dada \
		--header-version 4 \
		--page-size "${PAGE_SIZE}"

	# A self built image carries no valid AVB footer, so the stock
	# bootloader refuses it.  On an unlocked device the standard way out is
	# a vbmeta image with the "disable verification" and "disable verity"
	# flags.  avbtool is optional: without it the user has to use the
	# vbmeta of their own backup.
	if python3 -c 'import avbtool' >/dev/null 2>&1; then
		python3 -m avbtool make_vbmeta_image \
			--flags 3 \
			--output "${OUTDIR}/vbmeta_disabled.img" >/dev/null 2>&1 \
			|| warn "avbtool failed to build vbmeta_disabled.img"
		[ -f "${OUTDIR}/vbmeta_disabled.img" ] \
			&& log "vbmeta: ${OUTDIR}/vbmeta_disabled.img"
	else
		warn "avbtool is not available: vbmeta_disabled.img was not generated"
	fi
fi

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
	cp -f "${IMAGE}" "${AK3_WORK}/Image"

	cat >"${AK3_WORK}/anykernel.sh" <<AKSH
### AnyKernel3 Ramdisk Mod Script
## ${KERNEL_NAME} for Xiaomi 15 (dada) - GKI android15-6.6 / KMI android15-8

properties() { '
kernel.string=${KERNEL_NAME} ${RELEASE} (SukiSU + SUSFS + KPM, lz4kd zram)
do.devicecheck=1
do.modules=0
do.systemless=0
do.cleanup=1
do.cleanuponabort=0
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
ui_print " boot carries the kernel only, init_boot and vendor_boot are untouched";

split_boot;
if [ -f "split_img/ramdisk.cpio" ]; then
	unpack_ramdisk;
	write_boot;
else
	flash_boot;
fi;

ui_print " Done. Reboot.";
AKSH

	AKZIP="${OUTDIR}/AnyKernel3-${BASE}.zip"
	chmod +x "${AK3_WORK}/tools/"* "${AK3_WORK}/META-INF/com/google/android/update-binary" 2>/dev/null || true
	( cd "${AK3_WORK}" && zip -r9 -q "${AKZIP}" . -x '.git/*' )
	log "anykernel3: ${AKZIP}"

	# The zip has to contain the kernel we just built and a sane script.
	# The extracted files go to disk first: `unzip -p ... | grep -q` would
	# make unzip die with SIGPIPE, and `set -o pipefail` would then turn a
	# healthy check into a failed build.
	CHECK_DIR="$(mktemp -d)"
	trap 'rm -rf "${AK3_WORK}" "${CHECK_DIR}"' EXIT
	unzip -p "${AKZIP}" anykernel.sh >"${CHECK_DIR}/anykernel.sh" 2>/dev/null || true
	grep -q 'BLOCK=boot' "${CHECK_DIR}/anykernel.sh" \
		|| die "the anykernel script is broken"
	unzip -p "${AKZIP}" Image >"${CHECK_DIR}/Image" 2>/dev/null || true
	strings_dump "${CHECK_DIR}/Image" "${CHECK_DIR}/Image.strings"
	grep -q "${RELEASE}" "${CHECK_DIR}/Image.strings" \
		|| die "the wrong Image was packed into the zip"
	rm -rf "${CHECK_DIR}" "${AK3_WORK}"
	trap - EXIT
fi

# ------------------------------------------------------------- build info
{
	echo "kernel: ${KERNEL_NAME}"
	echo "release: ${RELEASE}"
	echo "source tag: ${KERNEL_TAG:-unknown}"
	echo "KMI: android15-8 (kernel 6.6.118)"
	echo "root: SukiSU ${KSU_SHA:-unknown}"
	echo "susfs: ${SUSFS_VERSION:-none}"
	echo "features: SukiSU + SUSFS + KPM + lz4kd zram + zstd negative levels + WSF anti-downgrade lock"
} >"${OUTDIR}/build-info.txt"

log "artifacts in ${OUTDIR}:"
ls -lh "${OUTDIR}"
