#!/usr/bin/env bash
# Shared helpers for the Xiaomi 15 (dada) GKI build scripts.

set -euo pipefail

log()  { echo "==> $*"; }
warn() { echo "::warning::$*" >&2; }
die()  { echo "::error::$*" >&2; exit 1; }

# fetch <url> <output> - download with retries.
# Returns 1 when the download failed, so that the caller can try the next
# mirror.  (An earlier version aborted here, which meant a single broken
# mirror killed the whole build.)
fetch() {
	local url="$1" out="$2" attempt
	for attempt in 1 2 3; do
		log "download (attempt ${attempt}/3): ${url}"
		if curl -fL --retry 2 --retry-delay 5 \
			--connect-timeout 30 --max-time 3600 \
			-o "${out}" "${url}"; then
			return 0
		fi
		warn "download failed: ${url}"
		sleep 5
	done
	return 1
}

# fetch_first <output> <url> [url...] - try every url in order.
# Returns 1 when none of them worked (the caller decides what to do).
fetch_first() {
	local out="$1"; shift
	local url
	for url in "$@"; do
		if fetch "${url}" "${out}.part"; then
			mv -f "${out}.part" "${out}"
			return 0
		fi
		rm -f "${out}.part"
	done
	return 1
}

# require_file <path> <what>
require_file() {
	[ -f "$1" ] || die "$2 not found: $1"
}

# strings_dump <image> <outfile> - write the printable strings of an image to
# a file.
#
# Do not pipe `strings` into a grep that exits early (`grep -m1`, `grep -q`):
# the grep closes the pipe, `strings` dies with SIGPIPE (exit 141) and with
# `set -o pipefail` that aborts the whole build script.  Dumping to a file
# first and grepping the file removes the race completely.
strings_dump() {
	strings "$1" >"$2" 2>/dev/null || true
}

# kernel_release <image> - print the "Linux version 6.6.118-..." string of a
# kernel image.  Safe against the SIGPIPE trap described above.
kernel_release() {
	local image="$1" tmp
	tmp="$(mktemp)"
	strings_dump "${image}" "${tmp}"
	grep -m1 -oE 'Linux version [0-9][^ ]*' "${tmp}" | head -n1 | cut -d' ' -f3 || true
	rm -f "${tmp}"
}

# tree_root <dir> - find the directory that holds arch/arm64/configs/gki_defconfig
tree_root() {
	local found
	found="$(find "$1" -maxdepth 4 -type f -path '*/arch/arm64/configs/gki_defconfig' -print -quit)"
	[ -n "${found}" ] || return 1
	found="${found%/arch/arm64/configs/gki_defconfig}"
	printf '%s' "${found}"
}
