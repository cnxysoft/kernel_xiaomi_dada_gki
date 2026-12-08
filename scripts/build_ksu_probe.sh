#!/usr/bin/env bash
# Build the KernelSU supercall probe for the device.
#
# The probe is a freestanding aarch64 binary: no libc, no linker script,
# only svc #0.  Any clang with an aarch64 target can build it; by default
# the toolchain that the CI downloads is used.
#
#   ./scripts/build_ksu_probe.sh [output]
#
# Then push it to the device and run it as root:
#   adb push <output> /data/local/tmp/ksu_probe
#   adb shell su -c 'chmod 755 /data/local/tmp/ksu_probe'
#   adb shell su -c '/data/local/tmp/ksu_probe'
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OUT="${1:-${HERE}/../ksu_probe}"

CLANG="${CLANG:-}"
if [ -z "${CLANG}" ]; then
	for c in "${WORK:-/home/runner/gki-work}/clang/bin/clang" \
		"${HOME}/gki-work/clang/bin/clang" \
		"/root/gki-work/clang/bin/clang" \
		"$(command -v clang || true)"; do
		if [ -n "${c}" ] && [ -x "${c}" ]; then
			CLANG="${c}"
			break
		fi
	done
fi
[ -n "${CLANG}" ] || { echo "no clang found; set CLANG=/path/to/clang" >&2; exit 1; }

echo "using ${CLANG}"
"${CLANG}" --target=aarch64-linux-android -O2 -fno-stack-protector \
	-ffreestanding -nostdlib -static -fuse-ld=lld \
	"${HERE}/ksu_supercall_probe.c" -o "${OUT}"

echo "built ${OUT}"
file "${OUT}" 2>/dev/null || true
