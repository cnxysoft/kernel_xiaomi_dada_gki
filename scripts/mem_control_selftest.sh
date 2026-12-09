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

echo
echo "selftest: $PASS passed, $FAIL failed"
[ "$FAIL" = "0" ]
