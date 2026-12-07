#!/usr/bin/env python3
"""Build a boot.img for a GKI kernel (Android boot header v4, kernel only).

The boot partition of the Xiaomi 15 (dada) carries nothing but the kernel:
the generic ramdisk lives on init_boot and the vendor ramdisk on
vendor_boot, so a boot image can be synthesised from scratch - no stock
dump and no magiskboot binary are needed.

Usage:
    mkbootimg.py --kernel Image --out boot.img [--cmdline "..."]
                 [--header-version 4] [--page-size 4096]
"""
import argparse
import hashlib
import struct

BOOT_MAGIC = b"ANDROID!"
BOOT_NAME_SIZE = 16
BOOT_ARGS_SIZE = 512
BOOT_ID_SIZE = 32
BOOT_EXTRA_ARGS_SIZE = 1024

# Default layout used by AOSP for arm64.
DEFAULT_KERNEL_ADDR = 0x10008000
DEFAULT_RAMDISK_ADDR = 0x11000000
DEFAULT_SECOND_ADDR = 0x10F00000
DEFAULT_TAGS_ADDR = 0x10000100


def b(string: str, size: int) -> bytes:
    data = string.encode("utf-8")
    if len(data) >= size:
        raise SystemExit("string too long for its field: %r" % string)
    return data + b"\x00" * (size - len(data))


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--kernel", required=True)
    ap.add_argument("--out", required=True)
    ap.add_argument("--cmdline", default="")
    ap.add_argument("--name", default="dada")
    ap.add_argument("--header-version", type=int, default=4)
    ap.add_argument("--page-size", type=int, default=4096)
    ap.add_argument("--kernel-addr", type=lambda v: int(v, 0), default=DEFAULT_KERNEL_ADDR)
    ap.add_argument("--ramdisk-addr", type=lambda v: int(v, 0), default=DEFAULT_RAMDISK_ADDR)
    ap.add_argument("--second-addr", type=lambda v: int(v, 0), default=DEFAULT_SECOND_ADDR)
    ap.add_argument("--tags-addr", type=lambda v: int(v, 0), default=DEFAULT_TAGS_ADDR)
    # Android 15 (major 15, minor 0, patch 0, sub 0)
    ap.add_argument("--os-version", type=lambda v: int(v, 0), default=(15 << 14))
    args = ap.parse_args()

    with open(args.kernel, "rb") as fh:
        kernel = fh.read()

    header = struct.pack(
        "<8sI Q I Q I Q Q I I I",
        BOOT_MAGIC,
        len(kernel),                 # kernel_size
        args.kernel_addr,           # kernel_addr
        0,                          # ramdisk_size
        args.ramdisk_addr,          # ramdisk_addr
        0,                          # second_size
        args.second_addr,           # second_addr
        args.tags_addr,             # tags_addr
        args.page_size,             # page_size
        args.header_version,        # header_version
        args.os_version,            # os_version
    )
    header += b(args.name, BOOT_NAME_SIZE)
    header += b(args.cmdline, BOOT_ARGS_SIZE)
    header += hashlib.sha1(kernel).digest()[:BOOT_ID_SIZE]
    if args.header_version >= 4:
        header += b("", BOOT_EXTRA_ARGS_SIZE)

    pad = (-len(header)) % args.page_size
    header += b"\x00" * pad

    kernel_padded = kernel + b"\x00" * ((-len(kernel)) % args.page_size)

    with open(args.out, "wb") as fh:
        fh.write(header)
        fh.write(kernel_padded)

    print(
        "boot.img: %s (kernel %d bytes, header v%d, page %d)"
        % (args.out, len(kernel), args.header_version, args.page_size)
    )


if __name__ == "__main__":
    main()
