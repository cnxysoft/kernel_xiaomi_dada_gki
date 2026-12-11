#!/system/bin/sh
# service.sh — boot time restore.
#
# Applying a setting is the persistent state, so whatever is saved in
# /data/adb/mem_control/config.env is restored here when ENABLED=1:
#   * the WSF lock and swappiness
#   * the zstd level
#   * the zram compressors (primary and secondary) and the cold page
#     recompression daemon.
#
# The secondary compressor can only be registered while zram is empty, so the
# early stage (post-fs-data.sh) rebuilds zram once when the configuration asks
# for it - at boot, never while swap is in use.
#
# "boot" starts the daemon, and the daemon is started late: the framework may
# have already frozen the shell by then.  The following "kick" therefore checks
# the fresh heartbeat once more and restarts the daemon if it never came up.
# Both run in the same background chain, so the boot is not delayed.
#
# The watchdog (v2.1.6) is the path back from a frozen daemon.  A daemon that
# was started from the WebUI inherits the manager's /apps/uid_<manager> cgroup,
# and the MIUI freezer freezes that whole subtree while the screen is off; a
# frozen process cannot repair itself.  service.d runs from the root cgroup, so
# a five minute busybox crond job calls "memctl.sh watchdog", which moves the
# daemon back into the cgroup v2 root (that unfreezes it) and kicks it when the
# heartbeat is stale.

MODDIR=${0%/*}
CTL="$MODDIR/bin/memctl.sh"
STATE="${MEMCTL_STATE_DIR:-/data/adb/mem_control}"

[ -f "$CTL" ] || exit 0

# register_watchdog: one busybox crond job per boot that runs
# "memctl.sh watchdog" every five minutes from the root cgroup.  Falls back to
# a plain background loop when no usable busybox exists.
register_watchdog() {
	CRON_DIR="$STATE/cron"
	BOOT_ID=$(cat /proc/sys/kernel/random/boot_id 2>/dev/null)
	[ -n "$BOOT_ID" ] || BOOT_ID=unknown
	LAST_BOOT=$(cat "$STATE/watchdog.boot" 2>/dev/null)
	# One registration per boot: a second crond on the same directory would run
	# the job twice.
	[ "$LAST_BOOT" = "$BOOT_ID" ] && return 0

	mkdir -p "$CRON_DIR" 2>/dev/null
	# busybox crond executes every file of its crontab directory; the file name
	# is the user, so the root job lives in a file called "root".
	printf '%s\n' \
		"*/5 * * * * /system/bin/sh $CTL watchdog >/dev/null 2>&1" \
		>"$CRON_DIR/root" 2>/dev/null || return 0

	BB=""
	for _c in busybox /data/adb/ksu/bin/busybox /system/bin/busybox; do
		if [ "$_c" = "busybox" ]; then
			command -v busybox >/dev/null 2>&1 && BB=$(command -v busybox) && break
		elif [ -x "$_c" ]; then
			BB="$_c"
			break
		fi
	done
	if [ -n "$BB" ] && "$BB" crond -b -c "$CRON_DIR" >/dev/null 2>&1; then
		printf '%s\n' "$BOOT_ID" >"$STATE/watchdog.boot" 2>/dev/null
		return 0
	fi

	# No usable busybox: a plain background loop.  sleep(1) counts awake time
	# only, so the loop pauses during suspend; the heartbeat check uses
	# boottime and fires right after the resume.
	LOOP_PID="$STATE/watchdog.loop.pid"
	_old=$(cat "$LOOP_PID" 2>/dev/null)
	if [ -n "$_old" ] && kill -0 "$_old" 2>/dev/null; then
		return 0
	fi
	setsid sh -c 'while :; do sleep 300; sh "'"$CTL"'" watchdog >/dev/null 2>&1; done' \
		>/dev/null 2>&1 &
	printf '%s\n' "$!" >"$LOOP_PID" 2>/dev/null
	printf '%s\n' "$BOOT_ID" >"$STATE/watchdog.boot" 2>/dev/null
	return 0
}

nohup sh -c 'sh "$0" boot >/dev/null 2>&1; sh "$0" kick >/dev/null 2>&1' "$CTL" >/dev/null 2>&1 &

# One immediate watchdog pass so the first log line exists even before the
# first crond slot, then the five minute job.
( sh "$CTL" watchdog >/dev/null 2>&1 || true ) &
register_watchdog

exit 0
