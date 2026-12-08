#!/usr/bin/env bash
# Check that the kernel really exports the vendor symbols the OEM modules of
# the device import from the kernel itself.
#
# This is the check that separates the two bases:
#
#   * the pure ACK tree (android15-6.6) does not implement the Qualcomm
#     ipc_logging / smem / ssr code, so every OEM module that imports one of
#     those symbols fails to load with "Unknown symbol".  The display, the
#     touch and the haptics modules are among them, and a phone without a
#     display driver is a phone that sits on the first screen.
#
#   * the vendor tree (Qualcomm/Lineage) implements them, so the modules load
#     unmodified.
#
# The symbol list lives in config/vendor-symbols.txt.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
source "${HERE}/lib.sh"

WORK="${WORK:?WORK is not set}"
REPO_ROOT="$(cd "${HERE}/.." && pwd)"
KERNEL_SOURCE="${KERNEL_SOURCE:-ack}"
LIST="${REPO_ROOT}/config/vendor-symbols.txt"

require_file "${LIST}" "the vendor symbol list"

# The exported symbols of the kernel: vmlinux.symvers holds the symbols the
# kernel itself exports, Module.symvers the ones the modules export.
SYMBOLS="$(mktemp)"
trap 'rm -f "${SYMBOLS}"' EXIT
: >"${SYMBOLS}"
for f in "${WORK}/out/vmlinux.symvers" "${WORK}/out/Module.symvers"; do
	if [ -f "${f}" ]; then
		awk '{print $2}' "${f}" >>"${SYMBOLS}"
		log "read $(basename "${f}") ($(wc -l <"${f}") symbols)"
	fi
done
[ -s "${SYMBOLS}" ] || die "no symbol table found in ${WORK}/out"

log "checking the vendor symbols the OEM modules need"
missing=0
checked=0
while read -r sym; do
	case "${sym}" in ''|\#*) continue ;; esac
	checked=$((checked + 1))
	if ! grep -qxF "${sym}" "${SYMBOLS}"; then
		missing=$((missing + 1))
		warn "missing vendor symbol: ${sym}"
	fi
done <"${LIST}"

log "${checked} symbol(s) checked, ${missing} missing"

if [ "${missing}" -gt 0 ]; then
	if [ "${KERNEL_SOURCE}" = "vendor" ]; then
		die "${missing} vendor symbol(s) are missing: the OEM modules that import them cannot load"
	fi
	warn "the ACK base does not export the vendor symbols - the OEM modules that import them cannot load."
	warn "Use the vendor base (kernel_source=vendor) for a kernel that boots on the device."
fi

log "vendor symbol check done"
