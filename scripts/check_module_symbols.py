#!/usr/bin/env python3
"""Check the OEM vendor modules against the exported symbols of our kernel.

The tool answers the question that decides whether a self built GKI kernel can
run the vendor modules of the device:

    which symbols do the vendor modules import that our kernel does not export?

Two inputs:

  * a directory with the OEM modules (``/vendor/lib/modules`` or
    ``/vendor_dlkm/lib/modules``), and
  * the symbol table of our build: ``Module.symvers`` (all modules) and/or
    ``vmlinux.symvers`` (the built-in ones).  Both are produced by the kernel
    build; ``Module.symvers`` is the complete list because the GKI ships a lot
    of drivers as modules.

Output: the missing symbols, ranked by the number of modules that need them.

Usage:
    check_module_symbols.py --modules <dir> --symvers Module.symvers [vmlinux.symvers]
"""
import argparse
import collections
import os
import struct
import sys

SHT_SYMTAB = 2
STB_GLOBAL = 1
STB_WEAK = 2
STT_FUNC = 2
STT_OBJECT = 1


def read_elf_symbols(path):
    """Return the set of undefined (imported) symbol names of an ELF file."""
    with open(path, "rb") as fh:
        data = fh.read()
    if data[:4] != b"\x7fELF":
        return None
    is64 = data[4] == 2
    little = data[5] == 1
    end = "<" if little else ">"

    if is64:
        e_shoff = struct.unpack_from(end + "Q", data, 0x28)[0]
        e_shentsize = struct.unpack_from(end + "H", data, 0x3A)[0]
        e_shnum = struct.unpack_from(end + "H", data, 0x3C)[0]
        e_shstrndx = struct.unpack_from(end + "H", data, 0x3E)[0]
    else:
        e_shoff = struct.unpack_from(end + "I", data, 0x20)[0]
        e_shentsize = struct.unpack_from(end + "H", data, 0x2E)[0]
        e_shnum = struct.unpack_from(end + "H", data, 0x30)[0]
        e_shstrndx = struct.unpack_from(end + "H", data, 0x32)[0]

    def section(idx):
        off = e_shoff + idx * e_shentsize
        if is64:
            name, stype, _flags, _addr, offset, size, link, _info, _align, entsize = \
                struct.unpack_from(end + "IIQQQQIIQQ", data, off)
        else:
            name, stype, _flags, _addr, offset, size, link, _info, _align, entsize = \
                struct.unpack_from(end + "IIIIIIIIII", data, off)
        return dict(name=name, type=stype, offset=offset, size=size,
                    link=link, entsize=entsize)

    shstr = section(e_shstrndx)
    strtab = data[shstr["offset"]:shstr["offset"] + shstr["size"]]

    def name_at(tab, offset):
        end = tab.find(b"\x00", offset)
        return tab[offset:end].decode("utf-8", "replace")

    undefined = set()
    for idx in range(e_shnum):
        sh = section(idx)
        if sh["type"] != SHT_SYMTAB or sh["entsize"] == 0:
            continue
        strsec = section(sh["link"])
        strdata = data[strsec["offset"]:strsec["offset"] + strsec["size"]]
        count = sh["size"] // sh["entsize"]
        for i in range(count):
            off = sh["offset"] + i * sh["entsize"]
            if is64:
                st_name, st_info, st_other, st_shndx, st_value, st_size = \
                    struct.unpack_from(end + "IBBHQQ", data, off)
            else:
                st_name, st_value, st_size, st_info, st_other, st_shndx = \
                    struct.unpack_from(end + "IIIBBH", data, off)
            if st_shndx == 0 and st_name:
                undefined.add(name_at(strdata, st_name).split("@")[0])
        break
    return undefined


def load_exports(paths):
    exports = set()
    for path in paths:
        if not os.path.exists(path):
            print("warning: %s does not exist" % path, file=sys.stderr)
            continue
        with open(path, "r", encoding="utf-8", errors="replace") as fh:
            for line in fh:
                parts = line.split()
                if len(parts) >= 2:
                    exports.add(parts[1].split("@")[0])
    return exports


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--modules", required=True, help="directory with the OEM .ko files")
    ap.add_argument("--symvers", nargs="+", required=True, help="Module.symvers / vmlinux.symvers")
    ap.add_argument("--only", help="only report modules whose name matches this regex")
    ap.add_argument("--top", type=int, default=40)
    args = ap.parse_args()

    exports = load_exports(args.symvers)
    print("our kernel exports %d symbols" % len(exports))

    modules = []
    for root, _dirs, files in os.walk(args.modules):
        for name in sorted(files):
            if name.endswith(".ko"):
                modules.append(os.path.join(root, name))
    print("scanning %d modules" % len(modules))

    need = collections.defaultdict(set)   # symbol -> set of modules
    undef_total = 0
    for path in modules:
        base = os.path.basename(path)
        if args.only and args.only not in base:
            continue
        syms = read_elf_symbols(path)
        if syms is None:
            print("skip (not an ELF file): %s" % base)
            continue
        undef_total += len(syms)
        for s in syms:
            if s not in exports:
                need[s].add(base)

    print("imported symbol references: %d" % undef_total)
    print("symbols our kernel does not export: %d" % len(need))
    print()
    print("=== missing symbols, ranked by the number of modules that need them ===")
    ranked = sorted(need.items(), key=lambda kv: (-len(kv[1]), kv[0]))
    for sym, mods in ranked[:args.top]:
        print("%4d  %-50s  e.g. %s" % (len(mods), sym, ", ".join(sorted(mods)[:3])))
    if len(ranked) > args.top:
        print("... %d more" % (len(ranked) - args.top))

    print()
    print("=== per module ===")
    for sym, mods in sorted(ranked, key=lambda kv: kv[0]):
        for m in sorted(mods):
            print("%s: %s" % (m, sym))


if __name__ == "__main__":
    sys.exit(main())
