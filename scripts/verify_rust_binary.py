#!/usr/bin/env python3
"""Verify Linux ARM ELF architecture and static linkage before packaging.

Uses Python's standard library so the same check runs on macOS and Linux.
This verifies build output, not whether arbitrary untrusted executables are safe.
"""
from __future__ import annotations

import argparse
import hashlib
import json
from pathlib import Path
import struct
import sys

TARGETS = {
    "aarch64-unknown-linux-musl": (2, 183),
    "armv7-unknown-linux-musleabihf": (1, 40),
}


def verify(data: bytes, target: str) -> dict:
    if target not in TARGETS:
        raise ValueError(f"unsupported target: {target}")
    elf_class, machine = TARGETS[target]
    if len(data) < 16 or data[:4] != b"\x7fELF":
        raise ValueError("not an ELF binary")
    if data[4:7] != bytes((elf_class, 1, 1)):
        raise ValueError("wrong ELF class, byte order or version")
    header = struct.Struct("<HHIQQQIHHHHHH" if elf_class == 2 else "<HHIIIIIHHHHHH")
    program = struct.Struct("<IIQQQQQQ" if elf_class == 2 else "<IIIIIIII")
    dynamic = struct.Struct("<qQ" if elf_class == 2 else "<iI")

    def region(offset, size):
        if offset < 0 or size < 0 or offset + size > len(data):
            raise ValueError("truncated ELF structure")
        return data[offset:offset + size]

    fields = header.unpack(region(16, header.size))
    kind, actual_machine, version, entry, phoff, _, flags, ehsize, phsize, phnum = fields[:10]
    if kind not in (2, 3) or actual_machine != machine or version != 1 or entry == 0:
        raise ValueError("wrong architecture or not an executable")
    if ehsize != 16 + header.size or phsize != program.size or not 0 < phnum < 65535:
        raise ValueError("invalid or unsupported ELF program table")
    if elf_class == 1 and (flags & 0xFF000000 != 0x05000000 or flags & 0x600 != 0x400):
        raise ValueError("ARM binary must use EABI5 and the hard-float ABI")
    region(phoff, phnum * phsize)
    loads = 0
    for index in range(phnum):
        segment = program.unpack(region(phoff + index * phsize, phsize))
        segment_type = segment[0]
        if elf_class == 2:
            offset, size, memory_size = segment[2], segment[5], segment[6]
        else:
            offset, size, memory_size = segment[1], segment[4], segment[5]
        if segment_type == 3:
            raise ValueError("PT_INTERP requires a dynamic loader")
        if segment_type == 1:
            if size > memory_size:
                raise ValueError("invalid load segment size")
            region(offset, size)
            loads += 1
        if segment_type == 2:
            content = region(offset, size)
            if not size or size % dynamic.size:
                raise ValueError("invalid dynamic table size")
            terminated = False
            for position in range(0, size, dynamic.size):
                tag, _ = dynamic.unpack_from(content, position)
                if tag == 1:
                    raise ValueError("DT_NEEDED requires a shared library")
                if tag == 0:
                    terminated = True
                    break
            if not terminated:
                raise ValueError("unterminated dynamic table")
    if not loads:
        raise ValueError("executable has no loadable segments")
    return {
        "target": target,
        "elf_bits": 64 if elf_class == 2 else 32,
        "static": True,
        "size_bytes": len(data),
        "sha256": hashlib.sha256(data).hexdigest(),
    }


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--target", choices=tuple(TARGETS), required=True)
    parser.add_argument("binary", type=Path)
    args = parser.parse_args(argv)
    try:
        result = verify(args.binary.read_bytes(), args.target)
    except (OSError, ValueError, struct.error) as error:
        print(f"binary verification failed: {error}", file=sys.stderr)
        return 1
    print(json.dumps(result, indent=2))
    return 0


if __name__ == "__main__":
    sys.exit(main())
