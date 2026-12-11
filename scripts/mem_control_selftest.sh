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

echo "== daemon loop: screen gate, pending catch-up, pass evidence =="
# A fake zram node (plain files) plus a fake panel let the real loop run in the
# sandbox: the first slice is forced to pass with the screen off, which has to
# turn into pending=1 and a "pass deferred" line, and switching the panel on
# has to run the owed pass within one slice.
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

if wait_grep "$LSTATE/mem_control.log" 'pass deferred' 40; then
	ok "the loop defers a pass while the screen is off"
else
	bad "the loop did not defer the pass (log: $(cat "$LSTATE/mem_control.log" 2>/dev/null))"
fi
if wait_grep "$LSTATE/daemon.heartbeat" 'pending=1' 40; then
	ok "the deferred pass is remembered in the heartbeat"
else
	bad "the heartbeat does not report pending=1: $(cat "$LSTATE/daemon.heartbeat" 2>/dev/null)"
fi

echo 1 >"$LOOP/screen"
if wait_grep "$LSTATE/mem_control.log" 'pass ran' 40; then
	ok "the owed pass runs once the screen comes back on"
else
	bad "the catch-up pass did not run (log: $(cat "$LSTATE/mem_control.log" 2>/dev/null))"
fi
case "$(cat "$LSTATE/mem_control.log" 2>/dev/null)" in
*'reason=pending'*) ok "the catch-up pass is attributed to pending" ;;
*) bad "the catch-up pass is not attributed to pending" ;;
esac
if grep -q '^pass=ran' "$LSTATE/daemon.heartbeat" 2>/dev/null &&
	grep -q '^compr_delta=' "$LSTATE/daemon.heartbeat" 2>/dev/null; then
	ok "the heartbeat carries the pass evidence (mm_stat deltas)"
else
	bad "the heartbeat is missing the pass evidence: $(cat "$LSTATE/daemon.heartbeat" 2>/dev/null)"
fi
if [ -s "$LSTATE/daemon.pid" ]; then
	ok "the running daemon wrote its pid file"
else
	bad "the daemon did not write a pid file"
fi

_LPID=$(head -n 1 "$LSTATE/daemon.pid" 2>/dev/null)
[ -n "$_LPID" ] && kill "$_LPID" 2>/dev/null
_i=0
while [ -f "$LSTATE/daemon.pid" ] && [ "$_i" -lt 10 ]; do
	sleep 1
	_i=$((_i + 1))
done
[ -f "$LSTATE/daemon.pid" ] && bad "the daemon left its pid file behind" ||
	ok "the daemon removes its own pid file when it stops"
kill "$_LOOP_SHELL" 2>/dev/null
wait "$_LOOP_SHELL" 2>/dev/null

echo
echo "selftest: $PASS passed, $FAIL failed"
[ "$FAIL" = "0" ]
