#!/usr/bin/python3 -I
# file-version.py <file.exe>: prints a Windows program's file version, e.g. 5.0.0.6331.
# Reads the VS_FIXEDFILEINFO block from its version resource, with the standard library only.
# Exits 1 when the file has none or can't be read, 2 on a usage error.

import mmap
import struct
import sys

# VS_FIXEDFILEINFO starts with this signature, then the struct version (1.0).
SIGNATURE = struct.pack("<II", 0xFEEF04BD, 0x00010000)


def file_version(path):
    with open(path, "rb") as f, mmap.mmap(f.fileno(), 0, access=mmap.ACCESS_READ) as data:
        # The version resource sits in .rsrc, near the end of the file.
        at = data.rfind(SIGNATURE)
        if at < 0:
            return None
        ms, ls = struct.unpack_from("<II", data, at + len(SIGNATURE))
    return f"{ms >> 16}.{ms & 0xFFFF}.{ls >> 16}.{ls & 0xFFFF}"


def main():
    if len(sys.argv) != 2:
        print("Usage: file-version.py <file.exe>", file=sys.stderr)
        return 2
    try:
        version = file_version(sys.argv[1])
    except (OSError, ValueError) as error:
        print(f"file-version.py: {error}", file=sys.stderr)
        return 1
    if version is None:
        return 1
    print(version)
    return 0


if __name__ == "__main__":
    sys.exit(main())
