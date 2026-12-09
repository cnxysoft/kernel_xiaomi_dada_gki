#!/system/bin/sh
# memctl.sh — kernel memory control for KernelSU.
#
#   WSF lock   : vm.watermark_scale_factor + vm.swappiness, silent write
#   zram       : read the real algorithm list, switch it (optionally reset)
#   zstd level : /sys/module/zstd/parameters/comp_level
#
# Every command prints one JSON object on stdout.  The WebUI parses it with
# JSON.parse(), so the output has to stay valid JSON even on failures.
#
# There is no "apply on boot" switch: saving the configuration (apply /
# zram-apply / zstd-apply) is the persistent state and is restored on every
# boot; "unlock" (取消固定) sets ENABLED=0 and the boot path then restores
# nothing.
#
# Only POSIX sh is used here, and only toybox/busybox applets.

MODDIR=/data/adb/modules/mem_control
[ -d "$MODDIR" ] || MODDIR=$(cd "${0%/*}/.." 2>/dev/null && pwd)

STATE_DIR=/data/adb/mem_control
CFG="$STATE_DIR/config.env"
LOG="$STATE_DIR/mem_control.log"

WSF_PATH="/proc/sys/vm/watermark_scale_factor"
SWP_PATH="/proc/sys/vm/swappiness"
WSF_SINK="/dev/wsf_sink"
SWP_SINK="/dev/swappiness_sink"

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

ZSTD_PARAM="/sys/module/zstd/parameters/comp_level"

# ---------------------------------------------------------------- defaults

ENABLED=1
WSF=150
SWAPPINESS_ENABLED=1
SWAPPINESS=150
SWAPPINESS_LOCK=0
# Selected zram compressor.  Empty means "leave the kernel default alone".
# It is only written in the boot path while the device is still empty: that
# path never resets zram, because a reset drops the whole swap content.
ZRAM_ALGO_SEL=""
# Selected zstd compression level.  Empty means "leave the kernel default alone".
ZSTD_LEVEL=""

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

load_cfg() {
	# shellcheck disable=SC1090
	[ -f "$CFG" ] && . "$CFG" 2>/dev/null
	# The configuration file uses the short key ZRAM_ALGO, the script works
	# with ZRAM_ALGO_SEL.
	if [ -n "${ZRAM_ALGO:-}" ]; then
		ZRAM_ALGO_SEL="$ZRAM_ALGO"
	else
		ZRAM_ALGO_SEL=""
	fi
	is_uint "$ENABLED" || ENABLED=1
	is_uint "$WSF" || WSF=150
	is_uint "$SWAPPINESS_ENABLED" || SWAPPINESS_ENABLED=1
	is_uint "$SWAPPINESS" || SWAPPINESS=150
	is_uint "$SWAPPINESS_LOCK" || SWAPPINESS_LOCK=0
	case "$ZRAM_ALGO_SEL" in
	'' | *[!a-z0-9_-]*) ZRAM_ALGO_SEL="" ;;
	esac
	is_int "$ZSTD_LEVEL" || ZSTD_LEVEL=""
	return 0
}

save_cfg() {
	mkdir -p "$STATE_DIR" 2>/dev/null
	{
		echo "ENABLED=$ENABLED"
		echo "WSF=$WSF"
		echo "SWAPPINESS_ENABLED=$SWAPPINESS_ENABLED"
		echo "SWAPPINESS=$SWAPPINESS"
		echo "SWAPPINESS_LOCK=$SWAPPINESS_LOCK"
		echo "ZRAM_ALGO=$ZRAM_ALGO_SEL"
		echo "ZSTD_LEVEL=$ZSTD_LEVEL"
	} >"$CFG.tmp" 2>/dev/null || return 1
	mv -f "$CFG.tmp" "$CFG" 2>/dev/null || cp -f "$CFG.tmp" "$CFG" 2>/dev/null
	chmod 644 "$CFG" 2>/dev/null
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
	fi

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
    "mem_used_total": $ZRAM_MEMUSED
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
		# The kernel side lock only stops intercepting writes, the value
		# itself stays where it was: put it back on our own.
		printf '%s\n' "$_restore" >"$WSF_PATH" 2>/dev/null || true
		log "unlock: kernel side lock released"
		return 0
	fi

	umount_all_g "$WSF_PATH"
	rm -f "$WSF_SINK" 2>/dev/null || true
	printf '%s\n' "$_restore" >"$WSF_PATH" 2>/dev/null || true

	umount_all_g "$SWP_PATH"
	rm -f "$SWP_SINK" 2>/dev/null || true

	log "unlock: bind mount lock removed"
	return 0
}

cmd_apply() {
	load_cfg
	_wsf=${1:-$WSF}
	_swp_en=${2:-$SWAPPINESS_ENABLED}
	_swp=${3:-$SWAPPINESS}
	_swp_lock=${4:-$SWAPPINESS_LOCK}

	if ! is_uint "$_wsf" || [ "$_wsf" -lt 10 ] || [ "$_wsf" -gt 500 ]; then
		fail "watermark_scale_factor must be between 10 and 500"
	fi
	if ! is_uint "$_swp" || [ "$_swp" -gt 200 ]; then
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
	save_cfg

	if ! apply_lock; then
		fail "could not lock watermark_scale_factor"
	fi
	log "apply ok: wsf=$WSF swp_en=$SWAPPINESS_ENABLED swp=$SWAPPINESS swp_lock=$SWAPPINESS_LOCK"
	cmd_status
}

cmd_unlock() {
	load_cfg
	_restore=${1:-70}
	is_uint "$_restore" || _restore=70
	[ "$_restore" -ge 10 ] && [ "$_restore" -le 500 ] || _restore=70

	unlock_lock "$_restore"
	ENABLED=0
	save_cfg
	log "unlock ok: restored wsf=$_restore"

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
	if [ ! -d "$ZRAM_DEV" ]; then
		fail "no zram device at $ZRAM_DEV"
	fi

	zram_read_algos
	[ -n "$ZRAM_LIST" ] || fail "cannot read $ZRAM_ALGO_FILE"
	if ! zram_algo_exists "$_algo"; then
		fail "$_algo is not offered by this kernel (available: $ZRAM_LIST)"
	fi

	_old_size=$(zram_read_disksize)
	is_uint "$_old_size" || _old_size=0
	_swap_was=0

	if [ "$_reset" = "1" ]; then
		# A reset throws away everything zram currently holds and it also
		# resets the compressor to the kernel default, so the algorithm has
		# to be written again afterwards.  The device must not be in use.
		if zram_swap_active; then
			_swap_was=1
			_swap_dev=$(zram_swap_dev)
			[ -n "$_swap_dev" ] || _swap_dev=/dev/block/zram0
			log "zram: swapoff $_swap_dev"
			if ! swapoff "$_swap_dev" 2>/dev/null; then
				fail "swapoff $_swap_dev failed, the zram device is still in use"
			fi
		fi
		if ! zram_reset; then
			if [ "$_swap_was" = "1" ]; then
				swapon "$_swap_dev" 2>/dev/null || true
			fi
			fail "zram reset failed (the device is busy)"
		fi
		log "zram: reset done, the previous content was dropped"
		zram_read_algos
	fi

	if ! printf '%s\n' "$_algo" >"$ZRAM_ALGO_FILE" 2>/dev/null; then
		# Keep the wish: the UI shows it as "selected but not effective".
		ZRAM_ALGO_SEL=$_algo
		save_cfg
		if is_pos "$_old_size" && [ "$_reset" != "1" ]; then
			fail "the kernel refused the switch: the zram device is already initialized (disksize>0). Use \"switch and reset\"."
		fi
		fail "the kernel refused to switch to $_algo"
	fi

	# Read it back and confirm.
	zram_read_algos
	if [ "$ZRAM_ACTIVE" != "$_algo" ]; then
		fail "the kernel did not switch to $_algo (active is still ${ZRAM_ACTIVE:-unknown})"
	fi

	# After a reset the device is empty and its size is zero again: put the
	# size back so that the zram keeps working with the new compressor.
	if [ "$_reset" = "1" ] && is_pos "$_old_size"; then
		if printf '%s\n' "$_old_size" >"$ZRAM_DISKSIZE_FILE" 2>/dev/null; then
			_new_size=$(zram_read_disksize)
			if [ "$_new_size" = "$_old_size" ]; then
				log "zram: disksize restored to $_old_size"
			else
				log "zram: the disksize was restored to ${_new_size:-0} instead of $_old_size"
			fi
		else
			log "zram: could not restore the disksize ($_old_size)"
		fi
	fi

	if [ "$_swap_was" = "1" ]; then
		# A reset wipes the device, so the swap signature has to be put back
		# before the swap can be enabled again.
		mkswap "$_swap_dev" >/dev/null 2>&1 || true
		if swapon "$_swap_dev" 2>/dev/null; then
			log "zram: swap enabled again on $_swap_dev"
		else
			log "zram: swapon failed, the swap stays off until the next reboot"
			fail "the compressor was switched but swapon $_swap_dev failed: the swap stays off until the next reboot"
		fi
	fi

	ZRAM_ALGO_SEL=$_algo
	# Applying a setting is the persistent state.
	ENABLED=1
	save_cfg
	log "zram: switched to $_algo (reset=$_reset)"
	cmd_status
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
	# documented fast modes, 1..19 the regular ones.
	if [ "$_level" -lt -2 ] || [ "$_level" -gt 19 ] || [ "$_level" = "0" ]; then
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
	# Applying a setting is the persistent state.
	ENABLED=1
	save_cfg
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
		ENABLED=1
		;;
	zstd_level)
		if [ -n "$_val" ]; then
			is_int "$_val" || fail "invalid zstd compression level"
			if [ "$_val" -lt -2 ] || [ "$_val" -gt 19 ] || [ "$_val" = "0" ]; then
				fail "zstd level must be -1, -2 or between 1 and 19"
			fi
		fi
		ZSTD_LEVEL=$_val
		ENABLED=1
		;;
	*)
		fail "unknown config key: ${_key:-<empty>}"
		;;
	esac

	save_cfg || fail "cannot write $CFG"
	log "cfg: $_key=$_val"
	cmd_status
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

	# There is no separate "apply on boot" switch: a saved configuration
	# means the user applied it, so it is restored.  ENABLED=0 (取消固定)
	# means the boot path restores nothing.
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

	# The zstd level is a plain module parameter: restoring it is always safe.
	if [ "$ENABLED" = "1" ] && [ -n "$ZSTD_LEVEL" ] && zstd_present; then
		printf '%s\n' "$ZSTD_LEVEL" >"$ZSTD_PARAM" 2>/dev/null ||
			log "boot: could not restore the zstd level"
	fi

	# Last attempt for the compressor: post-fs-data tried while the device
	# was certainly empty, this one covers a slow zram setup.
	if [ "$ENABLED" = "1" ]; then
		boot_zram_algo || true
	fi

	log "boot: done"
	exit 0
}

# post-fs-data stage.  It runs before the system initializes zram, which is
# the only window in which a new primary compressor is accepted, so it is
# kept short: no getprop polling, only the compressor.
cmd_early_boot() {
	load_cfg
	if [ "$ENABLED" = "1" ]; then
		boot_zram_algo || true
	fi
	log "early-boot: done"
	exit 0
}

case "$1" in
status | "") cmd_status ;;
apply)
	shift
	cmd_apply "$@"
	;;
unlock)
	shift
	cmd_unlock "$@"
	;;
zram-apply)
	shift
	cmd_zram_apply "$@"
	;;
zstd-apply)
	shift
	cmd_zstd_apply "$@"
	;;
cfg-set)
	shift
	cmd_cfg_set "$@"
	;;
boot) cmd_boot ;;
early-boot) cmd_early_boot ;;
*) fail "unknown command" ;;
esac
