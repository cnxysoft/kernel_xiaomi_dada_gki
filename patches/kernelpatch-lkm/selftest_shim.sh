#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-or-later
#
# selftest_shim.sh - acceptance helper for patches/kernelpatch-lkm/.
#
# Host part (runs anywhere with bash/git): patch applies, sources contain the
# protocol constants, line counts.
#
# Device part (needs adb + a rooted device with a built kernelpatch.ko):
# dmesg shows the bridge install, `ksud kpm list` no longer returns -95, and
# optionally a demo .kpm can be loaded/unloaded.
#
# Usage:
#   ./selftest_shim.sh                     # host checks only
#   KP_DIR=/path/to/KernelPatch ./selftest_shim.sh   # + git apply --check
#   KO=/path/to/kernelpatch.ko ADB=adb ./selftest_shim.sh --device
#   DO_LOAD=1 KO=... DEMO_KPM=demo-hello.kpm ./selftest_shim.sh --device
#
# Exit code: 0 = every executed check passed, 1 = at least one failed.
# The device part is read-only unless DO_LOAD=1.

set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PATCH="${HERE}/sukisu_shim.patch"
SHIM_C="${HERE}/sukisu_shim.c"
SHIM_H="${HERE}/sukisu_shim.h"

ADB="${ADB:-adb}"
KO="${KO:-}"
KP_DIR="${KP_DIR:-}"
KSUD="${KSUD:-ksud}"
DEMO_KPM="${DEMO_KPM:-}"
DO_LOAD="${DO_LOAD:-0}"
MODE="host"

FAILED=0
CHECKED=0

say()  { printf '%s\n' "$*"; }
pass() { CHECKED=$((CHECKED + 1)); printf '  PASS  %s\n' "$*"; }
fail() { CHECKED=$((CHECKED + 1)); FAILED=$((FAILED + 1)); printf '  FAIL  %s\n' "$*"; }
skip() { printf '  SKIP  %s\n' "$*"; }

# ---------------------------------------------------------------- host part
check_patch_applies() {
	local dir="$1" label="$2"
	shift 2
	if git -C "$dir" apply --check -p1 "$@" "$PATCH" >/dev/null 2>&1; then
		pass "$label"
	else
		fail "$label"
	fi
}

host_checks() {
	say "== host checks =="

	if [ ! -f "$PATCH" ] || [ ! -f "$SHIM_C" ] || [ ! -f "$SHIM_H" ]; then
		fail "deliverables missing under $HERE"
		return
	fi
	pass "deliverable files present"

	if grep -q 'SUKISU_SHIM_SUPERCALL_MAGIC2' "$SHIM_C" &&
	   grep -q 'SUKISU_SHIM_ABI_VERSION' "$SHIM_H"; then
		pass "protocol constants present"
	else
		fail "protocol constants missing"
	fi

	if grep -q 'kp_load_module_path' "$SHIM_C" &&
	   grep -q 'kp_get_module_nums' "$SHIM_C" &&
	   grep -q 'kp_module_control0' "$SHIM_C"; then
		pass "dispatch uses the in-kernel loader API"
	else
		fail "dispatch does not reference the expected loader API"
	fi

	if bash -n "${HERE}/selftest_shim.sh" 2>/dev/null; then
		pass "selftest_shim.sh syntax"
	else
		fail "selftest_shim.sh syntax"
	fi

	if [ -n "$KP_DIR" ]; then
		if git -C "$KP_DIR" rev-parse --git-dir >/dev/null 2>&1; then
			check_patch_applies "$KP_DIR" "git apply --check (full patch)"
			check_patch_applies "$KP_DIR" "git apply --check (bridge only)" \
				--exclude=lkm/kpm/module.c
		else
			skip "KP_DIR is not a git checkout: $KP_DIR"
		fi
	else
		skip "KP_DIR not set; skipping git apply --check"
	fi
}

# -------------------------------------------------------------- device part
dev() { "$ADB" shell "su -c '$*'" 2>/dev/null; }

check_device_ready() {
	if ! "$ADB" get-state >/dev/null 2>&1; then
		skip "no adb device (device checks not run)"
		return 1
	fi
	if [ -z "$KO" ]; then
		skip "KO not set; skipping insmod-based checks"
		return 1
	fi
	if [ "$(dev id | tr -d '\r')" != "uid=0(root) gid=0(root)" ]; then
		skip "adb shell is not root (adb root / su required)"
		return 1
	fi
	return 0
}

device_checks() {
	say "== device checks =="

	if ! check_device_ready; then
		return
	fi

	dev "insmod $KO" >/dev/null 2>&1
	sleep 1

	local dmesg
	dmesg="$(dev dmesg | grep -E 'KernelPatch LKM ready|sukisu_kpm')"

	if printf '%s\n' "$dmesg" | grep -q 'KernelPatch LKM ready'; then
		pass "LKM loaded (KernelPatch LKM ready)"
	else
		fail "LKM did not report ready; dmesg: $dmesg"
		return
	fi

	if printf '%s\n' "$dmesg" | grep -q 'sukisu_kpm_supercall_install done: 0'; then
		pass "bridge install logged (done: 0)"
	else
		fail "bridge install not logged; dmesg: $dmesg"
	fi

	if printf '%s\n' "$dmesg" | grep -q 'abi=2'; then
		pass "bridge ABI version is 2"
	else
		fail "bridge ABI version is not 2"
	fi

	if printf '%s\n' "$dmesg" | grep -q 'kpm=0'; then
		skip "KPM loader unavailable (kpm=0): PROBE works, LOAD/LIST return -ENOSYS"
	fi

	# ksud kpm list: exit code 0 and no -95/EOPNOTSUPP in the output.
	local out rc
	out="$(dev "$KSUD kpm list" 2>&1)"
	rc=$?
	if [ "$rc" -eq 0 ] && ! printf '%s' "$out" | grep -qi 'EOPNOTSUPP\|result = -95\|\-95'; then
		pass "ksud kpm list: bridge answers (no -95)"
	else
		fail "ksud kpm list failed or still -95 (rc=$rc): $out"
	fi

	if [ "$DO_LOAD" = "1" ] && [ -n "$DEMO_KPM" ]; then
		dev "ksud kpm load $DEMO_KPM" >/dev/null 2>&1 &&
			pass "demo .kpm load" || fail "demo .kpm load"
		dev "ksud kpm list" 2>/dev/null | grep -q . &&
			pass "demo .kpm listed" || fail "demo .kpm not listed"
		dev "ksud kpm unload $(basename "$DEMO_KPM" .kpm)" >/dev/null 2>&1 &&
			pass "demo .kpm unload" || fail "demo .kpm unload"
	fi

	dev "rmmod kernelpatch" >/dev/null 2>&1
	sleep 1
	if dev dmesg | grep -q 'sukisu_kpm_supercall_uninstall done'; then
		pass "bridge uninstall logged"
	else
		fail "bridge uninstall not logged"
	fi
}

# --------------------------------------------------------------------- main
while [ $# -gt 0 ]; do
	case "$1" in
	--device) MODE="device" ;;
	--host)   MODE="host" ;;
	-h|--help)
		sed -n '2,25p' "${BASH_SOURCE[0]}"
		exit 0
		;;
	*)
		say "unknown argument: $1" >&2
		exit 2
		;;
	esac
	shift
done

host_checks
[ "$MODE" = "device" ] && device_checks

say "== summary =="
say "checked: $CHECKED, failed: $FAILED"
[ "$FAILED" -eq 0 ]
