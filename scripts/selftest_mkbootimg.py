#!/usr/bin/env python3
"""Self test for the "repack a stock boot image" path of mkbootimg.py.

The CI never has a stock boot image, so the repack path would otherwise never
be exercised.  This test builds a synthetic stock image that has the same
shape as the real one (header page, kernel, padding, a vbmeta blob and the
64 byte AVB footer at the very end), repacks it and checks the invariants
that matter:

  * the result is exactly as large as the partition - an image that is larger
    cannot be flashed (fastboot transfers it, the bootloader refuses the
    write);
  * the header still describes the new kernel;
  * the kernel payload is the new kernel, byte for byte;
  * the tail is zero filled: the stock tail describes the stock kernel and
    can never validate the new one.

Usage:
    python3 selftest_mkbootimg.py [path/to/mkbootimg.py]
"""
import os
import struct
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
MKBOOTIMG = sys.argv[1] if len(sys.argv) > 1 else os.path.join(HERE, "mkbootimg.py")

BOOT_MAGIC = b"ANDROID!"
PAGE = 4096
HEADER_SIZE = 1584
# A small partition keeps the test fast; the real boot_a is 100663296 bytes.
PARTITION_SIZE = 8 * 1024 * 1024
STOCK_KERNEL_SIZE = 1024 * 1024
NEW_KERNEL_SIZE = 3 * 1024 * 1024


def build_stock(path):
    header = struct.pack(
        "<8sIII I 4I I",
        BOOT_MAGIC,
        STOCK_KERNEL_SIZE,     # kernel_size
        0,                     # ramdisk_size
        0,                     # os_version
        HEADER_SIZE,           # header_size
        0, 0, 0, 0,            # reserved
        4,                     # header_version
    )
    header += b"\x00" * (PAGE - len(header))
    assert len(header) == PAGE

    kernel = b"STOCKKERNEL" + b"\x00" * (STOCK_KERNEL_SIZE - len("STOCKKERNEL"))

    original_image_size = PAGE + STOCK_KERNEL_SIZE
    vbmeta = b"AVB0" + b"\x00" * 2364
    vbmeta_offset = original_image_size
    vbmeta_size = len(vbmeta)

    footer = struct.pack(
        ">4sIIQQQ28s",
        b"AVBf",
        1, 0,
        original_image_size,
        vbmeta_offset,
        vbmeta_size,
        b"\x00" * 28,
    )
    assert len(footer) == 64

    out = header + kernel
    out += b"\x00" * (vbmeta_offset - len(out))
    out += vbmeta
    out += b"\x00" * (PARTITION_SIZE - len(out) - len(footer))
    out += footer
    assert len(out) == PARTITION_SIZE, len(out)

    with open(path, "wb") as fh:
        fh.write(out)


def check(name, cond, detail=""):
    if cond:
        print("  ok   %s" % name)
        return 0
    print("  FAIL %s %s" % (name, detail))
    return 1


def main() -> int:
    rc = 0
    with tempfile.TemporaryDirectory() as tmp:
        stock = os.path.join(tmp, "stock.img")
        new_kernel = os.path.join(tmp, "Image")
        out = os.path.join(tmp, "boot.img")

        build_stock(stock)
        with open(new_kernel, "wb") as fh:
            fh.write(b"NEWKERNEL!" + b"\x00" * (NEW_KERNEL_SIZE - len("NEWKERNEL!")))

        res = subprocess.run(
            [sys.executable, MKBOOTIMG, "--kernel", new_kernel, "--stock", stock,
             "--out", out, "--partition-size", str(PARTITION_SIZE)],
            capture_output=True, text=True,
        )
        print(res.stdout.strip())
        if res.returncode != 0:
            print("  FAIL mkbootimg.py failed:\n%s" % res.stderr)
            return 1

        data = open(out, "rb").read()
        rc |= check("the result is exactly the partition size",
                    len(data) == PARTITION_SIZE, "(%d bytes)" % len(data))
        rc |= check("the result is not larger than the partition",
                    len(data) <= PARTITION_SIZE)

        magic = data[0:8]
        rc |= check("the boot magic survived", magic == BOOT_MAGIC)
        ksize = struct.unpack_from("<I", data, 8)[0]
        rc |= check("the header describes the new kernel", ksize == NEW_KERNEL_SIZE,
                    "(kernel_size=%d)" % ksize)
        rc |= check("the kernel payload is the new kernel",
                    data[PAGE:PAGE + NEW_KERNEL_SIZE] == open(new_kernel, "rb").read())

        tail = data[PAGE + NEW_KERNEL_SIZE:]
        rc |= check("the tail is zero filled", tail == b"\x00" * len(tail))
        rc |= check("the stale AVB footer is gone", data[-64:-60] != b"AVBf")

        # the size checker has to agree
        checker = os.path.join(HERE, "check_bootimg_size.py")
        res = subprocess.run(
            [sys.executable, checker, out, "--partition-size", str(PARTITION_SIZE),
             "--exact"],
            capture_output=True, text=True,
        )
        rc |= check("check_bootimg_size.py accepts the image", res.returncode == 0,
                    res.stdout.strip())

    print("selftest_mkbootimg: %s" % ("PASSED" if rc == 0 else "FAILED"))
    return rc


if __name__ == "__main__":
    sys.exit(main())
