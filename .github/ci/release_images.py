"""Recognise the executable layouts produced by the release toolchain."""

import argparse
from pathlib import Path
import re
import struct


def elf(data):
    if len(data) < 64 or not data.startswith(b"\x7fELF\x02\x01\x01"):
        return None
    kind, cpu, version, entry, table, sections = struct.unpack_from("<HHIQQQ", data, 16)
    header, width, count, sh_width, sh_count = struct.unpack_from("<5H", data, 52)
    if (version != 1 or kind not in (2, 3) or header != 64 or width != 56
            or table < header or table + width * count > len(data)
            or (sections and (sh_width != 64 or not sh_count
                              or sections + sh_width * sh_count > len(data)))):
        return None
    executable = False
    interpreter = False
    for i in range(count):
        segment, flags, offset, address, _, size, memory = struct.unpack_from(
            "<II5Q", data, table + i * width)
        if size and offset + size > len(data):
            return None
        if segment == 1:  # PT_LOAD
            if size > memory:
                return None
            if flags & 1 and entry and address <= entry < address + size:
                executable = True
        if segment == 3:  # PT_INTERP distinguishes a dynamic PIE from a library.
            interpreter = size > 1 and data[offset + size - 1] == 0
    if executable and (kind == 2 or interpreter):
        return {62: "x86_64-linux", 183: "aarch64-linux"}.get(cpu)
    return None


# <mach-o/loader.h> dylib_command variants that load another image.
DYLIB_LOADS = {
    0xC,         # LC_LOAD_DYLIB
    0x80000018,  # LC_LOAD_WEAK_DYLIB
    0x8000001F,  # LC_REEXPORT_DYLIB
    0x20,        # LC_LAZY_LOAD_DYLIB
    0x80000023,  # LC_LOAD_UPWARD_DYLIB
}


def macho(data):
    if len(data) < 32 or not data.startswith(b"\xcf\xfa\xed\xfe"):
        return None
    cpu, _, kind, count, size = struct.unpack_from("<5I", data, 4)
    stop = 32 + size
    if kind != 2 or stop > len(data):  # MH_EXECUTE
        return None
    position = 32
    entry = 0
    code = []
    imports = []
    for _ in range(count):
        if position + 8 > stop:
            return None
        command, length = struct.unpack_from("<II", data, position)
        if length < 8 or position + length > stop:
            return None
        if command == 0x19:  # LC_SEGMENT_64
            if length < 72:
                return None
            offset, size, _, protection, sections = struct.unpack_from("<QQIII", data, position + 40)
            if 72 + sections * 80 > length or offset + size > len(data):
                return None
            if protection & 4:
                code.append(range(offset, offset + size))
        elif command == 0x80000028:  # LC_MAIN
            if length != 24:
                return None
            entry, = struct.unpack_from("<Q", data, position + 8)
        elif command in DYLIB_LOADS:
            if length < 24:
                return None
            offset, = struct.unpack_from("<I", data, position + 8)
            if not 24 <= offset < length:
                return None
            name, terminator, _ = data[position + offset:position + length].partition(b"\0")
            if not name or not terminator:
                return None
            imports.append(name)
        position += length
    if position == stop and entry >= stop and any(entry in region for region in code):
        for name in imports:
            leaf = name.rsplit(b"/", 1)[-1]
            if (b"openssl.framework" in name.lower().split(b"/")
                    or re.match(rb"(?:libssl|libcrypto|openssl)(?:[^a-z]|$)", leaf, re.I)):
                raise ValueError(f"macOS executable has a prohibited direct dependency on {name!r}")
        if b"/usr/lib/libSystem.B.dylib" not in imports:
            raise ValueError("macOS executable has no expected libSystem import")
        return {0x01000007: "x86_64-darwin", 0x0100000C: "aarch64-darwin"}.get(cpu)
    return None


def pe(data):
    if len(data) < 64 or not data.startswith(b"MZ"):
        return None
    offset, = struct.unpack_from("<I", data, 60)
    if offset < 64 or offset + 26 > len(data) or data[offset:offset + 4] != b"PE\0\0":
        return None
    cpu, sections = struct.unpack_from("<HH", data, offset + 4)
    size, flags, magic = struct.unpack_from("<HHH", data, offset + 20)
    table = offset + 24 + size
    end = table + 40 * sections
    if (not flags & 2 or flags & 0x2000 or end > len(data)
            or size < {0x20B: 112, 0x10B: 96}.get(magic, 65536)):
        return None
    entry, = struct.unpack_from("<I", data, offset + 40)
    executable = False
    for i in range(table, end, 40):
        address, raw_size, raw_start = struct.unpack_from("<III", data, i + 12)
        protection, = struct.unpack_from("<I", data, i + 36)
        if raw_size and (raw_start < end or raw_start + raw_size > len(data)):
            return None
        if protection & 0x20000000 and entry and address <= entry < address + raw_size:
            executable = True
    if executable:
        return {(0x8664, 0x20B): "x86_64-win64", (0x14C, 0x10B): "i386-win32"}.get((cpu, magic))
    return None


def identify(data):
    """Check the executable layout and enforce macOS direct linkage policy."""
    return elf(data) or macho(data) or pe(data)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("target")
    parser.add_argument("binary", type=Path)
    args = parser.parse_args()
    try:
        actual = identify(args.binary.read_bytes())
    except (OSError, ValueError) as error:
        parser.error(str(error))
    if actual != args.target:
        parser.error(f"{args.binary} is not a valid {args.target} executable")
    print(f"Verified {args.binary} for {actual}")
