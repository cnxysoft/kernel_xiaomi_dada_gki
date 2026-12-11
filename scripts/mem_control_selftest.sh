#!/bin/sh
# Offline self test for the mem-control module.  It never touches a device,
# never runs adb and never writes outside a temporary state directory: it
# only checks the argument clamping, the configuration validation and the
# stale lock handling of bin/memctl.sh against a temporary
# MEMCTL_STATE_DIR.  Run it from the repository root or from anywhere:
#
#   sh scripts/mem_control_selftest.sh
#
# Exit code 0 means every check passed.

set -u

ROOT=$(cd "$(dirname "$0")/.." 2>/dev/null && pwd) || exit 1
CTL="$ROOT/modules/mem-control/bin/memctl.sh"
if [ ! -f "$CTL" ]; then
	echo "selftest: cannot find $CTL" >&2
	exit 1
fi

PY=""
if command -v python3 >/dev/null 2>&1; then
	PY=python3
elif command -v python >/dev/null 2>&1; then
	PY=python
fi

TMP=$(mktemp -d 2>/dev/null) || exit 1
trap 'rm -rf "$TMP"' EXIT INT TERM
STATE="$TMP/state"
mkdir -p "$STATE"
PASS=0
FAIL=0

ok() {
	PASS=$((PASS + 1))
	echo "ok   - $1"
}

bad() {
	FAIL=$((FAIL + 1))
	echo "FAIL - $1"
}

# run <args...>: run memctl with the temporary state directory, output in $OUT
run() {
	OUT=$(MEMCTL_STATE_DIR="$STATE" sh "$CTL" "$@" 2>"$TMP/stderr")
	RC=$?
}

json_valid() {
	if [ -n "$PY" ]; then
		printf '%s' "$1" | "$PY" -c 'import json,sys; json.load(sys.stdin)' >/dev/null 2>&1
		return $?
	fi
	# No interpreter available: at least require a JSON object shape.
	case "$1" in
	'{'*'}'*) return 0 ;;
	esac
	return 1
}

# check_ok <name> <args...>: the command has to succeed and print valid JSON
check_ok() {
	_name=$1
	shift
	run "$@"
	if [ "$RC" = "0" ] && json_valid "$OUT"; then
		ok "$_name"
	else
		bad "$_name (rc=$RC, out=$OUT)"
	fi
}

# check_fail <name> <needle> <args...>: the command has to fail with ok:false
check_fail() {
	_name=$1
	_needle=$2
	shift 2
	run "$@"
	case "$OUT" in
	*'"error"'*) _has_err=1 ;;
	*) _has_err=0 ;;
	esac
	if [ "$RC" != "0" ] && [ "$_has_err" = "1" ] && json_valid "$OUT"; then
		case "$OUT" in
		*"$_needle"*) ok "$_name" ;;
		*) bad "$_name (missing \"$_needle\" in $OUT)" ;;
		esac
	else
		bad "$_name (expected failure, rc=$RC, out=$OUT)"
	fi
}

cfg_value() {
	sed -n "s/^$1='\(.*\)'$/\1/p" "$STATE/config.env" 2>/dev/null | tail -n1
}

# The compiler the prefix below needs for the temp-file check is plain sh.

echo "== status =="
check_ok "status prints valid JSON" status
run status
case "$OUT" in
*'"ok": true'*) ok "status is ok:true" ;;
*) bad "status is not ok:true" ;;
esac
if [ -n "$PY" ]; then
	printf '%s' "$OUT" | "$PY" -c '
import json, sys
d = json.load(sys.stdin)
assert d["config"]["wsf"] == 150, d["config"]
assert d["config"]["recomp_idle"] == 3600, d["config"]
assert "secondary_active_prio" in d["zram"], d["zram"]
' >/dev/null 2>&1 && ok "status JSON has the expected fields" ||
		bad "status JSON does not have the expected fields"
fi

echo "== broken config falls back to the defaults =="
cat >"$STATE/config.env" <<'EOC'
ENABLED='1'
WSF='abc'
SWAPPINESS='-5'
SWAPPINESS_ENABLED='yes'
ZRAM_ALGO2_PRIO='9'
RECOMP_IDLE='0'
RECOMP_THRESH='1.5'
RECOMP_INTERVAL=''
ZSTD_LEVEL='00'
KERNEL_ID='broken|#id'
EOC
check_ok "status survives a broken config" status
run status
if [ -n "$PY" ]; then
	printf '%s' "$OUT" | "$PY" -c '
import json, sys
d = json.load(sys.stdin)
c = d["config"]
assert c["wsf"] == 150, c
assert c["swappiness"] == 150, c
assert c["swappiness_enabled"] == 1, c
assert c["zram_algo2_prio"] == 1, c
assert c["recomp_idle"] == 3600, c
assert c["recomp_thresh"] == 2048, c
assert c["recomp_interval"] == 1800, c
assert c["zstd_level"] == "", c
assert c["kernel_id"] == "broken|#id", c
' && ok "broken values fall back to the defaults" ||
		bad "broken values did not fall back to the defaults: $OUT"
fi

echo "== cfg-set clamps =="
check_ok "cfg-set accepts a valid threshold" cfg-set recomp_thresh 4096
[ "$(cfg_value RECOMP_THRESH)" = "4096" ] && ok "the threshold was saved" ||
	bad "the threshold was not saved"
check_fail "cfg-set refuses a short idle" "between" cfg-set recomp_idle 30
check_fail "cfg-set refuses a bad prio" "priority" cfg-set zram_algo2_prio 5
check_fail "cfg-set refuses zstd 00" "zstd" cfg-set zstd_level 00
check_fail "cfg-set refuses an unknown key" "unknown" cfg-set no_such_key 1
check_fail "cfg-set refuses a bad compressor name" "invalid" cfg-set zram_algo 'a b'
run cfg-set recomp_interval 900
[ "$(cfg_value RECOMP_INTERVAL)" = "900" ] && ok "the interval was saved" ||
	bad "the interval was not saved"

# The atomic write must never leave its temporary file behind.
_tmp_left=$(ls "$STATE" 2>/dev/null | grep -c 'config\.env\.tmp' || true)
[ "$_tmp_left" = "0" ] && ok "no temporary config file is left behind" ||
	bad "$_tmp_left temporary config file(s) left behind"

echo "== lock =="
# A lock left by a dead process must be taken over, not deadlock.
mkdir -p "$STATE/lock"
printf '%s\n%s\n' 999999 "$(cat /proc/sys/kernel/random/boot_id 2>/dev/null || echo unknown)" >"$STATE/lock/owner"
check_ok "a stale lock is taken over" cfg-set recomp_thresh 8192
[ -d "$STATE/lock" ] && bad "the lock directory survived a successful run" ||
	ok "the lock directory is removed after the run"

# A lock held by a live memctl-like process must be refused.  The owner is
# recognised by /proc/<pid>/cmdline; some hosts (Windows/MSYS sh) exec the
# last command and lose the "memctl.sh" argv entry, so probe that first and
# skip only when this host cannot expose it.
sh -c 'sleep 30' memctl.sh >/dev/null 2>&1 &
_probe=$!
sleep 1
_probe_cmd=$(tr '\0' ' ' <"/proc/$_probe/cmdline" 2>/dev/null)
kill "$_probe" 2>/dev/null
wait "$_probe" 2>/dev/null
case "$_probe_cmd" in
*memctl.sh*)
	sh -c 'sleep 30' memctl.sh >/dev/null 2>&1 &
	_holder=$!
	mkdir -p "$STATE/lock"
	printf '%s\n%s\n' "$_holder" "$(cat /proc/sys/kernel/random/boot_id 2>/dev/null || echo unknown)" >"$STATE/lock/owner"
	check_fail "a live lock refuses a second command" "another memctl" cfg-set recomp_thresh 4096
	kill "$_holder" 2>/dev/null
	wait "$_holder" 2>/dev/null
	rm -rf "$STATE/lock"
	;;
*)
	echo "skip - a live lock refuses a second command (this host loses the memctl.sh argv in /proc/<pid>/cmdline)"
	rm -rf "$STATE/lock"
	;;
esac

echo "== zram argument checks (no device needed) =="
check_fail "zram-apply rejects a bad name" "invalid" zram-apply 'a/b' 0
check_fail "zram-apply rejects a bad reset flag" "reset flag" zram-apply lz4 2
check_fail "zstd-apply rejects level 0" "zstd" zstd-apply 0
check_fail "zstd-apply rejects level 20" "zstd" zstd-apply 20
check_fail "apply rejects wsf 5" "watermark_scale_factor" apply 5 1 100 0
check_fail "apply rejects swappiness 201" "swappiness" apply 150 1 201 0
check_fail "unknown command" "unknown command" frobnicate

echo "== daemon heartbeat / kick / degraded (v2.1.6) =="
# No secondary compressor means no daemon at all: kick must say so and leave
# everything untouched.
run kick
case "$OUT" in
*'"kick": "off"'* | *'"kick":"off"'*) ok "kick reports off without a secondary compressor" ;;
*) bad "kick did not report off: $OUT" ;;
esac

# Kick restarts a missing daemon.  The sandbox has no zram node, so
# start_daemon cannot come up and kick has to report the failure and remember
# the attempt (that memory is what later becomes the degraded marker).
cat >"$STATE/config.env" <<'EOC'
ENABLED='0'
ZRAM_ALGO='lz4kd'
ZRAM_ALGO2='zstd'
ZRAM_ALGO2_PRIO='1'
RECOMP_IDLE='1800'
RECOMP_THRESH='2048'
RECOMP_INTERVAL='900'
EOC
run kick
case "$OUT" in
*'"restart-failed"'*) ok "kick reports restart-failed when the daemon cannot start" ;;
*) bad "kick should have reported a failed restart: $OUT" ;;
esac
[ -s "$STATE/daemon.kicklog" ] && ok "kick records the restart attempt" ||
	bad "kick did not record the restart attempt"

# An explicit stop (uninstall, "memctl.sh stop") must never be undone by a
# boot hook or a WebUI status pull.
printf 'since=1\n' >"$STATE/daemon.stopped"
run kick
case "$OUT" in
*'"stopped"'*) ok "kick respects an explicit stop" ;;
*) bad "kick ignored daemon.stopped: $OUT" ;;
esac
rm -f "$STATE/daemon.stopped"

# Three restarts within ten minutes mean the system keeps taking the daemon
# down: the module has to say "degraded" instead of restarting forever.
_i=0
while [ "$_i" -lt 2 ]; do
	run kick
	_i=$((_i + 1))
done
[ -f "$STATE/daemon.degraded" ] && ok "three restarts mark the daemon degraded" ||
	bad "the degraded marker was not written"

run status
if [ -n "$PY" ]; then
	printf '%s' "$OUT" | "$PY" -c '
import json, sys
d = json.load(sys.stdin)["zram"]
assert d["daemon_degraded"] == 1, d
assert isinstance(d["daemon_last_gap_s"], int), d
assert isinstance(d["daemon_heartbeat_age_s"], int), d
' >/dev/null 2>&1 && ok "status exposes the degraded flag, the last gap and the heartbeat age" ||
		bad "status is missing the daemon durability fields: $OUT"
else
	case "$OUT" in
	*'"daemon_degraded": 1'*) ok "status exposes the degraded flag" ;;
	*) bad "status is missing daemon_degraded: $OUT" ;;
	esac
fi

# A fresh heartbeat alone is not health: the pid still has to exist.  This only
# checks the age arithmetic against a heartbeat we just wrote.
printf '%s\n%s\n%s\n' 7 "$(cut -d. -f1 /proc/uptime 2>/dev/null)" \
	"$(cat /proc/sys/kernel/random/boot_id 2>/dev/null || echo unknown)" >"$STATE/daemon.heartbeat"
run status
if [ -n "$PY" ]; then
	printf '%s' "$OUT" | "$PY" -c '
import json, sys
age = json.load(sys.stdin)["zram"]["daemon_heartbeat_age_s"]
assert age >= 0 and age <= 60, age
' >/dev/null 2>&1 && ok "status computes the heartbeat age" ||
		bad "status did not compute the heartbeat age: $OUT"
fi

echo "== daemon cgroup: ancestor freeze detection and root migration =="
# Field case (2026-12-11): cgroup.freeze is 0 on the leaf apps/uid_10136/pid_29517
# while the ancestor apps/uid_10136 is 1, so a leaf-only test calls a frozen
# daemon healthy.  The fake tree also lets the migration path run: writing the
# pid into the root cgroup.procs is what unfreezes the task on the device.
CG="$TMP/cg"
mkdir -p "$CG/tree/apps/uid_10136/pid_29517"
echo 0 >"$CG/tree/apps/uid_10136/pid_29517/cgroup.freeze"
echo 1 >"$CG/tree/apps/uid_10136/cgroup.freeze"
: >"$CG/tree/cgroup.procs"
printf '0::/apps/uid_10136/pid_29517\n' >"$CG/pid.cgroup"
CSTATE="$CG/state"
mkdir -p "$CSTATE"
cat >"$CSTATE/config.env" <<'EOC'
ENABLED='0'
ZRAM_ALGO='lz4kd'
ZRAM_ALGO2='zstd'
ZRAM_ALGO2_PRIO='1'
RECOMP_INTERVAL='60'
EOC

# run_cg <args...>: memctl against the fake cgroup tree and a fake pid.  The
# sandbox has no /proc/<pid>/cgroup for a process the runner does not own, so
# MEMCTL_CGROUP_FILE stands in for that read.
run_cg() {
	OUT=$(MEMCTL_STATE_DIR="$CSTATE" MEMCTL_TEST_PID=424242 MEMCTL_KICK_DISABLE=1 \
		MEMCTL_CGROUP_FILE="$CG/pid.cgroup" MEMCTL_CGROUP_ROOT="$CG/tree" \
		sh "$CTL" "$@" 2>"$TMP/stderr")
	RC=$?
}
run_cg status
if [ -n "$PY" ]; then
	printf '%s' "$OUT" | "$PY" -c '
import json, sys
d = json.load(sys.stdin)["daemon"]
assert d["frozen"] == 1, d
assert d["frozen_at"] == "apps/uid_10136", d
assert d["cgroup"] == "/apps/uid_10136/pid_29517", d
assert d["in_root_cgroup"] == 0, d
' >/dev/null 2>&1 && ok "status reports the frozen ancestor layer, not the leaf" ||
		bad "status did not report the frozen ancestor: $OUT"
else
	case "$OUT" in
	*'"frozen": 1'*'"frozen_at": "apps/uid_10136"'*) ok "status reports the frozen ancestor layer" ;;
	*) bad "status did not report the frozen ancestor: $OUT" ;;
	esac
fi

# The watchdog walks the same chain, moves the pid into the root group (that
# write is the unfreeze) and must say so in the fixed one-line format the
# device-side retest greps.
printf '%s\n%s\n%s\n' 9 1 "$(cat /proc/sys/kernel/random/boot_id 2>/dev/null || echo unknown)" >"$CSTATE/daemon.heartbeat"
run_cg watchdog
if grep -q 'daemon: watchdog cgroup=/ frozen=1 layer=apps/uid_10136 heartbeat_ago=' "$CSTATE/mem_control.log" 2>/dev/null; then
	ok "the watchdog logs the frozen ancestor layer in the fixed format"
else
	bad "the watchdog line is missing or malformed: $(cat "$CSTATE/mem_control.log" 2>/dev/null)"
fi
if [ "$(cat "$CG/tree/cgroup.procs" 2>/dev/null)" = "424242" ]; then
	ok "the watchdog writes the daemon pid into the root cgroup.procs"
else
	bad "the watchdog did not move the pid: $(cat "$CG/tree/cgroup.procs" 2>/dev/null)"
fi

# An unwritable root group must not crash anything: the move reports failure and
# the daemon keeps its place for the next watchdog run.
CG2="$TMP/cg2"
mkdir -p "$CG2/tree/apps/uid_10136" "$CG2/state"
echo 1 >"$CG2/tree/apps/uid_10136/cgroup.freeze"
printf '0::/apps/uid_10136\n' >"$CG2/pid.cgroup"
cp "$CSTATE/config.env" "$CG2/state/config.env"
OUT=$(MEMCTL_STATE_DIR="$CG2/state" MEMCTL_TEST_PID=424243 MEMCTL_KICK_DISABLE=1 \
	MEMCTL_CGROUP_FILE="$CG2/pid.cgroup" MEMCTL_CGROUP_ROOT="$CG2/tree" \
	sh "$CTL" watchdog 2>"$TMP/stderr")
RC=$?
if [ "$RC" = "0" ] && json_valid "$OUT"; then
	ok "the watchdog survives a root cgroup it cannot write"
else
	bad "the watchdog failed on an unwritable root cgroup (rc=$RC, out=$OUT)"
fi
if grep -q 'cannot move daemon pid 424243 out of /apps/uid_10136' "$CG2/state/mem_control.log" 2>/dev/null; then
	ok "the unwritable move is reported as a warning"
else
	bad "the unwritable move was not reported: $(cat "$CG2/state/mem_control.log" 2>/dev/null)"
fi

# A daemon already in the root group needs no move.
printf '0::/\n' >"$CG/pid.cgroup"
run_cg status
case "$OUT" in
*'"in_root_cgroup": 1'*) ok "a root-cgroup daemon is reported as such" ;;
*) bad "status did not report the root cgroup: $OUT" ;;
esac

echo "== daemon loop: due pass, last-pass bookkeeping, pass evidence =="
# The pass runs as soon as the deadline is due, whatever the screen state: the
# daemon is killed by MIUI's freezer and by suspend, not by the panel, and a
# deferred pass is what the field report missed.  A fake zram node and a fake
# panel make the real loop runnable offline.
LOOP="$TMP/loop"
LSTATE="$LOOP/state"
LZRAM="$LOOP/zram0"
mkdir -p "$LSTATE" "$LZRAM"
printf '4096 1000000 2000000 5000000 0 0\n' >"$LZRAM/mm_stat"
: >"$LZRAM/idle"
cat >"$LSTATE/config.env" <<'EOC'
ENABLED='0'
ZRAM_ALGO='lz4kd'
ZRAM_ALGO2='zstd'
ZRAM_ALGO2_PRIO='1'
RECOMP_IDLE='1800'
RECOMP_THRESH='2048'
RECOMP_INTERVAL='60'
EOC
echo 0 >"$LOOP/screen"
MEMCTL_STATE_DIR="$LSTATE" MEMCTL_ZRAM_DEV="$LZRAM" MEMCTL_SCREEN_FILE="$LOOP/screen" \
MEMCTL_NO_ISOLATE=1 MEMCTL_SLEEP_SLICE=1 MEMCTL_FIRST_SLICE=1 \
	sh "$CTL" daemon >"$LOOP/daemon.out" 2>&1 &
_LOOP_SHELL=$!

# wait_grep <file> <pattern> <seconds>
wait_grep() {
	_i=0
	while [ "$_i" -lt "$3" ]; do
		grep -q "$2" "$1" 2>/dev/null && return 0
		sleep 1
		_i=$((_i + 1))
	done
	return 1
}

if wait_grep "$LSTATE/mem_control.log" 'recompression pass done (idle 1800s thresh 2048B,' 60; then
	ok "the loop runs the pass as soon as it is due, even with the screen off"
else
	bad "the pass did not run (log: $(cat "$LSTATE/mem_control.log" 2>/dev/null))"
fi
if grep -q '^pass=ran' "$LSTATE/daemon.heartbeat" 2>/dev/null &&
	grep -q '^compr_delta=' "$LSTATE/daemon.heartbeat" 2>/dev/null; then
	ok "the heartbeat carries the pass evidence (mm_stat deltas)"
else
	bad "the heartbeat is missing the pass evidence: $(cat "$LSTATE/daemon.heartbeat" 2>/dev/null)"
fi
case "$(cat "$LSTATE/mem_control.log" 2>/dev/null)" in
*'reason='*) ok "the pass line names the trigger (reason=...)" ;;
*) bad "the pass line does not name the trigger" ;;
esac
if [ -s "$LSTATE/daemon.lastpass" ]; then
	ok "the last pass time is recorded for the panel"
else
	bad "daemon.lastpass was not written"
fi
if [ -s "$LSTATE/daemon.pid" ]; then
	ok "the running daemon wrote its pid file"
else
	bad "the daemon did not write a pid file"
fi

# The panel reads last_pass_ago_s from status; it has to be a small number right
# after a pass, otherwise the field report repeats ("no idea when it last ran").
OUT=$(MEMCTL_STATE_DIR="$LSTATE" MEMCTL_ZRAM_DEV="$LZRAM" MEMCTL_KICK_DISABLE=1 sh "$CTL" status 2>/dev/null)
if [ -n "$PY" ]; then
	printf '%s' "$OUT" | "$PY" -c '
import json, sys
d = json.load(sys.stdin)["daemon"]
assert d["last_pass_ago_s"] >= 0 and d["last_pass_ago_s"] <= 180, d
assert isinstance(d["asleep_s"], int), d
' >/dev/null 2>&1 && ok "status exposes last_pass_ago_s after a pass" ||
		bad "status is missing a sane last_pass_ago_s: $OUT"
else
	case "$OUT" in
	*'"last_pass_ago_s"'*) ok "status exposes last_pass_ago_s" ;;
	*) bad "status is missing last_pass_ago_s: $OUT" ;;
	esac
fi

_LPID=$(head -n 1 "$LSTATE/daemon.pid" 2>/dev/null)
[ -n "$_LPID" ] && kill "$_LPID" 2>/dev/null
_i=0
while [ -f "$LSTATE/daemon.pid" ] && [ "$_i" -lt 10 ]; do
	sleep 1
	_i=$((_i + 1))
done
if [ -f "$LSTATE/daemon.pid" ]; then
	bad "the daemon left its pid file behind"
	_LP2=$(head -n 1 "$LSTATE/daemon.pid" 2>/dev/null)
	[ -n "$_LP2" ] && kill -9 "$_LP2" 2>/dev/null
	rm -f "$LSTATE/daemon.pid"
else
	ok "the daemon removes its own pid file when it stops"
fi
kill "$_LOOP_SHELL" 2>/dev/null
wait "$_LOOP_SHELL" 2>/dev/null

# ---------------------------------------------------------------------------
# v2.1.7: compression ratio, dual-compression counters, isolation label.
# ---------------------------------------------------------------------------

echo "== bytes_human (v2.1.7 format) =="
run fmt-bytes 0 1023 1024 1048576 104857600 1073741824 5470876
_expect='0 B
1023 B
1 KiB
1 MiB
0.10 GiB
1.00 GiB
5 MiB'
if [ "$OUT" = "$_expect" ]; then
	ok "bytes_human uses the adaptive B/KiB/MiB/GiB bands"
else
	bad "bytes_human format changed: $(printf '%s' "$OUT" | tr '\n' '|')"
fi

echo "== compression ratio fields (v2.1.7) =="
# Every derived number comes from this one mm_stat snapshot, so the ratios
# below are exactly the arithmetic of these three counters.
RRATIO="$TMP/ratio"
RSTATE="$RRATIO/state"
RZ="$RRATIO/zram0"
mkdir -p "$RSTATE" "$RZ"
printf '11431452672 4069749205 4409094144 0 0 0\n' >"$RZ/mm_stat"
: >"$RZ/idle"
OUT=$(MEMCTL_STATE_DIR="$RSTATE" MEMCTL_ZRAM_DEV="$RZ" MEMCTL_KICK_DISABLE=1 \
	sh "$CTL" status 2>"$TMP/stderr")
RC=$?
if [ "$RC" = "0" ] && json_valid "$OUT"; then
	ok "status on a populated zram node is valid JSON"
else
	bad "status on a populated zram node failed (rc=$RC, out=$OUT)"
fi
if [ -n "$PY" ]; then
	printf '%s' "$OUT" | "$PY" -c '
import json, sys
z = json.load(sys.stdin)["zram"]
o, c, m = 11431452672, 4069749205, 4409094144
assert z["ratio"] == round(o / c, 2), z
assert z["mem_ratio"] == round(o / m, 2), z
assert z["overhead_bytes"] == max(0, m - c), z
assert z["saved_bytes"] == max(0, o - m), z
assert z["compr_saved_bytes"] == max(0, o - c), z
' >/dev/null 2>&1 && ok "ratio/mem_ratio/overhead/saved match the mm_stat arithmetic" ||
		bad "the derived ratio fields are wrong: $OUT"
else
	case "$OUT" in
	*'"ratio": 2.81'*'"mem_ratio": 2.59'*) ok "ratio/mem_ratio are derived from mm_stat" ;;
	*) bad "ratio fields are missing: $OUT" ;;
	esac
fi

# A zero denominator must be reported as null, never as a made-up ratio.
printf '1000000 0 0 0 0 0\n' >"$RZ/mm_stat"
OUT=$(MEMCTL_STATE_DIR="$RSTATE" MEMCTL_ZRAM_DEV="$RZ" MEMCTL_KICK_DISABLE=1 \
	sh "$CTL" status 2>/dev/null)
if [ -n "$PY" ]; then
	printf '%s' "$OUT" | "$PY" -c '
import json, sys
z = json.load(sys.stdin)["zram"]
assert z["ratio"] is None, z
assert z["mem_ratio"] is None, z
assert z["saved_bytes"] == 0 and z["overhead_bytes"] == 0, z
' >/dev/null 2>&1 && ok "a zero denominator reports null instead of a ratio" ||
		bad "a zero denominator is not reported as null: $OUT"
else
	case "$OUT" in
	*'"ratio": null'*) ok "a zero denominator reports null" ;;
	*) bad "a zero denominator is not null: $OUT" ;;
	esac
fi
printf '11431452672 4069749205 4409094144 0 0 0\n' >"$RZ/mm_stat"

echo "== recomp counters: only a real pass is counted (v2.1.7) =="
RDIR="$TMP/recomp"
RSTATE="$RDIR/state"
RZ="$RDIR/zram0"
mkdir -p "$RSTATE" "$RZ"
printf '1000000 2000000 5000000 0 0 0\n' >"$RZ/mm_stat"
: >"$RZ/idle"
# The fake kernel rewrites mm_stat between the pass' two reads: 500 kB moved to
# the secondary compressor (-500000 compr, -1000000 mem_used).
cat >"$RDIR/hook.sh" <<'EOH'
#!/bin/sh
printf '1000000 1500000 4000000 0 0 0\n' >"$1"
EOH
cat >"$RSTATE/config.env" <<'EOC'
ENABLED='0'
ZRAM_ALGO='lz4kd'
ZRAM_ALGO2='zstd'
ZRAM_ALGO2_PRIO='1'
RECOMP_IDLE='1800'
RECOMP_THRESH='2048'
RECOMP_INTERVAL='60'
EOC
stats_get() {
	sed -n "s/^$2='\(.*\)'$/\1/p" "$1" 2>/dev/null | tail -n1
}
start_pass_daemon() {
	MEMCTL_STATE_DIR="$RSTATE" MEMCTL_ZRAM_DEV="$RZ" MEMCTL_SCREEN_FILE="$LOOP/screen" \
		MEMCTL_NO_ISOLATE=1 MEMCTL_SLEEP_SLICE=1 MEMCTL_FIRST_SLICE=1 \
		MEMCTL_FAKE_RECOMP_HOOK="$RDIR/hook.sh" \
		MEMCTL_SETTLE_DELAY_S="${MEMCTL_SETTLE_DELAY_S:-90}" \
		sh "$CTL" daemon >>"$RDIR/daemon.out" 2>&1 &
	_RD_WRAP=$!
}
stop_pass_daemon() {
	_rd_pid=$(head -n 1 "$RSTATE/daemon.pid" 2>/dev/null)
	[ -n "$_rd_pid" ] && kill "$_rd_pid" 2>/dev/null
	[ -n "${_RD_WRAP:-}" ] && kill "$_RD_WRAP" 2>/dev/null
	_i=0
	while [ -f "$RSTATE/daemon.pid" ] && [ "$_i" -lt 15 ]; do
		sleep 1
		_i=$((_i + 1))
	done
	if [ -f "$RSTATE/daemon.pid" ]; then
		_rd_pid=$(head -n 1 "$RSTATE/daemon.pid" 2>/dev/null)
		[ -n "$_rd_pid" ] && kill -9 "$_rd_pid" 2>/dev/null
		rm -f "$RSTATE/daemon.pid"
	fi
}

start_pass_daemon
wait_grep "$RSTATE/mem_control.log" 'recompression pass done' 90
_RST="$RSTATE/recomp_stats"
if [ -f "$_RST" ]; then
	ok "a real pass writes the recomp stats file"
else
	bad "the pass did not write recomp_stats: $(cat "$RSTATE/mem_control.log" 2>/dev/null)"
fi
[ "$(stats_get "$_RST" passes)" = "1" ] && ok "the pass counter starts at 1" ||
	bad "passes=$(stats_get "$_RST" passes)"
[ "$(stats_get "$_RST" effective_passes)" = "1" ] && ok "a pass that lowered mem_used is an effective round" ||
	bad "effective_passes=$(stats_get "$_RST" effective_passes)"
[ "$(stats_get "$_RST" effective_saved_mem_bytes)" = "1000000" ] &&
	ok "the effective saving is stored as a positive magnitude" ||
	bad "effective_saved_mem_bytes=$(stats_get "$_RST" effective_saved_mem_bytes)"
[ "$(stats_get "$_RST" effective_saved_compr_bytes)" = "500000" ] &&
	ok "the effective compressed saving is stored as a magnitude" ||
	bad "effective_saved_compr_bytes=$(stats_get "$_RST" effective_saved_compr_bytes)"
[ "$(stats_get "$_RST" last_delta_mem)" = "-1000000" ] &&
	ok "the raw delta keeps the kernel sign" ||
	bad "last_delta_mem=$(stats_get "$_RST" last_delta_mem)"
case "$(stats_get "$_RST" last_reason)" in
initial | deadline | deferred | resume) ok "the pass records its trigger token" ;;
*) bad "last_reason=$(stats_get "$_RST" last_reason)" ;;
esac
if [ -n "$(ls "$RSTATE"/recomp_stats.tmp.* 2>/dev/null)" ]; then
	bad "the stats update left a temp file behind"
else
	ok "the stats file is replaced atomically (no temp file left)"
fi
stop_pass_daemon

echo "== v2.1.8 settle sample (the pass-end reading under-reports) =="
# The pass-end sample says +22.5 MB while the real saving shows up later,
# once zsmalloc frees the old class pages.  Arm a second sample 1 s later and
# make the mm_stat read smaller in between: it has to be recorded, not folded
# into the pass counters.
printf '11431452672 4000000000 3000000000 0 0 0\n' >"$RZ/mm_stat"
MEMCTL_SETTLE_DELAY_S=1 start_pass_daemon
_i=0
while [ "$_i" -lt 60 ]; do
	_sdb=$(stats_get "$_RST" settle_due_bt)
	[ -n "$_sdb" ] && [ "$_sdb" != "0" ] && break
	sleep 1
	_i=$((_i + 1))
done
# keep the post-pass value low until the daemon picks it up (1 s slice)
_i=0
while [ "$_i" -lt 30 ]; do
	printf '11431452672 3900000000 3000000 0 0 777 0 12000 15000000\n' >"$RZ/mm_stat"
	grep -q 'settle sample' "$RSTATE/mem_control.log" 2>/dev/null && break
	sleep 1
	_i=$((_i + 1))
done
[ "$(stats_get "$_RST" settle_passes)" = "1" ] &&
	ok "the settle sample runs once after the pass" ||
	bad "settle_passes=$(stats_get "$_RST" settle_passes)"
[ "$(stats_get "$_RST" last_settle_mem_bytes)" = "-1000000" ] &&
	ok "the settle delta keeps the signed mem_used_total difference" ||
	bad "last_settle_mem_bytes=$(stats_get "$_RST" last_settle_mem_bytes)"
[ "$(stats_get "$_RST" settle_due_bt)" = "0" ] &&
	ok "the settle pending marker is cleared after the sample" ||
	bad "settle_due_bt=$(stats_get "$_RST" settle_due_bt)"
[ "$(stats_get "$_RST" settle_saved_mem_bytes)" = "1000000" ] &&
	ok "a negative settle delta is accumulated as a positive saving" ||
	bad "settle_saved_mem_bytes=$(stats_get "$_RST" settle_saved_mem_bytes)"
[ "$(stats_get "$_RST" last_settle_same_pages)" = "777" ] &&
	ok "the settle sample records the same-page delta" ||
	bad "last_settle_same_pages=$(stats_get "$_RST" last_settle_same_pages)"
[ "$(stats_get "$_RST" last_settle_huge_pages)" = "12000" ] &&
	ok "the settle sample records the huge-page delta" ||
	bad "last_settle_huge_pages=$(stats_get "$_RST" last_settle_huge_pages)"
[ "$(stats_get "$_RST" last_settle_huge_compr_bytes)" = "15000000" ] &&
	ok "the settle sample records the huge compressed-size delta" ||
	bad "last_settle_huge_compr_bytes=$(stats_get "$_RST" last_settle_huge_compr_bytes)"
[ "$(stats_get "$_RST" passes)" = "2" ] &&
	ok "the settle sample does not count as a pass" ||
	bad "passes after settle=$(stats_get "$_RST" passes)"
stop_pass_daemon

# A second process has to keep counting from the stored file: counters are
# monotonic and survive a daemon restart.
printf '1000000 2000000 5000000 0 0 0\n' >"$RZ/mm_stat"
start_pass_daemon
_i=0
while [ "$_i" -lt 120 ]; do
	_p3=$(stats_get "$_RST" passes)
	[ -n "$_p3" ] && [ "$_p3" -ge 3 ] && break
	sleep 1
	_i=$((_i + 1))
done
[ "$(stats_get "$_RST" passes)" = "3" ] && ok "the pass counter survives a daemon restart (monotonic)" ||
	bad "passes after restart=$(stats_get "$_RST" passes)"
[ "$(stats_get "$_RST" effective_saved_mem_bytes)" = "2000000" ] &&
	ok "the effective savings accumulate across restarts" ||
	bad "effective_saved_mem_bytes after restart=$(stats_get "$_RST" effective_saved_mem_bytes)"
[ "$(stats_get "$_RST" effective_saved_compr_bytes)" = "1000000" ] &&
	ok "the compressed savings accumulate across restarts" ||
	bad "effective_saved_compr_bytes after restart=$(stats_get "$_RST" effective_saved_compr_bytes)"

# The panel reads one status call; the recomp schema is frozen, the v2.1.6
# field names must be gone so no reader mixes the two calibers.
OUT=$(MEMCTL_STATE_DIR="$RSTATE" MEMCTL_ZRAM_DEV="$RZ" MEMCTL_KICK_DISABLE=1 \
	sh "$CTL" status 2>/dev/null)
if [ -n "$PY" ]; then
	printf '%s' "$OUT" | "$PY" -c '
import json, sys
d = json.load(sys.stdin)
z = d["zram"]
rc = z["recomp"]
want = {"secondary", "prio", "idle", "thresh", "interval", "passes",
        "effective_passes", "effective_saved_compr_bytes",
        "effective_saved_mem_bytes", "last_delta_orig", "last_delta_compr",
        "last_delta_mem", "last_net_bytes", "last_pass_ago_s",
        "last_asleep_s", "last_dur_s", "last_reason"}
assert want <= set(rc), sorted(want - set(rc))
assert "last_net_compr_bytes" not in rc, rc
assert "saved_compr_bytes" not in rc, rc
assert "saved_mem_bytes" not in rc, rc
assert rc["passes"] == 3 and rc["effective_passes"] == 2, rc
assert rc["settle_passes"] == 1, rc
assert rc["last_settle_mem_bytes"] == -1000000, rc
assert rc["settle_saved_mem_bytes"] == 1000000, rc
assert rc["last_settle_after_s"] >= 0, rc
assert rc["last_settle_same_pages"] == 777, rc
assert rc["last_settle_huge_pages"] == 12000, rc
assert rc["last_settle_huge_compr_bytes"] == 15000000, rc
assert rc["settle_pending"] in (0, 1), rc
assert rc["effective_saved_mem_bytes"] == 2000000, rc
assert rc["effective_saved_compr_bytes"] == 1000000, rc
assert rc["last_delta_mem"] == -1000000 and rc["last_net_bytes"] == -1000000, rc
assert rc["last_delta_compr"] == -500000 and rc["last_delta_orig"] == 0, rc
assert rc["last_pass_ago_s"] >= 0, rc
assert isinstance(rc["last_asleep_s"], int) and rc["last_dur_s"] >= 0, rc
assert rc["last_reason"] in ("initial", "deadline", "deferred", "resume"), rc
assert z["ratio"] == 0.67 and z["mem_ratio"] == 0.25, z
' >/dev/null 2>&1 &&
		ok "status zram.recomp has the frozen v2.1.7 schema and values" ||
		bad "status zram.recomp schema/values are wrong: $OUT"
else
	case "$OUT" in
	*'"effective_passes"'*'"last_net_bytes"'*'"last_reason"'*) ok "status zram.recomp exists" ;;
	*) bad "status is missing zram.recomp: $OUT" ;;
	esac
fi
stop_pass_daemon

# A daemon that never attempts a pass must not touch the counters (no
# secondary compressor configured -> the loop refuses to start).
SDIR="$TMP/skip"
SSTATE="$SDIR/state"
SZ="$SDIR/zram0"
mkdir -p "$SSTATE" "$SZ"
printf '1000000 2000000 5000000 0 0 0\n' >"$SZ/mm_stat"
: >"$SZ/idle"
cat >"$SSTATE/config.env" <<'EOC'
ENABLED='0'
ZRAM_ALGO='lz4kd'
ZRAM_ALGO2=''
RECOMP_IDLE='1800'
RECOMP_THRESH='2048'
RECOMP_INTERVAL='60'
EOC
MEMCTL_STATE_DIR="$SSTATE" MEMCTL_ZRAM_DEV="$SZ" MEMCTL_SCREEN_FILE="$LOOP/screen" \
	MEMCTL_NO_ISOLATE=1 MEMCTL_SLEEP_SLICE=1 MEMCTL_FIRST_SLICE=1 \
	sh "$CTL" daemon >"$SDIR/out" 2>&1
if [ ! -f "$SSTATE/recomp_stats" ]; then
	ok "a skipped daemon (no secondary compressor) records no pass"
else
	bad "a skipped daemon still wrote recomp_stats: $(cat "$SSTATE/recomp_stats" 2>/dev/null)"
fi
case "$(cat "$SSTATE/mem_control.log" 2>/dev/null)" in
*'nothing to do'*) ok "the skip is explained in the log" ;;
*) bad "the skip is not explained: $(cat "$SSTATE/mem_control.log" 2>/dev/null)" ;;
esac

echo "== cgroup isolation label: (already) vs (warn) =="
# A daemon that starts already at the root cgroup is healthy: v2.1.6 logged
# cgroup=/(warn) here because "no change" fell into the generic branch.
ISOD="$TMP/iso"
mkdir -p "$ISOD/tree" "$ISOD/state" "$ISOD/zram0"
printf '0::/\n' >"$ISOD/pid.cgroup"
: >"$ISOD/tree/cgroup.procs"
printf '1000000 2000000 5000000 0 0 0\n' >"$ISOD/zram0/mm_stat"
: >"$ISOD/zram0/idle"
cp "$RSTATE/config.env" "$ISOD/state/config.env"
MEMCTL_STATE_DIR="$ISOD/state" MEMCTL_ZRAM_DEV="$ISOD/zram0" MEMCTL_SCREEN_FILE="$LOOP/screen" \
	MEMCTL_CGROUP_FILE="$ISOD/pid.cgroup" MEMCTL_CGROUP_ROOT="$ISOD/tree" \
	MEMCTL_SLEEP_SLICE=1 MEMCTL_FIRST_SLICE=1 \
	sh "$CTL" daemon >"$ISOD/out" 2>&1 &
_ISO_WRAP=$!
wait_grep "$ISOD/state/mem_control.log" 'daemon: isolation:' 60
if grep -q 'cgroup=/(already)' "$ISOD/state/mem_control.log" 2>/dev/null; then
	ok "a daemon started at the root cgroup logs cgroup=/(already)"
else
	bad "the (already) label is missing: $(cat "$ISOD/state/mem_control.log" 2>/dev/null)"
fi
if grep -q '(warn)' "$ISOD/state/mem_control.log" 2>/dev/null; then
	bad "a healthy daemon still logs (warn)"
else
	ok "a healthy daemon does not log (warn)"
fi
if grep -q 'daemon: cgroup before=/ after=/ (no change)' "$ISOD/state/mem_control.log" 2>/dev/null; then
	ok "the fixed judgement line stays byte-identical"
else
	bad "the fixed judgement line changed: $(cat "$ISOD/state/mem_control.log" 2>/dev/null)"
fi
_i=0
while [ -f "$ISOD/state/daemon.pid" ] && [ "$_i" -lt 10 ]; do
	_iso_pid=$(head -n 1 "$ISOD/state/daemon.pid" 2>/dev/null)
	[ -n "$_iso_pid" ] && kill "$_iso_pid" 2>/dev/null
	sleep 1
	_i=$((_i + 1))
done
kill "$_ISO_WRAP" 2>/dev/null
[ -f "$ISOD/state/daemon.pid" ] && rm -f "$ISOD/state/daemon.pid"

# A real failure keeps (warn): the root cgroup and every ancestor are
# unwritable, so the daemon cannot leave /apps/uid_5.
ISOD2="$TMP/iso2"
mkdir -p "$ISOD2/tree" "$ISOD2/state" "$ISOD2/zram0"
printf '0::/apps/uid_5\n' >"$ISOD2/pid.cgroup"
printf '1000000 2000000 5000000 0 0 0\n' >"$ISOD2/zram0/mm_stat"
: >"$ISOD2/zram0/idle"
cp "$RSTATE/config.env" "$ISOD2/state/config.env"
MEMCTL_STATE_DIR="$ISOD2/state" MEMCTL_ZRAM_DEV="$ISOD2/zram0" MEMCTL_SCREEN_FILE="$LOOP/screen" \
	MEMCTL_CGROUP_FILE="$ISOD2/pid.cgroup" MEMCTL_CGROUP_ROOT="$ISOD2/tree" \
	MEMCTL_SLEEP_SLICE=1 MEMCTL_FIRST_SLICE=1 \
	sh "$CTL" daemon >"$ISOD2/out" 2>&1 &
_ISO_WRAP2=$!
wait_grep "$ISOD2/state/mem_control.log" 'daemon: isolation:' 60
if grep -q 'cgroup=/apps/uid_5(warn)' "$ISOD2/state/mem_control.log" 2>/dev/null; then
	ok "a real cgroup failure keeps the (warn) label"
else
	bad "(warn) is missing on a failed move: $(cat "$ISOD2/state/mem_control.log" 2>/dev/null)"
fi
_i=0
while [ -f "$ISOD2/state/daemon.pid" ] && [ "$_i" -lt 10 ]; do
	_iso2_pid=$(head -n 1 "$ISOD2/state/daemon.pid" 2>/dev/null)
	[ -n "$_iso2_pid" ] && kill "$_iso2_pid" 2>/dev/null
	sleep 1
	_i=$((_i + 1))
done
kill "$_ISO_WRAP2" 2>/dev/null
[ -f "$ISOD2/state/daemon.pid" ] && rm -f "$ISOD2/state/daemon.pid"

echo "== WebUI render (headless, v2.1.7) =="
if command -v node >/dev/null 2>&1 && [ -f "$ROOT/scripts/mem_control_ui_test.js" ]; then
	printf '11431452672 4069749205 4409094144 0 0 0\n' >"$RZ/mm_stat"
	OUT=$(MEMCTL_STATE_DIR="$RSTATE" MEMCTL_ZRAM_DEV="$RZ" MEMCTL_KICK_DISABLE=1 \
		sh "$CTL" status 2>/dev/null)
	printf '%s\n' "$OUT" >"$TMP/ui-status.json"
	printf '{}\n' >"$TMP/ui-empty.json"
	if node "$ROOT/scripts/mem_control_ui_test.js" \
		"$ROOT/modules/mem-control/webroot/index.html" \
		"$TMP/ui-status.json" "$TMP/ui-empty.json" >"$TMP/ui.out" 2>&1; then
		ok "the page renders a real status and an empty status without NaN/undefined"
	else
		bad "the headless UI render failed: $(cat "$TMP/ui.out" 2>/dev/null)"
	fi
else
	echo "skip - the WebUI render test needs node"
fi

echo
echo "selftest: $PASS passed, $FAIL failed"
[ "$FAIL" = "0" ]
