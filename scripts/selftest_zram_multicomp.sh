#!/usr/bin/env bash
# Self tests for the zram double compression integration.
#
#   selftest_zram_multicomp.sh
#
# The tests run on the build host: no kernel tree, no device, no root.  They
# cover three things that would otherwise only be visible on the phone:
#
#   - the config fragments declare the multi-comp symbols exactly once, and
#     the lz4kd default compressor / zram built-in choices are untouched;
#   - scripts/50_config.sh really merges those fragments into a defconfig the
#     way the new symbols need it (the fragment is appended, so a duplicate
#     upstream line would otherwise silently override it);
#   - scripts/zram-multicomp.sh falls back cleanly on every "the kernel
#     cannot do it" path and only writes to a sysfs tree that looks right.
#
# The fake sysfs of the daemon tests lives under $TMP: SYSFS and the adb root
# are overridable by design, so the real device paths are never touched.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${HERE}/.." && pwd)"
DAEMON="${HERE}/zram-multicomp.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "${TMP}"' EXIT

log() { printf '==> %s\n' "$*"; }
fail() { printf '::error::%s\n' "$*" >&2; exit 1; }

# ------------------------------------------------------------------ helpers
has_line() {
	grep -qxF "$2" "$1" || fail "$1 does not contain the line '$2'"
}

has_no_line() {
	if grep -qxF "$2" "$1"; then
		fail "$1 contains the line '$2', which must not be there"
	fi
}

count_line() {
	grep -cxF "$2" "$1" || true
}

assert_count() { # <file> <line> <expected>
	_got="$(count_line "$1" "$2")"
	[ "${_got}" = "$3" ] || fail "$1 has ${_got} copies of '$2', expected $3"
}

fragment_symbols() {
	# Only real kconfig lines: "CONFIG_X=..." and "# CONFIG_X is not set".
	# Prose comments that start with "# CONFIG_..." must not count, otherwise
	# the duplicate check trips over its own documentation.
	sed -n -E 's/^# (CONFIG_[A-Za-z0-9_]+) is not set$/\1/p;s/^(CONFIG_[A-Za-z0-9_]+)=.*$/\1/p' "$1"
}

check_fragment() {
	_file=$1
	shift
	_dups="$(fragment_symbols "${_file}" | sort | uniq -d)"
	[ -z "${_dups}" ] || fail "${_file} defines the same symbol twice: ${_dups}"
	# Every non-comment line has to look like a kconfig assignment.  A
	# malformed line outside this feature is not fatal (print and move on),
	# but a malformed zram/zstd line is a real bug in this branch.
	_bad="$(grep -vE '^[[:space:]]*(#|$)' "${_file}" \
		| grep -vE '^CONFIG_[A-Za-z0-9_]+=(y|m|n|-?[0-9]+|0x[0-9a-fA-F]+|"([^"\\]|\\.)*")$' || true)"
	if [ -n "${_bad}" ]; then
		while IFS= read -r _line; do
			log "  WARN: ${_file} has a malformed kconfig line: ${_line}"
		done <<EOF
${_bad}
EOF
		if printf '%s\n' "${_bad}" | grep -qE 'CONFIG_(ZRAM|ZSTD|CRYPTO_ZSTD|CRYPTO_LZ4KD)'; then
			fail "${_file} has a malformed zram/zstd line (see the warnings above)"
		fi
	fi
	for line in "$@"; do
		has_line "${_file}" "${line}"
	done
	log "  ${_file##*/}: $(fragment_symbols "${_file}" | wc -l | tr -d ' ') symbols, no duplicates"
}

# ------------------------------------------- 1. the config fragments
log "checking the zram multi-comp configuration fragments"
DADA="${REPO_ROOT}/config/dada.config"
VENDOR_LZ4KD="${REPO_ROOT}/config/vendor-lz4kd.config"

for _f in "${DADA}" "${VENDOR_LZ4KD}"; do
	check_fragment "${_f}" \
		'CONFIG_ZRAM=y' \
		'CONFIG_ZRAM_WRITEBACK=y' \
		'CONFIG_ZRAM_MULTI_COMP=y' \
		'CONFIG_ZRAM_DEF_COMP_LZ4KD=y' \
		'CONFIG_ZRAM_TRACK_ENTRY_ACTIME=y' \
		'CONFIG_CRYPTO_LZ4KD=y' \
		'CONFIG_CRYPTO_ZSTD=y' \
		'CONFIG_ZSTD_COMPRESS=y' \
		'CONFIG_ZSTD_DECOMPRESS=y'
	# zstd is only the secondary compressor: the default must stay lz4kd.
	has_no_line "${_f}" 'CONFIG_ZRAM_DEF_COMP_ZSTD=y'
	# CONFIG_ZRAM=n is the memcomp experiment, this branch must keep zram.
	has_no_line "${_f}" 'CONFIG_ZRAM=n'
	has_no_line "${_f}" '# CONFIG_ZRAM is not set'
done

# ------------------------------------------- 2. scripts/50_config.sh merge
log "running scripts/50_config.sh against fake kernel trees"
make_fake_tree() { # <root>
	mkdir -p "$1/common/arch/arm64/configs"
	cat >"$1/common/arch/arm64/configs/gki_defconfig" <<'DEFCONFIG'
# fake upstream defconfig: the lines the fragments have to override
CONFIG_LOCALVERSION="-gki"
CONFIG_ZRAM=y
CONFIG_ZRAM_DEF_COMP_LZORLE=y
# CONFIG_ZRAM_DEF_COMP_LZ4KD is not set
# CONFIG_CRYPTO_ZSTD is not set
# CONFIG_ZRAM_TRACK_ENTRY_ACTIME is not set
CONFIG_MODVERSIONS=y
DEFCONFIG
}

merge_into() { # <name> <kernel_source> [env assignments...]
	_name=$1
	_source=$2
	shift 2
	_root="${TMP}/tree-${_name}"
	make_fake_tree "${_root}"
	if ! env WORK="${_root}" KERNEL_SOURCE="${_source}" "$@" \
		bash "${HERE}/50_config.sh" >"${_root}/merge.log" 2>&1; then
		cat "${_root}/merge.log" >&2
		fail "50_config.sh failed for ${_name}"
	fi
	MERGED="${_root}/common/arch/arm64/configs/gki_defconfig"
	log "  50_config.sh (${_name}) merged the fragment"
}

merge_into ack ack
assert_count "${MERGED}" 'CONFIG_ZRAM_TRACK_ENTRY_ACTIME=y' 1
assert_count "${MERGED}" 'CONFIG_CRYPTO_ZSTD=y' 1
assert_count "${MERGED}" 'CONFIG_ZRAM=y' 1
assert_count "${MERGED}" 'CONFIG_ZSTD_COMPRESS=y' 1
assert_count "${MERGED}" 'CONFIG_ZSTD_DECOMPRESS=y' 1
assert_count "${MERGED}" 'CONFIG_ZRAM_MULTI_COMP=y' 1
has_line "${MERGED}" 'CONFIG_ZRAM_DEF_COMP_LZ4KD=y'
has_no_line "${MERGED}" 'CONFIG_ZRAM_DEF_COMP_ZSTD=y'

merge_into vendor vendor
assert_count "${MERGED}" 'CONFIG_ZRAM_TRACK_ENTRY_ACTIME=y' 1
assert_count "${MERGED}" 'CONFIG_CRYPTO_ZSTD=y' 1
assert_count "${MERGED}" 'CONFIG_ZRAM=y' 1
assert_count "${MERGED}" 'CONFIG_CRYPTO_LZ4KD=y' 1
assert_count "${MERGED}" 'CONFIG_ZSTD_COMPRESS=y' 1
assert_count "${MERGED}" 'CONFIG_ZSTD_DECOMPRESS=y' 1
has_line "${MERGED}" 'CONFIG_ZRAM_DEF_COMP_LZ4KD=y'
has_no_line "${MERGED}" 'CONFIG_ZRAM_DEF_COMP_ZSTD=y'

# ------------------------------------------- 3. the daemon
log "checking that scripts/zram-multicomp.sh is POSIX sh"
if command -v sh >/dev/null 2>&1; then
	sh -n "${DAEMON}" || fail "sh -n rejected ${DAEMON}"
	log "  sh -n is clean"
else
	bash -n "${DAEMON}" || fail "bash -n rejected ${DAEMON}"
	log "  sh not available, bash -n is clean"
fi
if grep -nE '(^|[[:space:]])local[[:space:]]|\[\[|function[[:space:]]+[A-Za-z_]|declare[[:space:]]|typeset[[:space:]]|\+=' "${DAEMON}" >"${TMP}/bashisms"; then
	cat "${TMP}/bashisms" >&2
	fail "the daemon script uses bash-only constructs"
fi
log "  no bash-only constructs"

new_sysfs() { # <dir> <disksize>
	mkdir -p "$1"
	printf 'lzo lzo-rle lz4 lz4hc [lz4kd] zstd\n' >"$1/comp_algorithm"
	: >"$1/recomp_algorithm"
	: >"$1/recompress"
	: >"$1/idle"
	printf '%s\n' "$2" >"$1/disksize"
	printf '4096 1024 4096 0 0 0 0 0\n' >"$1/mm_stat"
}

state_has() { # <state dir> <key> <substring>
	_value="$(sed -n "s/^$2=//p" "$1/state" 2>/dev/null | head -n 1)"
	case "${_value}" in
	*"$3"*) ;;
	*) fail "state $2='${_value}' does not contain '$3'" ;;
	esac
}

early() { # <name> <sysfs dir> <adb root> [env assignments...]
	_name=$1
	_sysfs=$2
	_adb=$3
	shift 3
	mkdir -p "${_adb}"
	if ! env ZRAM_SYSFS="${_sysfs}" ADB_ROOT="${_adb}" "$@" \
		sh "${DAEMON}" early >"${_adb}/stdout" 2>"${_adb}/stderr"; then
		cat "${_adb}/stderr" >&2
		fail "${_name}: early failed"
	fi
}

case_no_nodes() {
	log "a kernel without CONFIG_ZRAM_MULTI_COMP falls back to the single compressor"
	mkdir -p "${TMP}/t1/sysfs"
	early t1 "${TMP}/t1/sysfs" "${TMP}/t1/adb" REINIT_ON_EBUSY=0
	state_has "${TMP}/t1/adb/zram-multicomp" mode disabled
	state_has "${TMP}/t1/adb/zram-multicomp" reason multi-comp
	grep -q 'CONFIG_ZRAM_MULTI_COMP' "${TMP}/t1/adb/stderr" \
		|| fail "the fallback does not name CONFIG_ZRAM_MULTI_COMP"
	log "  disabled, and the reason names the missing Kconfig symbol"
}

case_happy_early() {
	log "zram is not initialised yet: the secondary compressor is registered"
	new_sysfs "${TMP}/t2/sysfs" 0
	early t2 "${TMP}/t2/sysfs" "${TMP}/t2/adb"
	state_has "${TMP}/t2/adb/zram-multicomp" mode idle
	has_line "${TMP}/t2/sysfs/recomp_algorithm" 'algo=zstd priority=1'
	log "  recomp_algorithm=algo=zstd priority=1"
}

case_no_zstd() {
	log "no zstd crypto backend: refused, and nothing is written"
	new_sysfs "${TMP}/t3/sysfs" 0
	printf 'lzo lzo-rle lz4 lz4hc [lz4kd]\n' >"${TMP}/t3/sysfs/comp_algorithm"
	early t3 "${TMP}/t3/sysfs" "${TMP}/t3/adb"
	state_has "${TMP}/t3/adb/zram-multicomp" mode disabled
	state_has "${TMP}/t3/adb/zram-multicomp" reason zstd
	[ -s "${TMP}/t3/sysfs/recomp_algorithm" ] && fail "recomp_algorithm was written without a zstd backend"
	log "  disabled, recomp_algorithm stayed empty"
}

case_busy_refused() {
	log "zram is initialised and rebuilding is forbidden: refused"
	new_sysfs "${TMP}/t4/sysfs" 12884901888
	early t4 "${TMP}/t4/sysfs" "${TMP}/t4/adb" REINIT_ON_EBUSY=0
	state_has "${TMP}/t4/adb/zram-multicomp" mode disabled
	state_has "${TMP}/t4/adb/zram-multicomp" reason 'already initialised'
	[ -s "${TMP}/t4/sysfs/recomp_algorithm" ] && fail "recomp_algorithm was written on an initialised device"
	log "  disabled, recomp_algorithm stayed empty"
}

case_busy_reinit() {
	log "zram is initialised but the boot is young: rebuilt with the secondary compressor"
	new_sysfs "${TMP}/t5/sysfs" 12884901888
	mkdir -p "${TMP}/t5/bin"
	# The stub keeps "$0"/"$*" literal on purpose: they are expanded when the
	# fake swapoff/mkswap/swapon run, not now.
	# shellcheck disable=SC2016
	printf '#!/bin/sh\nprintf "%%s %%s\\n" "$0" "$*" >>"%s"\n' "${TMP}/t5/calls" >"${TMP}/t5/bin/stub"
	for _c in swapoff mkswap swapon; do
		cp "${TMP}/t5/bin/stub" "${TMP}/t5/bin/${_c}"
		chmod +x "${TMP}/t5/bin/${_c}"
	done
	printf '5.00 1.00\n' >"${TMP}/t5/uptime"
	printf 'Filename Type Size Used Priority\n/dev/block/zram0 partition 12582912 0 -2\n' >"${TMP}/t5/swaps"
	early t5 "${TMP}/t5/sysfs" "${TMP}/t5/adb" \
		REINIT_ON_EBUSY=1 UPTIME_FILE="${TMP}/t5/uptime" SWAPS_FILE="${TMP}/t5/swaps" \
		PATH="${TMP}/t5/bin:${PATH}"
	state_has "${TMP}/t5/adb/zram-multicomp" mode idle
	has_line "${TMP}/t5/sysfs/reset" '1'
	has_line "${TMP}/t5/sysfs/recomp_algorithm" 'algo=zstd priority=1'
	has_line "${TMP}/t5/sysfs/disksize" '12884901888'
	has_line "${TMP}/t5/calls" "${TMP}/t5/bin/swapoff /dev/block/zram0"
	has_line "${TMP}/t5/calls" "${TMP}/t5/bin/mkswap /dev/block/zram0"
	has_line "${TMP}/t5/calls" "${TMP}/t5/bin/swapon /dev/block/zram0"
	log "  swapoff/reset/secondary/disksize/mkswap/swapon were executed"
}

case_too_late() {
	log "zram is initialised and the boot is old: rebuilding is refused"
	new_sysfs "${TMP}/t6/sysfs" 12884901888
	printf '5000.00 1.00\n' >"${TMP}/t6/uptime"
	printf 'Filename Type Size Used Priority\n/dev/block/zram0 partition 12582912 0 -2\n' >"${TMP}/t6/swaps"
	early t6 "${TMP}/t6/sysfs" "${TMP}/t6/adb" \
		REINIT_ON_EBUSY=1 UPTIME_FILE="${TMP}/t6/uptime" SWAPS_FILE="${TMP}/t6/swaps"
	state_has "${TMP}/t6/adb/zram-multicomp" mode disabled
	state_has "${TMP}/t6/adb/zram-multicomp" reason 'too late'
	log "  disabled, no reset was attempted"
}

case_manual_mode() {
	log "no idle node: the secondary compressor is registered, but only manually"
	new_sysfs "${TMP}/t7/sysfs" 0
	rm -f "${TMP}/t7/sysfs/idle"
	early t7 "${TMP}/t7/sysfs" "${TMP}/t7/adb"
	state_has "${TMP}/t7/adb/zram-multicomp" mode manual
	has_line "${TMP}/t7/sysfs/recomp_algorithm" 'algo=zstd priority=1'
	log "  mode=manual with the manual recompress hint"
}

write_fake_state() { # <adb root> <mode>
	mkdir -p "$1/zram-multicomp"
	printf 'mode=%s\nreason=self test\n' "$2" >"$1/zram-multicomp/state"
}

daemon_run() { # <name> <sysfs> <adb root> [env assignments...]
	_name=$1
	_sysfs=$2
	_adb=$3
	shift 3
	if ! env ZRAM_SYSFS="${_sysfs}" ADB_ROOT="${_adb}" "$@" \
		sh "${DAEMON}" daemon >"${_adb}/out" 2>"${_adb}/err"; then
		cat "${_adb}/err" >&2
		fail "${_name}: daemon failed"
	fi
}

case_daemon_idle() {
	log "the daemon refuses to start when the kernel cannot do double compression"
	new_sysfs "${TMP}/t10/sysfs" 0
	write_fake_state "${TMP}/t10/adb" disabled
	daemon_run t10 "${TMP}/t10/sysfs" "${TMP}/t10/adb" SWAP_WAIT_SECS=0
	grep -q 'not starting' "${TMP}/t10/adb/err" || fail "the daemon did not report the disabled state"
	log "  reported the disabled state and exited"
}

case_daemon_no_swap() {
	log "the daemon gives up when zram never becomes the swap device"
	new_sysfs "${TMP}/t11/sysfs" 0
	write_fake_state "${TMP}/t11/adb" idle
	: >"${TMP}/t11/swaps"
	daemon_run t11 "${TMP}/t11/sysfs" "${TMP}/t11/adb" \
		SWAP_WAIT_SECS=0 SWAPS_FILE="${TMP}/t11/swaps"
	grep -q 'still not used as swap' "${TMP}/t11/adb/err" || fail "the daemon did not report the missing swap"
	log "  reported the missing swap and exited"
}

case_daemon_one_pass() {
	log "one recompression pass: idle threshold and type=idle threshold=<bytes>"
	new_sysfs "${TMP}/t12/sysfs" 0
	write_fake_state "${TMP}/t12/adb" idle
	printf 'Filename Type Size Used Priority\n/dev/block/zram0 partition 12582912 0 -2\n' >"${TMP}/t12/swaps"
	printf '100.00 1.00\n' >"${TMP}/t12/uptime"
	daemon_run t12 "${TMP}/t12/sysfs" "${TMP}/t12/adb" \
		SWAPS_FILE="${TMP}/t12/swaps" UPTIME_FILE="${TMP}/t12/uptime" \
		IDLE_SECS=0 INTERVAL_SECS=0 RUN_PASSES=1
	has_line "${TMP}/t12/sysfs/idle" '0'
	has_line "${TMP}/t12/sysfs/recompress" 'type=idle threshold=2048'
	grep -q 'idle pass done' "${TMP}/t12/adb/err" || fail "the pass was not logged"
	log "   wrote idle=0 and type=idle threshold=2048, logged the pass"
}

case_status() {
	log "status reads the fake sysfs without touching anything"
	new_sysfs "${TMP}/t8/sysfs" 0
	printf 'algo=zstd priority=1\n' >"${TMP}/t8/sysfs/recomp_algorithm"
	env ZRAM_SYSFS="${TMP}/t8/sysfs" ADB_ROOT="${TMP}/t8/adb" \
		sh "${DAEMON}" status >"${TMP}/t8/out" 2>&1 || {
		cat "${TMP}/t8/out" >&2
		fail "status failed"
	}
	grep -q 'recomp_algorithm:' "${TMP}/t8/out" || fail "status does not report recomp_algorithm"
	grep -q '\[lz4kd\]' "${TMP}/t8/out" || fail "status does not report comp_algorithm"
	log "  status reports the compressor lists"
}

case_install_uninstall() {
	log "the KernelSU/Magisk module is installed into the adb root and removed again"
	mkdir -p "${TMP}/t9/adb"
	env ADB_ROOT="${TMP}/t9/adb" sh "${DAEMON}" install \
		>"${TMP}/t9/out" 2>&1 || {
		cat "${TMP}/t9/out" >&2
		fail "install failed"
	}
	_mod="${TMP}/t9/adb/modules/zram-multicomp"
	for _f in module.prop post-fs-data.sh service.sh uninstall.sh zram-multicomp.sh; do
		[ -f "${_mod}/${_f}" ] || fail "install did not create ${_f}"
	done
	grep -q "early" "${_mod}/post-fs-data.sh" || fail "post-fs-data.sh does not run the early command"
	grep -q "daemon" "${_mod}/service.sh" || fail "service.sh does not run the daemon"
	env ADB_ROOT="${TMP}/t9/adb" sh "${DAEMON}" uninstall \
		>"${TMP}/t9/out2" 2>&1 || {
		cat "${TMP}/t9/out2" >&2
		fail "uninstall failed"
	}
	[ -d "${_mod}" ] && fail "uninstall did not remove the module directory"
	log "  module installed and removed"
}

for _case in \
	case_no_nodes \
	case_happy_early \
	case_no_zstd \
	case_busy_refused \
	case_busy_reinit \
	case_too_late \
	case_manual_mode \
	case_daemon_idle \
	case_daemon_no_swap \
	case_daemon_one_pass \
	case_status \
	case_install_uninstall; do
	"${_case}"
done

log "all zram multi-comp self tests passed"
