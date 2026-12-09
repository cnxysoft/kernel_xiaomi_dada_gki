#!/usr/bin/env python3
"""Build a boot.img for a GKI kernel (Android boot image header v0..v4).

Two modes:

1. Synthesise a boot image from scratch (header v3/v4, kernel only).  This is
   only correct when the boot partition of the device carries nothing but the
   kernel - on a GKI device the generic ramdisk lives on init_boot and the
   vendor ramdisk plus the device tree live on vendor_boot.  Whether that is
   true for a given device is NOT a guess: it is checked with
   ``inspect_bootimg.py`` against the stock boot image.

2. Repack a *stock* boot image (``--stock``): the stock header is taken as is
   and only the kernel payload is replaced.  Everything else - header version,
   page size, load addresses, ramdisk, appended device tree, command line and
   os_version - is preserved byte for byte.  This is the safe way to build a
   bootable image when the layout of the stock partition is not known.

   The result is **exactly as large as the boot partition** (the stock image
   was pulled off the partition, so its size *is* the partition size).  A
   boot image that is larger than the partition cannot be flashed:

       fastboot flash boot_a boot.img
       Warning: skip copying boot_a image avb footer (boot_a partition size:
                 100663296, boot_a image size: 101617664)
       Writing 'boot_a'  FAILED (remote: 'Error flashing partition : 0000000B')

   That is why the tail of the stock image is *not* copied: the stock tail
   holds the padding, the vbmeta blob and the AVB footer, and all three
   describe the *stock* kernel.  The vbmeta blob also sits at an offset
   (36,888,576 on the Xiaomi 15) that the new, larger kernel overlaps, so it
   cannot even be relocated.  The tail is zero filled instead, and the image
   therefore carries no AVB footer yet: ``scripts/add_avb_footer.sh`` writes a
   fresh footer and vbmeta for the new kernel right after this step (the
   packaging in ``scripts/80_package.sh`` always does that).  Without the
   footer the bootloader fails the chained verification of boot and drops back
   to fastboot - see ``docs/BOOT_FROM_PARTITION_ROOTCAUSE.md``.

Usage:
    mkbootimg.py --kernel Image --out boot.img [--cmdline "..."]
                 [--header-version 3] [--os-version 15.0.0]
                 [--os-patch-level 2026-01]

    mkbootimg.py --kernel Image --stock stock_boot.img --out boot.img
                 [--partition-size 100663296]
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

# The size of the boot_a partition of the Xiaomi 15 (dada).  The stock
# boot_a.img was pulled off that partition, so its file size is exactly this
# number - that is the whole reason the repacked image has to match it.
BOOT_PARTITION_SIZE = 100663296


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


def parse_avb_footer(data: bytes):
    """Return (original_image_size, vbmeta_offset, vbmeta_size) of the AVB
    footer of an image, or None when it has none.  The AVB structures are big
    endian and the footer is the last 64 bytes of the image."""
    if len(data) < 64 or data[-64:-60] != b"AVBf":
        return None
    return struct.unpack_from(">QQQ", data, len(data) - 52)


def repack_from_stock(stock: bytes, kernel: bytes, partition_size=None) -> bytes:
    """Replace the kernel payload of a stock boot image, keep everything else.

    The result is exactly as large as the boot partition, because an image
    that is larger than the partition cannot be flashed.
    """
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

    compression = detect_compression(stock_kernel)
    dtb = find_dtb(stock_kernel)
    if dtb is not None:
        # the device tree is appended to the kernel payload
        dtb_blob = stock_kernel[dtb[0]:dtb[0] + dtb[1]]
        new_kernel = compress_like(kernel, compression) + dtb_blob
    else:
        new_kernel = compress_like(kernel, compression)

    struct.pack_into("<I", header, 8, len(new_kernel))

    # The target size is the size of the boot partition.  The stock image was
    # pulled off that partition, so its own size is the best guess for it;
    # --partition-size overrides it.
    target = partition_size if partition_size else len(stock)
    if partition_size and len(stock) != partition_size:
        print(
            "warning: the stock image is %d bytes but the partition is %d bytes"
            % (len(stock), partition_size)
        )

    natural = bytes(header) + new_kernel + b"\x00" * (-len(new_kernel) % page_size)
    if len(natural) > target:
        raise SystemExit(
            "the kernel does not fit into the boot partition: the header and "
            "the kernel are %d bytes, the partition is %d bytes" % (len(natural), target)
        )

    # The tail of the stock image (the padding, the vbmeta blob and the AVB
    # footer) describes the *stock* kernel, so it is not carried over:
    #   - the hash descriptor in the vbmeta blob covers the stock content and
    #     can never validate the new kernel;
    #   - the vbmeta blob sits at vbmeta_offset, which the larger new kernel
    #     overlaps, so it cannot even be relocated;
    #   - a stale footer is worse than no footer at all: the bootloader would
    #     find it and try to verify against a blob that does not match.
    # The tail is zero filled up to the partition size instead, and
    # scripts/add_avb_footer.sh writes a fresh footer and vbmeta for the new
    # kernel afterwards.  Without that step the bootloader fails the chained
    # verification of boot and drops back to fastboot
    # (docs/BOOT_FROM_PARTITION_ROOTCAUSE.md).
    out = natural + b"\x00" * (target - len(natural))

    if len(out) > target:
        raise SystemExit(
            "the boot image is %d bytes but the boot partition is only %d bytes"
            % (len(out), target)
        )

    print(
        "repacked from the stock image: header v%d, page %d, kernel %d -> %d bytes (%s%s), "
        "image %d bytes, partition %d bytes"
        % (
            header_version,
            page_size,
            kernel_size,
            len(new_kernel),
            compression,
            ", device tree preserved" if dtb is not None else "",
            len(out),
            target,
        )
    )
    footer = parse_avb_footer(stock)
    if footer:
        print(
            "  the stock image carried an AVB footer (original image %d bytes, "
            "vbmeta at %d, %d bytes): it is NOT carried over, it describes the "
            "stock kernel; the tail is zero filled instead"
            % (footer[0], footer[1], footer[2])
        )
    else:
        print("  the stock image carried no AVB footer")
    return out


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--kernel", required=True)
    ap.add_argument("--out", required=True)
    ap.add_argument("--cmdline", default="")
    ap.add_argument(
        "--header-version",
        type=int,
        default=4,
        choices=(3, 4),
        help="header version of the synthesised image; v4 is the default "
             "because the Xiaomi 15 (dada) bootloader rejects a v3 boot image "
             "(it flashes fine but drops back to fastboot)",
    )
    ap.add_argument("--os-version", type=parse_os_version, default=parse_os_version("15.0.0"))
    ap.add_argument("--os-patch-level", type=parse_os_patch_level, default=parse_os_patch_level("2026-01"))
    ap.add_argument(
        "--stock",
        help="stock boot.img: only the kernel payload is replaced, everything "
             "else (ramdisk, device tree, cmdline, addresses) is kept, and the "
             "result is exactly as large as the boot partition",
    )
    ap.add_argument(
        "--partition-size",
        type=int,
        default=None,
        help="the size of the boot partition; the repacked image is padded to "
             "exactly this size.  Defaults to the size of the stock image, "
             "which was pulled off the partition and therefore is the "
             "partition size (boot_a of the Xiaomi 15 is %d bytes)"
             % BOOT_PARTITION_SIZE,
    )
    args = ap.parse_args()

    with open(args.kernel, "rb") as fh:
        kernel = fh.read()

    if args.stock:
        with open(args.stock, "rb") as fh:
            stock = fh.read()
        image = repack_from_stock(stock, kernel, partition_size=args.partition_size)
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
