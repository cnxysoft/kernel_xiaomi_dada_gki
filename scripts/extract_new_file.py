#!/usr/bin/env python3
"""Extract the files that a unified diff creates ("--- /dev/null").

The WSF patch carries a brand new driver file.  Applying the patch as a
whole needs the exact context of the target tree, and the vendor tree does
not have the same `drivers/misc/Makefile` context as the ACK tree.  For the
vendor base the file is therefore taken out of the patch directly and the two
build system lines are added by hand.

    usage: extract_new_file.py <patchfile> <destination directory>
"""
import os
import re
import sys

NEW = re.compile(r"^--- /dev/null\s*$")
PLUS = re.compile(r"^\+\+\+ b/(.+)$")
HUNK = re.compile(r"^@@ ")


def main() -> int:
    if len(sys.argv) != 3:
        sys.stderr.write("usage: extract_new_file.py <patchfile> <outdir>\n")
        return 2

    patch, outdir = sys.argv[1], sys.argv[2]
    os.makedirs(outdir, exist_ok=True)

    with open(patch, encoding="utf-8", errors="replace") as fh:
        lines = fh.readlines()

    written = []
    index = 0
    while index < len(lines):
        if not NEW.match(lines[index]):
            index += 1
            continue

        plus = PLUS.match(lines[index + 1]) if index + 1 < len(lines) else None
        if not plus:
            index += 1
            continue

        name = plus.group(1)
        index += 2

        body = []
        while index < len(lines) and not HUNK.match(lines[index]):
            index += 1
        index += 1  # skip the hunk header

        while index < len(lines):
            line = lines[index]
            if line.startswith("diff -u ") or NEW.match(line):
                break
            if line.startswith("+"):
                body.append(line[1:])
            elif line.startswith("\\"):
                pass  # "\ No newline at end of file"
            index += 1

        target = os.path.join(outdir, os.path.basename(name))
        with open(target, "w", encoding="utf-8", newline="\n") as fh:
            fh.writelines(body)
        written.append((target, len(body)))

    if not written:
        sys.stderr.write("the patch does not add any file\n")
        return 1

    for target, lines_written in written:
        print("%s (%d lines)" % (target, lines_written))

    return 0


if __name__ == "__main__":
    sys.exit(main())
