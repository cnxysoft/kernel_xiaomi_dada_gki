#!/usr/bin/env python3
"""Inspect an Android boot image (v0..v4).

Prints the header fields, the payload layout and - most importantly - how the
kernel payload is stored (raw arm64 Image, gzip, lz4, zstd, with or without an
appended DTB).  This is the information that decides whether a boot image can
be synthesised from scratch or whether the stock image has to be reused.

Usage:
    inspect_bootimg.py <boot.img> [--extract-kernel out.bin] [--extract-dtb out.dtb]
"""
import argparse
import gzip
import struct
import sys

BOOT_MAGIC = b"ANDROID!"
PAGE_SIZE_DEFAULT = 2048


def u32(data: int, off: int) -> int:
    return struct.unpack_from("<I", data, off)[0]


def u64(data: int, off: int) -> int:
    return struct.unpack_from("<Q", data, off)[0]


class BootImage:
    def __init__(self, raw: bytes):
        if raw[:8] != BOOT_MAGIC:
            raise SystemExit("not a boot image (bad magic)")
        self.raw = raw
        self.header_version = u32(raw, 40)
        if self.header_version >= 3:
            self._parse_v3()
        else:
            self._parse_v012()

    # ------------------------------------------------------------------ parse
    def _parse_v3(self):
        raw = self.raw
        self.kernel_size = u32(raw, 8)
        self.ramdisk_size = u32(raw, 12)
        self.os_version = u32(raw, 16)
        self.header_size = u32(raw, 20)
        self.page_size = 4096
        self.kernel_addr = None
        self.ramdisk_addr = None
        self.dtb_size = 0
        self.second_size = 0
        self.signature_size = u32(raw, self.header_size - 4) if self.header_version >= 4 else 0
        self.cmdline = raw[44:44 + 1536].split(b"\x00", 1)[0].decode("utf-8", "replace")

    def _parse_v012(self):
        raw = self.raw
        self.kernel_size = u32(raw, 8)
        self.kernel_addr = u32(raw, 12)
        self.ramdisk_size = u32(raw, 16)
        self.ramdisk_addr = u32(raw, 20)
        self.second_size = u32(raw, 24)
        self.second_addr = u32(raw, 28)
        self.tags_addr = u32(raw, 32)
        self.page_size = u32(raw, 36)
        self.os_version = u32(raw, 44)
        self.cmdline = raw[64:64 + 512].split(b"\x00", 1)[0].decode("utf-8", "replace")
        self.header_size = 1632
        self.signature_size = 0
        self.dtb_size = 0
        if self.header_version >= 1:
            self.header_size = u64(raw, 1640)
        if self.header_version >= 2:
            self.dtb_size = u32(raw, 1648 + 8)

    # ----------------------------------------------------------------- layout
    def _pad(self, n: int) -> int:
        return n + (-n % self.page_size)

    def payload(self):
        """Return a dict with the payload parts and their offsets."""
        raw = self.raw
        off = self._pad(self.header_size)
        out = {}
        out["kernel"] = (off, self.kernel_size)
        off += self._pad(self.kernel_size)
        out["ramdisk"] = (off, self.ramdisk_size)
        off += self._pad(self.ramdisk_size)
        if self.header_version < 3 and self.second_size:
            out["second"] = (off, self.second_size)
            off += self._pad(self.second_size)
        if self.header_version < 3 and self.dtb_size:
            out["dtb"] = (off, self.dtb_size)
            off += self._pad(self.dtb_size)
        out["end"] = (off, self.signature_size)
        return out

    def part(self, name: str) -> bytes:
        p = self.payload()
        off, size = p[name]
        return self.raw[off:off + size]


def kernel_format(blob: bytes):
    """Detect the kernel payload format and the appended DTB."""
    info = {"compression": "raw", "dtb_offset": None, "dtb_size": 0}
    if blob[:2] == b"\x1f\x8b":
        info["compression"] = "gzip"
    elif blob[:4] == b"\x28\xb5\x2f\xfd":
        info["compression"] = "zstd"
    elif blob[:4] == b"\x02\x21\x4c\x18":
        info["compression"] = "lz4"
    elif blob[:4] == b"\x04\x22\x4d\x18":
        info["compression"] = "lz4-legacy"
    elif blob[:4] == b"\x5d\x00\x00":
        info["compression"] = "lzma"
    # arm64 Image magic "ARM\x64" at offset 56
    if blob[56:60] == b"ARM\x64":
        info["arm64_image"] = True
    else:
        info["arm64_image"] = False
    # look for a flattened device tree (magic 0xd00dfeed, big endian).
    # A real device tree is at least a few kilobytes; without that lower
    # bound random data inside the kernel image is mistaken for one.
    for off in range(0, max(0, len(blob) - 4), 4):
        if blob[off:off + 4] == b"\xd0\x0d\xfe\xed":
            size = struct.unpack_from(">I", blob, off + 4)[0]
            if 1024 <= size <= len(blob) - off:
                info["dtb_offset"] = off
                info["dtb_size"] = size
                break
    return info


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("image")
    ap.add_argument("--extract-kernel")
    ap.add_argument("--extract-dtb")
    args = ap.parse_args()

    raw = open(args.image, "rb").read()
    bi = BootImage(raw)
    parts = bi.payload()

    print("=== %s ===" % args.image)
    print("size on disk       : %d bytes" % len(raw))
    print("header version     : %d" % bi.header_version)
    print("header size        : %d" % bi.header_size)
    print("page size          : %d" % bi.page_size)
    print("kernel size        : %d" % bi.kernel_size)
    print("ramdisk size       : %d" % bi.ramdisk_size)
    print("dtb size (header)  : %d" % bi.dtb_size)
    print("signature size     : %d" % bi.signature_size)
    print("kernel address     : %s" % bi.kernel_addr)
    print("ramdisk address    : %s" % bi.ramdisk_addr)
    print("os version         : 0x%08x" % bi.os_version)
    print("cmdline            : %r" % bi.cmdline)
    for name, (off, size) in parts.items():
        print("payload %-9s : offset %-10d size %d" % (name, off, size))

    kernel = bi.part("kernel")
    fmt = kernel_format(kernel)
    print()
    print("=== kernel payload ===")
    print("compression        : %s" % fmt["compression"])
    print("arm64 Image magic  : %s" % fmt["arm64_image"])
    if fmt["dtb_offset"] is not None:
        print("appended DTB       : yes (offset %d, size %d)" % (fmt["dtb_offset"], fmt["dtb_size"]))
    else:
        print("appended DTB       : no")
    # the release string of the stock kernel
    idx = kernel.find(b"Linux version ")
    if idx >= 0:
        end = kernel.find(b"\x00", idx)
        print("stock release      : %s" % kernel[idx:end].decode("utf-8", "replace"))
    else:
        print("stock release      : (not found in the kernel payload)")

    if args.extract_kernel:
        open(args.extract_kernel, "wb").write(kernel)
        print("wrote %s" % args.extract_kernel)
    if args.extract_dtb and fmt["dtb_offset"] is not None:
        open(args.extract_dtb, "wb").write(kernel[fmt["dtb_offset"]:fmt["dtb_offset"] + fmt["dtb_size"]])
        print("wrote %s" % args.extract_dtb)


if __name__ == "__main__":
    sys.exit(main())
