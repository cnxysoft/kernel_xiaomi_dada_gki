#!/system/bin/sh
# daemon-freeze-probe.sh — READ-ONLY forensics for a mem-control daemon that
# does not run when it should.
#
# What was actually observed on the device (Xiaomi 15, HyperOS, 6.6.144,
# 2026-12-11 11:38 CST, read-only from an android_shell root shell): the root
# cause is MIUI's cgroup v2 freezer, not the AOSP app freezer and not suspend.
# A daemon started from the WebUI (KSU manager context) inherits the manager's
# cgroup 0::/apps/uid_10136/pid_29517, and MIUI freezes the whole
# apps/uid_10136 subtree while the screen is off:
#   /proc/4658/cgroup       0::/apps/uid_10136/pid_29517
#   4:memory:/mimd/uid_10136   (v1 memory, not used for freeze)
#   /sys/fs/cgroup/apps/uid_10136/cgroup.freeze              = 1  (ancestor!)
#   /sys/fs/cgroup/apps/uid_10136/pid_29517/cgroup.freeze    = 0  (leaf)
#   wchan = do_freezer_trap (do_freezer_trap <- get_signal <- do_notify_resume)
# Writing the pid into /sys/fs/cgroup/cgroup.procs unfroze it and the pass ran
# within two seconds.  A crond started from service.d lives in 0::/ and was
# never frozen (control).  Because the freeze is hierarchical, a leaf-only
# check (cgroup.freeze == 0) wrongly calls a frozen daemon healthy: always walk
# the ancestor chain.
#
# Secondary, real but smaller effect: sleep() is CLOCK_MONOTONIC and does not
# count suspended time, so the old "sleep RECOMP_INTERVAL" skipped suspended
# time (912 s observed for a 900 s sleep), and a long synchronous recompress
# write (not freezable) makes the PM core abort a suspend with "Freezing user
# space processes failed".
#
# The possible reasons a daemon "does nothing" are therefore:
#   (a) cgroup v2 freezer        -> cgroup.freeze 1 on an *ancestor* of the
#                                   task's v2 group; ps STAT S, wchan
#                                   do_freezer_trap.  PRIMARY on HyperOS when
#                                   the daemon came from the WebUI.
#   (b) system suspend / s2idle  -> dmesg "PM: suspend entry (s2idle)", large
#                                   asleep_s, heartbeat age explained by the
#                                   boottime/monotonic split.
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

sec "CGROUP FREEZE EVIDENCE (primary hypothesis: walk every ancestor)"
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
		echo "no cgroup v2 path (v1/hybrid layout, e.g. 4:memory:/mimd/uid_x): on"
		echo "this device the v2 line is the one that matters (0::/apps/uid_*/...);"
		echo "a missing v2 path is evidence against the freezer hypothesis."
	fi
	hdr "ancestor layers of the daemon's own v2 group (any freeze=1 freezes it)"
	if [ -n "$CG" ]; then
		D="/sys/fs/cgroup"
		for seg in $(printf '%s\n' "${CG#/}" | tr '/' ' '); do
			D="$D/$seg"
			[ -e "$D" ] || continue
			printf '%-52s freeze=%s frozen_usec=%s tasks=%s\n' "$D" \
				"$(cat "$D/cgroup.freeze" 2>/dev/null)" \
				"$(sed -n 's/^frozen_usec //p' "$D/cgroup.stat.local" 2>/dev/null)" \
				"$(wc -l <"$D/cgroup.procs" 2>/dev/null)"
		done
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
echo "mm_stat fields: 1 orig_data_size 2 compr_data_size 3 mem_used_total ..."
echo "field 7 is pages_compacted (compaction), NOT a recompression pass count."
echo "A pass is proven by the 'recompression pass done' line plus the deltas of"
echo "fields 1/2/3; the daemon also records last_pass_at/ago_s in status."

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
hdr "daemon.degraded / daemon.lastgap / daemon.stopped / daemon.kicklog / daemon.lastpass"
for f in daemon.degraded daemon.lastgap daemon.stopped daemon.kicklog daemon.lastpass; do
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
1. cgroup.freeze=1 on an ancestor (apps/uid_<uid>) while the leaf is 0,
   wchan do_freezer_trap, STAT S:
     => (a) cgroup v2 freezer (MIUI).  This is the field case.  The daemon was
        started from the WebUI and inherited the manager's apps group.  Fix:
        write the pid into /sys/fs/cgroup/cgroup.procs (v2.1.6 does this at
        start and the 5-minute watchdog re-does it); a leaf-only check lies.
2. ps STAT T, wchan do_signal_stop, no freeze file set, frozen_usec flat:
     => (c) SIGSTOP from userspace (vendor daemon/debugger), not the freezer.
3. suspend_stats.success grows, dmesg "PM: suspend entry (s2idle)", large
   asleep_s in the pass line while awake_s stays small:
     => (b) system suspend, secondary effect.  Normal hardware behaviour; the
        v2.1.6 loop decides on CLOCK_BOOTTIME and runs the owed pass on the
        first slice after resume.
4. STAT D + zram wchan, or "pass ran ... dur <big>s" right before the gap:
     => (d) the synchronous recompress write, i.e. work, not a freeze.  Such a
        pass is not freezable and aborts a suspend in progress; that shows up
        as suspend_stats.failed_freeze and is logged, not prevented.
5. pid dead / other boot id / no heartbeat:
     => (e) not running: OOM, uninstall, or a stale pid file.  Check dmesg for
        "Killed process" and the AMS kill lines in logcat.
6. Frozen app groups are normal on HyperOS: uid_10133/uid_10136/uid_10547/
   uid_99000/uid_99005 were all frozen at the same moment as uid_10136
   (com.sukisu.nova).  The bug is that the memctl daemon was a member of one.
EOF
sec "DONE (probe wrote nothing)"
