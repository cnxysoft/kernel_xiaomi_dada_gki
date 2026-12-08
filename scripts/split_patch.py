#!/usr/bin/env python3
"""Split a unified diff into one file per hunk group.

The lz4kd patch of the SukiSU collection is one file, but it touches several
independent areas of the tree: the lz4k/lz4kd algorithms, the zram Kconfig and
- the one that matters for the module loader - ``kernel/module/main.c``.

The bisect on the device needs exactly one of those areas to be left out, so
the patch has to be splittable.  This script writes ``part01.patch``,
``part02.patch``, ... into the output directory, one per ``diff -u`` group.
"""
import os
import re
import sys

HEADER = re.compile(r"^diff -u ")


def main() -> int:
    if len(sys.argv) != 3:
        sys.stderr.write("usage: split_patch.py <patchfile> <outdir>\n")
        return 2

    patch, outdir = sys.argv[1], sys.argv[2]
    os.makedirs(outdir, exist_ok=True)

    with open(patch, encoding="utf-8", errors="replace") as fh:
        lines = fh.readlines()

    groups, current = [], None
    for line in lines:
        if HEADER.match(line):
            current = []
            groups.append(current)
        if current is None:
            # Everything before the first "diff -u" line belongs to the first
            # group, otherwise the file headers would be lost.
            current = []
            groups.append(current)
        current.append(line)

    if not groups:
        sys.stderr.write("the patch has no diff groups\n")
        return 1

    written = []
    for index, group in enumerate(groups, start=1):
        if len(group) < 2:
            continue
        name = "part%02d.patch" % index
        path = os.path.join(outdir, name)
        with open(path, "w", encoding="utf-8", newline="\n") as fh:
            fh.writelines(group)
        written.append(name)

    for name in written:
        print(name)

    return 0


if __name__ == "__main__":
    sys.exit(main())
