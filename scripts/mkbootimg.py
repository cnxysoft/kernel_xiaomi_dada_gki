#!/usr/bin/env python3
"""Build a boot.img for a GKI kernel (Android boot image header v0..v4).

Two modes:

1. Synthesise a boot image from scratch (header v3/v4, kernel only).  This is
   only correct when the boot partition of the device carries nothing but the
   kernel - on a GKI device the generic ramdisk lives on init_boot and the
   vendor ramdisk plus the device tree live on vendor_boot.  Whether that is
   true for a given device is NOT a guess: it is checked with
   ``inspect_bootimg.py`` against the stock boot image.

2. Repack a *stock* boot image (``--stock``): the stock image is taken as is
   and only the kernel payload is replaced.  Everything else - header version,
   page size, load addresses, ramdisk, appended device tree, command line and
   os_version - is preserved byte for byte.  This is the safe way to build a
   bootable image when the layout of the stock partition is not known.

Usage:
    mkbootimg.py --kernel Image --out boot.img [--cmdline "..."]
                 [--header-version 3] [--os-version 15.0.0]
                 [--os-patch-level 2026-01]

    mkbootimg.py --kernel Image --stock stock_boot.img --out boot.img
"""
import argparse
import gzip
import io
import struct
import sys

BOOT_MAGIC = b"ANDROID!"
BOOT_MAGIC_SIZE = 8
BOOT_ARGS_SIZE = 512
BOOT_EXTRA_ARGS_SIZE = 1024
BOOT_CMDLINE_SIZE = BOOT_ARGS_SIZE + BOOT_EXTRA_ARGS_SIZE

BOOT_IMAGE_HEADER_V3_SIZE = 1580
BOOT_IMAGE_HEADER_V4_SIZE = 1584
BOOT_IMAGE_HEADER_V3_PAGESIZE = 4096
PAGE_SIZE_FALLBACK = 2048


def parse_os_version(text: str) -> int:
    """'15.0.0' -> the packed A.B.C representation."""
    parts = (text.split(".") + ["0", "0"])[:3]
    a, b, c = (int(p) for p in parts)
    for value in (a, b, c):
        if not 0 <= value < 128:
            raise SystemExit("os version out of range: %r" % text)
    return (a << 14) | (b << 7) | c


def parse_os_patch_level(text: str) -> int:
    """'2026-01' -> the packed (year-2000, month) representation."""
    year, month = (int(p) for p in text.split("-")[:2])
    if not 0 <= year - 2000 < 128 or not 0 <= month < 16:
        raise SystemExit("os patch level out of range: %r" % text)
    return ((year - 2000) << 4) | month


# --------------------------------------------------------------------------
# stock image handling
# --------------------------------------------------------------------------
def u32(data: bytes, off: int) -> int:
    return struct.unpack_from("<I", data, off)[0]


def u64(data: bytes, off: int) -> int:
    return struct.unpack_from("<Q", data, off)[0]


MIN_DTB_SIZE = 1024


def find_dtb(blob: bytes):
    """Return (offset, size) of an appended flattened device tree, or None.

    A real device tree is at least a few kilobytes, the size is stored in the
    first 64 bit of the FDT header.  The lower bound keeps random data inside
    the kernel image from being mistaken for a device tree.
    """
    for off in range(0, max(0, len(blob) - 4), 4):
        if blob[off:off + 4] == b"\xd0\x0d\xfe\xed":
            size = struct.unpack_from(">I", blob, off + 4)[0]
            if MIN_DTB_SIZE <= size <= len(blob) - off:
                return off, size
    return None


def detect_compression(blob: bytes) -> str:
    if blob[:2] == b"\x1f\x8b":
        return "gzip"
    if blob[:4] == b"\x28\xb5\x2f\xfd":
        return "zstd"
    if blob[:4] == b"\x02\x21\x4c\x18":
        return "lz4"
    if blob[:4] == b"\x04\x22\x4d\x18":
        return "lz4-legacy"
    return "raw"


def compress_like(data: bytes, how: str) -> bytes:
    if how == "raw":
        return data
    if how == "gzip":
        buf = io.BytesIO()
        # mtime=0 keeps the output reproducible
        with gzip.GzipFile(fileobj=buf, mode="wb", mtime=0) as fh:
            fh.write(data)
        return buf.getvalue()
    raise SystemExit(
        "the stock kernel uses the %s compression, which this script cannot "
        "reproduce - keep the stock kernel payload as is or convert it first" % how
    )


def repack_from_stock(stock: bytes, kernel: bytes) -> bytes:
    """Replace the kernel payload of a stock boot image, keep everything else."""
    if stock[:8] != BOOT_MAGIC:
        raise SystemExit("the stock image is not a boot image (bad magic)")
    header_version = u32(stock, 40)
    if header_version >= 3:
        kernel_size = u32(stock, 8)
        header_size = u32(stock, 20)
        page_size = 4096
    else:
        kernel_size = u32(stock, 8)
        page_size = u32(stock, 36) or PAGE_SIZE_FALLBACK
        header_size = 1632
        if header_version >= 1:
            header_size = u64(stock, 1640)

    def pad(n):
        return n + (-n % page_size)

    header = bytearray(stock[:pad(header_size)])
    body = stock[pad(header_size):]
    stock_kernel = body[:kernel_size]
    rest = body[pad(kernel_size):]

    compression = detect_compression(stock_kernel)
    dtb = find_dtb(stock_kernel)
    if dtb is not None:
        # the device tree is appended to the kernel payload
        dtb_blob = stock_kernel[dtb[0]:dtb[0] + dtb[1]]
        new_kernel = compress_like(kernel, compression) + dtb_blob
    else:
        new_kernel = compress_like(kernel, compression)

    struct.pack_into("<I", header, 8, len(new_kernel))

    out = bytes(header) + new_kernel + b"\x00" * (-len(new_kernel) % page_size) + rest
    print(
        "repacked from the stock image: header v%d, page %d, kernel %d -> %d bytes (%s%s)"
        % (
            header_version,
            page_size,
            kernel_size,
            len(new_kernel),
            compression,
            ", device tree preserved" if dtb is not None else "",
        )
    )
    return out


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--kernel", required=True)
    ap.add_argument("--out", required=True)
    ap.add_argument("--cmdline", default="")
    ap.add_argument("--header-version", type=int, default=3, choices=(3, 4))
    ap.add_argument("--os-version", type=parse_os_version, default=parse_os_version("15.0.0"))
    ap.add_argument("--os-patch-level", type=parse_os_patch_level, default=parse_os_patch_level("2026-01"))
    ap.add_argument(
        "--stock",
        help="stock boot.img: only the kernel payload is replaced, everything "
             "else (ramdisk, device tree, cmdline, addresses) is kept",
    )
    args = ap.parse_args()

    with open(args.kernel, "rb") as fh:
        kernel = fh.read()

    if args.stock:
        with open(args.stock, "rb") as fh:
            stock = fh.read()
        image = repack_from_stock(stock, kernel)
        with open(args.out, "wb") as fh:
            fh.write(image)
        print("boot.img: %s (%d bytes)" % (args.out, len(image)))
        return

    cmdline = args.cmdline.encode("utf-8")
    if len(cmdline) >= BOOT_CMDLINE_SIZE:
        raise SystemExit("cmdline too long for the boot header")

    header_size = (
        BOOT_IMAGE_HEADER_V4_SIZE if args.header_version >= 4 else BOOT_IMAGE_HEADER_V3_SIZE
    )

    header = struct.pack(
        "<8sIII I 4I I",
        BOOT_MAGIC,
        len(kernel),                  # kernel_size
        0,                           # ramdisk_size (the ramdisk is in init_boot)
        (args.os_version << 11) | args.os_patch_level,
        header_size,                 # header_size
        0, 0, 0, 0,                  # reserved
        args.header_version,
    )
    header += cmdline + b"\x00" * (BOOT_CMDLINE_SIZE - len(cmdline))
    if args.header_version >= 4:
        # No GKI signature is added: the image is meant for an unlocked
        # device with the verification disabled.
        header += struct.pack("<I", 0)

    if len(header) != header_size:
        raise SystemExit("internal error: header is %d bytes, expected %d" % (len(header), header_size))

    # The header always occupies a full page and the payload is padded to
    # the page size, exactly like the reference implementation does.  Boot
    # image v3 and later always use 4096 byte pages, the page size is not
    # part of the header any more.
    header += b"\x00" * ((-len(header)) % BOOT_IMAGE_HEADER_V3_PAGESIZE)
    kernel_padded = kernel + b"\x00" * ((-len(kernel)) % BOOT_IMAGE_HEADER_V3_PAGESIZE)

    with open(args.out, "wb") as fh:
        fh.write(header)
        fh.write(kernel_padded)

    print(
        "boot.img: %s (kernel %d bytes, header v%d, header %d bytes, page %d)"
        % (args.out, len(kernel), args.header_version, header_size,
           BOOT_IMAGE_HEADER_V3_PAGESIZE)
    )


if __name__ == "__main__":
    sys.exit(main())
