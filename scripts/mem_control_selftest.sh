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

# A lock held by a live memctl-like process must be refused.
sh -c 'sleep 30' memctl.sh >/dev/null 2>&1 &
_holder=$!
mkdir -p "$STATE/lock"
printf '%s\n%s\n' "$_holder" "$(cat /proc/sys/kernel/random/boot_id 2>/dev/null || echo unknown)" >"$STATE/lock/owner"
check_fail "a live lock refuses a second command" "another memctl" cfg-set recomp_thresh 4096
kill "$_holder" 2>/dev/null
wait "$_holder" 2>/dev/null
rm -rf "$STATE/lock"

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

echo
echo "selftest: $PASS passed, $FAIL failed"
[ "$FAIL" = "0" ]
