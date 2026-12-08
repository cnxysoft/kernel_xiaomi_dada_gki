#!/usr/bin/env python3
"""Check that a boot image fits into the boot partition.

An image that is larger than the partition cannot be flashed.  fastboot
transfers it happily and then the bootloader refuses the write:

    fastboot flash boot_a boot.img
    Warning: skip copying boot_a image avb footer (boot_a partition size:
              100663296, boot_a image size: 101617664)
    Sending 'boot_a' (99236 KB)                        OKAY [  0.266s]
    Writing 'boot_a'                                   FAILED (remote:
              'Error flashing partition : 0000000B')

The boot_a partition of the Xiaomi 15 (dada) is 100663296 bytes.  The stock
boot_a.img was pulled off that partition, so its file size is exactly that
number - that is where the constant comes from.

Usage:
    check_bootimg_size.py <boot image> [--partition-size 100663296]
"""
import argparse
import os
import sys

# The size of the boot_a partition of the Xiaomi 15 (dada).  The stock
# boot_a.img was pulled off that partition, so its file size is exactly this
# number - the two facts are the same fact.
BOOT_PARTITION_SIZE = 100663296


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("image")
    ap.add_argument("--partition-size", type=int, default=BOOT_PARTITION_SIZE)
    ap.add_argument(
        "--exact",
        action="store_true",
        help="also require the image to be exactly as large as the partition",
    )
    args = ap.parse_args()

    if not os.path.isfile(args.image):
        print("FAIL: %s does not exist" % args.image)
        return 1

    size = os.path.getsize(args.image)
    print(
        "boot image : %s (%d bytes)" % (args.image, size)
    )
    print(
        "partition  : boot_a = %d bytes" % args.partition_size
    )

    if size > args.partition_size:
        print(
            "FAIL: the boot image is %d bytes, which is %d bytes larger than the "
            "boot partition (%d bytes).  fastboot will transfer it and the "
            "bootloader will refuse the write."
            % (size, size - args.partition_size, args.partition_size)
        )
        return 1

    if args.exact and size != args.partition_size:
        print(
            "FAIL: the boot image is %d bytes, expected exactly the partition "
            "size (%d bytes)" % (size, args.partition_size)
        )
        return 1

    print("OK: the boot image fits into the boot partition")
    return 0


if __name__ == "__main__":
    sys.exit(main())
