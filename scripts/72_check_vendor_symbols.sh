#!/usr/bin/env bash
# Compare the exported symbols of the built kernel with the symbols the OEM
# vendor modules of the device import from the kernel.
#
# Why this matters
# ---------------
# The OEM modules of the Xiaomi 15 (dada) are built against the OEM's own
# kernel tree.  When they are loaded on a different kernel, every symbol that
# only the OEM tree implements has to be provided by something:
#
#   * the kernel itself (vmlinux), or
#   * another module that is already loaded.
#
# The pure ACK tree implements a whole family of these symbols
# (ipc_log_*, altmode_*, llcc_*, mca_*, qcom_smem_*, walt_*, synx_* ...)
# nowhere.  The modules that need them - the display driver, the touch
# driver, the haptics driver - then fail to load, and the phone ends up on
# the first screen without a display.
#
# The script does not fail the build on a missing symbol: some of the
# symbols are provided by the GKI modules that ship in /system_dlkm, and
# whether they are built into the kernel or into a module depends on the
# configuration.  It writes a report instead, so the two bases can be
# compared with numbers.
#
#   config/oem-module-symbols.txt    the 1844 symbols the OEM modules import
#   config/vendor-symbols.txt        the vendor private symbols that only a
#                                    vendor tree implements
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
source "${HERE}/lib.sh"

WORK="${WORK:?WORK is not set}"
REPO_ROOT="$(cd "${HERE}/.." && pwd)"
KERNEL_SOURCE="${KERNEL_SOURCE:-ack}"
OUTDIR="${OUTDIR:-${WORK}/artifacts}"
OEM_LIST="${REPO_ROOT}/config/oem-module-symbols.txt"
VENDOR_LIST="${REPO_ROOT}/config/vendor-symbols.txt"

require_file "${OEM_LIST}" "the OEM symbol list"
require_file "${VENDOR_LIST}" "the vendor symbol list"
mkdir -p "${OUTDIR}"

# The exported symbols of the kernel: vmlinux.symvers holds what the kernel
# itself exports, Module.symvers the modules (it also contains the kernel
# symbols when the modules were built).
SYMBOLS="$(mktemp)"
REPORT="${OUTDIR}/vendor-symbol-report.txt"
trap 'rm -f "${SYMBOLS}"' EXIT
: >"${SYMBOLS}"
for f in "${WORK}/out/vmlinux.symvers" "${WORK}/out/Module.symvers"; do
	if [ -f "${f}" ]; then
		awk '{print $2}' "${f}" >>"${SYMBOLS}"
		log "read $(basename "${f}") ($(wc -l <"${f}") symbols)"
	fi
done
[ -s "${SYMBOLS}" ] || die "no symbol table found in ${WORK}/out"
sort -u -o "${SYMBOLS}" "${SYMBOLS}"

count_present() {
	local list="$1" present=0 total=0 sym
	while read -r sym; do
		case "${sym}" in ''|\#*) continue ;; esac
		total=$((total + 1))
		if grep -qxF "${sym}" "${SYMBOLS}"; then
			present=$((present + 1))
		fi
	done <"${list}"
	printf '%s %s' "${present}" "${total}"
}

OEM_PRESENT="$(count_present "${OEM_LIST}")"
VENDOR_PRESENT="$(count_present "${VENDOR_LIST}")"
OEM_P="${OEM_PRESENT%% *}"; OEM_T="${OEM_PRESENT##* }"
VEN_P="${VENDOR_PRESENT%% *}"; VEN_T="${VENDOR_PRESENT##* }"

{
	echo "exported symbols in this kernel: $(wc -l <"${SYMBOLS}")"
	echo
	echo "base tree                 : ${KERNEL_SOURCE}"
	echo "OEM module symbols present: ${OEM_P} / ${OEM_T}"
	echo "vendor private symbols    : ${VEN_P} / ${VEN_T} present"
	echo
	echo "The OEM modules import ${OEM_T} symbols that the ACK tree does not export."
	echo "The higher this number, the more of the OEM modules can be loaded."
	echo
	echo "=== vendor private symbols, one per line, present/missing ==="
	while read -r sym; do
		case "${sym}" in ''|\#*) continue ;; esac
		if grep -qxF "${sym}" "${SYMBOLS}"; then
			echo "present  ${sym}"
		else
			echo "MISSING  ${sym}"
		fi
	done <"${VENDOR_LIST}"
	echo
	echo "=== every OEM module symbol, present/missing ==="
	while read -r sym; do
		case "${sym}" in ''|\#*) continue ;; esac
		if grep -qxF "${sym}" "${SYMBOLS}"; then
			echo "present  ${sym}"
		else
			echo "MISSING  ${sym}"
		fi
	done <"${OEM_LIST}"
} >"${REPORT}"

# The symbol tables themselves are part of the artifacts: with them the user
# can run scripts/check_module_loadability.py against the real module set of
# the device and see exactly which modules cannot be loaded.
for f in "${WORK}/out/vmlinux.symvers" "${WORK}/out/Module.symvers"; do
	if [ -f "${f}" ]; then
		cp -f "${f}" "${OUTDIR}/$(basename "${f}")"
		log "symbol table: ${OUTDIR}/$(basename "${f}")"
	fi
done

log "OEM module symbols present: ${OEM_P}/${OEM_T}"
log "vendor private symbols:    ${VEN_P}/${VEN_T}"
log "report: ${REPORT}"
cat "${REPORT}"
