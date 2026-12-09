#!/system/bin/sh
# memctl.sh — kernel memory control for KernelSU.
#
#   WSF lock   : vm.watermark_scale_factor + vm.swappiness, silent write
#   zram       : read the real algorithm list, switch it (optionally reset),
#                and register a secondary compressor for cold pages
#   recompress : the daemon that marks cold pages idle and recompresses them
#   zstd level : /sys/module/zstd/parameters/comp_level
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

ZRAM_DEV="/sys/block/zram0"
ZRAM_ALGO_FILE="$ZRAM_DEV/comp_algorithm"
ZRAM_DISKSIZE_FILE="$ZRAM_DEV/disksize"
ZRAM_RESET_FILE="$ZRAM_DEV/reset"
ZRAM_MMSTAT_FILE="$ZRAM_DEV/mm_stat"
ZRAM_RECOMP_FILE="$ZRAM_DEV/recomp_algorithm"
ZRAM_IDLE_FILE="$ZRAM_DEV/idle"
ZRAM_RECOMPRESS_FILE="$ZRAM_DEV/recompress"

DAEMON_PID="$STATE_DIR/daemon.pid"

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
    "secondary_supported": $ZRAM_SECONDARY_SUPPORTED,
    "secondary_raw": "$(json_escape "$ZRAM_SECONDARY_RAW")",
    "secondary_active": "$(json_escape "$ZRAM_SECONDARY_ACTIVE")",
    "secondary_active_prio": $ZRAM_SECONDARY_ACTIVE_PRIO,
    "idle_supported": $ZRAM_IDLE,
    "daemon_running": $ZRAM_DAEMON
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
	if ! daemon_pid_write "$$"; then
		log "daemon: cannot write the pid file $DAEMON_PID"
		return 1
	fi
	# The pid file belongs to this process from now on; an exit through a
	# signal must not delete somebody else's file either.
	trap 'daemon_pid_remove "$$"' EXIT INT TERM
	log "daemon: started (pid $$, idle=${RECOMP_IDLE}s threshold=${RECOMP_THRESH}B interval=${RECOMP_INTERVAL}s)"
	while :; do
		sleep "$RECOMP_INTERVAL"
		load_cfg
		if [ -z "$ZRAM_ALGO2_SEL" ]; then
			log "daemon: the configuration changed, stopping"
			break
		fi
		if ! printf '%s\n' "$RECOMP_IDLE" >"$ZRAM_IDLE_FILE" 2>/dev/null; then
			log "daemon: the kernel rejected idle=$RECOMP_IDLE"
			break
		fi
		if ! printf 'type=idle threshold=%s\n' "$RECOMP_THRESH" >"$ZRAM_RECOMPRESS_FILE" 2>/dev/null; then
			log "daemon: the recompression pass failed"
			continue
		fi
		log "daemon: recompression pass done"
		# Pick a configuration change up before the next long sleep: a
		# zram-reset has to stop this daemon, not wait one interval.
		load_cfg
		if [ -z "$ZRAM_ALGO2_SEL" ]; then
			log "daemon: the configuration changed, stopping"
			break
		fi
		if ! zram_idle_supported; then
			log "daemon: the kernel lost the idle node, stopping"
			break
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
*) fail "unknown command" ;;
esac
