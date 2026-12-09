# Vendored `avbtool.py`

`avbtool.py` is the AVB image tool of the Android Open Source Project.  The
packaging pipeline uses one sub-command of it, `add_hash_footer`, to append the
AVB footer and the chained vbmeta blob to `boot.img`
(`scripts/add_avb_footer.sh`).  Without that footer the bootloader refuses the
image and the device drops back to fastboot about ten seconds after the flash -
`docs/BOOT_FROM_PARTITION_ROOTCAUSE.md` has the measurements.

`scripts/vendor/avbtool.py` is an **unmodified copy** of the upstream file.

## Upstream

| | |
| --- | --- |
| Project | Android Open Source Project, `external/avb` |
| URL | <https://android.googlesource.com/platform/external/avb> |
| Branch | `main-kernel` |
| Pinned commit | `0cf9e8f7384fbcfb0fd5890d1cc03738bf985d75` (2025-02-04, "avbtool: Add --set_verification_disabled_flag arg") |
| git blob of `avbtool.py` | `595936c88d24b6e571b303a23a0e7cfe2e185bc7` |
| Version | `avbtool 1.3.0` (`AVB_VERSION_MAJOR/MINOR/SUB` = 1/3/0) |
| sha256 of the copy | `e5a664a38db623da00f080219bc0ee60a640a9dc4a872803616fae4938ac749b` |
| Upstream `LICENSE` | copied to `scripts/vendor/LICENSE` (63 lines) |

The pin is the commit that introduced this exact blob: the file did not change
between it and the tip of `main-kernel` when it was vendored, and the next
commit that touches `avbtool.py` (`052379558f3ae482d1c81a635d07a9d48a805d28`,
2025-04-16, "Sort chained partitions") changes the blob, so the pin identifies
the file unambiguously.

`scripts/vendor/avbtool.py.sha256` pins the copy itself: the CI runs
`sha256sum -c` on it before the build, so a modified or truncated file is
caught before it can end up in a boot image.

## Why it is vendored instead of downloaded or installed

1. **The artefact has to stay reproducible.**  The bytes of the footer and the
   chained vbmeta are part of `boot.img`; the device-verified image has
   sha256 `888320a5d348f58f8c7b74da015690aae5a84799d4f5b9f7dda55e8704b7c3dc`.
   A moving branch would change that hash silently.  With a pinned copy the
   whole pipeline is offline and byte-for-byte reproducible.
2. **There is no release to depend on.**  `avbtool` is not on PyPI (an earlier
   revision of this repository tried that, see commit
   `34d4fc9 "build: get avbtool from the AOSP source instead of PyPI"`); the only
   distribution channel is the AOSP git server.  The CI used to clone
   `external/avb` (~100 MB, branch `main-kernel`) on every build just to get
   this one 200 KB script - a network dependency that could break the build
   without a change in this repository.
3. **A missing tool must fail loudly.**  A boot image without a footer does not
   boot.  With the tool inside the tree "missing" can only mean a broken
   checkout, and `scripts/add_avb_footer.sh` treats it as a hard error instead
   of shipping a bad image.
4. **Updating is a reviewable change.**  Bumping the pin is a normal commit:
   replace the file, update the table above, run
   `scripts/selftest_avb_footer.sh` and compare the generated image.

## License

The AOSP `external/avb` project is published under the Apache License 2.0.  Its
`LICENSE` points out that the repository uses more than one license and that
each file decides: `avbtool.py` carries the MIT permission notice in its header
("Copyright 2016, The Android Open Source Project"), which is kept verbatim at
the top of the vendored copy.  Vendoring the unmodified file together with its
notice and the upstream `LICENSE` in `scripts/vendor/LICENSE` satisfies both.
The Apache License 2.0 text is at <http://www.apache.org/licenses/LICENSE-2.0>.
