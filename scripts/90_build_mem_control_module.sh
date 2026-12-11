#!/usr/bin/env bash
# Build the installable KernelSU zip of the mem-control module.
#
# This does not touch the kernel build: it only packs the module directory
# into artifacts/.  The script is safe to run on a checkout without any
# toolchain.
#
#   ./scripts/90_build_mem_control_module.sh
#
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="$(cd "${here}/.." && pwd)"

src="${here}/../modules/mem-control"
out="${here}/../artifacts/mem_control-v2.1.7.zip"

log() { echo "==> $*"; }
die() { echo "::error::$*" >&2; exit 1; }

[ -d "$src" ] || die "module directory not found: $src"

# A syntax error in a module script would only show up as a broken boot, so
# check every shell script before packing it.
for sh in "$src"/*.sh "$src"/bin/*.sh; do
	[ -f "$sh" ] || continue
	sh -n "$sh" || die "shell syntax error in $sh"
	log "syntax ok: ${sh#"$root"/}"
done

py=""
for cand in python3 python; do
	if command -v "$cand" >/dev/null 2>&1; then
		py="$cand"
		break
	fi
done
[ -n "$py" ] || die "no python3/python found"

"$py" "${here}/build_mem_control_zip.py" --src "$src" --out "$out"

log "module zip ready: $out"
