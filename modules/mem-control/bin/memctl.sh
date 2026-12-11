#!/system/bin/sh
# memctl.sh — kernel memory control for KernelSU.
#
#   WSF lock   : vm.watermark_scale_factor + vm.swappiness, silent write
#   zram       : read the real algorithm list, switch it (optionally reset),
#                and register a secondary compressor for cold pages
#   recompress : the daemon that marks cold pages idle and recompresses them
#   zstd level : /sys/module/zstd/parameters/comp_level
#
# The recompression daemon is a long-lived shell loop, and Android is allowed
# to freeze background processes.  It therefore isolates itself at startup
# (own session, oom protection, out of freezable cgroups), writes a heartbeat
# every round, and a separate "kick" command restarts it when that heartbeat
# goes stale -- a frozen process can never recover itself.
#
# The loop also schedules on CLOCK_BOOTTIME instead of sleeping one long
# interval: sleep() does not count suspended time, so the old loop could skip
# a whole day of wall time.  It now wakes every 60 s, catches up after a
# suspend, and only runs the recompression pass while the screen is on -- the
# pass is a long busy sysfs write, and a busy process makes the PM core abort
# the suspend ("Freezing user space processes failed").
#
# Every command prints one JSON object on stdout.  The WebUI parses it with
# JSON.parse(), so the output has to stay valid JSON even on failures.
#
# There is no "apply on boot" switch: saving a setting is the persistent
# state.  ENABLED only says whether the WSF/swappiness lock is re-applied on
# boot ("unlock" 取消固定 sets it to 0); the compressors and the zstd level
# are restored whenever their own keys are non-empty, so releasing the WSF
# lock does not silently drop the zram setup.
#
# Only POSIX sh is used here, and only toybox/busybox applets.

MODDIR=/data/adb/modules/mem_control
[ -d "$MODDIR" ] || MODDIR=$(cd "${0%/*}/.." 2>/dev/null && pwd)

# The state directory can be overridden only so the offline self test can run
# against a temporary directory; on the device the default is always used.
STATE_DIR=${MEMCTL_STATE_DIR:-/data/adb/mem_control}
CFG="$STATE_DIR/config.env"
LOG="$STATE_DIR/mem_control.log"

WSF_PATH="/proc/sys/vm/watermark_scale_factor"
SWP_PATH="/proc/sys/vm/swappiness"
WSF_SINK="/dev/wsf_sink"
SWP_SINK="/dev/swappiness_sink"
# Values "unlock" and "zram-reset" restore. 100 is the Android default for
# swappiness; 3 is the default zstd level of the module.
SWAPPINESS_DEFAULT=100
ZSTD_DEFAULT_LEVEL=3

# Kernel side lock (upstreamed later).  The interface is:
#   /sys/kernel/wsf_lock/control   write "lock <knob> <value>" | "unlock <knob>" | "unlock all"
#   /sys/kernel/wsf_lock/state     read only, one "knob: effective=N locked=N value=N" per line
KLOCK_DIR="/sys/kernel/wsf_lock"
KLOCK_CTRL="$KLOCK_DIR/control"
KLOCK_STATE="$KLOCK_DIR/state"

# MEMCTL_ZRAM_DEV is only used by the offline self test (a directory of plain
# files stands in for the sysfs device); the module always uses the real node.
ZRAM_DEV="${MEMCTL_ZRAM_DEV:-/sys/block/zram0}"
ZRAM_ALGO_FILE="$ZRAM_DEV/comp_algorithm"
ZRAM_DISKSIZE_FILE="$ZRAM_DEV/disksize"
ZRAM_RESET_FILE="$ZRAM_DEV/reset"
ZRAM_MMSTAT_FILE="$ZRAM_DEV/mm_stat"
ZRAM_RECOMP_FILE="$ZRAM_DEV/recomp_algorithm"
ZRAM_IDLE_FILE="$ZRAM_DEV/idle"
ZRAM_RECOMPRESS_FILE="$ZRAM_DEV/recompress"

DAEMON_PID="$STATE_DIR/daemon.pid"
# Daemon durability (v2.1.6).  A daemon frozen by the system cannot recover
# itself, so it leaves a heartbeat behind for an external "kick" to read, and
# every context that still runs (post-fs-data, service, the WebUI status poll)
# pokes it.  The same files are the evidence a post-mortem needs.
DAEMON_HEARTBEAT="$STATE_DIR/daemon.heartbeat"
DAEMON_LOG="$STATE_DIR/daemon.log"
DAEMON_LASTGAP="$STATE_DIR/daemon.lastgap"
DAEMON_DEGRADED_FILE="$STATE_DIR/daemon.degraded"
DAEMON_KICKLOG="$STATE_DIR/daemon.kicklog"
DAEMON_STOPPED="$STATE_DIR/daemon.stopped"
KICK_THROTTLE_FILE="$STATE_DIR/kick.last"
# How far behind a heartbeat may be before kick decides the daemon is in
# trouble: one full interval plus fifteen minutes.  The heartbeat is refreshed
# on every 60 s slice, so a healthy loop is never more than a slice behind; the
# extra room covers a long synchronous recompression pass, which blocks the
# loop while it runs.
KICK_GRACE=900
DAEMON_LASTPASS="$STATE_DIR/daemon.lastpass"
# v2.1.7: per-pass recompression accounting (see recomp_stats_record()).  The
# zram driver has no recompression counter and the kernel does not report
# savings per compressor, so the daemon measures every pass with the mm_stat
# deltas around it and accumulates the totals here.
RECOMP_STATS="$STATE_DIR/recomp_stats"
# cgroup v2 mount point.  The override only exists for the offline self test.
CGROUP_ROOT="${MEMCTL_CGROUP_ROOT:-/sys/fs/cgroup}"
# WebUI status pulls trigger a kick at most this often.
KICK_THROTTLE=300

ZSTD_PARAM="/sys/module/zstd/parameters/comp_level"

# ---------------------------------------------------------------- defaults

ENABLED=0
WSF=150
SWAPPINESS_ENABLED=1
SWAPPINESS=150
SWAPPINESS_LOCK=0
# Selected zram compressor.  Empty means "leave the kernel default alone".
# The boot path only writes it while the device is still empty.  The single
# exception is post-fs-data (early-boot): it may rebuild zram once, inside its
# first 240 seconds, when the saved setup does not match the device yet - the
# secondary compressor can only be registered on an empty device, and that is
# the only window in which the device is certainly still empty.
ZRAM_ALGO_SEL=""
# Selected zstd compression level.  Empty means "leave the kernel default alone".
ZSTD_LEVEL=""
# Secondary (cold page) compressor.  Empty means "single compressor", which is
# what the device does without this module.  The secondary slot is only
# accepted while zram is empty, so switching it on rebuilds zram once - at
# boot, not while swap is in use.
ZRAM_ALGO2_SEL=""
ZRAM_ALGO2_PRIO=1
# Recompression daemon: only pages older than RECOMP_IDLE seconds (at least a
# minute), at least RECOMP_THRESH bytes compressed, are recompressed, and a
# pass runs every RECOMP_INTERVAL seconds.
RECOMP_IDLE=3600
RECOMP_THRESH=2048
RECOMP_INTERVAL=1800
# Identity of the kernel build the settings were made for.
KERNEL_ID=""

log() {
	[ -d "$STATE_DIR" ] || mkdir -p "$STATE_DIR" 2>/dev/null
	[ -w "$STATE_DIR" ] || return 0
	echo "[$(cut -d. -f1 /proc/uptime 2>/dev/null || echo 0)s] $*" >>"$LOG" 2>/dev/null
	return 0
}

json_escape() {
	printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g'
}

fail() {
	printf '{"ok":false,"error":"%s"}\n' "$(json_escape "$1")"
	exit 1
}

is_uint() {
	case "$1" in
	'' | *[!0-9]*) return 1 ;;
	*) return 0 ;;
	esac
}

is_int() {
	case "$1" in
	'' | *[!0-9-]*) return 1 ;;
	-*) case "${1#-}" in '' | *[!0-9]*) return 1 ;; *) return 0 ;; esac ;;
	*) return 0 ;;
	esac
}

# 1 when the argument is a decimal number greater than zero.  Android's sh
# computes with 32-bit integers, so a 16 GiB disksize (17179869184) compared
# with [ -gt ] overflows and reads as negative: test the digits instead.
is_pos() {
	case "$1" in
	'' | *[!0-9]*) return 1 ;;
	esac
	case "$1" in
	*[1-9]*) return 0 ;;
	*) return 1 ;;
	esac
}

# ------------------------------------------------------------------ config

cfg_get() {
	# Read one key without sourcing the file: a stray quote or a pipe in a
	# value must never turn into shell syntax.
	_cv=$(sed -n "s/^$1=//p" "$CFG" 2>/dev/null | tail -n1 | tr -d '\r')
	_cv=${_cv#\'}
	_cv=${_cv%\'}
	printf '%s' "$_cv"
}

load_cfg() {
	# A config written by an older release has no line for a new key, and
	# an empty value must never replace the built-in default: an empty
	# number makes the status JSON invalid, and the next save would freeze
	# it.  Only a present, non-empty value wins, and every numeric key is
	# range checked: one corrupted value must not break the JSON output (the
	# UI would then fail on every command) or the daemon's sleep.
	_t=$(cfg_get ENABLED)
	if [ -n "$_t" ]; then
		if cfg_bool "$_t"; then ENABLED=$_t; else log "config: invalid ENABLED=$_t, keeping $ENABLED"; fi
	fi
	_t=$(cfg_get WSF)
	if [ -n "$_t" ]; then
		if cfg_uint "$_t" 10 500; then WSF=$_t; else log "config: invalid WSF=$_t, keeping $WSF"; fi
	fi
	_t=$(cfg_get SWAPPINESS_ENABLED)
	if [ -n "$_t" ]; then
		if cfg_bool "$_t"; then SWAPPINESS_ENABLED=$_t; else log "config: invalid SWAPPINESS_ENABLED=$_t, keeping $SWAPPINESS_ENABLED"; fi
	fi
	_t=$(cfg_get SWAPPINESS)
	if [ -n "$_t" ]; then
		if cfg_uint "$_t" 0 200; then SWAPPINESS=$_t; else log "config: invalid SWAPPINESS=$_t, keeping $SWAPPINESS"; fi
	fi
	_t=$(cfg_get SWAPPINESS_LOCK)
	if [ -n "$_t" ]; then
		if cfg_bool "$_t"; then SWAPPINESS_LOCK=$_t; else log "config: invalid SWAPPINESS_LOCK=$_t, keeping $SWAPPINESS_LOCK"; fi
	fi
	_t=$(cfg_get ZRAM_ALGO)
	if [ -n "$_t" ]; then
		if cfg_algo_name "$_t"; then ZRAM_ALGO_SEL=$_t; else log "config: invalid ZRAM_ALGO=$_t, keeping ${ZRAM_ALGO_SEL:-<empty>}"; fi
	fi
	_t=$(cfg_get ZSTD_LEVEL)
	if [ -n "$_t" ]; then
		if cfg_zstd_level "$_t"; then ZSTD_LEVEL=$_t; else log "config: invalid ZSTD_LEVEL=$_t, keeping ${ZSTD_LEVEL:-<empty>}"; fi
	fi
	_t=$(cfg_get ZRAM_ALGO2)
	if [ -n "$_t" ]; then
		if cfg_algo_name "$_t"; then ZRAM_ALGO2_SEL=$_t; else log "config: invalid ZRAM_ALGO2=$_t, keeping ${ZRAM_ALGO2_SEL:-<empty>}"; fi
	fi
	_t=$(cfg_get ZRAM_ALGO2_PRIO)
	if [ -n "$_t" ]; then
		if cfg_uint "$_t" 1 3; then ZRAM_ALGO2_PRIO=$_t; else log "config: invalid ZRAM_ALGO2_PRIO=$_t, keeping $ZRAM_ALGO2_PRIO"; fi
	fi
	_t=$(cfg_get RECOMP_IDLE)
	if [ -n "$_t" ]; then
		if cfg_uint "$_t" 60 86400; then RECOMP_IDLE=$_t; else log "config: invalid RECOMP_IDLE=$_t, keeping $RECOMP_IDLE"; fi
	fi
	_t=$(cfg_get RECOMP_THRESH)
	if [ -n "$_t" ]; then
		if cfg_uint "$_t" 0 1073741824; then RECOMP_THRESH=$_t; else log "config: invalid RECOMP_THRESH=$_t, keeping $RECOMP_THRESH"; fi
	fi
	_t=$(cfg_get RECOMP_INTERVAL)
	if [ -n "$_t" ]; then
		if cfg_uint "$_t" 60 86400; then RECOMP_INTERVAL=$_t; else log "config: invalid RECOMP_INTERVAL=$_t, keeping $RECOMP_INTERVAL"; fi
	fi
	_t=$(cfg_get KERNEL_ID); [ -n "$_t" ] && KERNEL_ID=$_t
	return 0
}

# Write the config atomically and report failures: a half written file or a
# silent failure means the next boot silently falls back to the defaults.
# The temporary file is created next to the target so mv stays a rename.
save_cfg() {
	mkdir -p "$STATE_DIR" 2>/dev/null
	_tmp="$CFG.tmp.$$"
	_bad=0
	# Quote every value: the kernel id contains a pipe and a hash, which would
	# otherwise be parsed as shell syntax when the file is sourced again.
	if ! {
		echo "ENABLED='$ENABLED'" || _bad=1
		echo "WSF='$WSF'" || _bad=1
		echo "SWAPPINESS_ENABLED='$SWAPPINESS_ENABLED'" || _bad=1
		echo "SWAPPINESS='$SWAPPINESS'" || _bad=1
		echo "SWAPPINESS_LOCK='$SWAPPINESS_LOCK'" || _bad=1
		echo "ZRAM_ALGO='$ZRAM_ALGO_SEL'" || _bad=1
		echo "ZSTD_LEVEL='$ZSTD_LEVEL'" || _bad=1
		echo "ZRAM_ALGO2='$ZRAM_ALGO2_SEL'" || _bad=1
		echo "ZRAM_ALGO2_PRIO='$ZRAM_ALGO2_PRIO'" || _bad=1
		echo "RECOMP_IDLE='$RECOMP_IDLE'" || _bad=1
		echo "RECOMP_THRESH='$RECOMP_THRESH'" || _bad=1
		echo "RECOMP_INTERVAL='$RECOMP_INTERVAL'" || _bad=1
		echo "KERNEL_ID='$KERNEL_ID'" || _bad=1
	} >"$_tmp" 2>/dev/null; then
		_bad=1
	fi
	if [ "$_bad" = "0" ]; then
		chmod 644 "$_tmp" 2>/dev/null
		mv -f "$_tmp" "$CFG" 2>/dev/null || _bad=1
	fi
	if [ "$_bad" != "0" ]; then
		rm -f "$_tmp" 2>/dev/null || true
		return 1
	fi
	return 0
}

# ------------------------------------------------------------------- lock

# Only one command may touch zram or write the config at a time: two WebUI
# sessions (or a WebUI command and the boot path) interleaving swapoff ->
# reset -> disksize -> mkswap -> swapon leave the device in a state that
# matches neither caller.  mkdir is the atomic test; the owner file inside
# carries the pid and the boot id so a lock left behind by a crashed or
# rebooted process is recognised as stale instead of deadlocking everything.
LOCK_DIR="$STATE_DIR/lock"
LOCK_HELD=0

# 1 when the owner file still belongs to a live memctl of this boot.
lock_owner_alive() {
	[ -f "$1/owner" ] || return 1
	_pid=$(sed -n '1p' "$1/owner" 2>/dev/null)
	_bid=$(sed -n '2p' "$1/owner" 2>/dev/null)
	case "$_pid" in '' | *[!0-9]*) return 1 ;; esac
	[ "$_bid" = "$(boot_id)" ] || return 1
	kill -0 "$_pid" 2>/dev/null || return 1
	_cmd=$(tr '\0' ' ' <"/proc/$_pid/cmdline" 2>/dev/null)
	case "$_cmd" in *memctl.sh*) return 0 ;; esac
	return 1
}

# 1 when nobody owns the lock any more.  A missing owner file may be the
# short window between mkdir and its write, so give the creator a moment.
lock_is_stale() {
	lock_owner_alive "$1" && return 1
	if [ ! -f "$1/owner" ]; then
		sleep 1
		[ -f "$1/owner" ] && lock_owner_alive "$1" && return 1
	fi
	return 0
}

lock_acquire() {
	# A command that already owns the lock (boot -> early-boot -> cfg-set,
	# daemon restart inside zram-config) must not deadlock against itself.
	[ "$LOCK_HELD" = "1" ] && return 0
	mkdir -p "$STATE_DIR" 2>/dev/null
	_try=0
	while :; do
		if mkdir "$LOCK_DIR" 2>/dev/null; then
			printf '%s\n%s\n' "$$" "$(boot_id)" >"$LOCK_DIR/owner" 2>/dev/null || :
			LOCK_HELD=1
			trap 'lock_release' EXIT INT TERM
			return 0
		fi
		if lock_is_stale "$LOCK_DIR"; then
			log "lock: removing the stale lock in $LOCK_DIR"
			rm -rf "$LOCK_DIR" 2>/dev/null || true
			_try=$((_try + 1))
			[ "$_try" -lt 3 ] || fail "another memctl is running (the stale lock cannot be cleared)"
			continue
		fi
		fail "another memctl is running, try again later"
	done
}

lock_release() {
	[ "$LOCK_HELD" = "1" ] || return 0
	LOCK_HELD=0
	trap - 0 1 2 15 2>/dev/null || true
	_owner=$(sed -n '1p' "$LOCK_DIR/owner" 2>/dev/null)
	if [ "$_owner" = "$$" ]; then
		rm -f "$LOCK_DIR/owner" 2>/dev/null || true
		rmdir "$LOCK_DIR" 2>/dev/null || true
	fi
	return 0
}

# ------------------------------------------------------- config validation

# $1 value, $2 min, $3 max (empty = no bound).  The length guard keeps a
# hostile value away from the shell's integer arithmetic (32 bit on some
# Android shells): 1073741824 is the largest value we ever accept.
cfg_uint() {
	is_uint "$1" || return 1
	[ "${#1}" -le 10 ] || return 1
	[ -z "${2:-}" ] || [ "$1" -ge "$2" ] || return 1
	[ -z "${3:-}" ] || [ "$1" -le "$3" ] || return 1
	return 0
}

cfg_bool() {
	case "$1" in
	0 | 1) return 0 ;;
	esac
	return 1
}

cfg_algo_name() {
	case "$1" in
	'' | *[!a-z0-9_-]*) return 1 ;;
	esac
	return 0
}

# -2 / -1 / 1..19, the levels the kernel accepts.
cfg_zstd_level() {
	case "$1" in
	-2 | -1) return 0 ;;
	1 | 2 | 3 | 4 | 5 | 6 | 7 | 8 | 9 | 10) return 0 ;;
	11 | 12 | 13 | 14 | 15 | 16 | 17 | 18 | 19) return 0 ;;
	esac
	return 1
}


# Identity of the running kernel build: the release plus the build stamp the
# compiler puts into /proc/version.  Flashing a new boot image changes it.
kernel_id() {
	# /proc/version carries the real kernel; uname -r may be spoofed by SuSFS,
	# and changing that spoof must not look like a kernel upgrade.
	_release=$(sed -n 's/^Linux version \([^ ]*\).*/\1/p' /proc/version 2>/dev/null | head -n1)
	_stamp=$(sed -n 's/.* \(#[0-9].*\)$/\1/p' /proc/version 2>/dev/null | head -n1)
	printf '%s|%s' "$_release" "$_stamp"
}

# A new kernel can drop a compressor, move a sysfs node or change a limit, so
# the stored settings are not trusted across it: on the first boot after the
# kernel changed everything goes back to the defaults and nothing is applied.
# $1 = the kernel id the old settings belonged to.
cfg_reset_to_defaults() {
	_old=${1:-unknown}
	ENABLED=0
	WSF=150
	SWAPPINESS_ENABLED=1
	SWAPPINESS=150
	SWAPPINESS_LOCK=0
	ZRAM_ALGO_SEL=""
	ZRAM_ALGO2_SEL=""
	ZRAM_ALGO2_PRIO=1
	ZSTD_LEVEL=""
	RECOMP_IDLE=3600
	RECOMP_THRESH=2048
	RECOMP_INTERVAL=1800
	KERNEL_ID=$(kernel_id)
	if ! save_cfg; then
		log "config: could not persist the reset configuration ($CFG)"
		return 1
	fi
	log "config: the kernel changed (${_old} -> ${KERNEL_ID}), settings reset to the defaults"
	return 0
}

# ------------------------------------------------------- mount namespace

# Everything that touches the mount table has to run inside the mount
# namespace of PID 1, otherwise the bind mount only exists in our own
# namespace and the system never sees it.
run_g() {
	if command -v nsenter >/dev/null 2>&1; then
		nsenter -t 1 -m -- "$@"
	else
		"$@"
	fi
}

is_mounted_g() {
	run_g grep -q " $1 " /proc/mounts 2>/dev/null
}

umount_all_g() {
	_target="$1"
	_i=0
	while [ "$_i" -lt 6 ]; do
		is_mounted_g "$_target" || break
		run_g umount "$_target" 2>/dev/null || run_g umount -l "$_target" 2>/dev/null || break
		_i=$((_i + 1))
	done
}

# Bind mount a writable sink file over a read only sysctl.  A write to the
# sysctl then lands in the sink file: the writer sees a successful write,
# the value in the kernel never changes.
bind_lock_g() {
	_path="$1"
	_sink="$2"
	_val="$3"

	umount_all_g "$_path"
	run_g sh -c "printf '%s\n' '$_val' > '$_path'" || return 1
	run_g sh -c "printf '%s\n' '$_val' > '$_sink' && chmod 666 '$_sink'" || return 1
	run_g chcon --reference="$_path" "$_sink" 2>/dev/null || true
	run_g mount -o bind "$_sink" "$_path" || return 1
	return 0
}

# --------------------------------------------------------- kernel side lock

klock_available() {
	[ -d "$KLOCK_DIR" ] && [ -w "$KLOCK_CTRL" ]
}

# Read the kernel side state into the KLOCK_* variables.
klock_read_state() {
	KLOCK_WSF_EFF=""
	KLOCK_WSF_LOCKED=0
	KLOCK_WSF_VALUE=""
	KLOCK_SWP_EFF=""
	KLOCK_SWP_LOCKED=0
	KLOCK_SWP_VALUE=""
	KLOCK_RAW=""
	[ -r "$KLOCK_STATE" ] || return 1
	KLOCK_RAW=$(cat "$KLOCK_STATE" 2>/dev/null)
	[ -n "$KLOCK_RAW" ] || return 1

	_k=$(printf '%s\n' "$KLOCK_RAW" | grep '^watermark_scale_factor:' | head -n1)
	if [ -n "$_k" ]; then
		KLOCK_WSF_EFF=$(printf '%s' "$_k" | sed -n 's/.*effective=\(-\{0,1\}[0-9]*\).*/\1/p')
		KLOCK_WSF_LOCKED=$(printf '%s' "$_k" | sed -n 's/.*locked=\([0-9]*\).*/\1/p')
		KLOCK_WSF_VALUE=$(printf '%s' "$_k" | sed -n 's/.*value=\(-\{0,1\}[0-9]*\).*/\1/p')
	fi

	_s=$(printf '%s\n' "$KLOCK_RAW" | grep '^swappiness:' | head -n1)
	if [ -n "$_s" ]; then
		KLOCK_SWP_EFF=$(printf '%s' "$_s" | sed -n 's/.*effective=\(-\{0,1\}[0-9]*\).*/\1/p')
		KLOCK_SWP_LOCKED=$(printf '%s' "$_s" | sed -n 's/.*locked=\([0-9]*\).*/\1/p')
		KLOCK_SWP_VALUE=$(printf '%s' "$_s" | sed -n 's/.*value=\(-\{0,1\}[0-9]*\).*/\1/p')
	fi
	return 0
}

klock_write() {
	# $1 = verb, $2 = knob, $3 = value (value optional)
	if [ -n "$3" ]; then
		printf '%s %s %s\n' "$1" "$2" "$3" >"$KLOCK_CTRL" 2>/dev/null
	else
		printf '%s %s\n' "$1" "$2" >"$KLOCK_CTRL" 2>/dev/null
	fi
}

# ------------------------------------------------------------------ zram

# The kernel prints the available compressors and wraps the selected one in
# square brackets: "lz4 lz4hc [zstd]".  Parse both halves out of it.
zram_read_algos() {
	ZRAM_RAW=""
	ZRAM_ACTIVE=""
	ZRAM_LIST=""
	[ -r "$ZRAM_ALGO_FILE" ] || return 1
	ZRAM_RAW=$(cat "$ZRAM_ALGO_FILE" 2>/dev/null)
	[ -n "$ZRAM_RAW" ] || return 1
	# The active compressor is printed as "[lz4kd]".  Unquoted in the token
	# loop below that is a glob pattern, and Android's "/" really does hold
	# an entry named "d", so the pattern would expand to "d": the active
	# compressor would be lost and a bogus "d" would show up in the list.
	# Disable pathname expansion while splitting, and restore it only if it
	# had not already been turned off by the caller.
	_glob_was_off=0
	case "$-" in
	*f*) _glob_was_off=1 ;;
	*) set -f ;;
	esac
	for _tok in $ZRAM_RAW; do
		case "$_tok" in
		\[*\]*)
			_name=$(printf '%s' "$_tok" | tr -d '[]')
			ZRAM_ACTIVE="$_name"
			ZRAM_LIST="$ZRAM_LIST $_name"
			;;
		*)
			ZRAM_LIST="$ZRAM_LIST $_tok"
			;;
		esac
	done
	[ "$_glob_was_off" = "1" ] || set +f
	ZRAM_LIST=$(printf '%s' "$ZRAM_LIST" | sed 's/^ *//')
	return 0
}

zram_algo_exists() {
	for _tok in $ZRAM_LIST; do
		[ "$_tok" = "$1" ] && return 0
	done
	return 1
}

# The kernel refuses a compressor change once the device is initialised
# (disksize set), so a switch has to reset the device first.  A reset throws
# away everything that is currently stored in zram and puts the compressor
# back to the kernel default.
zram_reset() {
	[ -w "$ZRAM_RESET_FILE" ] || return 1
	printf '1\n' >"$ZRAM_RESET_FILE" 2>/dev/null || return 1
	return 0
}

zram_read_disksize() {
	[ -r "$ZRAM_DISKSIZE_FILE" ] || return 1
	cat "$ZRAM_DISKSIZE_FILE" 2>/dev/null | tr -dc '0-9'
}

# 1 when zram0 is currently used as a swap device.  Android's init swaps on
# /dev/block/zram0 and only /proc/swaps knows the real path, so match on the
# device entry instead of a hard coded path.
zram_swap_active() {
	[ -r /proc/swaps ] || return 1
	grep -q -E '^/dev/(block/)?zram0([[:space:]]|$)' /proc/swaps 2>/dev/null
}

# The swap device path exactly as /proc/swaps reports it.  Android swaps on
# /dev/block/zram0 while the sysfs node is /sys/block/zram0, so the path for
# swapoff/swapon has to come from the kernel instead of being assembled.
zram_swap_dev() {
	[ -r /proc/swaps ] || return 1
	while read -r _dev _type _size _used _prio; do
		case "$_dev" in
		/dev/zram0|/dev/block/zram0)
			printf '%s\n' "$_dev"
			return 0
			;;
		esac
	done </proc/swaps
	# Fall back to the Android convention when /proc/swaps is not readable.
	[ -e /dev/block/zram0 ] && printf '%s\n' /dev/block/zram0 && return 0
	[ -e /dev/zram0 ] && printf '%s\n' /dev/zram0 && return 0
	return 1
}

# Multi compression: /sys/block/zram0/recomp_algorithm lists the secondary
# slots and marks each slot's active compressor: "#1: lzo lz4hc [zstd]".
# The node only exists on kernels with CONFIG_ZRAM_MULTI_COMP, and it only
# accepts a write while the device is empty.
zram_secondary_supported() {
	[ -e "$ZRAM_RECOMP_FILE" ] && [ -e "$ZRAM_RECOMPRESS_FILE" ]
}

zram_secondary_raw() {
	[ -e "$ZRAM_RECOMP_FILE" ] || return 1
	cat "$ZRAM_RECOMP_FILE" 2>/dev/null | tr -d '\r'
}

# The compressor the kernel marked with brackets in the secondary slot.
zram_secondary_active() {
	_raw=$(zram_secondary_raw) || return 1
	[ -n "$_raw" ] || return 1
	printf '%s\n' "$_raw" | tr ' ' '\n' | sed -n 's/^\[\(.*\)\]$/\1/p' | head -n1
}

# The compressor the kernel marked with brackets in the primary slot.
zram_primary_active() {
	zram_read_algos >/dev/null 2>&1
	printf '%s' "$ZRAM_ACTIVE"
}

# The priority of the active secondary slot.  recomp_algorithm marks the slot
# under its "#N:" line, so N is the priority the kernel is actually using.
zram_secondary_active_prio() {
	_raw=$(zram_secondary_raw) || return 1
	[ -n "$_raw" ] || return 1
	printf '%s\n' "$_raw" | awk '
		/^#[0-9]+:/ {
			if (index($0, "[") > 0) {
				line = $0
				sub(/^#/, "", line)
				sub(/:.*/, "", line)
				print line
				exit
			}
		}'
	return 0
}

# 1 when the idle node exists, i.e. the kernel tracks page access times and
# can recompress only the cold pages (CONFIG_ZRAM_TRACK_ENTRY_ACTIME).
zram_idle_supported() {
	[ -e "$ZRAM_IDLE_FILE" ]
}

# Best effort undo of a failed rebuild: put the old compressors (and their
# priority), the old size and (when it was on) swap back, so a refused switch
# does not leave the system without swap until the next reboot.
# $1 = disksize, $2 = 1 when swap was on, $3 = swap device, $4 = old priority.
zram_recover() {
	_disk=${1:-0}
	_swap=${2:-0}
	_swap_dev=${3:-}
	_old_prio=${4:-1}
	is_uint "$_old_prio" && [ "$_old_prio" -ge 1 ] && [ "$_old_prio" -le 3 ] || _old_prio=1
	# Start from a clean, empty device: a compressor written by the failed
	# attempt has to be cleared as well, including the case where the old
	# primary was "kernel default" (there is no value to write back).
	zram_reset >/dev/null 2>&1 || true
	if [ -n "$_old_primary" ]; then
		printf '%s\n' "$_old_primary" >"$ZRAM_ALGO_FILE" 2>/dev/null ||
			log "zram: recovery could not restore the primary compressor $_old_primary"
	fi
	if [ -n "$_old_secondary" ] && zram_secondary_supported; then
		printf 'algo=%s priority=%s\n' "$_old_secondary" "$_old_prio" >"$ZRAM_RECOMP_FILE" 2>/dev/null ||
			log "zram: recovery could not restore the secondary compressor $_old_secondary"
	fi
	if is_pos "$_disk"; then
		printf '%s\n' "$_disk" >"$ZRAM_DISKSIZE_FILE" 2>/dev/null ||
			log "zram: recovery could not restore disksize=$_disk"
	fi
	if [ "$_swap" = "1" ] && [ -n "$_swap_dev" ]; then
		mkswap "$_swap_dev" >/dev/null 2>&1 || true
		if swapon "$_swap_dev" 2>/dev/null; then
			log "zram: swap restored on $_swap_dev"
		else
			log "zram: recovery could not re-enable swap on $_swap_dev, a reboot is needed"
		fi
	fi
	_new=$(zram_read_disksize)
	if is_pos "$_disk" && [ "$_new" != "$_disk" ]; then
		log "zram: recovery could not restore disksize=$_disk (now ${_new:-0})"
	fi
	# Read the compressors back: a recovery that silently did nothing is
	# worse than one that says so.
	zram_read_algos
	if [ -n "$_old_primary" ] && [ "$ZRAM_ACTIVE" != "$_old_primary" ]; then
		log "zram: recovery ended with primary=${ZRAM_ACTIVE:-unknown} instead of $_old_primary"
	fi
	if [ -n "$_old_secondary" ] && zram_secondary_supported; then
		_sec_now=$(zram_secondary_active)
		[ "$_sec_now" = "$_old_secondary" ] ||
			log "zram: recovery ended with secondary=${_sec_now:-none} instead of $_old_secondary"
	fi
}

# Rebuild zram so that a new primary and/or secondary compressor can be
# registered.  This drops the current swap content, so the caller decides
# when it is acceptable (boot, or an explicit "switch and reset").
# $1 = primary ("" to keep the kernel default), $2 = secondary ("" for none),
# $3 = secondary priority.  Sets LAST_ERROR on failure.
zram_rebuild() {
	_primary=${1:-}
	_secondary=${2:-}
	_prio=${3:-1}
	_disk=$(zram_read_disksize)
	is_uint "$_disk" || _disk=0
	_swap_dev=""
	_swap_was=0
	LAST_ERROR=""
	# A rebuild resets the device first, which throws away the compressor,
	# the size and the swap header.  Remember them so a failure halfway
	# through can be undone.
	_old_primary=$(zram_primary_active)
	_old_secondary=$(zram_secondary_active)
	_old_prio=$(zram_secondary_active_prio)
	is_uint "$_old_prio" || _old_prio=1
	if zram_swap_active; then
		_swap_dev=$(zram_swap_dev)
		[ -n "$_swap_dev" ] || _swap_dev=/dev/block/zram0
		_swap_was=1
		if ! swapoff "$_swap_dev" 2>/dev/null; then
			LAST_ERROR="swapoff $_swap_dev failed, the zram device is still in use"
			return 1
		fi
	fi
	if ! zram_reset; then
		[ "$_swap_was" = "1" ] && swapon "$_swap_dev" 2>/dev/null
		LAST_ERROR="zram reset failed (the device is busy)"
		return 1
	fi
	log "zram: reset done, the previous content was dropped"
	if [ -n "$_primary" ]; then
		if ! printf '%s\n' "$_primary" >"$ZRAM_ALGO_FILE" 2>/dev/null; then
			LAST_ERROR="the kernel refused the primary compressor $_primary"
			zram_recover "$_disk" "$_swap_was" "$_swap_dev" "$_old_prio"
			return 1
		fi
	fi
	if [ -n "$_secondary" ]; then
		if ! printf 'algo=%s priority=%s\n' "$_secondary" "$_prio" >"$ZRAM_RECOMP_FILE" 2>/dev/null; then
			LAST_ERROR="the kernel refused the secondary compressor $_secondary"
			zram_recover "$_disk" "$_swap_was" "$_swap_dev" "$_old_prio"
			return 1
		fi
	fi
	if is_pos "$_disk"; then
		if ! printf '%s\n' "$_disk" >"$ZRAM_DISKSIZE_FILE" 2>/dev/null; then
			LAST_ERROR="restoring the disksize $_disk failed"
			zram_recover "$_disk" "$_swap_was" "$_swap_dev" "$_old_prio"
			return 1
		fi
		_new=$(zram_read_disksize)
		if [ "$_new" != "$_disk" ]; then
			LAST_ERROR="the disksize came back as ${_new:-0} instead of $_disk"
			zram_recover "$_disk" "$_swap_was" "$_swap_dev" "$_old_prio"
			return 1
		fi
	fi
	if [ "$_swap_was" = "1" ]; then
		mkswap "$_swap_dev" >/dev/null 2>&1 || true
		if ! swapon "$_swap_dev" 2>/dev/null; then
			LAST_ERROR="swapon $_swap_dev failed, the swap stays off until the next reboot"
			zram_recover "$_disk" "$_swap_was" "$_swap_dev" "$_old_prio"
			return 1
		fi
		log "zram: swap enabled again on $_swap_dev"
	fi
	log "zram: rebuilt (primary=${_primary:-kernel default} secondary=${_secondary:-none})"
	return 0
}

# Identity of the current boot: pids are recycled after a reboot, so a
# pid file that survived one must never be trusted on its own.
boot_id() {
	cat /proc/sys/kernel/random/boot_id 2>/dev/null || printf 'unknown'
}

# The pid of the daemon this boot started, if it is still alive.  A stale
# file (other boot, recycled pid, other process) yields nothing, so the
# module can never SIGKILL an unrelated process.
daemon_pid() {
	# Offline self test hook: the sandbox has no /proc/<pid>/cmdline, so the
	# harness names the pid it wants the durability code to reason about.
	if [ -n "${MEMCTL_TEST_PID:-}" ]; then
		printf '%s\n' "$MEMCTL_TEST_PID"
		return 0
	fi
	[ -f "$DAEMON_PID" ] || return 1
	_pid=$(sed -n '1p' "$DAEMON_PID" 2>/dev/null)
	_bid=$(sed -n '2p' "$DAEMON_PID" 2>/dev/null)
	case "$_pid" in '' | *[!0-9]*) return 1 ;; esac
	[ "$_bid" = "$(boot_id)" ] || return 1
	kill -0 "$_pid" 2>/dev/null || return 1
	_cmd=$(tr '\0' ' ' <"/proc/$_pid/cmdline" 2>/dev/null)
	case "$_cmd" in *memctl.sh*daemon*) printf '%s' "$_pid"; return 0 ;; esac
	return 1
}

# Remove the pid file only when it still names $1: a process that stops a
# daemon must never delete the pid file of its replacement.
daemon_pid_remove() {
	[ -f "$DAEMON_PID" ] || return 0
	_pid=$(sed -n '1p' "$DAEMON_PID" 2>/dev/null)
	[ "$_pid" = "$1" ] && rm -f "$DAEMON_PID" 2>/dev/null
	return 0
}

# Write the pid file atomically so a reader never sees a half written file and
# therefore never believes the daemon is gone while it is starting.
daemon_pid_write() {
	_tmp="$DAEMON_PID.tmp.$$"
	if printf '%s\n%s\n' "$1" "$(boot_id)" >"$_tmp" 2>/dev/null; then
		mv -f "$_tmp" "$DAEMON_PID" 2>/dev/null && return 0
	fi
	rm -f "$_tmp" 2>/dev/null
	return 1
}

# Stop the recompression daemon, if this boot started one.
stop_daemon() {
	_pid=$(daemon_pid)
	if [ -z "$_pid" ]; then
		rm -f "$DAEMON_PID" 2>/dev/null
		return 0
	fi
	kill "$_pid" 2>/dev/null || true
	# A daemon that sits in a long sleep can take a moment to die, so wait
	# for the pid to disappear before falling back to SIGKILL.
	_i=0
	while kill -0 "$_pid" 2>/dev/null && [ "$_i" -lt 5 ]; do
		sleep 1
		_i=$((_i + 1))
	done
	kill -0 "$_pid" 2>/dev/null && kill -9 "$_pid" 2>/dev/null
	daemon_pid_remove "$_pid"
	return 0
}

# (Re)start the daemon when a secondary compressor is configured and the
# kernel has the idle node.  Both "boot" and "zram-config" use this: a runtime
# change has to bring the daemon back without waiting for a reboot.
# The old pid file is removed before the spawn and the new one is waited for,
# so a fork that dies before writing its pid cannot leave a daemon that the
# next start does not know about.
start_daemon() {
	stop_daemon
	# An explicit start outranks a previous "stop": a kick must not resurrect a
	# daemon the user stopped, but boot/zram-config must.
	rm -f "$DAEMON_STOPPED" 2>/dev/null
	if [ -z "$ZRAM_ALGO2_SEL" ]; then
		log "daemon: no secondary compressor, not starting it"
		return 0
	fi
	if ! zram_idle_supported; then
		log "daemon: this kernel has no idle node (CONFIG_ZRAM_TRACK_ENTRY_ACTIME)"
		return 0
	fi
	rm -f "$DAEMON_PID" 2>/dev/null
	( nohup sh "$0" daemon >/dev/null 2>&1 & ) 2>/dev/null || true
	_i=0
	while [ "$_i" -lt 10 ]; do
		_pid=$(daemon_pid)
		if [ -n "$_pid" ]; then
			log "daemon: started (pid $_pid, secondary=$ZRAM_ALGO2_SEL)"
			return 0
		fi
		sleep 1
		_i=$((_i + 1))
	done
	log "daemon: ERROR the daemon did not come up within 10s, stopping the attempt"
	stop_daemon
	return 1
}

daemon_running() {
	daemon_pid >/dev/null 2>&1
}

# ------------------------------------------------- daemon durability (v2.1.6)

# Monotonic seconds since boot.  /proc/uptime is the clock to use here: unlike
# the wall clock it cannot jump, and a frozen process resumes with the uptime
# it had when it stopped, so the size of a gap is the size of the freeze.
# The date fallback only exists for hosts without /proc/uptime (the offline
# self test runs on Windows).
now_s() {
	_n=$(cut -d. -f1 /proc/uptime 2>/dev/null | tr -dc '0-9')
	[ -n "$_n" ] || _n=$(date +%s 2>/dev/null | tr -dc '0-9')
	[ -n "$_n" ] || _n=0
	printf '%s' "$_n"
}

# Seconds since boot at which <pid> was started: /proc/<pid>/stat field 22
# (starttime, in clock ticks; USER_HZ is 100 on every Android ABI).  The comm
# field may contain spaces, so cut everything up to the last ")" first.
proc_start_s() {
	[ -n "${1:-}" ] || return 1
	_t=$(sed 's/^[^)]*) //' "/proc/$1/stat" 2>/dev/null | awk '{print $20}')
	case "$_t" in '' | *[!0-9]*) return 1 ;; esac
	printf '%s' "$((_t / 100))"
}

proc_age_s() {
	_s=$(proc_start_s "${1:-}") || return 1
	_n=$(now_s)
	[ "$_n" -ge "$_s" ] || return 1
	printf '%s' "$((_n - _s))"
}

# Write the heartbeat atomically: seq, boottime seconds, boot id, then the
# optional summary lines of the last pass (asleep=, compr_delta=, ...).  The
# boot id keeps a heartbeat left by a previous boot from being trusted, exactly
# like daemon.pid does.  kick only reads line 2, the extra lines are for
# post-mortem reading and for the probe script.
daemon_hb_write() {
	_tmp="$DAEMON_HEARTBEAT.tmp.$$"
	if printf '%s\n%s\n%s\n' "${1:-0}" "$(now_s)" "$(boot_id)" >"$_tmp" 2>/dev/null; then
		[ -n "${2:-}" ] && printf '%s\n' "$2" >>"$_tmp" 2>/dev/null
		mv -f "$_tmp" "$DAEMON_HEARTBEAT" 2>/dev/null && return 0
	fi
	rm -f "$_tmp" 2>/dev/null
	return 1
}

# Read the heartbeat into HB_SEQ/HB_UPTIME.  Returns 1 when it is missing,
# corrupted or belongs to another boot.
daemon_hb_read() {
	HB_SEQ=""
	HB_UPTIME=""
	[ -f "$DAEMON_HEARTBEAT" ] || return 1
	HB_SEQ=$(sed -n '1p' "$DAEMON_HEARTBEAT" 2>/dev/null | tr -dc '0-9')
	HB_UPTIME=$(sed -n '2p' "$DAEMON_HEARTBEAT" 2>/dev/null | tr -dc '0-9')
	_bid=$(sed -n '3p' "$DAEMON_HEARTBEAT" 2>/dev/null)
	[ -n "$HB_SEQ" ] && [ -n "$HB_UPTIME" ] || return 1
	[ "$_bid" = "$(boot_id)" ] || return 1
	return 0
}

# Seconds since the last heartbeat, empty when it is unknown.
daemon_hb_age() {
	daemon_hb_read || return 1
	_now=$(now_s)
	[ "$_now" -ge "$HB_UPTIME" ] || return 1
	printf '%s' "$((_now - HB_UPTIME))"
}

# Suspend accounting.  The observed "the daemon did not run for a day" is not
# a freezer: the device suspends to s2idle, every userspace task is frozen by
# the PM core, and sleep() is driven by CLOCK_MONOTONIC, which does not count
# suspended time.  A 900 s sleep therefore means 900 s of *awake* time and can
# span a whole night of wall time.  boottime (CLOCK_BOOTTIME, /proc/uptime)
# does include suspend, and these counters tell a suspend from a freeze:
# kernel/power/main.c counts every completed cycle in suspend_stats.success and
# every aborted "Freezing user space processes failed" in failed_freeze.
suspend_stat() {
	[ -r "/sys/power/suspend_stats/$1" ] || return 1
	_v=$(cat "/sys/power/suspend_stats/$1" 2>/dev/null | tr -dc '0-9')
	[ -n "$_v" ] || return 1
	printf '%s' "$_v"
}

# CLOCK_MONOTONIC in seconds (the clock sleep() uses).  /proc/uptime is
# CLOCK_BOOTTIME, so boottime - monotonic = time spent suspended.  The only
# userspace-readable monotonic clock is /proc/timer_list ("now at <ns> nsecs");
# kernels without CONFIG_TIMER_LIST answer "unknown" and the caller falls back
# to the suspend counters.
mono_s() {
	_n=""
	if [ -r /proc/timer_list ]; then
		_n=$(sed -n 's/^now at \([0-9][0-9]*\) nsecs$/\1/p' /proc/timer_list 2>/dev/null | head -n 1)
	fi
	case "$_n" in
	'' | *[!0-9]*) _n="" ;;
	*) _n=$((_n / 1000000000)) ;;
	esac
	if [ -z "$_n" ]; then
		_s=$(suspend_stat total_hw_sleep)
		_b=$(now_s)
		if [ -n "$_s" ] && [ "$_s" -gt 0 ]; then
			_n=$((_b - _s / 1000000))
		fi
	fi
	printf '%s' "$_n"
}

# zram mm_stat: field 2 is compr_data_size, field 3 mem_used_total.  The
# driver has no recompression counter (debug_stat only counts writestall /
# miss_free), so the daemon reports the deltas of a pass.
mmstat_field() {
	[ -r "$ZRAM_MMSTAT_FILE" ] || return 1
	_v=$(awk -v f="${1:-1}" '{print $f; exit}' "$ZRAM_MMSTAT_FILE" 2>/dev/null | tr -dc '0-9')
	[ -n "$_v" ] || return 1
	printf '%s' "$_v"
}

# Bytes -> the same three bands the WebUI shows (v2.1.7): below 100 MiB an
# integer MiB value ("37 MiB"), from 100 MiB on two decimal GiB ("0.42 GiB",
# "1.24 GiB").  B/KiB only for tiny values, integer.  The sign is preserved
# (a negative delta means the pass made zram smaller).
bytes_human() {
	case "${1:-}" in '' | *[!0-9-]*) printf 'unknown'; return 0 ;; esac
	_b=$1
	_sign=""
	if [ "$_b" -lt 0 ]; then
		_sign="-"
		_b=$((-_b))
	fi
	if [ "$_b" -lt 1024 ]; then
		printf '%s%s B' "$_sign" "$_b"
	elif [ "$_b" -lt 1048576 ]; then
		printf '%s%s KiB' "$_sign" "$(( (_b + 512) / 1024 ))"
	elif [ "$_b" -lt 104857600 ]; then
		printf '%s%s MiB' "$_sign" "$(( (_b + 524288) / 1048576 ))"
	else
		printf '%s%s GiB' "$_sign" "$(awk -v b="$_b" 'BEGIN { printf "%.2f", b / 1073741824 }')"
	fi
}

# daemon.log is the freeze log: the daemon (or a kick) appends here and the
# file is trimmed to the last 200 lines, so a device that runs for months
# cannot fill /data with "was frozen" lines.
daemon_log() {
	[ -d "$STATE_DIR" ] || mkdir -p "$STATE_DIR" 2>/dev/null
	[ -w "$STATE_DIR" ] || return 0
	printf '[%ss] %s\n' "$(now_s)" "$*" >>"$DAEMON_LOG" 2>/dev/null
	_n=$(wc -l <"$DAEMON_LOG" 2>/dev/null | tr -dc '0-9')
	case "$_n" in '' | *[!0-9]*) return 0 ;; esac
	if [ "$_n" -gt 200 ]; then
		if tail -n 200 "$DAEMON_LOG" >"$DAEMON_LOG.tmp.$$" 2>/dev/null; then
			mv -f "$DAEMON_LOG.tmp.$$" "$DAEMON_LOG" 2>/dev/null ||
				rm -f "$DAEMON_LOG.tmp.$$" 2>/dev/null
		else
			rm -f "$DAEMON_LOG.tmp.$$" 2>/dev/null
		fi
	fi
	# The main log ($STATE_DIR/mem_control.log) is what a user reads and what
	# the WebUI shows; a durability event must not be invisible there.  The
	# ring file above stays the bounded, probe-friendly copy.
	log "durability: $*"
	return 0
}

daemon_lastgap_write() {
	case "${1:-}" in '' | *[!0-9]*) return 0 ;; esac
	if printf '%s\n' "$1" >"$DAEMON_LASTGAP.tmp.$$" 2>/dev/null; then
		mv -f "$DAEMON_LASTGAP.tmp.$$" "$DAEMON_LASTGAP" 2>/dev/null ||
			rm -f "$DAEMON_LASTGAP.tmp.$$" 2>/dev/null
	fi
	return 0
}

daemon_lastgap_read() {
	_g=$(sed -n '1p' "$DAEMON_LASTGAP" 2>/dev/null | tr -dc '0-9')
	[ -n "$_g" ] || _g=0
	printf '%s' "$_g"
}

daemon_degraded_read() {
	if [ -f "$DAEMON_DEGRADED_FILE" ]; then printf '1'; else printf '0'; fi
}

daemon_degraded_set() {
	if printf 'since=%s restarts=%s\n' "$(now_s)" "${1:-3}" \
		>"$DAEMON_DEGRADED_FILE.tmp.$$" 2>/dev/null &&
		mv -f "$DAEMON_DEGRADED_FILE.tmp.$$" "$DAEMON_DEGRADED_FILE" 2>/dev/null; then
		daemon_log "daemon: degraded mode: ${1:-3} kick restarts within 10 minutes. The system keeps freezing this background process; prefer the one-shot trigger"
	else
		rm -f "$DAEMON_DEGRADED_FILE.tmp.$$" 2>/dev/null
	fi
	return 0
}

daemon_degraded_clear() {
	[ -f "$DAEMON_DEGRADED_FILE" ] || return 0
	rm -f "$DAEMON_DEGRADED_FILE" 2>/dev/null
	daemon_log "daemon: healthy again after a full pass, clearing the degraded mark"
	return 0
}

# Remember one kick restart.  Three of them inside ten minutes mean that
# restarting does not help any more: the daemon is frozen or dies again
# before it can finish a pass, and a user should stop trusting it.
daemon_restart_record() {
	_now=$(now_s)
	printf '%s\n' "$_now" >>"$DAEMON_KICKLOG" 2>/dev/null
	if tail -n 10 "$DAEMON_KICKLOG" >"$DAEMON_KICKLOG.tmp.$$" 2>/dev/null; then
		mv -f "$DAEMON_KICKLOG.tmp.$$" "$DAEMON_KICKLOG" 2>/dev/null ||
			rm -f "$DAEMON_KICKLOG.tmp.$$" 2>/dev/null
	fi
	_n=0
	while read -r _t; do
		case "$_t" in '' | *[!0-9]*) continue ;; esac
		if [ "$_t" -le "$_now" ] && [ "$((_now - _t))" -le 600 ]; then
			_n=$((_n + 1))
		fi
	done <"$DAEMON_KICKLOG"
	[ "$_n" -ge 3 ] && daemon_degraded_set "$_n"
	return 0
}

# The status command calls this at its end: at most one kick per throttle
# window and always in the background, so a frozen daemon can never delay or
# break the WebUI poll that just detected it.
kick_async() {
	[ "${MEMCTL_KICK_DISABLE:-0}" = "1" ] && return 0
	[ -n "$ZRAM_ALGO2_SEL" ] || return 0
	_now=$(now_s)
	_last=$(sed -n '1p' "$KICK_THROTTLE_FILE" 2>/dev/null | tr -dc '0-9')
	if [ -n "$_last" ] && [ "$_now" -ge "$_last" ] &&
		[ "$((_now - _last))" -lt "$KICK_THROTTLE" ]; then
		return 0
	fi
	printf '%s\n' "$_now" >"$KICK_THROTTLE_FILE" 2>/dev/null || true
	( sh "$0" kick >/dev/null 2>&1 & ) 2>/dev/null || true
	return 0
}

# ------------------------------------------------------------------ zstd

zstd_present() {
	[ -e "$ZSTD_PARAM" ]
}

zstd_read() {
	zstd_present || return 1
	cat "$ZSTD_PARAM" 2>/dev/null | tr -dc '0-9-'
}

# ------------------------------------------------------------------ status

cmd_status() {
	load_cfg

	# ---- WSF / swappiness
	WSF_LOCKED=0
	WSF_EFF=0
	WSF_NODE=0
	SWP_LOCKED=0
	SWP_NODE=0
	SINK_WSF=""
	SINK_SWP=""
	BACKEND="none"

	if klock_available; then
		BACKEND="kernel"
		klock_read_state
		[ "$KLOCK_WSF_LOCKED" = "1" ] && WSF_LOCKED=1
		[ "$KLOCK_SWP_LOCKED" = "1" ] && SWP_LOCKED=1
		WSF_EFF=${KLOCK_WSF_EFF:-0}
		WSF_NODE=$(cat "$WSF_PATH" 2>/dev/null | tr -dc '0-9')
		[ -n "$WSF_NODE" ] || WSF_NODE=0
		SWP_NODE=$(cat "$SWP_PATH" 2>/dev/null | tr -dc '0-9')
		[ -n "$SWP_NODE" ] || SWP_NODE=${KLOCK_SWP_EFF:-0}
	else
		BACKEND="bindmount"
		is_mounted_g "$WSF_PATH" && WSF_LOCKED=1
		is_mounted_g "$SWP_PATH" && SWP_LOCKED=1
		WSF_NODE=$(cat "$WSF_PATH" 2>/dev/null | tr -dc '0-9')
		[ -n "$WSF_NODE" ] || WSF_NODE=0
		SWP_NODE=$(cat "$SWP_PATH" 2>/dev/null | tr -dc '0-9')
		[ -n "$SWP_NODE" ] || SWP_NODE=0
		WSF_EFF=$WSF_NODE
		if [ "$WSF_LOCKED" = "1" ] && [ -f "$WSF_SINK" ]; then
			SINK_WSF=$(cat "$WSF_SINK" 2>/dev/null | tr -dc '0-9')
		fi
		if [ "$SWP_LOCKED" = "1" ] && [ -f "$SWP_SINK" ]; then
			SINK_SWP=$(cat "$SWP_SINK" 2>/dev/null | tr -dc '0-9')
		fi
	fi

	# ---- zone watermarks (the real kernel side values)
	ZONE_LINE=$(awk '
		/^Node [0-9]+, zone/ { zname=$4; free=0; min=0; low=0; high=0; managed=0; }
		/^[[:space:]]+pages free/ { free=$3 }
		/^[[:space:]]+min[[:space:]]+/ { min=$2 }
		/^[[:space:]]+low[[:space:]]+/ { low=$2 }
		/^[[:space:]]+high[[:space:]]+/ { high=$2 }
		/^[[:space:]]+managed[[:space:]]+/ {
			managed=$2;
			if (managed > best_managed) {
				best_managed=managed; best_name=zname;
				best_free=free; best_min=min; best_low=low; best_high=high;
			}
		}
		END {
			if (best_name == "") best_name = "Normal";
			eff=0;
			if (best_managed > 0 && best_low > best_min) {
				eff = int(((best_low - best_min) * 10000 + best_managed / 2) / best_managed);
			}
			printf "%s %d %d %d %d %d %d", best_name, best_managed+0, best_free+0, best_min+0, best_low+0, best_high+0, eff+0;
		}
	' /proc/zoneinfo 2>/dev/null)
	set -- $ZONE_LINE
	Z_NAME=${1:-Normal}
	Z_MANAGED=${2:-0}
	Z_FREE=${3:-0}
	Z_MIN=${4:-0}
	Z_LOW=${5:-0}
	Z_HIGH=${6:-0}
	EFF_WSF=${7:-0}

	MEM_LINE=$(awk '
		/^MemTotal:/     { mt=$2 }
		/^MemFree:/      { mf=$2 }
		/^MemAvailable:/ { ma=$2 }
		/^Cached:/       { ca=$2 }
		/^AnonPages:/    { an=$2 }
		/^SUnreclaim:/   { su=$2 }
		END { printf "%d %d %d %d %d %d", mt+0, mf+0, ma+0, ca+0, an+0, su+0 }
	' /proc/meminfo 2>/dev/null)
	set -- $MEM_LINE
	MEM_TOTAL=${1:-0}
	MEM_FREE=${2:-0}
	MEM_AVAIL=${3:-0}
	MEM_CACHED=${4:-0}
	MEM_ANON=${5:-0}
	MEM_SUNR=${6:-0}

	# ---- memcomp (present only on the memcomp kernels)
	MC_PRESENT=0
	MC_COMP=""
	MC_ORIG=0
	MC_COMPR=0
	MC_POOL=0
	MC_SWAPPED=0
	if [ -f /sys/kernel/mm/memcomp/stat ]; then
		MC_PRESENT=1
		MC_COMP=$(cat /sys/kernel/mm/memcomp/compressor 2>/dev/null | tr -dc 'a-zA-Z0-9_-')
		MC_STAT=$(cat /sys/kernel/mm/memcomp/stat 2>/dev/null)
		set -- $MC_STAT
		MC_ORIG=${1:-0}
		MC_COMPR=${2:-0}
		MC_POOL=${3:-0}
		MC_SWAPPED=$(awk '/^swapped_entries /{print $2}' /sys/kernel/mm/memcomp/events 2>/dev/null)
		is_uint "$MC_SWAPPED" || MC_SWAPPED=0
	fi

	# ---- zram
	ZRAM_PRESENT=0
	ZRAM_ACTIVE=""
	ZRAM_RAW=""
	ZRAM_LIST=""
	ZRAM_DISKSIZE_BYTES=0
	ZRAM_ORIG=0
	ZRAM_COMPR=0
	ZRAM_MEMUSED=0
	ZRAM_SWAP=0
	ZRAM_INIT=0
	ZRAM_SECONDARY_SUPPORTED=0
	ZRAM_SECONDARY_RAW=""
	ZRAM_SECONDARY_ACTIVE=""
	ZRAM_SECONDARY_ACTIVE_PRIO=0
	ZRAM_IDLE=0
	if [ -d "$ZRAM_DEV" ]; then
		ZRAM_PRESENT=1
		zram_read_algos
		ZRAM_DISKSIZE_BYTES=$(zram_read_disksize)
		is_uint "$ZRAM_DISKSIZE_BYTES" || ZRAM_DISKSIZE_BYTES=0
		is_pos "$ZRAM_DISKSIZE_BYTES" && ZRAM_INIT=1
		MM_STAT=$(cat "$ZRAM_MMSTAT_FILE" 2>/dev/null)
		set -- $MM_STAT
		ZRAM_ORIG=${1:-0}
		ZRAM_COMPR=${2:-0}
		ZRAM_MEMUSED=${3:-0}
		is_uint "$ZRAM_ORIG" || ZRAM_ORIG=0
		is_uint "$ZRAM_COMPR" || ZRAM_COMPR=0
		is_uint "$ZRAM_MEMUSED" || ZRAM_MEMUSED=0
		zram_swap_active && ZRAM_SWAP=1
		if zram_secondary_supported; then
			ZRAM_SECONDARY_SUPPORTED=1
			ZRAM_SECONDARY_RAW=$(zram_secondary_raw)
			ZRAM_SECONDARY_ACTIVE=$(zram_secondary_active)
			_sec_prio=$(zram_secondary_active_prio)
			is_uint "$_sec_prio" || _sec_prio=0
			ZRAM_SECONDARY_ACTIVE_PRIO=$_sec_prio
		fi
		zram_idle_supported && ZRAM_IDLE=1
	fi
	ZRAM_DAEMON=0
	daemon_running && ZRAM_DAEMON=1

	# ---- compression ratios (v2.1.7).  Everything below is derived from the
	# single mm_stat snapshot read above, so the numbers on one card always
	# describe the same instant (ratios taken at different moments are not
	# comparable).  Awk does the division: a 17 GB byte value overflows the
	# shell's integer arithmetic, and the ratios need decimals.  A zero
	# denominator is reported as null instead of a made-up number.
	ZRAM_RATIO="null"
	ZRAM_MEM_RATIO="null"
	ZRAM_OVERHEAD=0
	ZRAM_SAVED=0
	ZRAM_COMPR_SAVED=0
	if [ "$ZRAM_PRESENT" = "1" ]; then
		_ratio_line=$(awk -v o="$ZRAM_ORIG" -v c="$ZRAM_COMPR" -v m="$ZRAM_MEMUSED" 'BEGIN {
			if (c > 0) printf "%.2f", o / c; else printf "null"
			printf " "
			if (m > 0) printf "%.2f", o / m; else printf "null"
			printf " "
			if (m > c) printf "%.0f", m - c; else printf "0"
			printf " "
			if (o > 0 && m > 0 && o > m) printf "%.0f", o - m; else printf "0"
			printf " "
			if (o > 0 && c > 0 && o > c) printf "%.0f", o - c; else printf "0"
		}')
		set -- $_ratio_line
		ZRAM_RATIO=${1:-null}
		ZRAM_MEM_RATIO=${2:-null}
		ZRAM_OVERHEAD=${3:-0}
		ZRAM_SAVED=${4:-0}
		ZRAM_COMPR_SAVED=${5:-0}
	fi

	# ---- recompression accounting (v2.1.7).  The counters come from
	# $STATE_DIR/recomp_stats, which only counts passes the daemon really ran.
	recomp_stats_load
	RR_SECONDARY="$ZRAM_SECONDARY_ACTIVE"
	RR_PRIO=$ZRAM_SECONDARY_ACTIVE_PRIO
	if [ -z "$RR_SECONDARY" ]; then
		RR_SECONDARY="$ZRAM_ALGO2_SEL"
		[ "$RR_PRIO" = "0" ] && RR_PRIO=$ZRAM_ALGO2_PRIO
	fi
	is_int "$RR_PRIO" || RR_PRIO=0
	# -1 means "never": the panel shows "--" instead of pretending 0 seconds.
	RR_LAST_AGO=-1
	if is_uint "$RC_LAST_PASS_BT" && [ "$RC_LAST_PASS_BT" -gt 0 ]; then
		_rr_now=$(now_s)
		RR_LAST_AGO=$((_rr_now - RC_LAST_PASS_BT))
		[ "$RR_LAST_AGO" -lt 0 ] && RR_LAST_AGO=0
	fi
	# The three deltas keep the kernel sign.  The net change of a round is the
	# mem_used_total delta - the same basis as saved_bytes (orig - mem_used), so
	# the two figures are comparable; a cross-caliber subtraction would both
	# ignore the index and blame concurrent allocations on the pass.
	RR_LAST_NET=$RC_LAST_D_MEM
	is_int "$RR_LAST_NET" || RR_LAST_NET=0
	# v2.1.8: a second post-pass sample is armed or done.
	RC_SETTLE_PENDING=0
	if is_uint "$RC_SETTLE_DUE_BT" && [ "$RC_SETTLE_DUE_BT" -gt 0 ]; then
		RC_SETTLE_PENDING=1
	fi

	# ---- daemon durability (v2.1.6): heartbeat age, last freeze gap, degraded
	# The age is reported even when no daemon runs: a stale heartbeat is the
	# best evidence of when the loop stopped.
	DAEMON_AGE=-1
	_da_age=$(daemon_hb_age 2>/dev/null)
	[ -n "$_da_age" ] && DAEMON_AGE=$_da_age
	DAEMON_DEGRADED=$(daemon_degraded_read)
	DAEMON_LASTGAP=$(daemon_lastgap_read)
	# cgroup/freezer evidence for the panel: the same ancestor-chain test the
	# watchdog uses, so both always report the same layer.  The freeze only
	# matters when a pid is live; with no pid the fields are empty/zero.
	DAEMON_PID_N=0
	DAEMON_CGROUP=""
	DAEMON_IN_ROOT=0
	DAEMON_FROZEN=0
	DAEMON_FROZEN_AT=""
	_da_pid=$(daemon_pid)
	if [ -n "$_da_pid" ]; then
		DAEMON_PID_N=$_da_pid
		DAEMON_CGROUP=$(daemon_cgroup_of "$_da_pid")
		[ "$DAEMON_CGROUP" = "/" ] && DAEMON_IN_ROOT=1
		_da_fr=$(daemon_cgroup_frozen "$_da_pid" 2>/dev/null)
		case "$_da_fr" in
		frozen:*)
			DAEMON_FROZEN=1
			DAEMON_FROZEN_AT=${_da_fr#frozen:}
			DAEMON_FROZEN_AT=${DAEMON_FROZEN_AT#/}
			;;
		esac
	fi
	# Last pass in CLOCK_BOOTTIME seconds, and how long ago that was.
	DAEMON_LASTPASS_AT=0
	DAEMON_LASTPASS_AGO=0
	_da_lp=$(daemon_lastpass_read)
	if is_uint "$_da_lp"; then
		DAEMON_LASTPASS_AT=$_da_lp
		_da_now=$(now_s)
		DAEMON_LASTPASS_AGO=$((_da_now - _da_lp))
		[ "$DAEMON_LASTPASS_AGO" -lt 0 ] && DAEMON_LASTPASS_AGO=0
	fi
	DAEMON_ASLEEP=$(daemon_hb_field asleep_s)
	is_uint "$DAEMON_ASLEEP" || DAEMON_ASLEEP=0

	# A pending switch means: the user picked a compressor that is not the one
	# the kernel is using right now.  Either the write failed, or the device
	# still holds pages compressed with the old algorithm.
	ZRAM_PENDING=0
	if [ "$ZRAM_PRESENT" = "1" ] && [ -n "$ZRAM_ALGO_SEL" ] && [ -n "$ZRAM_ACTIVE" ]; then
		[ "$ZRAM_ALGO_SEL" != "$ZRAM_ACTIVE" ] && ZRAM_PENDING=1
	fi

	# ---- zstd
	ZSTD_PRESENT=0
	ZSTD_CUR=""
	if zstd_present; then
		ZSTD_PRESENT=1
		ZSTD_CUR=$(zstd_read)
		[ -n "$ZSTD_CUR" ] || ZSTD_CUR=""
	fi

	# ---- algorithm list as a JSON array
	ZRAM_JSON="["
	_first=1
	for _tok in $ZRAM_LIST; do
		if [ "$_first" = "1" ]; then
			_first=0
		else
			ZRAM_JSON="$ZRAM_JSON,"
		fi
		ZRAM_JSON="$ZRAM_JSON\"$(json_escape "$_tok")\""
	done
	ZRAM_JSON="$ZRAM_JSON]"

	cat <<EOF
{
  "ok": true,
  "backend": "$BACKEND",
  "wsf_locked": $WSF_LOCKED,
  "effective_wsf": $EFF_WSF,
  "wsf_node_read": $WSF_NODE,
  "wsf_effective": $WSF_EFF,
  "sink_captured": "$(json_escape "$SINK_WSF")",
  "swappiness_locked": $SWP_LOCKED,
  "swappiness_read": $SWP_NODE,
  "swappiness_sink": "$(json_escape "$SINK_SWP")",
  "zone": {
    "name": "$(json_escape "$Z_NAME")",
    "managed_pages": $Z_MANAGED,
    "free_pages": $Z_FREE,
    "min_pages": $Z_MIN,
    "low_pages": $Z_LOW,
    "high_pages": $Z_HIGH
  },
  "meminfo_kb": {
    "total": $MEM_TOTAL,
    "free": $MEM_FREE,
    "available": $MEM_AVAIL,
    "cached": $MEM_CACHED,
    "anon": $MEM_ANON,
    "sunreclaim": $MEM_SUNR
  },
  "memcomp": {
    "present": $MC_PRESENT,
    "compressor": "$(json_escape "$MC_COMP")",
    "orig_bytes": $MC_ORIG,
    "compr_bytes": $MC_COMPR,
    "pool_bytes": $MC_POOL,
    "swapped_entries": $MC_SWAPPED
  },
  "zram": {
    "present": $ZRAM_PRESENT,
    "algorithms": $ZRAM_JSON,
    "active": "$(json_escape "$ZRAM_ACTIVE")",
    "raw": "$(json_escape "$ZRAM_RAW")",
    "disksize": $ZRAM_DISKSIZE_BYTES,
    "initialized": $ZRAM_INIT,
    "swap_active": $ZRAM_SWAP,
    "orig_data_size": $ZRAM_ORIG,
    "compr_data_size": $ZRAM_COMPR,
    "mem_used_total": $ZRAM_MEMUSED,
    "ratio": $ZRAM_RATIO,
    "mem_ratio": $ZRAM_MEM_RATIO,
    "overhead_bytes": $ZRAM_OVERHEAD,
    "saved_bytes": $ZRAM_SAVED,
    "compr_saved_bytes": $ZRAM_COMPR_SAVED,
    "secondary_supported": $ZRAM_SECONDARY_SUPPORTED,
    "secondary_raw": "$(json_escape "$ZRAM_SECONDARY_RAW")",
    "secondary_active": "$(json_escape "$ZRAM_SECONDARY_ACTIVE")",
    "secondary_active_prio": $ZRAM_SECONDARY_ACTIVE_PRIO,
    "idle_supported": $ZRAM_IDLE,
    "daemon_running": $ZRAM_DAEMON,
    "daemon_heartbeat_age_s": $DAEMON_AGE,
    "daemon_degraded": $DAEMON_DEGRADED,
    "daemon_last_gap_s": $DAEMON_LASTGAP,
    "recomp": {
      "secondary": "$(json_escape "$RR_SECONDARY")",
      "prio": $RR_PRIO,
      "idle": $RECOMP_IDLE,
      "thresh": $RECOMP_THRESH,
      "interval": $RECOMP_INTERVAL,
      "passes": $RC_PASSES,
      "effective_passes": $RC_EFFECTIVE_PASSES,
      "effective_saved_compr_bytes": $RC_EFF_SAVED_COMPR,
      "effective_saved_mem_bytes": $RC_EFF_SAVED_MEM,
      "last_delta_orig": $RC_LAST_D_ORIG,
      "last_delta_compr": $RC_LAST_D_COMPR,
      "last_delta_mem": $RC_LAST_D_MEM,
      "last_net_bytes": $RR_LAST_NET,
      "last_pass_ago_s": $RR_LAST_AGO,
      "last_asleep_s": $RC_LAST_ASLEEP_S,
      "last_dur_s": $RC_LAST_DUR_S,
      "last_reason": "$(json_escape "$RC_LAST_REASON")",
      "settle_passes": $RC_SETTLE_PASSES,
      "settle_saved_mem_bytes": $RC_SETTLE_SAVED_MEM,
      "last_settle_mem_bytes": $RC_LAST_SETTLE_MEM,
      "last_settle_after_s": $RC_LAST_SETTLE_AFTER,
      "last_settle_same_pages": $RC_LAST_SETTLE_SAME,
      "last_settle_huge_pages": $RC_LAST_SETTLE_HUGE,
      "last_settle_huge_compr_bytes": $RC_LAST_SETTLE_HUGE_SIZE,
      "settle_pending": $RC_SETTLE_PENDING
    }
  },
  "daemon": {
    "running": $ZRAM_DAEMON,
    "pid": $DAEMON_PID_N,
    "cgroup": "$(json_escape "$DAEMON_CGROUP")",
    "in_root_cgroup": $DAEMON_IN_ROOT,
    "frozen": $DAEMON_FROZEN,
    "frozen_at": "$(json_escape "$DAEMON_FROZEN_AT")",
    "heartbeat_age_s": $DAEMON_AGE,
    "last_pass_at": $DAEMON_LASTPASS_AT,
    "last_pass_ago_s": $DAEMON_LASTPASS_AGO,
    "asleep_s": $DAEMON_ASLEEP,
    "degraded": $DAEMON_DEGRADED,
    "last_gap_s": $DAEMON_LASTGAP
  },
  "zstd": {
    "present": $ZSTD_PRESENT,
    "level": "$(json_escape "$ZSTD_CUR")"
  },
  "config": {
    "enabled": $ENABLED,
    "wsf": $WSF,
    "swappiness_enabled": $SWAPPINESS_ENABLED,
    "swappiness": $SWAPPINESS,
    "swappiness_lock": $SWAPPINESS_LOCK,
    "zram_algo": "$(json_escape "$ZRAM_ALGO_SEL")",
    "zram_algo2": "$(json_escape "$ZRAM_ALGO2_SEL")",
    "zram_algo2_prio": $ZRAM_ALGO2_PRIO,
    "recomp_idle": $RECOMP_IDLE,
    "recomp_thresh": $RECOMP_THRESH,
    "recomp_interval": $RECOMP_INTERVAL,
    "kernel_id": "$(json_escape "$KERNEL_ID")",
    "zstd_level": "$(json_escape "$ZSTD_LEVEL")"
  }
}
EOF

	# Every status poll is also a chance to recover a frozen daemon.  The kick
	# is throttled and backgrounded so the poll itself never waits for it.
	kick_async
}

# ------------------------------------------------------------------ apply

# Apply the WSF lock.  Uses the kernel side lock when it exists, otherwise
# falls back to the bind mount sink.  The configuration has to be loaded
# already: this function only acts on the current variables.
apply_lock() {
	if [ "$ENABLED" != "1" ]; then
		unlock_lock 70
		return $?
	fi

	if klock_available; then
		klock_write lock watermark_scale_factor "$WSF" || return 1
		if [ "$SWAPPINESS_ENABLED" = "1" ]; then
			klock_write lock swappiness "$SWAPPINESS" || return 1
		else
			klock_write unlock swappiness || true
		fi
		log "apply: kernel side lock wsf=$WSF swp=$SWAPPINESS"
		return 0
	fi

	if ! bind_lock_g "$WSF_PATH" "$WSF_SINK" "$WSF"; then
		log "apply failed: bind_lock wsf=$WSF"
		return 1
	fi

	if [ "$SWAPPINESS_ENABLED" = "1" ]; then
		if [ "$SWAPPINESS_LOCK" = "1" ]; then
			bind_lock_g "$SWP_PATH" "$SWP_SINK" "$SWAPPINESS" || log "warn: swappiness bind failed"
		else
			umount_all_g "$SWP_PATH"
			rm -f "$SWP_SINK" 2>/dev/null || true
			run_g sh -c "printf '%s\n' '$SWAPPINESS' > '$SWP_PATH'" 2>/dev/null || true
		fi
	else
		umount_all_g "$SWP_PATH"
		rm -f "$SWP_SINK" 2>/dev/null || true
	fi

	log "apply: bind mount lock wsf=$WSF swp_en=$SWAPPINESS_ENABLED swp=$SWAPPINESS swp_lock=$SWAPPINESS_LOCK"
	return 0
}

# Remove the lock.  $1 = the value the knob is restored to.
unlock_lock() {
	_restore=${1:-70}
	is_uint "$_restore" || _restore=70
	[ "$_restore" -ge 10 ] && [ "$_restore" -le 500 ] || _restore=70

	if klock_available; then
		klock_write unlock all || true
		# The kernel side lock only stops intercepting writes, the values
		# themselves stay where they were: put them back on our own.
		printf '%s\n' "$_restore" >"$WSF_PATH" 2>/dev/null || true
		printf '%s\n' "$SWAPPINESS_DEFAULT" >"$SWP_PATH" 2>/dev/null || true
		log "unlock: kernel side lock released, wsf=$_restore swappiness=$SWAPPINESS_DEFAULT"
		return 0
	fi

	umount_all_g "$WSF_PATH"
	rm -f "$WSF_SINK" 2>/dev/null || true
	printf '%s\n' "$_restore" >"$WSF_PATH" 2>/dev/null || true

	umount_all_g "$SWP_PATH"
	rm -f "$SWP_SINK" 2>/dev/null || true
	# "取消固定" means "hand the knob back to the system", so swappiness goes
	# back to its default instead of staying at the value we raised it to.
	printf '%s\n' "$SWAPPINESS_DEFAULT" >"$SWP_PATH" 2>/dev/null || true

	log "unlock: bind mount lock removed, wsf=$_restore swappiness=$SWAPPINESS_DEFAULT"
	return 0
}

cmd_apply() {
	load_cfg
	_wsf=${1:-$WSF}
	_swp_en=${2:-$SWAPPINESS_ENABLED}
	_swp=${3:-$SWAPPINESS}
	_swp_lock=${4:-$SWAPPINESS_LOCK}

	# The length guards keep a hostile value away from the shell's integer
	# arithmetic before it is compared.
	if ! is_uint "$_wsf" || [ "${#_wsf}" -gt 3 ] || [ "$_wsf" -lt 10 ] || [ "$_wsf" -gt 500 ]; then
		fail "watermark_scale_factor must be between 10 and 500"
	fi
	if ! is_uint "$_swp" || [ "${#_swp}" -gt 3 ] || [ "$_swp" -gt 200 ]; then
		fail "swappiness must be between 0 and 200"
	fi
	[ "$_swp_en" = "1" ] || _swp_en=0
	[ "$_swp_lock" = "1" ] || _swp_lock=0

	WSF=$_wsf
	SWAPPINESS_ENABLED=$_swp_en
	SWAPPINESS=$_swp
	SWAPPINESS_LOCK=$_swp_lock
	ENABLED=1

	# Save first: the applied value has to survive even when the lock itself
	# fails half way.
	if ! save_cfg; then
		fail "cannot write $CFG: the settings were not saved"
	fi

	if ! apply_lock; then
		fail "could not lock watermark_scale_factor"
	fi
	log "apply ok: wsf=$WSF swp_en=$SWAPPINESS_ENABLED swp=$SWAPPINESS swp_lock=$SWAPPINESS_LOCK"
	cmd_status
}

# "zram-reset": drop the saved compressors and the zstd level, and stop the
# cold-page daemon.  It does not touch the WSF/swappiness lock.
cmd_zram_reset() {
	load_cfg
	stop_daemon
	_disk=$(zram_read_disksize)
	is_uint "$_disk" || _disk=0
	# Put the live device back to the kernel defaults as well: no explicit
	# primary compressor (the kernel then uses its built-in default) and no
	# secondary compressor.  This uses the same rebuild path as a compressor
	# switch, so it drops the current swap content - which is the only way the
	# kernel accepts a compressor change on an initialised device.
	if [ "$_disk" != "0" ]; then
		if ! zram_rebuild "" "" 1; then
			# The setup did not change, so the daemon that was stopped above
			# has to come back: leaving it dead would silently disable the
			# cold-page recompression of the still configured secondary.
			start_daemon || true
			fail "resetting zram failed: ${LAST_ERROR:-unknown error}. The previous state was restored when possible; reboot if the swap stays off"
		fi
	fi
	# The zstd level belongs to the compressor setup as well: leaving it at
	# the value the user picked made "cleared" look half-done in the UI.
	if zstd_present; then
		printf '%s\n' "$ZSTD_DEFAULT_LEVEL" >"$ZSTD_PARAM" 2>/dev/null || true
	fi
	ZRAM_ALGO_SEL=""
	ZRAM_ALGO2_SEL=""
	ZRAM_ALGO2_PRIO=1
	ZSTD_LEVEL=""
	if ! save_cfg; then
		fail "zram was reset but $CFG could not be written: the old setup comes back on the next boot"
	fi
	log "zram-reset ok: device back on the kernel default compressor, secondary compressor and saved settings cleared"
	cmd_status
}

cmd_unlock() {
	load_cfg
	_restore=${1:-70}
	is_uint "$_restore" || _restore=70
	[ "$_restore" -ge 10 ] && [ "$_restore" -le 500 ] || _restore=70

	unlock_lock "$_restore"

	# "取消固定" releases the WSF and swappiness pins and stops the boot path
	# from re-applying them.  The compressor setup is a separate choice, so
	# its keys and the cold-page daemon are deliberately left alone: only an
	# explicit "zram-reset" clears those.
	WSF=$_restore
	SWAPPINESS=$SWAPPINESS_DEFAULT
	SWAPPINESS_LOCK=0
	ENABLED=0
	if ! save_cfg; then
		fail "cannot write $CFG: the lock was released but the boot path may re-apply it"
	fi
	log "unlock ok: restored wsf=$_restore and swappiness=$SWAPPINESS_DEFAULT, released the WSF/swappiness lock"

	cmd_status
}

# -------------------------------------------------------------- zram switch

# cmd_zram_apply <algo> <reset:0|1>
cmd_zram_apply() {
	load_cfg
	_algo=${1:-}
	_reset=${2:-0}

	if [ -z "$_algo" ]; then
		fail "no compression algorithm given"
	fi
	case "$_algo" in
	*[!a-z0-9_-]*) fail "invalid compression algorithm name" ;;
	esac
	case "$_reset" in
	0 | 1) ;;
	*) fail "the reset flag must be 0 or 1" ;;
	esac
	if [ ! -d "$ZRAM_DEV" ]; then
		fail "no zram device at $ZRAM_DEV"
	fi

	zram_read_algos
	[ -n "$ZRAM_LIST" ] || fail "cannot read $ZRAM_ALGO_FILE"
	if ! zram_algo_exists "$_algo"; then
		fail "$_algo is not offered by this kernel (available: $ZRAM_LIST)"
	fi

	# A reset is only needed on an initialized device: on an empty one the
	# compressor can be written directly, and resetting it would fail.
	_cur_size=$(zram_read_disksize)
	is_uint "$_cur_size" || _cur_size=0
	[ "$_reset" = "1" ] && [ "$_cur_size" = "0" ] && _reset=0

	if [ "$_reset" = "1" ]; then
		# Reuse the one rebuild path: it remembers the size and the swap,
		# puts them back afterwards and undoes a half done switch.  This is
		# exactly what the duplicated copy of this flow used to get wrong.
		if ! zram_rebuild "$_algo" "" 1; then
			# Keep the wish so the UI can show it as "selected but not
			# effective"; the old compressor is back in place.
			ZRAM_ALGO_SEL=$_algo
			save_cfg || log "config: could not save the requested compressor $_algo"
			fail "switching to $_algo failed: ${LAST_ERROR:-unknown error}. The previous state was restored when possible; reboot if the swap stays off"
		fi
	else
		if ! printf '%s\n' "$_algo" >"$ZRAM_ALGO_FILE" 2>/dev/null; then
			# Keep the wish: the UI shows it as "selected but not effective".
			ZRAM_ALGO_SEL=$_algo
			save_cfg || log "config: could not save the requested compressor $_algo"
			if is_pos "$_cur_size"; then
				fail "the kernel refused the switch: the zram device is already initialized (disksize>0). Use \"switch and reset\"."
			fi
			fail "the kernel refused to switch to $_algo"
		fi
		# Read it back and confirm.
		zram_read_algos
		if [ "$ZRAM_ACTIVE" != "$_algo" ]; then
			fail "the kernel did not switch to $_algo (active is still ${ZRAM_ACTIVE:-unknown})"
		fi
	fi

	ZRAM_ALGO_SEL=$_algo
	# Switching the compressor is not the same as the "lock WSF/swappiness at
	# boot" switch: ENABLED must stay untouched here.
	if ! save_cfg; then
		fail "the compressor was switched to $_algo but $CFG could not be written"
	fi
	log "zram: switched to $_algo (reset=$_reset)"
	cmd_status
}

# cmd_zram_config <primary|-> <secondary|-> <prio> <reset:0|1>
# Applies the whole zram compressor setup: the primary compressor, the
# secondary one that takes over the cold pages and its priority.  The
# secondary slot only exists with CONFIG_ZRAM_MULTI_COMP and the kernel only
# accepts it while zram is empty, so switching it on rebuilds zram once and
# that drops the current swap content.  The WebUI asks before it does that.
cmd_zram_config() {
	load_cfg
	_p=${1:--}
	_s=${2:--}
	_prio=${3:-1}
	_reset=${4:-1}

	[ "$_p" = "-" ] && _p=""
	[ "$_s" = "-" ] && _s=""
	[ -n "$_p" ] || [ -n "$_s" ] || fail "nothing to configure: pick a primary or a secondary compressor"

	case "$_p" in
	*[!a-z0-9_-]*) fail "invalid primary compressor name" ;;
	esac
	case "$_s" in
	*[!a-z0-9_-]*) fail "invalid secondary compressor name" ;;
	esac
	case "$_prio" in
	1 | 2 | 3) ;;
	*) fail "the secondary priority must be 1, 2 or 3" ;;
	esac
	[ -d "$ZRAM_DEV" ] || fail "no zram device at $ZRAM_DEV"

	zram_read_algos
	[ -n "$ZRAM_LIST" ] || fail "cannot read $ZRAM_ALGO_FILE"
	if [ -n "$_p" ] && ! zram_algo_exists "$_p"; then
		fail "$_p is not offered by this kernel (available: $ZRAM_LIST)"
	fi
	if [ -n "$_s" ]; then
		zram_secondary_supported || fail "this kernel has no CONFIG_ZRAM_MULTI_COMP"
		if ! zram_algo_exists "$_s"; then
			fail "$_s is not offered by this kernel (available: $ZRAM_LIST)"
		fi
		[ "$_s" != "$_p" ] || fail "the secondary compressor must differ from the primary one"
	fi

	_disk=$(zram_read_disksize)
	is_uint "$_disk" || _disk=0
	if is_pos "$_disk"; then
		# The device already holds swap: only an explicit reset is acceptable.
		if [ "$_reset" != "1" ]; then
			fail "zram is initialized (disksize>0): switching needs a reset that drops the current swap content"
		fi
		# The daemon writes idle/recompress while it runs, so it must not be
		# in the middle of a pass while the device is reset.  Its pid file
		# and configuration are untouched, so a failed rebuild restarts it.
		stop_daemon
		if ! zram_rebuild "$_p" "$_s" "$_prio"; then
			start_daemon || true
			fail "the zram setup failed: ${LAST_ERROR:-unknown error}. The previous state was restored when possible; reboot if the swap stays off"
		fi
	else
		if [ -n "$_p" ] && ! printf '%s\n' "$_p" >"$ZRAM_ALGO_FILE" 2>/dev/null; then
			fail "the kernel refused the primary compressor $_p"
		fi
		if [ -n "$_s" ] && ! printf 'algo=%s priority=%s\n' "$_s" "$_prio" >"$ZRAM_RECOMP_FILE" 2>/dev/null; then
			fail "the kernel refused the secondary compressor $_s"
		fi
	fi

	# Read the result back: the kernel's view is the truth.  A mismatch here
	# means the saved configuration would not describe the running device.
	zram_read_algos
	if [ -n "$_p" ] && [ "$ZRAM_ACTIVE" != "$_p" ]; then
		fail "the primary compressor is ${ZRAM_ACTIVE:-kernel default}, not the requested $_p"
	fi
	if [ -n "$_s" ]; then
		_sec_now=$(zram_secondary_active)
		if [ "$_sec_now" != "$_s" ]; then
			fail "the secondary compressor is ${_sec_now:-none}, not the requested $_s"
		fi
		_prio_now=$(zram_secondary_active_prio)
		if [ -n "$_prio_now" ] && [ "$_prio_now" != "$_prio" ]; then
			fail "the secondary priority is $_prio_now, not the requested $_prio"
		fi
	fi

	ZRAM_ALGO_SEL=$_p
	ZRAM_ALGO2_SEL=$_s
	ZRAM_ALGO2_PRIO=$_prio
	if ! save_cfg; then
		fail "the zram setup was applied but $CFG could not be written"
	fi
	# Start/stop/restart the daemon right away: a compressor change is a
	# configuration change, and making the user reboot for the daemon would be
	# surprising (it also means the UI's daemon status is truthful at once).
	start_daemon || log "zram: the setup is applied but the daemon did not start"
	log "zram: configured primary=${_p:-kernel default} secondary=${_s:-none} prio=$_prio"
	cmd_status
}

# Best-effort self isolation at daemon start.  Every step is optional: when
# the kernel or the SELinux policy denies it the daemon still runs, it is only
# easier to freeze again - the heartbeat + kick layer is the real safety net.
DAEMON_ISOLATION=""

daemon_cgroup_try() {
	[ -n "${1:-}" ] || return 1
	[ -w "$1/cgroup.procs" ] || return 1
	# Helper-local names only: the shell has no `local`, and a daemon_* helper
	# that reuses the caller's variable name silently overwrites it (the
	# watchdog used to log "from /" for every move that way).
	_dct_f=$(cat "$1/cgroup.freeze" 2>/dev/null)
	[ "$_dct_f" = "0" ] || return 1
	printf '%s\n' "$$" >"$1/cgroup.procs" 2>/dev/null || return 1
	return 0
}

# The unified (v2) path of /proc/<pid>/cgroup, "/" for the root group.  The
# offline self test overrides the file through MEMCTL_CGROUP_FILE.
daemon_cgroup_of() {
	if [ -n "${MEMCTL_CGROUP_FILE:-}" ]; then
		sed -n 's/^0:://p' "$MEMCTL_CGROUP_FILE" 2>/dev/null | head -n 1
		return 0
	fi
	sed -n 's/^0:://p' "/proc/${1:-$$}/cgroup" 2>/dev/null | head -n 1
}

# cgroup v2 freezes a whole subtree: an ancestor with cgroup.freeze=1 freezes
# every descendant even while the leaf flag stays 0 (field evidence 2026-12-11:
# apps/uid_10136/cgroup.freeze=1 while apps/uid_10136/pid_29517/cgroup.freeze=0).
# Walk every layer; print "frozen:<layer>" when one of them is 1, else "ok".
# Returns 0 when frozen, 1 when not frozen (or the cgroup file is unreadable).
daemon_cgroup_frozen() {
	_dcf_cp=$(daemon_cgroup_of "${1:-$$}")
	[ -n "$_dcf_cp" ] || {
		printf 'unknown\n'
		return 1
	}
	_dcf_ca=""
	_dcf_cr=${_dcf_cp#/}
	while [ -n "$_dcf_cr" ]; do
		_dcf_cs=${_dcf_cr%%/*}
		_dcf_ca="$_dcf_ca/$_dcf_cs"
		_dcf_f="$CGROUP_ROOT$_dcf_ca/cgroup.freeze"
		if [ -r "$_dcf_f" ] && [ "$(cat "$_dcf_f" 2>/dev/null)" = "1" ]; then
			printf 'frozen:%s\n' "$_dcf_ca"
			return 0
		fi
		case "$_dcf_cr" in
		*/*) _dcf_cr=${_dcf_cr#*/} ;;
		*) _dcf_cr="" ;;
		esac
	done
	printf 'ok\n'
	return 1
}

daemon_cgroup_in_root() {
	_dci_cg=$(daemon_cgroup_of "${1:-$$}")
	[ "$_dci_cg" = "/" ]
}

# Move <pid> (default: this process) into the cgroup v2 root.  The freezer can
# only freeze a non-root cgroup, so this prevents our own freeze and also
# unfreezes a daemon that is already trapped (migrating out clears
# JOBCTL_TRAP_FREEZE in the kernel).  The v1 hierarchy (4:memory:/mimd/uid_*)
# still lists the manager uid; the freezer is v2 only, so that is harmless.
# Returns 0 moved/already root, 2 cgroup.procs not writable, 3 write failed,
# 4 the move did not show up in /proc/<pid>/cgroup.
daemon_cgroup_move_root() {
	_dcmr_pid=${1:-$$}
	daemon_cgroup_in_root "$_dcmr_pid" && return 0
	[ -w "$CGROUP_ROOT/cgroup.procs" ] || return 2
	printf '%s\n' "$_dcmr_pid" >"$CGROUP_ROOT/cgroup.procs" 2>/dev/null || return 3
	# The offline self test cannot change /proc/<pid>/cgroup; there a successful
	# write is the best available proof.
	[ -n "${MEMCTL_CGROUP_FILE:-}" ] && return 0
	daemon_cgroup_in_root "$_dcmr_pid" && return 0
	return 4
}

# Last completed pass in CLOCK_BOOTTIME seconds (same clock as the heartbeat
# and /proc/uptime; a wall clock would jump across suspend).
daemon_lastpass_write() {
	printf '%s\n' "${1:-$(now_s)}" >"$DAEMON_LASTPASS" 2>/dev/null || true
}

daemon_lastpass_read() {
	cat "$DAEMON_LASTPASS" 2>/dev/null | head -n 1
}

# One meta field of the heartbeat (key=value lines after the three fixed
# header lines).  Prints nothing when the daemon never wrote that field.
daemon_hb_field() {
	sed -n "s/^${1}=//p" "$DAEMON_HEARTBEAT" 2>/dev/null | head -n 1
}

# "+N" / "-N" for the pass log line; unknown values pass through.
signed_num() {
	case "${1:-}" in
	'' | *[!0-9-]*) printf '%s' "${1:-unknown}" ;;
	*) [ "$1" -ge 0 ] && printf '+%s' "$1" || printf '%s' "$1" ;;
	esac
}

# ------------------------------------------------ recompression accounting

# $STATE_DIR/recomp_stats is plain key=value with single quoted values: no
# shell syntax is ever parsed, and the file is never sourced.  Writes go
# through a temp file + mv, so a crash or a full /data cannot leave half a
# record behind (the panel would then show a wrong pass counter).
recomp_stats_read() {
	_rsv=$(sed -n "s/^$1=//p" "$RECOMP_STATS" 2>/dev/null | tail -n1 | tr -d '\r')
	_rsv=${_rsv#\'}
	_rsv=${_rsv%\'}
	printf '%s' "$_rsv"
}

# Load the counters into RC_*.  An absent or corrupted value falls back to 0:
# one damaged file must never break the status JSON or the daemon loop.
recomp_stats_load() {
	RC_PASSES=0
	RC_EFFECTIVE_PASSES=0
	RC_EFF_SAVED_COMPR=0
	RC_EFF_SAVED_MEM=0
	RC_LAST_PASS_BT=0
	RC_LAST_ASLEEP_S=0
	RC_LAST_DUR_S=0
	RC_LAST_REASON=""
	RC_LAST_D_ORIG=0
	RC_LAST_D_COMPR=0
	RC_LAST_D_MEM=0
	RC_SETTLE_PASSES=0
	RC_SETTLE_SAVED_MEM=0
	RC_LAST_SETTLE_MEM=0
	RC_LAST_SETTLE_AFTER=0
	RC_SETTLE_DUE_BT=0
	RC_SETTLE_PASS_BT=0
	RC_SETTLE_BASE_MEM=0
	RC_SETTLE_BASE_SAME=0
	RC_SETTLE_BASE_HUGE=0
	RC_SETTLE_BASE_HUGE_SIZE=0
	RC_LAST_SETTLE_SAME=0
	RC_LAST_SETTLE_HUGE=0
	RC_LAST_SETTLE_HUGE_SIZE=0
	_rsv=$(recomp_stats_read passes)
	is_uint "$_rsv" && RC_PASSES=$_rsv
	_rsv=$(recomp_stats_read effective_passes)
	is_uint "$_rsv" && RC_EFFECTIVE_PASSES=$_rsv
	_rsv=$(recomp_stats_read effective_saved_compr_bytes)
	is_uint "$_rsv" && RC_EFF_SAVED_COMPR=$_rsv
	_rsv=$(recomp_stats_read effective_saved_mem_bytes)
	is_uint "$_rsv" && RC_EFF_SAVED_MEM=$_rsv
	_rsv=$(recomp_stats_read last_pass_bt)
	is_uint "$_rsv" && RC_LAST_PASS_BT=$_rsv
	_rsv=$(recomp_stats_read last_asleep_s)
	is_uint "$_rsv" && RC_LAST_ASLEEP_S=$_rsv
	_rsv=$(recomp_stats_read last_dur_s)
	is_uint "$_rsv" && RC_LAST_DUR_S=$_rsv
	_rsv=$(recomp_stats_read last_delta_orig)
	is_int "$_rsv" && RC_LAST_D_ORIG=$_rsv
	_rsv=$(recomp_stats_read last_delta_compr)
	is_int "$_rsv" && RC_LAST_D_COMPR=$_rsv
	_rsv=$(recomp_stats_read last_delta_mem)
	is_int "$_rsv" && RC_LAST_D_MEM=$_rsv
	_rsv=$(recomp_stats_read settle_passes)
	is_uint "$_rsv" && RC_SETTLE_PASSES=$_rsv
	_rsv=$(recomp_stats_read settle_saved_mem_bytes)
	is_uint "$_rsv" && RC_SETTLE_SAVED_MEM=$_rsv
	_rsv=$(recomp_stats_read last_settle_mem_bytes)
	is_int "$_rsv" && RC_LAST_SETTLE_MEM=$_rsv
	_rsv=$(recomp_stats_read last_settle_after_s)
	is_uint "$_rsv" && RC_LAST_SETTLE_AFTER=$_rsv
	_rsv=$(recomp_stats_read settle_due_bt)
	is_uint "$_rsv" && RC_SETTLE_DUE_BT=$_rsv
	_rsv=$(recomp_stats_read settle_pass_bt)
	is_uint "$_rsv" && RC_SETTLE_PASS_BT=$_rsv
	_rsv=$(recomp_stats_read settle_base_mem)
	is_uint "$_rsv" && RC_SETTLE_BASE_MEM=$_rsv
	_rsv=$(recomp_stats_read settle_base_same)
	is_uint "$_rsv" && RC_SETTLE_BASE_SAME=$_rsv
	_rsv=$(recomp_stats_read settle_base_huge)
	is_uint "$_rsv" && RC_SETTLE_BASE_HUGE=$_rsv
	_rsv=$(recomp_stats_read settle_base_huge_size)
	is_uint "$_rsv" && RC_SETTLE_BASE_HUGE_SIZE=$_rsv
	_rsv=$(recomp_stats_read last_settle_same_pages)
	is_int "$_rsv" && RC_LAST_SETTLE_SAME=$_rsv
	_rsv=$(recomp_stats_read last_settle_huge_pages)
	is_int "$_rsv" && RC_LAST_SETTLE_HUGE=$_rsv
	_rsv=$(recomp_stats_read last_settle_huge_compr_bytes)
	is_int "$_rsv" && RC_LAST_SETTLE_HUGE_SIZE=$_rsv
	_rsv=$(recomp_stats_read last_reason)
	case "$_rsv" in
	'' | *[!a-z-]*) ;;
	*) RC_LAST_REASON=$_rsv ;;
	esac
	return 0
}

recomp_stats_save() {
	mkdir -p "$STATE_DIR" 2>/dev/null
	_rstmp="$RECOMP_STATS.tmp.$$"
	if ! {
		echo "passes='$RC_PASSES'"
		echo "effective_passes='$RC_EFFECTIVE_PASSES'"
		echo "effective_saved_compr_bytes='$RC_EFF_SAVED_COMPR'"
		echo "effective_saved_mem_bytes='$RC_EFF_SAVED_MEM'"
		echo "last_pass_bt='$RC_LAST_PASS_BT'"
		echo "last_asleep_s='$RC_LAST_ASLEEP_S'"
		echo "last_dur_s='$RC_LAST_DUR_S'"
		echo "last_reason='$RC_LAST_REASON'"
		echo "last_delta_orig='$RC_LAST_D_ORIG'"
		echo "last_delta_compr='$RC_LAST_D_COMPR'"
		echo "last_delta_mem='$RC_LAST_D_MEM'"
		echo "settle_passes='$RC_SETTLE_PASSES'"
		echo "settle_saved_mem_bytes='$RC_SETTLE_SAVED_MEM'"
		echo "last_settle_mem_bytes='$RC_LAST_SETTLE_MEM'"
		echo "last_settle_after_s='$RC_LAST_SETTLE_AFTER'"
		echo "settle_due_bt='$RC_SETTLE_DUE_BT'"
		echo "settle_pass_bt='$RC_SETTLE_PASS_BT'"
		echo "settle_base_mem='$RC_SETTLE_BASE_MEM'"
		echo "settle_base_same='$RC_SETTLE_BASE_SAME'"
		echo "settle_base_huge='$RC_SETTLE_BASE_HUGE'"
		echo "settle_base_huge_size='$RC_SETTLE_BASE_HUGE_SIZE'"
		echo "last_settle_same_pages='$RC_LAST_SETTLE_SAME'"
		echo "last_settle_huge_pages='$RC_LAST_SETTLE_HUGE'"
		echo "last_settle_huge_compr_bytes='$RC_LAST_SETTLE_HUGE_SIZE'"
	} >"$_rstmp" 2>/dev/null; then
		rm -f "$_rstmp" 2>/dev/null
		return 1
	fi
	chmod 644 "$_rstmp" 2>/dev/null
	if ! mv -f "$_rstmp" "$RECOMP_STATS" 2>/dev/null; then
		rm -f "$_rstmp" 2>/dev/null
		return 1
	fi
	return 0
}

# recomp_stats_record <delta_orig> <delta_compr> <delta_mem> <dur_s> <asleep_s> <reason> <pass_bt>
#
# Adds one pass the daemon actually executed (skips - no secondary, no idle
# support, frozen, rejected write - never reach this call).  The three deltas
# keep the kernel sign (negative = the counter got smaller); the effective
# savings are stored as positive magnitudes.  A round is effective only when
# mem_used_total actually went down (delta_mem < 0) - the same quantity as the
# stored "current actual saving" (orig - mem_used_total), so the two figures
# share one basis instead of mixing calibers.  The sums run in awk: a multi-GiB
# byte counter does not fit in the shell's 32-bit integer arithmetic.
recomp_stats_record() {
	_rr_do=${1:-0}
	_rr_dc=${2:-0}
	_rr_dm=${3:-0}
	is_int "$_rr_do" || _rr_do=0
	is_int "$_rr_dc" || _rr_dc=0
	is_int "$_rr_dm" || _rr_dm=0
	recomp_stats_load
	_rr_flag=$(awk -v m="$_rr_dm" 'BEGIN { printf "%d", (m < 0) ? 1 : 0 }')
	_rr_sc=0
	_rr_sm=0
	if [ "$_rr_flag" = "1" ]; then
		_rr_sc=$(awk -v c="$_rr_dc" 'BEGIN { printf "%.0f", (c < 0) ? -c : 0 }')
		_rr_sm=$(awk -v m="$_rr_dm" 'BEGIN { printf "%.0f", -m }')
	fi
	RC_PASSES=$((RC_PASSES + 1))
	if [ "$_rr_flag" = "1" ]; then
		RC_EFFECTIVE_PASSES=$((RC_EFFECTIVE_PASSES + 1))
		RC_EFF_SAVED_COMPR=$(awk -v a="$RC_EFF_SAVED_COMPR" -v b="$_rr_sc" 'BEGIN { printf "%.0f", a + b }')
		RC_EFF_SAVED_MEM=$(awk -v a="$RC_EFF_SAVED_MEM" -v b="$_rr_sm" 'BEGIN { printf "%.0f", a + b }')
	fi
	RC_LAST_D_ORIG=$_rr_do
	RC_LAST_D_COMPR=$_rr_dc
	RC_LAST_D_MEM=$_rr_dm
	case "${4:-}" in '' | *[!0-9]*) RC_LAST_DUR_S=0 ;; *) RC_LAST_DUR_S=$4 ;; esac
	case "${5:-}" in '' | *[!0-9]*) RC_LAST_ASLEEP_S=0 ;; *) RC_LAST_ASLEEP_S=$5 ;; esac
	case "${7:-}" in '' | *[!0-9]*) RC_LAST_PASS_BT=0 ;; *) RC_LAST_PASS_BT=$7 ;; esac
	RC_LAST_REASON=""
	case "${6:-}" in
	'' | *[!a-z-]*) ;;
	*) RC_LAST_REASON=$6 ;;
	esac
	recomp_stats_save
}

# v2.1.8: the pass measurement alone under-reports the real gain.  zsmalloc
# keeps the old class pages around until a whole slab is free, so right after
# a pass mem_used_total can even grow (field data 2026-12-11: compr -91.7 MB,
# mem_used +22.5 MB).  Arm a second sample SETTLE_DELAY_S later; it runs in the
# daemon slice loop, never sleeps and never delays the next pass.
# recomp_stats_arm_settle <pass_bt>; writes settle_due_bt/settle_pass_bt/
# settle_base_mem into recomp_stats so the panel sees a pending sample and a
# daemon restart does not invent one.
recomp_stats_arm_settle() {
	_rsar_bt=${1:-0}
	is_uint "$_rsar_bt" || return 1
	_rsar_mem=$(mmstat_field 3) || return 1
	_rsar_same=$(mmstat_field 6 2>/dev/null) || _rsar_same=0
	_rsar_huge=$(mmstat_field 8 2>/dev/null) || _rsar_huge=0
	_rsar_hsize=$(mmstat_field 9 2>/dev/null) || _rsar_hsize=0
	recomp_stats_load
	RC_SETTLE_DUE_BT=$((_rsar_bt + SETTLE_DELAY_S))
	RC_SETTLE_PASS_BT=$_rsar_bt
	RC_SETTLE_BASE_MEM=$_rsar_mem
	RC_SETTLE_BASE_SAME=$_rsar_same
	RC_SETTLE_BASE_HUGE=$_rsar_huge
	RC_SETTLE_BASE_HUGE_SIZE=$_rsar_hsize
	recomp_stats_save
}

# recomp_stats_settle <now_bt>: take the second sample, store the signed delta
# (negative = the pass really saved) and clear the pending marker.  Returns 1
# when there was nothing pending or the value is unreadable.
recomp_stats_settle() {
	_rsen_now=${1:-0}
	is_uint "$_rsen_now" || return 1
	recomp_stats_load
	[ "$RC_SETTLE_DUE_BT" -gt 0 ] || return 1
	_rsen_mem=$(mmstat_field 3) || return 1
	_rsen_d=$(awk -v a="$_rsen_mem" -v b="$RC_SETTLE_BASE_MEM" 'BEGIN { printf "%.0f", a - b }')
	# huge pages and same-page accounting tell "really freed" from "moved out
	# of the huge class", which mem_used_total alone cannot.
	_rsen_same=$(mmstat_field 6 2>/dev/null) || _rsen_same=0
	_rsen_huge=$(mmstat_field 8 2>/dev/null) || _rsen_huge=0
	_rsen_hsize=$(mmstat_field 9 2>/dev/null) || _rsen_hsize=0
	_rsen_dsame=$(awk -v a="$_rsen_same" -v b="$RC_SETTLE_BASE_SAME" 'BEGIN { printf "%.0f", a - b }')
	_rsen_dhuge=$(awk -v a="$_rsen_huge" -v b="$RC_SETTLE_BASE_HUGE" 'BEGIN { printf "%.0f", a - b }')
	_rsen_dhsize=$(awk -v a="$_rsen_hsize" -v b="$RC_SETTLE_BASE_HUGE_SIZE" 'BEGIN { printf "%.0f", a - b }')
	_rsen_after=$((_rsen_now - RC_SETTLE_PASS_BT))
	[ "$_rsen_after" -lt 0 ] && _rsen_after=0
	RC_SETTLE_DUE_BT=0
	RC_SETTLE_PASS_BT=0
	RC_SETTLE_BASE_MEM=0
	RC_SETTLE_BASE_SAME=0
	RC_SETTLE_BASE_HUGE=0
	RC_SETTLE_BASE_HUGE_SIZE=0
	RC_SETTLE_PASSES=$((RC_SETTLE_PASSES + 1))
	RC_LAST_SETTLE_MEM=$_rsen_d
	RC_LAST_SETTLE_AFTER=$_rsen_after
	RC_LAST_SETTLE_SAME=$_rsen_dsame
	RC_LAST_SETTLE_HUGE=$_rsen_dhuge
	RC_LAST_SETTLE_HUGE_SIZE=$_rsen_dhsize
	if awk -v d="$_rsen_d" 'BEGIN { exit !(d < 0) }'; then
		RC_SETTLE_SAVED_MEM=$(awk -v a="$RC_SETTLE_SAVED_MEM" -v b="$_rsen_d" 'BEGIN { printf "%.0f", a - b }')
	fi
	recomp_stats_save
	printf '%s' "$_rsen_d"
}

daemon_isolate() {
	DAEMON_ISOLATION=""

	# Offline self test hook: the sandbox cannot create sessions or move
	# itself between cgroups, and the test only exercises the loop.
	if [ -n "${MEMCTL_NO_ISOLATE:-}" ]; then
		DAEMON_ISOLATION="skipped(test)"
		return 0
	fi

	# 1. New session.  A signal sent to the process group that spawned us
	#    (KernelSU's service shell, a WebUI command, ...) no longer reaches
	#    the daemon.  setsid(2) only succeeds when we are not the process
	#    group leader; the "session id != pid" test below guarantees that,
	#    so the exec cannot fail after the test passed.
	if [ "${MEMCTL_DAEMON_SESSION:-0}" != "1" ] && command -v setsid >/dev/null 2>&1; then
		_sid=$(sed 's/^[^)]*) //' /proc/self/stat 2>/dev/null | awk '{print $4}')
		if [ -n "$_sid" ] && [ "$_sid" != "$$" ]; then
			MEMCTL_DAEMON_SESSION=1
			export MEMCTL_DAEMON_SESSION
			exec setsid sh "$0" daemon
		fi
	fi
	[ "${MEMCTL_DAEMON_SESSION:-0}" = "1" ] && DAEMON_ISOLATION="session=own"

	# 2. oom_score_adj=-1000: LMKD and the vendor memory-pressure paths skip
	#    a process that cannot be reclaimed, including the kill passes that
	#    run next to a freeze.  Root stays allowed to raise it again.
	if printf '%s\n' -1000 >/proc/self/oom_score_adj 2>/dev/null; then
		DAEMON_ISOLATION="$DAEMON_ISOLATION oom_score_adj=-1000"
	fi

	# 3. nice -n -5: the pass is short and latency sensitive; a busy system
	#    must not stretch the sleep window.  Denied without CAP_SYS_NICE.
	if command -v renice >/dev/null 2>&1 && renice -n -5 $$ >/dev/null 2>&1; then
		DAEMON_ISOLATION="$DAEMON_ISOLATION nice=-5"
	fi

	# 4. cgroup.  The MIUI app freezer freezes /apps/uid_<manager>: a daemon
	#    spawned from the WebUI (KernelSU runs the command in the manager process
	#    context) inherits that cgroup and is frozen together with the manager.
	#    The cgroup v2 root cannot be frozen, so move there - every child (the
	#    pass shell included) then starts from "/" as well.
	_cg_before=$(daemon_cgroup_of $$)
	_cg_after=""
	_cg_state="failed"
	if daemon_cgroup_move_root $$; then
		_cg_after=$(daemon_cgroup_of $$)
		[ -n "$_cg_after" ] || _cg_after="unknown"
		if [ "$_cg_after" = "/" ]; then
			if [ "$_cg_before" = "/" ]; then
				_cg_state="no change"
			else
				_cg_state="moved"
			fi
		fi
	else
		_cg_after=$(daemon_cgroup_of $$)
		[ -n "$_cg_after" ] || _cg_after="unknown"
	fi
	if [ "$_cg_state" = "failed" ] && [ -n "$_cg_before" ] && [ "$_cg_before" != "/" ]; then
		# Secondary path: the first writable, unfrozen ancestor.
		_p=$_cg_before
		while [ -n "$_p" ] && [ "$_p" != "/" ]; do
			if daemon_cgroup_try "$CGROUP_ROOT$_p"; then
				_cg_after="$_p"
				_cg_state="moved"
				break
			fi
			_p=${_p%/*}
		done
	fi
	case "$_cg_state" in
	moved) DAEMON_ISOLATION="$DAEMON_ISOLATION cgroup=$_cg_after" ;;
	# v2.1.7: starting already in the root group is healthy, not a warning.
	# This state used to fall into *) and every healthy boot logged
	# cgroup=/(warn); (warn) is kept for a real failure only.
	"no change") DAEMON_ISOLATION="$DAEMON_ISOLATION cgroup=${_cg_after:-/}(already)" ;;
	*) DAEMON_ISOLATION="$DAEMON_ISOLATION cgroup=${_cg_after:-unknown}(warn)" ;;
	esac
	# Fixed wording: the device-side retest greps exactly this line.
	daemon_log "daemon: cgroup before=${_cg_before:-unknown} after=${_cg_after:-unknown} (${_cg_state})"
	if [ "$_cg_state" = "failed" ]; then
		daemon_log "daemon: WARN cgroup is not the root group: 0:: is ${_cg_after:-unknown} ($(daemon_cgroup_frozen $$)); the watchdog retries every 5 minutes"
	fi

	daemon_log "daemon: isolation: $DAEMON_ISOLATION"
	return 0
}

# kick: the external "are you alive?" check.  A frozen daemon cannot run its
# own recovery code, so every context that still runs (post-fs-data, service,
# the WebUI status poll) pokes it from outside.  A pid alone proves nothing -
# a frozen daemon keeps its pid and its cmdline - so a missing/other-boot pid
# or a heartbeat older than two passes plus five minutes is what counts.
cmd_kick() {
	load_cfg
	if [ -z "$ZRAM_ALGO2_SEL" ]; then
		log "kick: no secondary compressor, the daemon is not supposed to run"
		printf '{"ok":true,"kick":"off","reason":"no-secondary"}\n'
		return 0
	fi
	if [ -f "$DAEMON_STOPPED" ]; then
		log "kick: the daemon was stopped explicitly, leaving it stopped"
		printf '{"ok":true,"kick":"stopped","reason":"stopped-by-user"}\n'
		return 0
	fi
	if [ -d "$LOCK_DIR" ] && lock_owner_alive "$LOCK_DIR"; then
		# A zram rebuild is in progress; starting the daemon now would have it
		# write idle/recompress against a device that is being reset.
		log "kick: a memctl command holds the lock, skipping this kick"
		printf '{"ok":true,"kick":"busy","reason":"lock-held"}\n'
		return 0
	fi

	_limit=$((RECOMP_INTERVAL + KICK_GRACE))
	_pid=$(daemon_pid)
	# The freezer is the second way a live pid stops working: a frozen daemon
	# keeps its pid and its cgroup, but no longer writes the heartbeat.  Read
	# the ancestor chain (a frozen layer can be an ancestor, not the leaf) and
	# try to move it back into the root group - migrating out of a frozen
	# cgroup unfreezes the task.
	_cg_now=""
	_cg_frozen=""
	_cg_restored=0
	if [ -n "$_pid" ]; then
		_cg_now=$(daemon_cgroup_of "$_pid")
		_cg_frozen=$(daemon_cgroup_frozen "$_pid" 2>/dev/null)
		if [ -n "$_cg_now" ] && [ "$_cg_now" != "/" ]; then
			if daemon_cgroup_move_root "$_pid"; then
				_cg_restored=1
				log "kick: moved daemon pid $_pid out of $_cg_now ($_cg_frozen) into the root cgroup"
				daemon_log "daemon: kick moved pid $_pid from $_cg_now ($_cg_frozen) into the root cgroup"
			else
				log "kick: daemon pid $_pid is in $_cg_now ($_cg_frozen) and cannot be moved out; restarting it"
			fi
		fi
	fi
	_age=$(daemon_hb_age 2>/dev/null)
	if [ -n "$_pid" ] && [ -n "$_age" ] && [ "$_age" -le "$_limit" ]; then
		# A fresh heartbeat is the only proof that the loop runs.  The
		# degraded mark is cleared only after a full pass (seq >= 2), so a
		# restart that is immediately frozen again cannot hide the problem.
		if daemon_hb_read && [ "$HB_SEQ" -ge 2 ]; then
			daemon_degraded_clear
		fi
		log "kick: healthy pid=$_pid age=${_age}s cgroup=${_cg_now:-unknown}"
		printf '{"ok":true,"kick":"healthy","pid":%s,"age_s":%s,"cgroup":"%s","restored":%s}\n' \
			"$_pid" "$_age" "$(json_escape "$_cg_now")" "$_cg_restored"
		return 0
	fi

	# A daemon that has not written a heartbeat yet is judged by its process
	# age: right after start_daemon the pid exists but the first heartbeat
	# may be a few milliseconds away.
	if [ -z "$_age" ] && [ -n "$_pid" ]; then
		_age=$(proc_age_s "$_pid")
	fi
	if [ -n "$_pid" ] && [ -n "$_age" ] && [ "$_age" -le "$_limit" ]; then
		log "kick: healthy pid=$_pid age=${_age}s (no heartbeat yet, process is young)"
		printf '{"ok":true,"kick":"healthy","pid":%s,"age_s":%s}\n' "$_pid" "$_age"
		return 0
	fi

	if [ -z "$_pid" ]; then
		_reason="no-pid"
	elif [ -n "$_cg_now" ] && [ "$_cg_now" != "/" ] && [ "$_cg_restored" = "0" ]; then
		_reason="cgroup"
	elif [ -z "$_age" ]; then
		_reason="no-heartbeat"
	else
		_reason="stale-heartbeat"
	fi
	if [ -n "$_age" ] && [ "$_age" -gt "$(daemon_lastgap_read)" ]; then
		# Record what the outside saw: even when the daemon never logged the
		# freeze itself (it was frozen before its first pass), the last gap
		# is the age of its final heartbeat.
		daemon_lastgap_write "$_age"
	fi

	log "kick: the daemon looks dead (reason=$_reason, pid=${_pid:-none}, age=${_age:-unknown}s), restarting it"
	daemon_log "kick: restart reason=$_reason old_pid=${_pid:-none} last_heartbeat_age=${_age:-unknown}s"
	stop_daemon
	daemon_restart_record
	start_daemon

	_new=$(daemon_pid)
	if [ -z "$_new" ]; then
		log "kick: the daemon did not come back (reason=$_reason)"
		printf '{"ok":false,"kick":"restart-failed","reason":"%s","error":"the daemon did not come back"}\n' "$_reason"
		return 1
	fi
	log "kick: restarted pid=$_new (reason=$_reason)"
	printf '{"ok":true,"kick":"restarted","pid":%s,"reason":"%s"}\n' "$_new" "$_reason"
	return 0
}


# "watchdog": the path back from a frozen daemon.  A manager-context start
# (WebUI apply) inherits the manager's /apps/uid_<uid> cgroup, and MIUI freezes
# that whole subtree while the screen is off.  The daemon cannot repair itself
# while frozen, so service.sh registers this command in a busybox crond job
# that runs from the root cgroup every five minutes.  Moves the daemon (if it
# drifted) back into the root group, which unfreezes it, and kicks it when the
# heartbeat is stale.  Same ancestor-chain test as status.
cmd_watchdog() {
	load_cfg
	if [ -z "$ZRAM_ALGO2_SEL" ]; then
		log "watchdog: no secondary compressor configured, nothing to watch"
		printf '{"ok":true,"watchdog":"off","reason":"no-secondary"}\n'
		return 0
	fi
	if [ -f "$DAEMON_STOPPED" ]; then
		log "watchdog: the daemon was stopped explicitly, leaving it stopped"
		printf '{"ok":true,"watchdog":"stopped","reason":"stopped-by-user"}\n'
		return 0
	fi
	_pid=$(daemon_pid)
	# _cg_before is a snapshot, not "the cgroup": daemon_cgroup_move_root() used
	# to overwrite the caller's variable through daemon_cgroup_in_root(), so the
	# watchdog logged "from /" even when it moved the daemon out of
	# /apps/uid_99999.  The helpers now use their own names; the JSON exposes
	# both the pre-move path (from) and the current one (now/cgroup).
	_cg_before=""
	_cg_now=""
	_frozen=0
	_frozen_at=""
	_age=""
	if [ -n "$_pid" ]; then
		_cg_before=$(daemon_cgroup_of "$_pid")
		_cg_now=$_cg_before
		_fr=$(daemon_cgroup_frozen "$_pid" 2>/dev/null)
		case "$_fr" in
		frozen:*)
			_frozen=1
			_frozen_at=${_fr#frozen:}
			_frozen_at=${_frozen_at#/}
			;;
		esac
		if [ -n "$_cg_before" ] && [ "$_cg_before" != "/" ]; then
			if daemon_cgroup_move_root "$_pid"; then
				log "watchdog: moved daemon pid $_pid from $_cg_before (frozen=$_frozen layer=${_frozen_at:--}) into the root cgroup"
				daemon_log "daemon: watchdog moved pid $_pid from $_cg_before (frozen=$_frozen layer=${_frozen_at:--}) into the root cgroup"
				_cg_now="/"
			else
				log "watchdog: WARN cannot move daemon pid $_pid out of $_cg_before (frozen=$_frozen layer=${_frozen_at:--})"
			fi
		fi
		_age=$(daemon_hb_age 2>/dev/null)
		[ -n "$_age" ] || _age=$(proc_age_s "$_pid")
		# Fixed wording, one line per run: the device-side retest greps it.
		log "daemon: watchdog cgroup=${_cg_now:-unknown} frozen=$_frozen layer=${_frozen_at:--} heartbeat_ago=${_age:--1}"
		if [ -n "$_age" ] && [ "$_age" -gt "$((RECOMP_INTERVAL + KICK_GRACE))" ]; then
			log "watchdog: heartbeat is ${_age}s old, kicking the daemon"
			cmd_kick
			return $?
		fi
		printf '{"ok":true,"watchdog":"healthy","pid":%s,"cgroup":"%s","from":"%s","now":"%s","frozen":%s,"frozen_at":"%s","heartbeat_ago_s":%s}\n' \
			"$_pid" "$(json_escape "$_cg_now")" "$(json_escape "$_cg_before")" "$(json_escape "$_cg_now")" "$_frozen" "$(json_escape "$_frozen_at")" "${_age:--1}"
		return 0
	fi
	log "daemon: watchdog cgroup=- frozen=0 layer=- heartbeat_ago=-1 pid=none"
	log "watchdog: the daemon is not running, kicking it"
	cmd_kick
}

# Screen state.  A recompression pass runs synchronously inside the sysfs write
# and such a task is not freezable: the PM core then aborts the suspend with
# "Freezing user space processes failed" (observed on the device: 55 failed
# freezes, 43 failed suspends).  The pass is therefore logged with the screen
# state and with the failed_freeze delta around it, but it is NOT postponed:
# a deferred pass is exactly what the field report showed was missing, and
# MIUI already freezes the daemon while the device is awake.  brightness is 0
# while the panel is off; when no readable node exists the panel is reported
# as unknown, never as "off".
screen_on() {
	# Offline self test hook: one file stands in for the panel; a value >0
	# means "screen on".  The device reads the real backlight nodes below.
	if [ -n "${MEMCTL_SCREEN_FILE:-}" ]; then
		_v=$(cat "$MEMCTL_SCREEN_FILE" 2>/dev/null | tr -dc '0-9')
		case "$_v" in
		'' | *[!0-9]*) return 0 ;;
		esac
		[ "$_v" -gt 0 ] && return 0
		return 1
	fi
	_found=0
	_on=0
	for _f in /sys/class/backlight/*/brightness \
		/sys/class/backlight/*/actual_brightness; do
		[ -e "$_f" ] || continue
		_v=$(cat "$_f" 2>/dev/null | tr -dc '0-9')
		case "$_v" in
		'' | *[!0-9]*) continue ;;
		esac
		_found=1
		[ "$_v" -gt 0 ] && _on=1
	done
	[ "$_found" = "0" ] && return 0
	[ "$_on" = "1" ] && return 0
	return 1
}

# One recompression pass.  The sysfs write is synchronous: the driver walks
# every zram slot and recompresses all pages that became idle before it
# returns, so this process is busy (not freezable, not sleeping) while it runs.
# Sets PASS_OK, PASS_DUR_S, PASS_COMPR_DELTA/PASS_MEM_DELTA (mm_stat deltas in
# bytes, negative = the pass made zram smaller) and PASS_FAILED_FREEZE (how
# many suspends were aborted by "Freezing user space processes failed" while
# the pass ran; the zram driver has no recompression counter, so the mm_stat
# deltas are the pass evidence).
daemon_pass() {
	PASS_OK=0
	PASS_DUR_S=0
	PASS_ORIG_DELTA=""
	PASS_COMPR_DELTA=""
	PASS_MEM_DELTA=""
	PASS_FAILED_FREEZE=""
	# The pass runs the sysfs write from this process; its shell children
	# inherit our cgroup.  Re-assert the root group once per pass so a later
	# move of this process cannot drag the children into a frozen group.
	if ! daemon_cgroup_in_root $$; then
		_cg_pass=$(daemon_cgroup_of $$)
		if daemon_cgroup_move_root $$; then
			log "daemon: cgroup before=${_cg_pass:-unknown} after=/ (moved)"
		else
			log "daemon: cgroup before=${_cg_pass:-unknown} after=$(daemon_cgroup_of $$) (failed)"
		fi
	fi
	_o0=$(mmstat_field 1)
	_c0=$(mmstat_field 2)
	_m0=$(mmstat_field 3)
	_ff0=$(suspend_stat failed_freeze)
	_p0=$(now_s)
	if ! printf '%s\n' "$RECOMP_IDLE" >"$ZRAM_IDLE_FILE" 2>/dev/null; then
		PASS_DUR_S=$(( $(now_s) - _p0 ))
		return 1
	fi
	if printf 'type=idle threshold=%s\n' "$RECOMP_THRESH" >"$ZRAM_RECOMPRESS_FILE" 2>/dev/null; then
		PASS_OK=1
		# Offline self test hook (never set on a device): the sandbox zram
		# node recompresses nothing, so the hook rewrites the fake mm_stat
		# between the two reads and the pass deltas become deterministic.
		if [ -n "${MEMCTL_FAKE_RECOMP_HOOK:-}" ] && [ -f "$MEMCTL_FAKE_RECOMP_HOOK" ]; then
			sh "$MEMCTL_FAKE_RECOMP_HOOK" "$ZRAM_MMSTAT_FILE" || true
		fi
	else
		log "daemon: the recompression pass failed"
	fi
	PASS_DUR_S=$(( $(now_s) - _p0 ))
	_o1=$(mmstat_field 1)
	_c1=$(mmstat_field 2)
	_m1=$(mmstat_field 3)
	if is_uint "$_o0" && is_uint "$_o1"; then
		PASS_ORIG_DELTA=$((_o1 - _o0))
	fi
	if is_uint "$_c0" && is_uint "$_c1"; then
		PASS_COMPR_DELTA=$((_c1 - _c0))
	fi
	if is_uint "$_m0" && is_uint "$_m1"; then
		PASS_MEM_DELTA=$((_m1 - _m0))
	fi
	_ff1=$(suspend_stat failed_freeze)
	if is_uint "$_ff0" && is_uint "$_ff1" && [ "$_ff1" -ge "$_ff0" ]; then
		PASS_FAILED_FREEZE=$((_ff1 - _ff0))
	fi
	return 0
}

# The recompression daemon: mark the pages that have not been touched for
# RECOMP_IDLE seconds as idle and let the kernel recompress them with the
# secondary compressor.  service.sh starts this when a secondary compressor
# is configured; it re-reads the configuration on every pass so that an
# unlock or a configuration change stops it.
cmd_daemon() {
	load_cfg
	if [ -z "$ZRAM_ALGO2_SEL" ]; then
		log "daemon: nothing to do (secondary=${ZRAM_ALGO2_SEL:-none})"
		return 0
	fi
	if ! zram_idle_supported; then
		log "daemon: this kernel has no idle node (CONFIG_ZRAM_TRACK_ENTRY_ACTIME)"
		return 0
	fi
	# A second daemon must never run: when the pid file already names a live
	# daemon, this process is a duplicate and has to disappear.
	_other=$(daemon_pid)
	if [ -n "$_other" ] && [ "$_other" != "$$" ]; then
		log "daemon: pid $_other is already running, refusing to start a second one"
		return 0
	fi
	mkdir -p "$STATE_DIR" 2>/dev/null
	# An explicit start (boot, zram-config, a manual "daemon") overrides a
	# previous "stop".
	rm -f "$DAEMON_STOPPED" 2>/dev/null

	# Self isolation runs before the pid file: it may exec setsid, and the
	# pid file has to name the process that finally runs the loop.
	daemon_isolate

	# Re-assert the root cgroup right before the loop.  isolation already moved
	# us; this also covers MEMCTL_NO_ISOLATE and any future start path, and it
	# makes a failed move visible in the log instead of silently staying in a
	# freezable group.
	if ! daemon_cgroup_in_root $$; then
		daemon_cgroup_move_root $$ >/dev/null 2>&1 || true
	fi
	if ! daemon_cgroup_in_root $$; then
		log "daemon: WARN cgroup is not the root group: 0:: is $(daemon_cgroup_of $$) ($(daemon_cgroup_frozen $$))"
	fi

	if ! daemon_pid_write "$$"; then
		log "daemon: cannot write the pid file $DAEMON_PID"
		return 1
	fi
	# The pid file belongs to this process from now on; an exit through a
	# signal must not delete somebody else's file either.
	trap 'daemon_pid_remove "$$"' EXIT
	# A trap on TERM switches off the default action: the handler has to
	# leave explicitly, otherwise stop_daemon would only work through its
	# SIGKILL fallback and the pid file would stay behind.
	trap 'daemon_pid_remove "$$"; exit 0' INT TERM
	log "daemon: started (pid $$, idle=${RECOMP_IDLE}s threshold=${RECOMP_THRESH}B interval=${RECOMP_INTERVAL}s, isolation=[$DAEMON_ISOLATION])"
	# Timing engine (v2.1.6).  sleep() uses CLOCK_MONOTONIC, which does not
	# count suspended time: a single `sleep $RECOMP_INTERVAL` therefore means
	# "every RECOMP_INTERVAL seconds of awake time" and can skip a whole night
	# in wall time.  /proc/uptime is CLOCK_BOOTTIME (suspend included), so the
	# loop sleeps in short slices and decides on the boottime deadline.  The
	# pass runs as soon as the deadline is due, whatever the screen state: the
	# field report showed a daemon that looked dead after a night in a pocket,
	# and MIUI's freezer can hold it while the device is awake anyway.  The
	# screen state and the asleep seconds are logged; a pass that comes due
	# late is tagged reason=deferred (or reason=resume when the slice went
	# through suspend) and the schedule is resynced instead of catching up one
	# pass per missed interval.
	SLEEP_SLICE=${MEMCTL_SLEEP_SLICE:-60}
	FIRST_SLICE=${MEMCTL_FIRST_SLICE:-5}
	# v2.1.8: the pass itself is measured too early to be trusted (the old
	# zsmalloc class pages are still in place), so a second sample is taken
	# this many seconds later.  It is a slice-polled check, not an extra
	# sleep: the next deadline is untouched.
	SETTLE_DELAY_S=${MEMCTL_SETTLE_DELAY_S:-90}
	_seq=0
	_next_deadline=0
	_first_pass=1
	_last_pass_bt=0
	_last_pass_mono=""
	_asleep_acc=0
	_awake_acc=0
	_hb_meta=""
	_hb_pass=""
	while :; do
		_seq=$((_seq + 1))
		# Re-read the configuration before every slice: a zram-reset or an
		# unlock must stop this daemon without waiting for the next pass.
		load_cfg
		if [ -z "$ZRAM_ALGO2_SEL" ]; then
			log "daemon: the configuration changed, stopping"
			break
		fi
		if ! zram_idle_supported; then
			log "daemon: the kernel lost the idle node, stopping"
			break
		fi
		_screen="off"
		screen_on && _screen="on"
		_hb_meta="screen=$_screen
next_bt=$_next_deadline
last_pass_bt=$_last_pass_bt
asleep_s=$_asleep_acc
awake_s=$_awake_acc$_hb_pass"
		# The heartbeat is written before the sleep: a frozen or killed
		# daemon stops updating it, which is exactly what kick looks for.
		daemon_hb_write "$_seq" "$_hb_meta"
		_bt0=$(now_s)
		_mono0=$(mono_s)
		_s0=$(suspend_stat success)
		_slice=$SLEEP_SLICE
		[ "$_seq" -eq 1 ] && _slice=$FIRST_SLICE
		sleep "$_slice"
		_bt1=$(now_s)
		_mono1=$(mono_s)
		_s1=$(suspend_stat success)
		_d_bt=$((_bt1 - _bt0))
		[ "$_d_bt" -lt 0 ] && _d_bt=0
		_over=$((_d_bt - _slice))
		[ "$_over" -lt 0 ] && _over=0
		_d_susp=""
		if is_uint "$_s0" && is_uint "$_s1" && [ "$_s1" -ge "$_s0" ]; then
			_d_susp=$((_s1 - _s0))
		fi
		# Split the slice into awake and asleep time.  With CLOCK_MONOTONIC
		# the split is exact; without it, sleep() not counting suspend makes
		# the overshoot the suspend time.  An overshoot without a suspend
		# counter moving means this process was frozen (or woke very late).
		_mono_delta=""
		_asleep=""
		_frozen=0
		if is_uint "$_mono0" && is_uint "$_mono1" && [ "$_mono1" -ge "$_mono0" ]; then
			_mono_delta=$((_mono1 - _mono0))
			_asleep=$((_d_bt - _mono_delta))
			[ "$_asleep" -lt 0 ] && _asleep=0
			_frozen=$((_mono_delta - _slice))
			[ "$_frozen" -lt 0 ] && _frozen=0
		elif is_uint "$_d_susp" && [ "$_d_susp" -gt 0 ]; then
			_asleep=$_over
			_mono_delta=$_slice
		else
			_mono_delta=$_d_bt
			_asleep=0
			_frozen=$_over
		fi
		if [ "$_frozen" -gt $((2 * SLEEP_SLICE + 60)) ]; then
			daemon_log "daemon: was frozen for ${_frozen}s (a ${_slice}s slice took $((_slice + _frozen))s, no suspend was counted)"
			daemon_lastgap_write "$_frozen"
		fi
		_asleep_acc=$((_asleep_acc + _asleep))
		_awake_acc=$((_awake_acc + _mono_delta))

		# v2.1.8: second sample of the previous pass, taken here so it cannot
		# delay the deadline below.  A sample that came due more than 10
		# minutes ago (long suspend) says nothing about that pass, so it is
		# dropped instead of being reported as a 90 s reading.
		recomp_stats_load
		if is_uint "$RC_SETTLE_DUE_BT" && [ "$RC_SETTLE_DUE_BT" -gt 0 ] &&
			[ "$_bt1" -ge "$RC_SETTLE_DUE_BT" ]; then
			if [ $((_bt1 - RC_SETTLE_DUE_BT)) -gt 600 ]; then
				daemon_log "daemon: settle sample skipped (${_bt1}s, due ${RC_SETTLE_DUE_BT}s)"
				RC_SETTLE_DUE_BT=0
				RC_SETTLE_PASS_BT=0
				RC_SETTLE_BASE_MEM=0
				recomp_stats_save
			elif _rsd=$(recomp_stats_settle "$_bt1"); then
				recomp_stats_load
				daemon_log "daemon: settle sample $(signed_num "$_rsd") bytes after ${RC_LAST_SETTLE_AFTER}s (mem_used_total)"
			else
				daemon_log "daemon: settle sample failed"
			fi
		fi

		_screen="off"
		screen_on && _screen="on"
		# Deadline policy (2026-12-11): the pass runs when the boottime
		# deadline has passed, regardless of the screen.  The screen state and
		# the asleep seconds are logged because they explain suspend collisions
		# and battery cost, but they no longer block the pass: a daemon that
		# only works while the panel is on would still look dead after a night
		# in the pocket.  A large overdue gap is logged as deferred=<seconds>.
		_run=0
		_reason=""
		if [ "$_bt1" -ge "$_next_deadline" ]; then
			_run=1
			_reason="deadline"
		fi
		if [ "$_run" = "1" ]; then
			_screen_used=$_screen
			_prev_deadline=$_next_deadline
			_overdue=0
			# A deadline that was 0 has never been armed: the first pass after
			# a start is the baseline, not a late one.
			if [ "$_prev_deadline" -gt 0 ]; then
				_overdue=$((_bt1 - _prev_deadline))
				[ "$_overdue" -lt 0 ] && _overdue=0
			fi
			if ! daemon_pass; then
				log "daemon: the kernel rejected idle=$RECOMP_IDLE, stopping"
				break
			fi
			# Keep the cadence when on schedule; when several intervals were
			# missed (boot, hours of screen-off) run one pass and resync
			# instead of catching up pass after pass.
			_next_deadline=$((_next_deadline + RECOMP_INTERVAL))
			[ "$_next_deadline" -le "$_bt1" ] &&
				_next_deadline=$((_bt1 + RECOMP_INTERVAL))
			_last_pass_bt=$_bt1
			_last_pass_mono=$_mono1
			daemon_lastpass_write "$_bt1"
			_asleep_used=$_asleep_acc
			_awake_used=$_awake_acc
			_asleep_acc=0
			_awake_acc=0
			_hb_meta="screen=$_screen_used
next_bt=$_next_deadline
last_pass_bt=$_last_pass_bt
pass=ran
pass_reason=$_reason
asleep_s=$_asleep_used
awake_s=$_awake_used
dur_s=$PASS_DUR_S
compr_delta=${PASS_COMPR_DELTA:-unknown}
mem_delta=${PASS_MEM_DELTA:-unknown}
orig_delta=${PASS_ORIG_DELTA:-unknown}
failed_freeze_delta=${PASS_FAILED_FREEZE:-unknown}"
			# The pre-sleep heartbeat of the following slices has to keep the
			# last pass evidence: kick and the panel read this file between two
			# passes (a heartbeat without pass=ran looks like a loop that never
			# ran).
			_hb_pass="
pass=ran
pass_reason=$_reason
dur_s=$PASS_DUR_S
compr_delta=${PASS_COMPR_DELTA:-unknown}
mem_delta=${PASS_MEM_DELTA:-unknown}
orig_delta=${PASS_ORIG_DELTA:-unknown}
failed_freeze_delta=${PASS_FAILED_FREEZE:-unknown}"
			# The heartbeat has to be refreshed after the pass: the pass
			# blocks this loop, and kick must not mistake work for a freeze.
			daemon_hb_write "$_seq" "$_hb_meta"
			# A pass that came due long ago (suspend, freeze, hours without a
			# slice) is announced as deferred=<seconds>; a slice that actually
			# went through suspend is a resume.  Both tokens are grepped on the
			# device, so they are emitted on the same line as everything else.
			_reason_tag=$_reason
			if [ "$_first_pass" = "1" ]; then
				_reason_tag="initial"
			elif [ "$_asleep" -gt 0 ]; then
				_reason_tag="resume"
			elif [ "$_overdue" -gt 0 ]; then
				_reason_tag="deferred"
			fi
			_first_pass=0
			_extra=""
			[ "$_overdue" -gt 0 ] && _extra=" deferred=${_overdue}s"
			# v2.1.7: only a pass that really ran reaches this point, so this
			# is the one place the counters may grow.
			recomp_stats_record "${PASS_ORIG_DELTA:-0}" "${PASS_COMPR_DELTA:-0}" \
				"${PASS_MEM_DELTA:-0}" "$PASS_DUR_S" "$_asleep_used" "$_reason_tag" "$_bt1" ||
				log "daemon: could not update $RECOMP_STATS"
			recomp_stats_arm_settle "$_bt1" ||
				log "daemon: could not arm the settle sample"
			log "daemon: recompression pass done (idle ${RECOMP_IDLE}s thresh ${RECOMP_THRESH}B, asleep ${_asleep_used}s, compr $(signed_num "${PASS_COMPR_DELTA:-unknown}") mem_used $(signed_num "${PASS_MEM_DELTA:-unknown}"), failed_freeze +${PASS_FAILED_FREEZE:-0}${_extra} reason=${_reason_tag} screen=${_screen} dur=${PASS_DUR_S}s orig=$(signed_num "${PASS_ORIG_DELTA:-unknown}") next_deadline=${_next_deadline}s)"
			if is_uint "$PASS_FAILED_FREEZE" && [ "$PASS_FAILED_FREEZE" -gt 0 ]; then
				log "daemon: the pass collided with a suspend and aborted ${PASS_FAILED_FREEZE} cycle(s) (suspend_stats.failed_freeze); that is logged, not prevented: the deadline wins over the screen state"
			fi
		fi
	done
	daemon_pid_remove "$$"
	return 0
}

# -------------------------------------------------------------- zstd level

# cmd_zstd_apply <level>
cmd_zstd_apply() {
	load_cfg
	_level=${1:-}

	if ! is_int "$_level"; then
		fail "invalid zstd compression level"
	fi
	# The kernel clamps the level to what zstd accepts; -1 and -2 are the
	# documented fast modes, 1..19 the regular ones.  "00" and other spellings
	# of zero are rejected as well, only the exact strings count.
	if ! cfg_zstd_level "$_level"; then
		fail "zstd level must be -1, -2 or between 1 and 19"
	fi
	if ! zstd_present; then
		fail "this kernel has no $ZSTD_PARAM parameter"
	fi

	if ! printf '%s\n' "$_level" >"$ZSTD_PARAM" 2>/dev/null; then
		fail "the kernel refused the zstd level $_level"
	fi

	# Read it back: the value has to be the one we asked for.
	_got=$(zstd_read)
	if [ "$_got" != "$_level" ]; then
		fail "zstd level was clamped to ${_got:-unknown}"
	fi

	ZSTD_LEVEL=$_level
	# A saved level is the persistent state; ENABLED only gates the WSF lock.
	if ! save_cfg; then
		fail "the zstd level was set but $CFG could not be written"
	fi
	log "zstd: level set to $_level"
	cmd_status
}

# ------------------------------------------------------------ config store

# cmd_cfg_set <key> <value> - store a setting without touching the system.
cmd_cfg_set() {
	load_cfg
	_key=${1:-}
	_val=${2:-}

	case "$_key" in
	zram_algo)
		case "$_val" in
		'' | *[!a-z0-9_-]*) fail "invalid compression algorithm name" ;;
		esac
		ZRAM_ALGO_SEL=$_val
		;;
	zram_algo2)
		case "$_val" in
		'' | *[!a-z0-9_-]*) fail "invalid compression algorithm name" ;;
		esac
		ZRAM_ALGO2_SEL=$_val
		;;
	zram_algo2_prio)
		cfg_uint "$_val" 1 3 || fail "the secondary priority must be 1, 2 or 3"
		ZRAM_ALGO2_PRIO=$_val
		;;
	recomp_idle)
		cfg_uint "$_val" 60 86400 || fail "the idle threshold must be between 60 and 86400 seconds"
		RECOMP_IDLE=$_val
		;;
	recomp_thresh)
		cfg_uint "$_val" 0 1073741824 || fail "invalid recompression threshold"
		RECOMP_THRESH=$_val
		;;
	recomp_interval)
		cfg_uint "$_val" 60 86400 || fail "the interval must be between 60 and 86400 seconds"
		RECOMP_INTERVAL=$_val
		;;
	zstd_level)
		if [ -n "$_val" ]; then
			cfg_zstd_level "$_val" || fail "zstd level must be -1, -2 or between 1 and 19"
		fi
		ZSTD_LEVEL=$_val
		;;
	*)
		fail "unknown config key: ${_key:-<empty>}"
		;;
	esac

	save_cfg || fail "cannot write $CFG"
	log "cfg: $_key=$_val"
	cmd_status
}

# "stop": stop the cold-page recompression daemon without touching any saved
# setting.  uninstall.sh uses this so a removed module cannot leave it behind.
cmd_stop() {
	load_cfg
	stop_daemon
	# Remember the explicit stop: the WebUI status pull and the boot kick would
	# otherwise start the daemon again (uninstall.sh uses this command too).
	printf 'since=%s\n' "$(now_s)" >"$DAEMON_STOPPED" 2>/dev/null || true
	log "stop: the recompression daemon is stopped"
	printf '{"ok":true,"daemon_running":false}\n'
}

# ------------------------------------------------------------------- boot

# Write the wanted compressor into an uninitialized zram.  The kernel only
# accepts a new compressor while the device is still empty.
boot_zram_algo() {
	[ -d "$ZRAM_DEV" ] || return 1
	[ -n "$ZRAM_ALGO_SEL" ] || return 1
	zram_read_algos || return 1
	[ -n "$ZRAM_LIST" ] || return 1
	if ! zram_algo_exists "$ZRAM_ALGO_SEL"; then
		log "boot: $ZRAM_ALGO_SEL is not offered by this kernel, skipping"
		return 1
	fi
	if [ "$ZRAM_ACTIVE" = "$ZRAM_ALGO_SEL" ]; then
		return 0
	fi
	# A new primary compressor is only accepted while the device is empty.
	# The boot path must never reset zram: that would drop the swap content.
	_size=$(zram_read_disksize)
	is_uint "$_size" || _size=0
	if is_pos "$_size"; then
		log "boot: zram is already initialized with ${ZRAM_ACTIVE:-unknown}, keeping it"
		return 1
	fi
	if ! printf '%s\n' "$ZRAM_ALGO_SEL" >"$ZRAM_ALGO_FILE" 2>/dev/null; then
		log "boot: could not set the zram compressor to $ZRAM_ALGO_SEL"
		return 1
	fi
	log "boot: zram compressor set to $ZRAM_ALGO_SEL"
	return 0
}

cmd_boot() {
	load_cfg

	# A new boot image is a new kernel: a compressor, a level or a limit that
	# the old one accepted may be gone, so the stored settings are dropped
	# back to the defaults on this first boot and nothing is applied.
	# The reset rewrites the whole config, so it must not race another command.
	_now_id=$(kernel_id)
	if [ -z "$KERNEL_ID" ] || [ "$KERNEL_ID" != "$_now_id" ]; then
		lock_acquire
		load_cfg
		if [ -z "$KERNEL_ID" ]; then
			KERNEL_ID=$_now_id
			save_cfg || log "boot: could not write the kernel id to $CFG"
		elif [ "$KERNEL_ID" != "$_now_id" ]; then
			cfg_reset_to_defaults "$KERNEL_ID" || true
			load_cfg
		fi
		lock_release
	fi

	# There is no separate "apply on boot" switch: a saved configuration
	# is restored.  ENABLED=0 (取消固定) only skips re-applying the WSF lock;
	# the compressor setup below has its own keys and is restored anyway.
	if [ "$ENABLED" = "1" ]; then
		# The vendor init scripts write these knobs during boot, so wait
		# until the system is up before locking anything.
		_i=0
		while [ "$_i" -lt 120 ]; do
			[ "$(getprop sys.boot_completed 2>/dev/null)" = "1" ] && break
			sleep 2
			_i=$((_i + 1))
		done
		sleep 8
		load_cfg
		if [ "$ENABLED" = "1" ]; then
			apply_lock || log "boot: could not apply the WSF lock"
		fi
	fi

	# The zram side takes the lock: a WebUI command may already be touching
	# the device, and the daemon start has to be serialized as well.
	lock_acquire
	load_cfg
	# The zstd level is a plain module parameter: restoring it is always safe.
	if [ -n "$ZSTD_LEVEL" ] && zstd_present; then
		printf '%s\n' "$ZSTD_LEVEL" >"$ZSTD_PARAM" 2>/dev/null ||
			log "boot: could not restore the zstd level"
	fi

	# Last attempt for the compressor: post-fs-data tried while the device
	# was certainly empty, this one covers a slow zram setup.
	boot_zram_algo || true

	# Start the cold-page recompression daemon when a secondary compressor is
	# configured; the helper is also used by zram-config at runtime.
	start_daemon || log "boot: the daemon did not start"
	lock_release

	log "boot: done"
	exit 0
}

# post-fs-data stage.  It runs before the system initializes zram, which is
# the only window in which a new primary compressor is accepted, so it is
# kept short: no getprop polling, only the compressor.
cmd_early_boot() {
	load_cfg

	_now_id=$(kernel_id)
	if [ -z "$KERNEL_ID" ]; then
		KERNEL_ID=$_now_id
		save_cfg || log "early-boot: could not write the kernel id to $CFG"
	elif [ "$KERNEL_ID" != "$_now_id" ]; then
		cfg_reset_to_defaults "$KERNEL_ID" || true
		load_cfg
	fi

	if [ ! -d "$ZRAM_DEV" ]; then
		log "early-boot: no zram device"
		exit 0
	fi

	_primary=$ZRAM_ALGO_SEL
	_secondary=$ZRAM_ALGO2_SEL
	if [ -z "$_primary" ] && [ -z "$_secondary" ]; then
		log "early-boot: no zram compressor configured"
		exit 0
	fi
	if [ -n "$_secondary" ] && ! zram_secondary_supported; then
		# The kernel cannot take a second compressor, but that must not stop
		# the primary one from being applied: keep the secondary in the config
		# (a newer kernel may offer it) and configure the primary only.
		log "early-boot: $_secondary requested but this kernel has no CONFIG_ZRAM_MULTI_COMP, applying the primary only"
		_secondary=""
		if [ -z "$_primary" ]; then
			log "early-boot: no primary compressor either, nothing to apply"
			exit 0
		fi
	fi

	zram_read_algos
	_need=0
	if [ -n "$_primary" ] && [ "$ZRAM_ACTIVE" != "$_primary" ]; then
		_need=1
	fi
	if [ -n "$_secondary" ] && [ "$(zram_secondary_active)" != "$_secondary" ]; then
		_need=1
	fi
	if [ -n "$_secondary" ]; then
		# The priority is part of the setup: same compressor at a different
		# priority means the cold pages are recompressed to the wrong slot.
		_prio_now=$(zram_secondary_active_prio)
		if [ -n "$_prio_now" ] && [ "$_prio_now" != "$ZRAM_ALGO2_PRIO" ]; then
			_need=1
		fi
	fi
	if [ "$_need" != "1" ]; then
		log "early-boot: zram already matches the configuration"
		exit 0
	fi
	# Rebuilding zram drops its content: only do it while the boot is young
	# and the swap has barely started filling up.
	_uptime=$(cut -d. -f1 /proc/uptime 2>/dev/null)
	if is_uint "$_uptime" && [ "$_uptime" -gt 240 ]; then
		log "early-boot: too late to rebuild zram (uptime ${_uptime}s), keeping the current compressors"
		exit 0
	fi
	if zram_rebuild "$_primary" "$_secondary" "$ZRAM_ALGO2_PRIO"; then
		log "early-boot: zram configured (primary=${_primary:-kernel default} secondary=${_secondary:-none})"
	else
		log "early-boot: $LAST_ERROR"
	fi
	exit 0
}

case "$1" in
status | "") cmd_status ;;
apply)
	lock_acquire
	shift
	cmd_apply "$@"
	;;
unlock)
	lock_acquire
	shift
	cmd_unlock "$@"
	;;
zram-apply)
	lock_acquire
	shift
	cmd_zram_apply "$@"
	;;
zram-config)
	lock_acquire
	shift
	cmd_zram_config "$@"
	;;
zram-reset)
	lock_acquire
	cmd_zram_reset
	;;
zstd-apply)
	lock_acquire
	shift
	cmd_zstd_apply "$@"
	;;
cfg-set)
	lock_acquire
	shift
	cmd_cfg_set "$@"
	;;
stop)
	lock_acquire
	cmd_stop
	;;
boot) cmd_boot ;;
early-boot)
	lock_acquire
	cmd_early_boot
	;;
daemon) cmd_daemon ;;
# External liveness check for the daemon: restarts it when its heartbeat went
# stale (e.g. because the system froze it), never takes the global lock so it
# can run while another command holds it.
kick) cmd_kick ;;
watchdog) cmd_watchdog ;;
# Diagnostic helper for the offline self test: prints the same human readable
# byte formatting the WebUI uses (three bands, see bytes_human()).
fmt-bytes)
	shift
	for _fb in "$@"; do
		bytes_human "$_fb"
		printf '\n'
	done
	;;
*) fail "unknown command" ;;
esac
