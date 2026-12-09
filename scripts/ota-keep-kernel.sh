#!/usr/bin/env bash
#
# Keep this kernel across a system OTA.
#
# The OTA always lands in the slot that is NOT running; when the stock update
# finishes staging, the idle slot holds a stock boot image, so the reboot that
# finishes the upgrade also throws the custom kernel away.  The window between
# "update installed" and "reboot" is where the custom boot image can be put
# into the idle slot instead.
#
#   scripts/ota-keep-kernel.sh status              # read-only: slots and hashes
#   scripts/ota-keep-kernel.sh stage <boot.img> --yes
#   scripts/ota-keep-kernel.sh restore --yes
#
# The device must be reachable over adb and rooted (su).  Files written on the
# device live under /data/local/tmp/ota-keep-kernel/.
#
# See docs/OTA-KEEP-KERNEL.md and artifacts/recon/ota-survival.md.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(dirname "${HERE}")"
ADB_BIN="${ADB_BIN:-adb}"
WORK_DIR="/data/local/tmp/ota-keep-kernel"

die() { printf 'error: %s\n' "$*" >&2; exit 1; }
log() { printf '%s\n' "$*"; }

# The device shell re-parses what it receives, so keep device commands free of
# single quotes and pass them through su.
dev() { "${ADB_BIN}" shell "su -c '$*'" | tr -d '\r'; }

need_device() {
	[ "$("${ADB_BIN}" get-state 2>/dev/null)" = "device" ] || die "no adb device; connect it first"
	[ "$(dev 'id -u')" = "0" ] || die "root shell is not available (su -c id -u)"
}

slot_suffix() { dev 'getprop ro.boot.slot_suffix'; }

other_slot() {
	case "$1" in
		_a) echo "_b" ;;
		_b) echo "_a" ;;
		*) die "unexpected slot suffix: $1" ;;
	esac
}

part_sha() { dev "sha256sum /dev/block/by-name/$1 2>/dev/null" | cut -d' ' -f1; }

part_size() { dev "blockdev --getsize64 /dev/block/by-name/$1 2>/dev/null"; }

# The dada bootloader only accepts a v4 boot header; a v3 image flashes fine
# and then drops straight back to fastboot.
check_image() {
	local image="$1" version
	[ -f "${image}" ] || die "no such image: ${image}"
	version="$(python - "${image}" <<'PY'
import struct, sys
with open(sys.argv[1], "rb") as f:
    head = f.read(48)
if len(head) < 48 or head[:8] != b"ANDROID!":
    print("not-android")
else:
    print(struct.unpack_from("<I", head, 40)[0])
PY
)"
	[ "${version}" = "4" ] || die "boot header version is '${version}', this device needs v4"
	if [ -f "${REPO_ROOT}/scripts/check_avb_footer.py" ]; then
		python "${REPO_ROOT}/scripts/check_avb_footer.py" "${image}" >/dev/null \
			|| die "the image is not bootable: check_avb_footer.py rejected it"
	fi
}

cmd_status() {
	need_device
	local cur other cur_sha idle_sha
	cur="$(slot_suffix)"
	other="$(other_slot "${cur}")"
	cur_sha="$(part_sha "boot${cur}")"
	idle_sha="$(part_sha "boot${other}")"

	log "running slot:     ${cur}  kernel $(dev 'uname -r')"
	log "idle slot:        ${other}"
	log "boot${cur}:         $(part_size "boot${cur}") B  sha256 ${cur_sha}"
	log "boot${other}:         $(part_size "boot${other}") B  sha256 ${idle_sha}"
	log "init_boot${other}:   $(part_size "init_boot${other}") B  sha256 $(part_sha "init_boot${other}")"

	if [ "${cur_sha}" = "${idle_sha}" ]; then
		log "state:            both slots hold the same boot image (no OTA boot staged yet)"
	else
		log "state:            the idle slot differs from the running slot; if a system"
		log "                  update was just installed, its boot image is in boot${other}"
	fi
	local manifest
	manifest="$(dev 'ls -l /data/misc/update_engine/prefs/manifest-bytes 2>/dev/null')"
	[ -n "${manifest}" ] && log "update_engine:    ${manifest}"
}

cmd_stage() {
	local image="${1:-}" confirm="${2:-}" cur other tmp host_sha dev_sha target idle_sha now_sha backup
	[ -n "${image}" ] || die "usage: $0 stage <boot.img> --yes"
	[ "${confirm}" = "--yes" ] || die "this writes a boot partition; pass --yes to confirm"
	check_image "${image}"
	need_device

	cur="$(slot_suffix)"
	other="$(other_slot "${cur}")"
	target="boot${other}"
	tmp="${WORK_DIR}/our-boot.img"
	host_sha="$(sha256sum "${image}" | cut -d' ' -f1)"

	dev "mkdir -p ${WORK_DIR}" >/dev/null
	# adb pushes as the shell user, so the directory has to be writable by it.
	dev "chmod 777 ${WORK_DIR}" >/dev/null
	"${ADB_BIN}" push "${image}" "${tmp}" >/dev/null
	dev_sha="$(dev "sha256sum ${tmp}" | cut -d' ' -f1)"
	[ "${host_sha}" = "${dev_sha}" ] || die "the image did not survive the push (${host_sha} vs ${dev_sha})"

	idle_sha="$(part_sha "${target}")"
	[ "${idle_sha}" = "${host_sha}" ] || true
	if [ "${idle_sha}" = "${host_sha}" ]; then
		die "${target} already carries this image; nothing to do"
	fi

	# Keep the current content of the idle slot: that is the image the update
	# installed, and it is what restore puts back.
	backup="${WORK_DIR}/backup-${target}.img"
	dev "dd if=/dev/block/by-name/${target} of=${backup} bs=4M 2>/dev/null" >/dev/null
	log "backup:  ${backup}  sha256 ${idle_sha}"

	log "writing: ${image}"
	log "         -> /dev/block/by-name/${target}"
	dev "dd if=${tmp} of=/dev/block/by-name/${target} bs=4M conv=fsync 2>/dev/null" >/dev/null
	now_sha="$(part_sha "${target}")"
	[ "${now_sha}" = "${host_sha}" ] || die "read back ${now_sha}, expected ${host_sha}: the write did not stick"

	dev "echo ${host_sha} > ${WORK_DIR}/applied-sha" >/dev/null
	log "ok:      ${target} now carries ${host_sha}"
	log ""
	log "reboot to finish the update: adb reboot"
	log "if it does not come up, switch back to the old slot:"
	log "  fastboot --set-active=$(printf '%s' "${cur#_}")"
	log "or drop the staged image again:"
	log "  $0 restore --yes"
}

cmd_restore() {
	local confirm="${1:-}" cur other backup target
	[ "${confirm}" = "--yes" ] || die "this writes a boot partition; pass --yes to confirm"
	need_device
	cur="$(slot_suffix)"
	other="$(other_slot "${cur}")"
	target="boot${other}"
	backup="${WORK_DIR}/backup-${target}.img"
	dev "test -f ${backup}" || die "no backup at ${backup}"
	dev "dd if=${backup} of=/dev/block/by-name/${target} bs=4M conv=fsync 2>/dev/null" >/dev/null
	log "restored ${target} from ${backup} (sha256 $(part_sha "${target}"))"
}

usage() { sed -n '3,20p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; }

case "${1:-}" in
	status)  cmd_status ;;
	stage)   cmd_stage "${2:-}" "${3:-}" ;;
	restore) cmd_restore "${2:-}" ;;
	*) usage; exit 1 ;;
esac
