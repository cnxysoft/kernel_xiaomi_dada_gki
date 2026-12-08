#!/usr/bin/env python3
"""Extract the kernel configuration embedded in a kernel Image (IKCONFIG).

The stock kernel was built with CONFIG_IKCONFIG_PROC=y, so the whole
.config is compressed into the Image behind the "IKCFG_ST" magic.
Extracting it gives the OEM's exact configuration, which is the reference
for every configuration difference we have to look at.
"""
import gzip
import sys


def extract(path):
    data = open(path, "rb").read()
    magic = b"IKCFG_ST"
    pos = data.find(magic)
    if pos < 0:
        return None
    start = pos + len(magic)
    end = data.find(b"IKCFG_ED", start)
    if end < 0:
        end = len(data)
    blob = data[start:end]
    try:
        return gzip.decompress(blob)
    except Exception:
        pass
    try:
        import zlib
        return zlib.decompress(blob, 16 + zlib.MAX_WBITS)
    except Exception as exc:  # pragma: no cover
        print(f"decompress failed: {exc}", file=sys.stderr)
        return None


if __name__ == "__main__":
    src = sys.argv[1]
    dst = sys.argv[2] if len(sys.argv) > 2 else None
    cfg = extract(src)
    if cfg is None:
        print(f"no embedded config in {src}")
        sys.exit(1)
    text = cfg.decode("utf-8", "replace")
    if dst:
        open(dst, "w", encoding="utf-8", newline="\n").write(text)
        print(f"wrote {dst} ({len(text.splitlines())} lines)")
    else:
        print(text)
