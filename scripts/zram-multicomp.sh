#!/system/bin/sh
# zram-multicomp.sh - enable and drive zram double compression on the device.
#
#   sh zram-multicomp.sh early      at post-fs-data: register the secondary
#                                   compressor before zram is initialised
#   sh zram-multicomp.sh daemon     late_start: mark cold pages idle and
#                                   recompress them, in a loop
#   sh zram-multicomp.sh status     print what the kernel currently does
#   sh zram-multicomp.sh install    install the KernelSU/Magisk autostart module
#   sh zram-multicomp.sh uninstall  stop the daemon and remove the module
#   sh zram-multicomp.sh rollback   = uninstall, plus the manual rollback hint
#
# The kernel side (which Kconfig symbols, why, and what it costs) is documented
# in docs/zram-multicomp.md.  This file only uses POSIX sh so that it runs under
# Android's toybox sh and mksh as well as under bash on the build host; it is
# normally exercised by scripts/selftest_zram_multicomp.sh, not on a phone.
#
# Exit codes: 0 = the request was handled (this includes "the kernel cannot do
# it, so the device keeps the single compressor" - that is a fallback, not an
# error), 1 = the requested setup failed, 2 = usage error.

set -u

# --------------------------------------------------------------- parameters
# Every knob can be overridden from the environment; the defaults are the
# conservative ones described in the documentation.
ZRAM_DEV=${ZRAM_DEV:-zram0}
ZRAM_SYSFS=${ZRAM_SYSFS:-/sys/block/$ZRAM_DEV}
PRIMARY_ALGO=${PRIMARY_ALGO:-lz4kd}
SECONDARY_ALGO=${SECONDARY_ALGO:-zstd}
SECONDARY_PRIO=${SECONDARY_PRIO:-1}
# Only pages that are at least this old (seconds) are marked idle.  Never go
# below one hour: below that the pass runs on pages that are still hot.
IDLE_SECS=${IDLE_SECS:-3600}
# Only pages whose compressed size is at least this big are recompressed.  A
# page that lz4kd already squeezed below 2 KiB does not get meaningfully
# smaller with zstd, and every candidate costs a decompress + compress cycle.
THRESHOLD_BYTES=${THRESHOLD_BYTES:-2048}
INTERVAL_SECS=${INTERVAL_SECS:-1800}
# If zram is already initialised when this script runs (the vendor zram setup
# won the race), recomp_algorithm cannot be changed any more and the only way
# is to rebuild zram.  That is safe right after boot and refused later: the
# uptime guard below is what makes it safe.
REINIT_ON_EBUSY=${REINIT_ON_EBUSY:-1}
REINIT_MAX_UPTIME=${REINIT_MAX_UPTIME:-120}
UPTIME_FILE=${UPTIME_FILE:-/proc/uptime}
SWAPS_FILE=${SWAPS_FILE:-/proc/swaps}
# How long the daemon waits for zram to become the swap device before it gives
# up; RUN_PASSES > 0 stops after that many recompression passes (used by the
# self test, the default 0 means "loop forever").
SWAP_WAIT_SECS=${SWAP_WAIT_SECS:-600}
RUN_PASSES=${RUN_PASSES:-0}
# ADB_ROOT exists so that the self test can run the install/uninstall paths in
# a temporary directory instead of the real /data/adb.
ADB_ROOT=${ADB_ROOT:-/data/adb}
STATE_DIR=${STATE_DIR:-$ADB_ROOT/zram-multicomp}
MODULE_DIR=${MODULE_DIR:-$ADB_ROOT/modules/zram-multicomp}
LOG_FILE=${LOG_FILE:-$STATE_DIR/zram-multicomp.log}
STATE_FILE=$STATE_DIR/state
PID_FILE=$STATE_DIR/daemon.pid
SWAP_DEV=${SWAP_DEV:-/dev/block/$ZRAM_DEV}

# The last failure detail, reported instead of a bare "failed".
LAST_ERROR=

# ------------------------------------------------------------------- output
log_line() {
	printf 'zram-multicomp: %s\n' "$*" >&2
	if [ -d "$STATE_DIR" ]; then
		printf '%s zram-multicomp: %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" \
			>>"$LOG_FILE" 2>/dev/null || :
	fi
}

ensure_state_dir() {
	[ -d "$STATE_DIR" ] && return 0
	mkdir -p "$STATE_DIR" 2>/dev/null && return 0
	return 1
}

write_state() {
	# write_state <mode> <reason>
	ensure_state_dir || return 1
	{
		printf 'mode=%s\n' "$1"
		printf 'reason=%s\n' "$2"
		printf 'primary=%s\n' "$PRIMARY_ALGO"
		printf 'secondary=%s\n' "$SECONDARY_ALGO"
		printf 'priority=%s\n' "$SECONDARY_PRIO"
		printf 'idle_secs=%s\n' "$IDLE_SECS"
		printf 'threshold_bytes=%s\n' "$THRESHOLD_BYTES"
		printf 'interval_secs=%s\n' "$INTERVAL_SECS"
		printf 'updated=%s\n' "$(date '+%Y-%m-%d %H:%M:%S')"
	} >"$STATE_FILE" 2>/dev/null
}

state_get() {
	[ -f "$STATE_FILE" ] || return 1
	sed -n "s/^$1=//p" "$STATE_FILE" 2>/dev/null | head -n 1
}

# --------------------------------------------------------------- sysfs I/O
attr_read() {
	cat "$1" 2>/dev/null || :
}

attr_write() {
	# attr_write <path> <value>; sets LAST_ERROR on failure.
	_err=$( { printf '%s\n' "$2" >"$1"; } 2>&1 )
	_rc=$?
	if [ "$_rc" -eq 0 ]; then
		LAST_ERROR=
		return 0
	fi
	LAST_ERROR=${_err:-exit status $_rc}
	return 1
}

algorithm_list() {
	# "lzo lz4 [lz4kd] zstd" -> "lzo lz4 lz4kd zstd"
	attr_read "$ZRAM_SYSFS/comp_algorithm" | tr -d '[]' | tr -s ' \t\n' ' '
}

algorithm_available() {
	case " $(algorithm_list) " in
	*" $1 "*) return 0 ;;
	esac
	return 1
}

device_initialized() {
	# Do not compare numerically: Android's toybox test truncates to 32 bits,
	# so 17179869184 (a 16 GiB zram) reads as 0 and the caller would take the
	# "not initialised yet" path and then fail with -EBUSY.  Any non-zero
	# decimal string means initialised.
	_disk=$(attr_read "$ZRAM_SYSFS/disksize")
	case "$_disk" in
	'' | 0 | *[!0-9]*) return 1 ;;
	esac
	return 0
}

swap_active() {
	# /proc/swaps puts the device in the first column.
	awk -v dev="$SWAP_DEV" '$1 == dev { found = 1 } END { exit(found ? 0 : 1) }' \
		"$SWAPS_FILE" 2>/dev/null
}

uptime_seconds() {
	cut -d' ' -f1 "$UPTIME_FILE" 2>/dev/null | cut -d. -f1
}

mm_usage() {
	# compr_data_size / mem_used of mm_stat, the two numbers recompression
	# is supposed to move.
	awk 'NR == 1 { printf "%s/%s", $2, $3 }' "$ZRAM_SYSFS/mm_stat" 2>/dev/null || :
}

# -------------------------------------------------------------- the work
set_secondary() {
	# recomp_algorithm only accepts writes while the device is not
	# initialised; the kernel answers -EBUSY afterwards.
	if ! attr_write "$ZRAM_SYSFS/recomp_algorithm" \
		"algo=$SECONDARY_ALGO priority=$SECONDARY_PRIO"; then
		return 1
	fi
	_show=$(attr_read "$ZRAM_SYSFS/recomp_algorithm")
	# The kernel echoes the list back as "#1: lzo lzo-rle lz4 [zstd]".  Accept
	# the raw "algo=... priority=..." form too: the self test uses a plain
	# file as the sysfs attribute, which cannot reformat the write.
	case "$_show" in
	*"[$SECONDARY_ALGO]"* | *"algo=$SECONDARY_ALGO "*) return 0 ;;
	esac
	LAST_ERROR="recomp_algorithm reads back as '${_show}'"
	return 1
}

reinit_device() {
	# Rebuild an already initialised zram so that the secondary compressor
	# can be registered.  Only called while the boot is still young; the
	# swap contents are written back to nothing (they are dropped), which is
	# acceptable in the first two minutes of a boot and nowhere else.
	_disk=$(attr_read "$ZRAM_SYSFS/disksize")
	[ -n "$_disk" ] || {
		LAST_ERROR="cannot read $ZRAM_SYSFS/disksize"
		return 1
	}
	_was_swap=0
	if swap_active; then
		command -v swapoff >/dev/null 2>&1 || {
			LAST_ERROR="swapoff is not available"
			return 1
		}
		if ! swapoff "$SWAP_DEV" 2>/dev/null; then
			LAST_ERROR="swapoff $SWAP_DEV failed"
			return 1
		fi
		_was_swap=1
	fi
	if ! attr_write "$ZRAM_SYSFS/reset" 1; then
		LAST_ERROR="reset failed: $LAST_ERROR"
		return 1
	fi
	if ! set_secondary; then
		return 1
	fi
	if ! attr_write "$ZRAM_SYSFS/disksize" "$_disk"; then
		LAST_ERROR="restoring disksize failed: $LAST_ERROR"
		return 1
	fi
	if [ "$_was_swap" = "1" ]; then
		command -v mkswap >/dev/null 2>&1 || {
			LAST_ERROR="mkswap is not available"
			return 1
		}
		if ! mkswap "$SWAP_DEV" >/dev/null 2>&1; then
			LAST_ERROR="mkswap $SWAP_DEV failed"
			return 1
		fi
		command -v swapon >/dev/null 2>&1 || {
			LAST_ERROR="swapon is not available"
			return 1
		}
		if ! swapon "$SWAP_DEV" 2>/dev/null; then
			LAST_ERROR="swapon $SWAP_DEV failed"
			return 1
		fi
	fi
	log_line "zram0 was rebuilt to register $SECONDARY_ALGO (disksize $_disk preserved)"
	return 0
}

cmd_early() {
	ensure_state_dir || log_line "warning: $STATE_DIR is not writable, state and log stay in memory"

	if [ ! -e "$ZRAM_SYSFS/recomp_algorithm" ] || [ ! -e "$ZRAM_SYSFS/recompress" ]; then
		write_state disabled "no multi-comp nodes under $ZRAM_SYSFS: this kernel does not have CONFIG_ZRAM_MULTI_COMP; the device keeps the single compressor ($PRIMARY_ALGO)"
		log_line "disabled: $ZRAM_SYSFS/recomp_algorithm is missing (CONFIG_ZRAM_MULTI_COMP is off); the device keeps the single compressor $PRIMARY_ALGO"
		return 0
	fi

	if ! algorithm_available "$SECONDARY_ALGO"; then
		write_state disabled "the secondary compressor $SECONDARY_ALGO is not registered: CONFIG_CRYPTO_ZSTD (or CONFIG_ZSTD_COMPRESS/DECOMPRESS) is off; the device keeps the single compressor ($PRIMARY_ALGO)"
		log_line "disabled: $SECONDARY_ALGO is not listed in $ZRAM_SYSFS/comp_algorithm; the device keeps the single compressor $PRIMARY_ALGO"
		return 0
	fi

	if device_initialized; then
		_disk=$(attr_read "$ZRAM_SYSFS/disksize")
		if [ "$REINIT_ON_EBUSY" != "1" ]; then
			write_state disabled "$ZRAM_DEV is already initialised (disksize ${_disk}): recomp_algorithm can only be set before disksize, and REINIT_ON_EBUSY=0 forbids rebuilding it; the device keeps the single compressor ($PRIMARY_ALGO)"
			log_line "disabled: $ZRAM_DEV is already initialised and REINIT_ON_EBUSY=0; the device keeps the single compressor $PRIMARY_ALGO"
			return 0
		fi
		_now=$(uptime_seconds)
		if [ -n "$_now" ] && [ "$_now" -gt "$REINIT_MAX_UPTIME" ]; then
			write_state disabled "too late: $ZRAM_DEV is already initialised and the boot is ${_now}s old (> ${REINIT_MAX_UPTIME}s); rebuilding zram now would throw away live swap, so the device keeps the single compressor ($PRIMARY_ALGO)"
			log_line "disabled: too late to rebuild $ZRAM_DEV (uptime ${_now}s > ${REINIT_MAX_UPTIME}s); the device keeps the single compressor $PRIMARY_ALGO"
			return 0
		fi
		log_line "$ZRAM_DEV is already initialised, rebuilding it now to register $SECONDARY_ALGO"
		if ! reinit_device; then
			write_state disabled "rebuilding $ZRAM_DEV failed: $LAST_ERROR; the device keeps the single compressor ($PRIMARY_ALGO)"
			log_line "disabled: rebuilding $ZRAM_DEV failed: $LAST_ERROR"
			return 0
		fi
	elif ! set_secondary; then
		write_state disabled "writing the secondary compressor to recomp_algorithm failed: $LAST_ERROR; the device keeps the single compressor ($PRIMARY_ALGO)"
		log_line "disabled: setting $SECONDARY_ALGO failed: $LAST_ERROR; the device keeps the single compressor $PRIMARY_ALGO"
		return 0
	fi

	if [ -e "$ZRAM_SYSFS/idle" ]; then
		write_state idle "secondary compressor $SECONDARY_ALGO registered with priority $SECONDARY_PRIO; pages older than ${IDLE_SECS}s are recompressed every ${INTERVAL_SECS}s (threshold ${THRESHOLD_BYTES} bytes)"
		log_line "enabled: primary=$PRIMARY_ALGO secondary=$SECONDARY_ALGO priority=$SECONDARY_PRIO idle=${IDLE_SECS}s threshold=${THRESHOLD_BYTES}B interval=${INTERVAL_SECS}s"
	else
		write_state manual "the secondary compressor is registered, but $ZRAM_SYSFS/idle is missing, so the daemon will not recompress by itself; trigger it by hand with 'echo threshold=$THRESHOLD_BYTES > $ZRAM_SYSFS/recompress'"
		log_line "enabled (manual): $SECONDARY_ALGO registered, but the idle node is missing; no automatic recompression"
	fi
	return 0
}

cmd_daemon() {
	_mode=$(state_get mode) || _mode=
	if [ "$_mode" != "idle" ]; then
		log_line "daemon: not starting (mode=${_mode:-unknown}: $(state_get reason))"
		return 0
	fi
	ensure_state_dir || {
		log_line "daemon: $STATE_DIR is not writable"
		return 1
	}

	_waited=0
	while ! swap_active; do
		_waited=$((_waited + 10))
		if [ "$_waited" -ge "$SWAP_WAIT_SECS" ]; then
			log_line "daemon: $SWAP_DEV is still not used as swap after ${_waited}s; stopping"
			return 0
		fi
		sleep 10
	done

	printf '%s\n' "$$" >"$PID_FILE" 2>/dev/null || :
	log_line "daemon: started (pid $$): idle=${IDLE_SECS}s threshold=${THRESHOLD_BYTES}B interval=${INTERVAL_SECS}s"

	_passes=0
	while :; do
		sleep "$INTERVAL_SECS"
		if [ -f "$MODULE_DIR/disable" ]; then
			log_line "daemon: the module is disabled, stopping"
			break
		fi
		_now=$(uptime_seconds)
		if [ -n "$_now" ] && [ "$_now" -lt "$IDLE_SECS" ]; then
			continue
		fi
		_before=$(mm_usage)
		if ! attr_write "$ZRAM_SYSFS/idle" "$IDLE_SECS"; then
			if [ -e "$ZRAM_SYSFS/idle" ]; then
				log_line "daemon: the kernel rejected 'idle=$IDLE_SECS' ($LAST_ERROR); access-time tracking is off, switching to manual mode"
				write_state manual "the kernel rejected the idle threshold '$IDLE_SECS' ($LAST_ERROR): CONFIG_ZRAM_TRACK_ENTRY_ACTIME is off; trigger recompression by hand with 'echo threshold=$THRESHOLD_BYTES > $ZRAM_SYSFS/recompress'"
			fi
			break
		fi
		if ! attr_write "$ZRAM_SYSFS/recompress" "type=idle threshold=$THRESHOLD_BYTES"; then
			log_line "daemon: recompress pass failed: $LAST_ERROR"
			continue
		fi
		_after=$(mm_usage)
		log_line "daemon: idle pass done (compr_data_size/mem_used: ${_before:-?} -> ${_after:-?})"
		_passes=$((_passes + 1))
		if [ "$RUN_PASSES" -gt 0 ] && [ "$_passes" -ge "$RUN_PASSES" ]; then
			log_line "daemon: stopping after ${_passes} pass(es)"
			break
		fi
	done

	rm -f "$PID_FILE" 2>/dev/null || :
	return 0
}

cmd_stop() {
	if [ -f "$PID_FILE" ]; then
		_pid=$(cat "$PID_FILE" 2>/dev/null || :)
		case "$_pid" in
		'' | *[!0-9]*) ;;
		*) kill "$_pid" 2>/dev/null || : ;;
		esac
		rm -f "$PID_FILE" 2>/dev/null || :
		log_line "stopped the daemon (pid ${_pid:-unknown})"
	fi
	return 0
}

cmd_status() {
	printf 'device:            %s\n' "$ZRAM_SYSFS"
	printf 'state:             %s\n' "${STATE_FILE}"
	printf 'mode:              %s\n' "$(state_get mode || : )"
	printf 'reason:            %s\n' "$(state_get reason || : )"
	printf 'comp_algorithm:    %s\n' "$(attr_read "$ZRAM_SYSFS/comp_algorithm")"
	printf 'recomp_algorithm:  %s\n' "$(attr_read "$ZRAM_SYSFS/recomp_algorithm")"
	printf 'disksize:          %s\n' "$(attr_read "$ZRAM_SYSFS/disksize")"
	printf 'idle node:         %s\n' "$(if [ -e "$ZRAM_SYSFS/idle" ]; then printf present; else printf MISSING; fi)"
	printf 'mm_stat (orig compr mem): %s\n' "$(attr_read "$ZRAM_SYSFS/mm_stat")"
	_swap=$(awk -v dev="$SWAP_DEV" '$1 == dev' "$SWAPS_FILE" 2>/dev/null || :)
	printf 'swap:              %s\n' "$(if [ -n "$_swap" ]; then printf '%s' "$_swap"; else printf 'not active'; fi)"
	printf 'daemon pid:        %s\n' "$(cat "$PID_FILE" 2>/dev/null || printf 'not running')"
	return 0
}

cmd_install() {
	[ -d "$ADB_ROOT" ] || {
		log_line "install: $ADB_ROOT does not exist, is this really an Android device?"
		return 1
	}
	mkdir -p "$MODULE_DIR" || {
		log_line "install: cannot create $MODULE_DIR"
		return 1
	}
	_self=$(cd "$(dirname "$0")" && pwd)/$(basename "$0")
	cp -f "$_self" "$MODULE_DIR/zram-multicomp.sh" || {
		log_line "install: cannot copy the script to $MODULE_DIR"
		return 1
	}
	chmod 755 "$MODULE_DIR/zram-multicomp.sh" 2>/dev/null || :

	cat >"$MODULE_DIR/module.prop" <<'MODULEPROP'
id=zram-multicomp
name=zram double compression (lz4kd + zstd)
version=1.0.0
versionCode=1
author=kernel_xiaomi_dada_gki feat/zram-multicomp
description=Registers zstd as the zram secondary compressor before zram is initialised and recompresses cold pages every 30 minutes. See docs/zram-multicomp.md.
MODULEPROP

	cat >"$MODULE_DIR/post-fs-data.sh" <<'POSTFS'
#!/system/bin/sh
# Runs before zygote.  zram may or may not be initialised by now; the script
# handles both cases (see "early" in zram-multicomp.sh).
MODDIR=${0%/*}
exec sh "$MODDIR/zram-multicomp.sh" early
POSTFS

	cat >"$MODULE_DIR/service.sh" <<'SERVICE'
#!/system/bin/sh
# Runs in late_start.  The loop is detached, it must not block the boot.
MODDIR=${0%/*}
sh "$MODDIR/zram-multicomp.sh" daemon >>"$MODDIR/daemon.log" 2>&1 &
SERVICE

	cat >"$MODULE_DIR/uninstall.sh" <<'UNINSTALL'
#!/system/bin/sh
MODDIR=${0%/*}
sh "$MODDIR/zram-multicomp.sh" stop
UNINSTALL

	chmod 755 "$MODULE_DIR"/*.sh 2>/dev/null || :
	log_line "installed into $MODULE_DIR; reboot to activate, then check with 'sh $MODULE_DIR/zram-multicomp.sh status'"
	return 0
}

cmd_uninstall() {
	case "$MODULE_DIR" in
	*/adb/modules/*) ;;
	*)
		log_line "uninstall: refusing to remove '$MODULE_DIR' (not an adb/modules directory)"
		return 1
		;;
	esac
	cmd_stop
	if [ -d "$MODULE_DIR" ]; then
		rm -rf "$MODULE_DIR" || {
			log_line "uninstall: cannot remove $MODULE_DIR"
			return 1
		}
		log_line "removed $MODULE_DIR; reboot to run with the single compressor again"
	else
		log_line "uninstall: $MODULE_DIR does not exist, nothing to do"
	fi
	return 0
}

cmd_rollback() {
	cmd_uninstall || return 1
	log_line "rollback: after the reboot zram starts with the single compressor $PRIMARY_ALGO again."
	log_line "rollback: the access-time tracking cost (8 bytes per zram slot, see docs/zram-multicomp.md) stays until the kernel is rebuilt without CONFIG_ZRAM_TRACK_ENTRY_ACTIME."
	log_line "rollback: to drop the 8 bytes per slot on the current kernel, rebuild zram by hand: swapoff $SWAP_DEV; echo 1 > $ZRAM_SYSFS/reset"
	return 0
}

usage() {
	cat <<'USAGE'
usage: zram-multicomp.sh <command>

  early      register the secondary compressor (run at post-fs-data)
  daemon     mark cold pages idle and recompress them, in a loop
  status     print the current kernel state
  stop       stop the daemon
  install    install the KernelSU/Magisk autostart module in /data/adb
  uninstall  stop the daemon and remove the autostart module
  rollback   uninstall + the manual rollback instructions

Environment: ZRAM_DEV, ZRAM_SYSFS, PRIMARY_ALGO, SECONDARY_ALGO,
SECONDARY_PRIO, IDLE_SECS, THRESHOLD_BYTES, INTERVAL_SECS,
REINIT_ON_EBUSY, REINIT_MAX_UPTIME, STATE_DIR, MODULE_DIR.
USAGE
}

# ---------------------------------------------------------------- dispatch
case "${1:-}" in
early) cmd_early ;;
daemon) cmd_daemon ;;
status) cmd_status ;;
stop) cmd_stop ;;
install) cmd_install ;;
uninstall) cmd_uninstall ;;
rollback) cmd_rollback ;;
-h | --help | help) usage ;;
*)
	usage >&2
	exit 2
	;;
esac
