#!/usr/bin/env python3
"""Build the kpm_host Magisk/KernelSU module zip.

The KernelPatch KPM host module is a kernel module that the SukiSU-Nova manager
ships inside its APK (assets/kpm/modules/kpm-<kmi>.ko).  This script takes it
out of that APK, sanity checks it, and packs it together with modules/kpm-host
into an installable zip.

Usage:
    python scripts/build_kpm_host_module.py --apk path/to/SukiSU_Nova.apk
    python scripts/build_kpm_host_module.py --ko path/to/kpm-android15-6.6.ko
    python scripts/build_kpm_host_module.py --apk ... --kmi android15-6.6 --out artifacts/kpm_host-v1.0.0.zip
"""

from __future__ import annotations

import argparse
import hashlib
import re
import struct
import sys
import zipfile
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
MODULE_DIR = REPO / "modules" / "kpm-host"
TEXT_SUFFIXES = {".sh", ".prop", ".txt", ".md"}


def read_version(module_dir: Path) -> str:
    text = (module_dir / "module.prop").read_text(encoding="utf-8")
    m = re.search(r"^version=(.+)$", text, re.MULTILINE)
    if not m:
        raise SystemExit("module.prop has no version= line")
    return m.group(1).strip()


def extract_ko_from_apk(apk: Path, kmi: str) -> bytes:
    want = f"assets/kpm/modules/kpm-{kmi}.ko"
    with zipfile.ZipFile(apk) as z:
        names = z.namelist()
        if want not in names:
            available = sorted(n for n in names if n.startswith("assets/kpm/modules/"))
            raise SystemExit(f"{want} is not in {apk}\navailable: {available}")
        return z.read(want)


def describe_ko(blob: bytes) -> dict:
    """Read the few ELF/.modinfo fields we care about without extra deps."""
    if blob[:4] != b"\x7fELF":
        raise SystemExit("the KPM host module is not an ELF file")
    if blob[4] != 2 or blob[5] != 1:
        raise SystemExit("the KPM host module is not ELF64 little endian")
    machine = struct.unpack_from("<H", blob, 18)[0]
    if machine != 183:
        raise SystemExit(f"the KPM host module is not aarch64 (e_machine={machine})")

    # e_shoff @0x28, e_shentsize @0x3a, e_shnum @0x3c, e_shstrndx @0x3e
    shoff = struct.unpack_from("<Q", blob, 0x28)[0]
    shentsize = struct.unpack_from("<H", blob, 0x3A)[0]
    shnum = struct.unpack_from("<H", blob, 0x3C)[0]
    shstrndx = struct.unpack_from("<H", blob, 0x3E)[0]

    def section(i: int) -> tuple[int, int, int, str]:
        off = shoff + i * shentsize
        name_off = struct.unpack_from("<I", blob, off)[0]
        addr = struct.unpack_from("<Q", blob, off + 0x10)[0]
        offset = struct.unpack_from("<Q", blob, off + 0x18)[0]
        size = struct.unpack_from("<Q", blob, off + 0x20)[0]
        return name_off, offset, size, ""

    strtab_off = section(shstrndx)[1]
    modinfo = b""
    for i in range(shnum):
        name_off, offset, size, _ = section(i)
        end = blob.index(b"\0", strtab_off + name_off)
        name = blob[strtab_off + name_off:end].decode("latin-1")
        if name == ".modinfo":
            modinfo = blob[offset:offset + size]
            break
    fields = {}
    for chunk in modinfo.split(b"\0"):
        if b"=" not in chunk:
            continue
        key, _, value = chunk.partition(b"=")
        fields[key.decode("latin-1")] = value.decode("latin-1", "replace")
    return {
        "sha256": hashlib.sha256(blob).hexdigest(),
        "size": len(blob),
        "vermagic": fields.get("vermagic", ""),
        "name": fields.get("name", ""),
        "version": fields.get("version", ""),
    }


def build(apk: Path | None, ko: Path | None, kmi: str, out: Path) -> None:
    if ko is not None:
        blob = ko.read_bytes()
        source = str(ko)
    elif apk is not None:
        blob = extract_ko_from_apk(apk, kmi)
        source = f"{apk}:assets/kpm/modules/kpm-{kmi}.ko"
    else:
        raise SystemExit("pass either --apk or --ko")

    info = describe_ko(blob)
    version = read_version(MODULE_DIR)
    out.parent.mkdir(parents=True, exist_ok=True)

    if out.exists():
        out.unlink()

    with zipfile.ZipFile(out, "w", zipfile.ZIP_DEFLATED) as z:
        for path in sorted(MODULE_DIR.rglob("*")):
            if not path.is_file():
                continue
            rel = path.relative_to(MODULE_DIR).as_posix()
            data = path.read_bytes()
            if path.suffix in TEXT_SUFFIXES:
                data = data.replace(b"\r\n", b"\n")
            z.writestr(rel, data)
        z.writestr(f"kpm-{kmi}.ko", blob)

    with zipfile.ZipFile(out) as z:
        names = z.namelist()
        required = ["module.prop", "service.sh", "bin/kpm-host.sh", f"kpm-{kmi}.ko"]
        missing = [name for name in required if name not in names]
        if missing:
            raise SystemExit(f"the module zip is missing {missing}")
        stored = z.read(f"kpm-{kmi}.ko")
        if hashlib.sha256(stored).hexdigest() != info["sha256"]:
            raise SystemExit("the ko inside the zip does not match the source")

    print(f"module     : {MODULE_DIR}")
    print(f"version    : {version}")
    print(f"host ko    : {source}")
    print(f"  name     : {info['name']} {info['version']}")
    print(f"  size     : {info['size']} bytes")
    print(f"  sha256   : {info['sha256']}")
    print(f"  vermagic : {info['vermagic']}")
    print(f"output     : {out} ({out.stat().st_size} bytes, {len(names)} entries)")


def main() -> int:
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--apk", type=Path, help="SukiSU-Nova manager APK to read the host module from")
    p.add_argument("--ko", type=Path, help="use this kpm-*.ko instead of reading it from an APK")
    p.add_argument("--kmi", default="android15-6.6", help="KMI suffix of the bundled module (default: android15-6.6)")
    p.add_argument("--out", type=Path, help="output zip (default: artifacts/kpm_host-<version>.zip)")
    args = p.parse_args()
    if not args.apk and not args.ko:
        p.error("pass --apk or --ko")
    version = read_version(MODULE_DIR)
    out = args.out or REPO / "artifacts" / f"kpm_host-{version}.zip"
    build(args.apk, args.ko, args.kmi, out)
    return 0


if __name__ == "__main__":
    sys.exit(main())
