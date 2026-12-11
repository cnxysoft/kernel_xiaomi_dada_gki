#!/system/bin/sh
# daemon-freeze-probe.sh — READ-ONLY forensics for a mem-control daemon that
# does not run when it should.
#
# What was actually observed on the device (Xiaomi 15, HyperOS, 6.6.144):
# the daemon is alive and sleeping (ps STAT S, wchan sigsuspend: the shell is
# waiting for its "sleep" child), there is no cgroup.freeze anywhere on its
# path, and the device spends most of the time suspended (dmesg shows repeated
# "PM: suspend entry (s2idle)").  sleep() is driven by CLOCK_MONOTONIC, which
# does not count suspended time, so the old loop's "sleep RECOMP_INTERVAL"
# meant RECOMP_INTERVAL seconds of *awake* time and could skip a whole night of
# wall time.  The recompression pass itself is a long busy sysfs write and is
# not freezable, so a pass that runs while the PM core is freezing user space
# makes the suspend fail ("Freezing user space processes failed").
#
# The four possible reasons a daemon "does nothing" are therefore:
#   (a) system suspend / s2idle  -> normal, but the schedule must use
#                                   CLOCK_BOOTTIME; a resume must catch up.
#   (b) cgroup v2 freezer        -> cgroup.freeze 1 on the task's cgroup or an
#                                   ancestor; ps STAT S, wchan do_freezer_trap.
#   (c) vendor SIGSTOP           -> ps STAT T, wchan do_signal_stop, no freeze
#                                   file set.
#   (d) long pass / D state      -> ps STAT D in the zram write path, or a
#                                   "recompression pass" line that took
#                                   minutes (the sysfs write is synchronous).
#   (e) not running at all       -> stale pid file from another boot, or the
#                                   process is gone (OOM, uninstall).
#
# This script only reads.  Run it as root (uid 0) and paste the whole output.
#
#   usage: sh daemon-freeze-probe.sh [pid]

STATE_DIR=${MEMCTL_STATE_DIR:-/data/adb/mem_control}
PID_FILE="$STATE_DIR/daemon.pid"
LOG_FILE="$STATE_DIR/mem_control.log"
PID_ARG="$1"

sec() { printf '\n########## %s ##########\n' "$*"; }
hdr() { printf '\n--- %s\n' "$*"; }
num() { tr -dc '0-9' 2>/dev/null; }

sec "ENVIRONMENT"
hdr "date / boottime (/proc/uptime) / boot id"
date 2>/dev/null
cat /proc/uptime 2>/dev/null
printf 'boot_id=%s\n' "$(cat /proc/sys/kernel/random/boot_id 2>/dev/null)"
hdr "id / uname"
id 2>/dev/null
uname -a 2>/dev/null
hdr "device props"
for p in ro.product.device ro.product.model ro.build.version.release \
	ro.miui.ui.version.name ro.mi.os.version.name ro.build.version.incremental; do
	v=$(getprop "$p" 2>/dev/null)
	[ -n "$v" ] && printf '%-30s %s\n' "$p" "$v"
done

sec "SCREEN STATE (the pass only runs while this is on)"
for f in /sys/class/backlight/*/brightness /sys/class/backlight/*/actual_brightness \
	/sys/class/graphics/fb0/blank /sys/class/graphics/fb0/blank; do
	[ -e "$f" ] || continue
	printf '%-58s %s\n' "$f" "$(cat "$f" 2>/dev/null)"
done

sec "SUSPEND ACCOUNTING (kernel/power/main.c)"
hdr "counters"
for f in success fail failed_freeze failed_prepare failed_suspend \
	last_hw_sleep total_hw_sleep max_hw_sleep; do
	printf '%-18s %s\n' "$f" "$(cat "/sys/power/suspend_stats/$f" 2>/dev/null)"
done
hdr "suspend entry/exit lines in dmesg (counts + last 10)"
dmesg 2>/dev/null | grep -cE 'PM: suspend entry' | sed 's/^/suspend entry lines: /'
dmesg 2>/dev/null | grep -cE 'PM: suspend exit' | sed 's/^/suspend exit  lines: /'
dmesg 2>/dev/null | grep -cE 'Freezing user space processes failed' |
	sed 's/^/failed-freeze lines: /'
dmesg 2>/dev/null | grep -E 'PM: suspend|Freezing user space|OOM killer enabled|Restarting tasks' |
	tail -n 20
hdr "tasks that refused to freeze (a running pass child shows as state:R, ppid = daemon)"
dmesg 2>/dev/null | grep -A3 'Freezing user space processes failed' | tail -n 12
hdr "other suspend/wakeup evidence"
cat /sys/power/state 2>/dev/null
cat /sys/power/wake_lock 2>/dev/null
(cat /sys/power/wakeup_count 2>/dev/null)

sec "CLOCKS (why a 900 s sleep spans hours)"
printf 'CLOCK_BOOTTIME  /proc/uptime     : %s\n' "$(cat /proc/uptime 2>/dev/null)"
if [ -r /proc/timer_list ]; then
	printf 'CLOCK_MONOTONIC /proc/timer_list : %s\n' \
		"$(sed -n 's/^now at \([0-9][0-9]*\) nsecs$/\1/p' /proc/timer_list 2>/dev/null | head -n 1) ns"
else
	echo "CLOCK_MONOTONIC /proc/timer_list : not available (no CONFIG_TIMER_LIST)"
fi
echo "boottime - monotonic = time spent suspended (used to split awake/asleep)"

sec "DAEMON PID FILE"
hdr "$PID_FILE"
ls -l "$PID_FILE" 2>/dev/null || echo "missing"
cat "$PID_FILE" 2>/dev/null || true

sec "PROCESS LIST (read STAT and WCHAN)"
ps -A 2>/dev/null | head -n 1
ps -A 2>/dev/null | grep -iE 'memctl|zram|recomp' | head -n 40

PID=""
if [ -n "$PID_ARG" ]; then
	PID="$PID_ARG"
elif [ -s "$PID_FILE" ]; then
	PID=$(head -n 1 "$PID_FILE" 2>/dev/null | num)
else
	PID=$(ps -A 2>/dev/null | grep 'memctl.sh' | grep 'daemon' | head -n 1 | awk '{print $2}')
fi

sec "SUBJECT PID: $PID"
if [ -z "$PID" ] || [ ! -d "/proc/$PID" ]; then
	echo "no live process for pid '$PID' -> (e) gone / stale pid file"
	echo "compare the boot id above with line 2 of $PID_FILE"
else
	hdr "/proc/PID/status"
	grep -E '^(Name|State|Tgid|Pid|PPid|Threads|SigQ|SigPnd|ShdPnd|SigBlk|SigIgn|SigCgt|voluntary_ctxt_switches|nonvoluntary_ctxt_switches):' \
		"/proc/$PID/status" 2>/dev/null
	hdr "/proc/PID/wchan (sigsuspend = waiting for the sleep child, do_freezer_trap = cgroup freeze, do_signal_stop = SIGSTOP)"
	cat "/proc/$PID/wchan" 2>/dev/null
	echo
	hdr "/proc/PID/stat (state + starttime at field 22)"
	cat "/proc/$PID/stat" 2>/dev/null
	hdr "/proc/PID/syscall (blocked syscall while D)"
	cat "/proc/$PID/syscall" 2>/dev/null || echo "(unavailable)"
	hdr "/proc/PID/schedstat (cpu_ns wait_ns timeslices)"
	cat "/proc/$PID/schedstat" 2>/dev/null
	hdr "/proc/PID/stack (D state only)"
	cat "/proc/$PID/stack" 2>/dev/null || echo "(unavailable)"
	hdr "/proc/PID/cgroup"
	cat "/proc/$PID/cgroup" 2>/dev/null
	hdr "/proc/PID/cmdline"
	tr '\0' ' ' <"/proc/$PID/cmdline" 2>/dev/null
	echo
	hdr "sleep child of the daemon (the loop waits for it in sigsuspend)"
	for c in $(ps -A 2>/dev/null | grep -w "sleep" | awk '{print $2}'); do
		ppid=$(sed 's/^[^)]*) //' "/proc/$c/stat" 2>/dev/null | awk '{print $2}')
		[ "$ppid" = "$PID" ] && printf 'pid %s: %s\n' "$c" "$(tr '\0' ' ' <"/proc/$c/cmdline" 2>/dev/null)"
	done
fi

sec "CGROUP FREEZE EVIDENCE (secondary hypothesis)"
if [ -n "$PID" ] && [ -d "/proc/$PID" ]; then
	CG=$(sed -n 's/^0:://p' "/proc/$PID/cgroup" 2>/dev/null | head -n 1)
	case "$CG" in /*) ;; *) CG="" ;; esac
	if [ -n "$CG" ]; then
		DIR="/sys/fs/cgroup$CG"
		echo "own cgroup: $DIR"
		while [ -n "$DIR" ] && [ "$DIR" != "/" ] && [ "$DIR" != "/sys/fs/cgroup" ]; do
			printf '%-50s freeze=%s events=[%s] %s\n' "$DIR" \
				"$(cat "$DIR/cgroup.freeze" 2>/dev/null)" \
				"$(tr '\n' ' ' <"$DIR/cgroup.events" 2>/dev/null)" \
				"$(grep -h 'frozen_usec' "$DIR/cgroup.stat.local" 2>/dev/null | tr '\n' ' ')"
			DIR=$(dirname "$DIR")
		done
	else
		echo "no cgroup v2 path (v1/hybrid layout, e.g. 4:memory:/mimd/uid_x): the"
		echo "AOSP app freezer writes cgroup.freeze only in the v2 hierarchy, so a"
		echo "missing v2 path is itself evidence against this hypothesis."
	fi
fi
hdr "any frozen cgroup (cgroup.freeze=1)"
for f in /sys/fs/cgroup/cgroup.freeze \
	/sys/fs/cgroup/*/cgroup.freeze \
	/sys/fs/cgroup/*/*/cgroup.freeze \
	/sys/fs/cgroup/*/*/*/cgroup.freeze; do
	[ -f "$f" ] || continue
	[ "$(cat "$f" 2>/dev/null)" = "1" ] || continue
	D=${f%/cgroup.freeze}
	printf 'FROZEN %s tasks=%s\n' "$D" "$(wc -l <"$D/cgroup.procs" 2>/dev/null)"
done

sec "ZRAM STATE (pass evidence: compare the deltas in the log)"
for f in disksize mem_used mem_limit comp_algorithm mm_stat idle recompress stat; do
	hdr "/sys/block/zram0/$f"
	cat "/sys/block/zram0/$f" 2>&1 | head -n 3
done
cat /proc/swaps 2>/dev/null

sec "DAEMON STATE FILES ($STATE_DIR)"
ls -l "$STATE_DIR" 2>/dev/null || echo "state dir missing"
hdr "daemon.heartbeat (line1 seq / line2 boottime / line3 boot_id, then the last pass summary)"
if [ -f "$STATE_DIR/daemon.heartbeat" ]; then
	cat "$STATE_DIR/daemon.heartbeat" 2>/dev/null
	HB=$(sed -n '2p' "$STATE_DIR/daemon.heartbeat" 2>/dev/null | num)
	NOW=$(cut -d. -f1 /proc/uptime 2>/dev/null | num)
	if [ -n "$HB" ] && [ -n "$NOW" ]; then
		echo "heartbeat age = $((NOW - HB)) s (a healthy loop refreshes it every 60 s slice)"
	fi
else
	echo "no heartbeat file -> old version or the daemon never started"
fi
hdr "daemon.degraded / daemon.lastgap / daemon.stopped / daemon.kicklog"
for f in daemon.degraded daemon.lastgap daemon.stopped daemon.kicklog; do
	printf '[%s] ' "$f"
	cat "$STATE_DIR/$f" 2>/dev/null || echo "(missing)"
done
hdr "config.env (relevant keys)"
grep -E '^(ENABLED|ZRAM_ALGO|ZRAM_ALGO2|RECOMP_|ZSTD)' "$STATE_DIR/config.env" 2>/dev/null ||
	echo "(missing)"
hdr "$LOG_FILE — daemon lines (tail 60)"
grep -E 'daemon:' "$LOG_FILE" 2>/dev/null | tail -n 60 || echo "(missing)"
hdr "daemon.log ring (tail 40)"
tail -n 40 "$STATE_DIR/daemon.log" 2>/dev/null || echo "(missing)"

sec "HOW TO READ THIS"
cat <<'EOF'
1. suspend_stats.success grows and dmesg shows "PM: suspend entry (s2idle)",
   heartbeat age small, pass lines show "asleep <large>s awake <small>s":
     => (a) system suspend.  Normal for the hardware; the timing semantics of
        the loop is what matters.  A pass that came due while asleep must be
        made up after resume (pending flag) and must not run every interval.
2. cgroup.freeze=1 on the task's cgroup or any ancestor, wchan do_freezer_trap:
     => (b) cgroup v2 freezer.  Note the cgroup path (uid_*/pid_* = app freezer).
3. STAT T, wchan do_signal_stop, no freeze file, frozen_usec flat:
     => (c) SIGSTOP from userspace (vendor daemon/debugger), not the freezer.
4. STAT D + zram wchan, or "pass ran ... dur <big>s" right before the gap:
     => (d) the synchronous recompress write, i.e. work, not a freeze.  The
        pass also shows up in suspend_stats.failed_freeze: it is not
        freezable, so a pass during suspend aborts the cycle.
5. pid dead / other boot id / no heartbeat:
     => (e) not running: OOM, uninstall, or a stale pid file.  Check dmesg for
        "Killed process" and the AMS kill lines in logcat.
6. STAT S, wchan sigsuspend, heartbeat fresh, screen off:
     => not a bug: the pass is deferred until the screen is on by design.
EOF

sec "DONE (probe wrote nothing)"
