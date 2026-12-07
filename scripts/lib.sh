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

# tree_root <dir> - find the directory that holds arch/arm64/configs/gki_defconfig
tree_root() {
	local found
	found="$(find "$1" -maxdepth 4 -type f -path '*/arch/arm64/configs/gki_defconfig' -print -quit)"
	[ -n "${found}" ] || return 1
	found="${found%/arch/arm64/configs/gki_defconfig}"
	printf '%s' "${found}"
}
