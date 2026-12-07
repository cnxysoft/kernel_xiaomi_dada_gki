#!/usr/bin/env python3
"""Build a boot.img for a GKI kernel (Android boot image header v3/v4).

The boot partition of the Xiaomi 15 (dada) carries nothing but the kernel:
the generic ramdisk lives on init_boot and the vendor ramdisk on vendor_boot,
so a boot image can be synthesised from scratch - no stock dump and no
magiskboot binary are needed.

The header layout follows the AOSP definition in
``system/tools/mkbootimg/include/bootimg/bootimg.h``:

    struct boot_img_hdr_v3 {          // packed, 1580 bytes
        uint8_t  magic[8];            // 0x000
        uint32_t kernel_size;         // 0x008
        uint32_t ramdisk_size;        // 0x00c
        uint32_t os_version;          // 0x010
        uint32_t header_size;         // 0x014
        uint32_t reserved[4];         // 0x018
        uint32_t header_version;      // 0x028
        uint8_t  cmdline[1536];       // 0x02c  (512 + 1024)
    };                               // -> 0x62c
    struct boot_img_hdr_v4 : v3 {     // + signature_size, 1584 bytes
        uint32_t signature_size;      // 0x62c
    };

Note that header v3 and later do NOT carry the load addresses, the page
size or the product name any more - the bootloader uses fixed addresses
(0x10008000 for arm64) and reads the page size from the partition itself.
Only header v0..v2 have kernel_addr / ramdisk_addr / tags_addr / page_size
/ name, so writing those fields into a "v4" image produces a header the
bootloader cannot parse.

Usage:
    mkbootimg.py --kernel Image --out boot.img [--cmdline "..."]
                 [--header-version 3] [--os-version 15.0.0]
                 [--os-patch-level 2026-01]
"""
import argparse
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


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--kernel", required=True)
    ap.add_argument("--out", required=True)
    ap.add_argument("--cmdline", default="")
    ap.add_argument("--header-version", type=int, default=3, choices=(3, 4))
    ap.add_argument("--os-version", type=parse_os_version, default=parse_os_version("15.0.0"))
    ap.add_argument("--os-patch-level", type=parse_os_patch_level, default=parse_os_patch_level("2026-01"))
    args = ap.parse_args()

    with open(args.kernel, "rb") as fh:
        kernel = fh.read()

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
