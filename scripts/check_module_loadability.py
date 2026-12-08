#!/usr/bin/env python3
"""Can the OEM modules of the device be loaded on our kernel?

For every .ko of the OEM directory:

  1. does it carry a __versions section?
     Without it the loader compares the WHOLE vermagic string, so the
     release part ("6.6.57-...") has to match the running kernel exactly.
  2. are all its undefined symbols resolvable?
     By the kernel itself, or by another OEM module that does load.

The second question is answered with a fixpoint: a module that cannot be
loaded cannot provide symbols either.

usage: check_module_loadability.py <module dir> [symvers ...]
"""
import os
import re
import subprocess
import sys
from collections import defaultdict

MODDIR = sys.argv[1] if len(sys.argv) > 1 else "/mnt/e/Develop/Github/kernel_xiaomi_dada_gki/.tmp_modules"
SYMFILES = sys.argv[2:] or [
    "/root/gki-work/out/vmlinux.symvers",
    "/root/gki-work/out/Module.symvers",
]
# the vermagic of the kernel we build
KERNEL_VERMAGIC = "6.6.118-android15-8-4k SMP preempt mod_unload modversions aarch64"

VMAGIC_RE = re.compile(rb"vermagic=([0-9A-Za-z\.\-\_ ]+?)\x00")


def run(args, path):
    return subprocess.run(args + [path], capture_output=True, text=True).stdout


def symbols(path):
    """(undefined, exported) symbols of a .ko, taken from its symbol table."""
    undef = set()
    exported = set()
    for line in run(["readelf", "-sW"], path).splitlines():
        parts = line.split()
        if len(parts) < 8 or not parts[0].endswith(":"):
            continue
        typ, bind, ndx, name = parts[3], parts[4], parts[6], parts[7]
        if typ in ("SECTION", "FILE", "TLS"):
            continue
        name = name.split("@")[0]
        if ndx == "UND":
            undef.add(name)
        elif bind in ("GLOBAL", "WEAK"):
            exported.add(name)
    return undef, exported


# ---------------------------------------------------------------- kernel exports
kernel_exports = set()
for path in SYMFILES:
    if not os.path.exists(path):
        continue
    with open(path, encoding="utf-8", errors="replace") as fh:
        for line in fh:
            parts = line.split()
            if len(parts) >= 2:
                kernel_exports.add(parts[1])
print(f"kernel exports        : {len(kernel_exports)} symbols")

# ---------------------------------------------------------------- module scan
modules = {}
for root, _dirs, files in os.walk(MODDIR):
    for fn in files:
        if not fn.endswith(".ko"):
            continue
        path = os.path.join(root, fn)
        secs = run(["readelf", "-S", "-W"], path)
        has_versions = "__versions" in secs
        with open(path, "rb") as fh:
            data = fh.read()
        m = VMAGIC_RE.search(data)
        vm = m.group(1).decode("ascii", "replace").strip() if m else None
        undef, exported = symbols(path)
        modules[fn] = {
            "versions": has_versions,
            "vermagic": vm,
            "undef": undef,
            "export": exported,
        }

print(f"OEM modules           : {len(modules)}")
print(f"total imported symbols: {len(set().union(*[d['undef'] for d in modules.values()]))}")
nover = [n for n, d in modules.items() if not d["versions"]]
print(f"without __versions    : {len(nover)}")


# --------------------------------------------------------------- fixpoint
def vermagic_ok(d):
    if d["versions"]:
        return True, "release skipped (the module has __versions)"
    if d["vermagic"] is None:
        return False, "no vermagic at all"
    if d["vermagic"].split() == KERNEL_VERMAGIC.split():
        return True, "exact match"
    return False, f"vermagic '{d['vermagic']}' != kernel '{KERNEL_VERMAGIC}'"


loadable = {}
missing_map = {}
changed = True
while changed:
    changed = False
    for name, d in modules.items():
        if name in loadable:
            continue
        ok, _why = vermagic_ok(d)
        if not ok:
            continue
        provided = set()
        for other in loadable:
            provided |= loadable[other]
        missing = d["undef"] - kernel_exports - provided
        if missing:
            missing_map[name] = missing
            continue
        loadable[name] = d["export"]
        changed = True

print(f"loadable on our kernel: {len(loadable)} / {len(modules)}")
print()
reasons = defaultdict(list)
for name, d in modules.items():
    if name in loadable:
        continue
    ok, why = vermagic_ok(d)
    if not ok:
        reasons["vermagic"].append((name, why))
    else:
        reasons["symbols"].append((name, sorted(missing_map.get(name, []))[:8]))

print(f"refused by the vermagic check : {len(reasons['vermagic'])}")
print(f"refused by missing symbols    : {len(reasons['symbols'])}")
print()
print("--- vermagic refusals ---")
for n, why in reasons["vermagic"]:
    print(f"  {n}: {why}")
print()
print("--- missing symbol refusals (up to 30) ---")
for n, syms in reasons["symbols"][:30]:
    print(f"  {n}: {', '.join(syms)}")
print()
critical = ["msm_drm.ko", "xiaomi_touch.ko", "qcom-hv-haptics.ko", "swr_haptics_dlkm.ko",
            "cnss2.ko", "icnss2.ko", "adsp_loader_dlkm.ko", "mca_parse_dts.ko",
            "mca_qcom_smem.ko", "mca_hwid.ko", "mca_charge_mievent.ko", "dump_display.ko",
            "mac80211.ko", "pci-msm-drv.ko", "frpc-adsprpc.ko"]
print("--- the critical modules ---")
for c in critical:
    if c not in modules:
        print(f"  {c:28s} (not in this module set)")
        continue
    if c in loadable:
        print(f"  {c:28s} LOADABLE")
    else:
        why = [w for n, w in reasons["vermagic"] if n == c]
        why = why[0] if why else ", ".join(sorted(missing_map.get(c, []))[:8])
        print(f"  {c:28s} REFUSED | {why}")
