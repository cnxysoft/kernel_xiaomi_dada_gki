#!/usr/bin/env python3
"""Check that a boot image carries the AVB footer and chained vbmeta it needs.

The vbmeta_a of the Xiaomi 15 (dada) describes boot as a *chain partition*, so
the bootloader reads the AVB footer ('AVBf', the last 64 bytes of the boot
partition), follows it to the chained vbmeta blob and verifies the hash
descriptor of the boot image.  An image whose tail is all zeroes has no footer:
the chained verification fails and the device drops back to fastboot about ten
seconds after the flash.  ``docs/BOOT_FROM_PARTITION_ROOTCAUSE.md`` has the
measurements behind that.

A boot image can therefore only be shipped when it has a footer - and the
footer has to describe *this* image.  This checker verifies that, without
calling avbtool:

  * the image is not larger than the boot partition (with ``--exact`` it has to
    be exactly as large);
  * the last 64 bytes are an AVB footer with magic 'AVBf' and version 1.0;
  * ``footer.original_image_size`` is the end of the boot header payload
    (aligned to 4096) - a footer left over from another kernel fails here;
  * ``footer.vbmeta_offset`` equals ``original_image_size`` (that is where
    avbtool puts the chained vbmeta) and both are 4096 byte aligned;
  * the vbmeta blob starts with 'AVB0', its header describes blocks that fit
    into ``vbmeta_size`` and it has a hash descriptor for the partition;
  * the hash descriptor covers ``original_image_size`` bytes and its
    ``sha256(image || salt)`` digest matches the image;
  * the three build properties the bootloader requires are present
    (``os_version``, ``fingerprint``, ``security_patch``); a chained vbmeta
    without them is rejected even when it is unsigned.

Exit code 0 means OK, 1 means FAIL.  Nothing is written.

Usage:
    check_avb_footer.py <boot image> [--partition-size 100663296] [--exact]
                        [--partition-name boot] [--prop KEY[=VALUE] ...]
"""
import argparse
import hashlib
import os
import struct
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
# inspect_bootimg.py parses the boot header; reuse it instead of keeping a
# second, subtly different copy of the same offsets in this file.
sys.path.insert(0, HERE)
from inspect_bootimg import BootImage  # noqa: E402

# The boot_a partition of the Xiaomi 15 (dada).  The stock boot_a.img was
# pulled off that partition, so its file size is exactly this number.
BOOT_PARTITION_SIZE = 100663296

FOOTER_SIZE = 64
AVB_ALIGNMENT = 4096
VBMETA_MAGIC = b"AVB0"
VBMETA_HEADER_SIZE = 256

# AVB descriptor tags (external/avb, avb_descriptor_tag_t).
TAG_PROPERTY = 0
TAG_HASH = 2

# A chained vbmeta without these three properties is rejected by the
# bootloader even when it is unsigned.  The rollback index is not required
# (the root cause document has the matrix), but the properties are.
REQUIRED_PROPS = {
    "com.android.build.boot.os_version": "15",
    "com.android.build.boot.fingerprint": (
        "Xiaomi/dada/dada:15/AQ3A.250226.002/OS4.0.4.0.XOCCN:user/release-keys"
    ),
    "com.android.build.boot.security_patch": "2026-10-01",
}


def be32(data, off):
    return struct.unpack_from(">I", data, off)[0]


def be64(data, off):
    return struct.unpack_from(">Q", data, off)[0]


def content_end(image):
    """Offset where the boot header payload ends, aligned to 4096.

    avbtool can only put the vbmeta blob (and the footer) after the boot
    content, and the bootloader expects ``vbmeta_offset`` to be 4096 byte
    aligned.  The padding in between is part of the hashed image.
    """
    bi = BootImage(image)
    parts = bi.payload()
    end = parts["end"][0] + bi.signature_size
    return end + (-end % AVB_ALIGNMENT)


def parse_footer(image):
    if len(image) < FOOTER_SIZE:
        raise AssertionError(
            "the image is only %d bytes, too small to carry an AVB footer" % len(image)
        )
    magic, major, minor, original, vbmeta_offset, vbmeta_size = struct.unpack_from(
        ">4sIIQQQ", image, len(image) - FOOTER_SIZE
    )
    if magic != b"AVBf":
        raise AssertionError(
            "the last 64 bytes are %r, not an AVB footer: the bootloader finds "
            "no footer, the chain partition verification of boot fails and the "
            "device drops back to fastboot" % magic
        )
    return {
        "major": major,
        "minor": minor,
        "original_image_size": original,
        "vbmeta_offset": vbmeta_offset,
        "vbmeta_size": vbmeta_size,
    }


def parse_vbmeta(image, offset, size):
    blob = image[offset:offset + size]
    if len(blob) < VBMETA_HEADER_SIZE:
        raise AssertionError(
            "the vbmeta blob is %d bytes, a vbmeta header alone needs %d"
            % (len(blob), VBMETA_HEADER_SIZE)
        )
    if blob[:4] != VBMETA_MAGIC:
        raise AssertionError(
            "the vbmeta blob at offset %d starts with %r instead of 'AVB0'"
            % (offset, blob[:4])
        )
    auth_size = be64(blob, 12)
    aux_size = be64(blob, 20)
    if VBMETA_HEADER_SIZE + auth_size + aux_size > len(blob):
        raise AssertionError(
            "the vbmeta header describes %d bytes but vbmeta_size is only %d"
            % (VBMETA_HEADER_SIZE + auth_size + aux_size, len(blob))
        )
    aux = blob[VBMETA_HEADER_SIZE + auth_size:]
    descriptors_offset = be64(blob, 96)
    descriptors_size = be64(blob, 104)
    if descriptors_offset + descriptors_size > len(aux):
        raise AssertionError(
            "the vbmeta descriptors (%d bytes at %d) do not fit into the "
            "auxiliary block" % (descriptors_size, descriptors_offset)
        )
    return {
        "version": (be32(blob, 4), be32(blob, 8)),
        "algorithm": be32(blob, 28),
        "rollback_index": be64(blob, 112),
        "flags": be32(blob, 120),
        "descriptors": aux[descriptors_offset:descriptors_offset + descriptors_size],
    }


def iter_descriptors(blob):
    off = 0
    while off + 16 <= len(blob):
        tag = be64(blob, off)
        size = be64(blob, off + 8)
        body = blob[off + 16:off + 16 + size]
        if len(body) != size:
            raise AssertionError(
                "descriptor %d claims %d bytes but only %d are left"
                % (tag, size, len(body))
            )
        yield tag, body
        off += 16 + size


# The fixed part of an AvbPropertyDescriptor after the 16 byte descriptor
# header: key size (8), value size (8).  Key and value follow, each NUL
# terminated, and the whole descriptor is padded to a multiple of 8 bytes.
PROPERTY_FIXED_SIZE = 16


def parse_properties(blob):
    props = {}
    for tag, body in iter_descriptors(blob):
        if tag != TAG_PROPERTY:
            continue
        if len(body) < PROPERTY_FIXED_SIZE:
            raise AssertionError("a property descriptor is truncated")
        key_size = be64(body, 0)
        value_size = be64(body, 8)
        key = body[PROPERTY_FIXED_SIZE:PROPERTY_FIXED_SIZE + key_size]
        value = body[PROPERTY_FIXED_SIZE + key_size + 1:
                     PROPERTY_FIXED_SIZE + key_size + 1 + value_size]
        if len(key) != key_size or len(value) != value_size:
            raise AssertionError("a property descriptor is truncated")
        props[key.decode("utf-8", "replace")] = value.decode("utf-8", "replace")
    return props


# The fixed part of an AvbHashDescriptor after the 16 byte descriptor header:
# image size (8), hash algorithm (32), partition name size (4), salt size (4),
# digest size (4), flags (4), reserved (60).
HASH_FIXED_SIZE = 8 + 32 + 4 + 4 + 4 + 4 + 60


def parse_hash_descriptors(blob):
    """Yield the hash descriptors of a vbmeta auxiliary block."""
    for tag, body in iter_descriptors(blob):
        if tag != TAG_HASH:
            continue
        if len(body) < HASH_FIXED_SIZE:
            raise AssertionError("a hash descriptor is truncated")
        image_size = be64(body, 0)
        hash_algorithm = body[8:40].split(b"\x00", 1)[0].decode("ascii", "replace")
        name_len = be32(body, 40)
        salt_len = be32(body, 44)
        digest_len = be32(body, 48)
        flags = be32(body, 52)
        name = body[HASH_FIXED_SIZE:HASH_FIXED_SIZE + name_len]
        salt = body[HASH_FIXED_SIZE + name_len:HASH_FIXED_SIZE + name_len + salt_len]
        digest = body[
            HASH_FIXED_SIZE + name_len + salt_len:
            HASH_FIXED_SIZE + name_len + salt_len + digest_len
        ]
        if len(name) != name_len or len(salt) != salt_len or len(digest) != digest_len:
            raise AssertionError("a hash descriptor is truncated")
        yield {
            "image_size": image_size,
            "hash_algorithm": hash_algorithm,
            "partition_name": name.decode("utf-8", "replace"),
            "salt": salt,
            "digest": digest,
            "flags": flags,
        }


class Checker:
    def __init__(self):
        self.failures = 0

    def ok(self, what, detail=""):
        print("  ok   %s%s" % (what, (" " + detail) if detail else ""))

    def fail(self, what, detail=""):
        print("  FAIL %s%s" % (what, (" " + detail) if detail else ""))
        self.failures += 1

    def require(self, cond, what, detail=""):
        if cond:
            self.ok(what, detail)
        else:
            self.fail(what, detail)
        return cond


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("image")
    ap.add_argument("--partition-size", type=int, default=BOOT_PARTITION_SIZE)
    ap.add_argument(
        "--exact",
        action="store_true",
        help="also require the image to be exactly as large as the partition",
    )
    ap.add_argument("--partition-name", default="boot")
    ap.add_argument(
        "--prop",
        action="append",
        default=[],
        metavar="KEY[=VALUE]",
        help="a build property the chained vbmeta has to carry; KEY alone "
             "requires the key with any value, KEY=VALUE also requires the "
             "value.  Defaults to the three properties the bootloader requires.",
    )
    args = ap.parse_args()

    if not os.path.isfile(args.image):
        print("FAIL: %s does not exist" % args.image)
        return 1

    size = os.path.getsize(args.image)
    print("boot image : %s (%d bytes)" % (args.image, size))
    print("partition  : %s = %d bytes" % (args.partition_name, args.partition_size))

    expected = dict(REQUIRED_PROPS)
    for item in args.prop:
        if "=" in item:
            key, value = item.split("=", 1)
            expected[key] = value
        else:
            expected[item] = None

    check = Checker()

    if not check.require(
        size <= args.partition_size,
        "the image fits into the partition",
        "(%d <= %d)" % (size, args.partition_size),
    ):
        print(
            "\nFAIL: the boot image is %d bytes, %d bytes larger than the "
            "partition.  fastboot would transfer it and the bootloader would "
            "refuse the write." % (size, size - args.partition_size)
        )
        return 1
    if args.exact:
        check.require(
            size == args.partition_size,
            "the image is exactly as large as the partition",
            "(%d bytes)" % size,
        )

    image = open(args.image, "rb").read()

    try:
        footer = parse_footer(image)
    except AssertionError as exc:
        check.fail("the image carries an AVB footer", "(%s)" % exc)
        print("\nFAIL: %s" % exc)
        return 1

    check.ok(
        "the image carries an AVB footer",
        "(footer %d.%d, original image %d bytes, vbmeta at %d, %d bytes)"
        % (
            footer["major"],
            footer["minor"],
            footer["original_image_size"],
            footer["vbmeta_offset"],
            footer["vbmeta_size"],
        ),
    )
    check.require(footer["major"] == 1 and footer["minor"] == 0,
                  "the footer version is 1.0")
    check.require(
        footer["original_image_size"] % AVB_ALIGNMENT == 0,
        "the footer's image size is 4096 byte aligned",
        "(0x%x)" % footer["original_image_size"],
    )
    check.require(
        footer["vbmeta_offset"] == footer["original_image_size"],
        "the vbmeta blob follows the boot content",
        "(offset %d == original image size)" % footer["vbmeta_offset"],
    )
    check.require(
        footer["vbmeta_offset"] + footer["vbmeta_size"] <= size - FOOTER_SIZE,
        "the vbmeta blob ends before the footer",
    )

    # A footer can be present and still describe a different kernel - that is
    # the "stale footer" case the repack path produces when the stock tail is
    # carried over.  Compare against the boot header instead of trusting it.
    try:
        end = content_end(image)
        check.require(
            footer["original_image_size"] == end,
            "the footer describes this image",
            "(original image size %d, boot payload ends at %d)"
            % (footer["original_image_size"], end),
        )
    except (AssertionError, ValueError) as exc:
        check.fail("the boot header can be parsed", "(%s)" % exc)

    try:
        vbmeta = parse_vbmeta(image, footer["vbmeta_offset"], footer["vbmeta_size"])
    except AssertionError as exc:
        check.fail("the vbmeta blob is valid", "(%s)" % exc)
        print("\nFAIL: %s" % exc)
        return 1

    check.ok(
        "the vbmeta blob is valid",
        "(vbmeta %d.%d, algorithm %d, rollback index %d, flags 0x%x)"
        % (
            vbmeta["version"][0],
            vbmeta["version"][1],
            vbmeta["algorithm"],
            vbmeta["rollback_index"],
            vbmeta["flags"],
        ),
    )

    descriptors = list(parse_hash_descriptors(vbmeta["descriptors"]))
    matching = [d for d in descriptors if d["partition_name"] == args.partition_name]
    if not check.require(
        bool(matching),
        "the vbmeta has a hash descriptor for %s" % args.partition_name,
        "(%d hash descriptor(s): %s)"
        % (len(descriptors), ", ".join(repr(d["partition_name"]) for d in descriptors) or "none"),
    ):
        print("\nFAIL: no hash descriptor for %s" % args.partition_name)
        return 1

    descriptor = matching[0]
    check.require(
        descriptor["image_size"] == footer["original_image_size"],
        "the hash descriptor covers the footer's image size",
        "(%d bytes)" % descriptor["image_size"],
    )
    check.require(
        descriptor["hash_algorithm"] == "sha256",
        "the hash algorithm is sha256",
        "(%r)" % descriptor["hash_algorithm"],
    )
    if descriptor["hash_algorithm"] == "sha256":
        # AVB hashes the salt first, then the image bytes (avbtool verifies
        # with `ha.update(salt); ha.update(data)`).
        digest = hashlib.sha256(
            descriptor["salt"] + image[:descriptor["image_size"]]
        ).digest()
        check.require(
            digest == descriptor["digest"],
            "the hash descriptor matches the image content",
            "(sha256 of salt + image, salt %s)" % descriptor["salt"].hex(),
        )

    props = parse_properties(vbmeta["descriptors"])
    for key, value in expected.items():
        if key not in props:
            check.fail("the prop %s is set" % key)
            continue
        if value is not None and props[key] != value:
            check.fail(
                "the prop %s is %r" % (key, value),
                "(the image says %r)" % props[key],
            )
        else:
            check.ok("the prop %s is set" % key, "(%r)" % props[key])

    if check.failures:
        print(
            "\nFAIL: %d check(s) failed - this boot image would not boot from "
            "the boot partition." % check.failures
        )
        return 1

    print(
        "\nOK: the image carries an AVB footer and a chained vbmeta that "
        "describes it (%d bytes, footer %s)." % (size, "AVBf")
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
