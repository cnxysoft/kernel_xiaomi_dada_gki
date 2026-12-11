#!/usr/bin/env python3
"""Build the installable KernelSU zip of the mem-control module.

The archive layout is the Magisk/KernelSU module layout: module.prop and the
scripts live in the root of the zip, META-INF/com/google/android holds the
installer stub.

The permissions are written explicitly instead of relying on the file system,
so the result is identical no matter whether the build runs on Linux (CI) or
on Windows.

Usage:
    python3 scripts/build_mem_control_zip.py [--src modules/mem-control]
                                                [--out artifacts/mem_control-v2.1.5.zip]
"""

import argparse
import os
import stat
import sys
import zipfile

# Path inside the archive -> mode.  Everything not listed here is stored 0644.
EXEC_FILES = {
    "service.sh",
    "post-fs-data.sh",
    "customize.sh",
    "uninstall.sh",
    "bin/memctl.sh",
    "META-INF/com/google/android/update-binary",
}

# Files that have to be in the archive for KernelSU to accept it.
REQUIRED = [
    "module.prop",
    "service.sh",
    "post-fs-data.sh",
    "customize.sh",
    "uninstall.sh",
    "bin/memctl.sh",
    "webroot/index.html",
    "META-INF/com/google/android/update-binary",
    "META-INF/com/google/android/updater-script",
]


def collect(src):
    """Return the list of (archive name, absolute path) pairs."""
    out = []
    for root, dirs, files in os.walk(src):
        dirs.sort()
        for name in sorted(files):
            if name.endswith(".pyc") or name == ".DS_Store":
                continue
            path = os.path.join(root, name)
            rel = os.path.relpath(path, src).replace(os.sep, "/")
            out.append((rel, path))
    return out


def mode_of(rel):
    if rel in EXEC_FILES:
        return 0o755
    return 0o644


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--src", default="modules/mem-control")
    parser.add_argument("--out", default="artifacts/mem_control-v2.1.5.zip")
    args = parser.parse_args()

    src = os.path.abspath(args.src)
    out = os.path.abspath(args.out)

    if not os.path.isdir(src):
        print("::error::module source not found: %s" % src, file=sys.stderr)
        return 1

    entries = collect(src)
    names = {rel for rel, _ in entries}
    missing = [r for r in REQUIRED if r not in names]
    if missing:
        print("::error::missing files in the module: %s" % ", ".join(missing),
              file=sys.stderr)
        return 1

    os.makedirs(os.path.dirname(out), exist_ok=True)
    if os.path.exists(out):
        os.remove(out)

    with zipfile.ZipFile(out, "w", zipfile.ZIP_DEFLATED) as zf:
        for rel, path in entries:
            info = zipfile.ZipInfo(rel, date_time=(1980, 1, 1, 0, 0, 0))
            info.compress_type = zipfile.ZIP_DEFLATED
            info.external_attr = (stat.S_IFREG | mode_of(rel)) << 16
            with open(path, "rb") as fh:
                data = fh.read()
            # A Windows checkout gives text files CRLF line endings, and a
            # CRLF shell script is broken on Android ("inaccessible or not
            # found").  Everything in this module is text, so normalize.
            zf.writestr(info, data.replace(b"\r\n", b"\n"))

    size = os.path.getsize(out)
    print("==> wrote %s (%d bytes, %d entries)" % (out, size, len(entries)))
    return 0


if __name__ == "__main__":
    sys.exit(main())
