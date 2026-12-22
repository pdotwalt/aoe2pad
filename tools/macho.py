#!/usr/bin/env python3
"""Pure-Python Mach-O arm64 inspector and header-only iOS retargeter.

Modifies ONLY Mach-O load commands (LC_BUILD_VERSION platform and dylib paths).
Every code and data section is cryptographically verified byte-identical before
and after retargeting. Works on macOS, Windows, and Linux with stdlib only.
"""
from __future__ import annotations

import hashlib
import re
import struct
from dataclasses import dataclass
from pathlib import Path
from typing import Dict, List, Optional, Tuple

MH_MAGIC_64 = 0xFEEDFACF
FAT_MAGIC = 0xCAFEBABE
FAT_MAGIC_64 = 0xCAFEBABF
CPU_TYPE_ARM64 = 0x0100000C

MH_EXECUTE = 2
MH_DYLIB = 6

LC_SEGMENT_64 = 0x19
LC_LOAD_DYLIB = 0x0C
LC_ID_DYLIB = 0x0D
LC_LOAD_WEAK_DYLIB = 0x80000018
LC_REEXPORT_DYLIB = 0x8000001F
LC_LAZY_LOAD_DYLIB = 0x80000020
LC_LOAD_UPWARD_DYLIB = 0x80000023
LC_CODE_SIGNATURE = 0x1D
LC_VERSION_MIN_MACOSX = 0x24
LC_BUILD_VERSION = 0x32
LC_MAIN = 0x80000028

PLATFORM_MACOS = 1
PLATFORM_IOS = 2
PLATFORM_IOSSIMULATOR = 7

DYLIB_LOAD_COMMANDS = {
    LC_LOAD_DYLIB,
    LC_LOAD_WEAK_DYLIB,
    LC_REEXPORT_DYLIB,
    LC_LAZY_LOAD_DYLIB,
    LC_LOAD_UPWARD_DYLIB,
}
ALL_DYLIB_COMMANDS = DYLIB_LOAD_COMMANDS | {LC_ID_DYLIB}


def _align8(n: int) -> int:
    return (n + 7) & ~7


def _encode_version(major: int, minor: int = 0, patch: int = 0) -> int:
    return ((major & 0xFFFF) << 16) | ((minor & 0xFF) << 8) | (patch & 0xFF)


def is_macho_bytes(data: bytes) -> bool:
    if len(data) < 8:
        return False
    magic_be = struct.unpack_from(">I", data, 0)[0]
    magic_le = struct.unpack_from("<I", data, 0)[0]
    return magic_be in (FAT_MAGIC, FAT_MAGIC_64) or magic_le == MH_MAGIC_64


def extract_arm64_slice(data: bytes) -> bytes:
    """Return the thin arm64 Mach-O slice from a thin or universal binary."""
    if len(data) < 32:
        raise ValueError("File too small to be a Mach-O image")
    magic_be = struct.unpack_from(">I", data, 0)[0]
    if magic_be in (FAT_MAGIC, FAT_MAGIC_64):
        nfat = struct.unpack_from(">I", data, 4)[0]
        wide = magic_be == FAT_MAGIC_64
        stride = 32 if wide else 20
        for i in range(nfat):
            off = 8 + i * stride
            if wide:
                cputype, _, slice_off, slice_size = struct.unpack_from(">iiQQ", data, off)[:4]
            else:
                cputype, _, slice_off, slice_size = struct.unpack_from(">iiII", data, off)[:4]
            if cputype == CPU_TYPE_ARM64:
                return data[slice_off : slice_off + slice_size]
        raise ValueError("Universal Mach-O does not contain an arm64 slice")
    magic_le, cputype = struct.unpack_from("<II", data, 0)
    if magic_le != MH_MAGIC_64 or cputype != CPU_TYPE_ARM64:
        raise ValueError(f"Expected thin arm64 Mach-O (magic={hex(magic_le)}, cpu={hex(cputype)})")
    return data


@dataclass
class MachOInfo:
    filetype: int
    platform: Optional[int]
    entryoff: Optional[int]
    dylibs: List[str]
    install_name: Optional[str]
    sections: List[Tuple[str, int, int]]  # (seg,sect, file_offset, size)


def inspect_arm64(data: bytes) -> MachOInfo:
    """Parse header, platform, LC_MAIN, dylib dependencies, and section bounds."""
    thin = extract_arm64_slice(data)
    _, _, _, filetype, ncmds, sizeofcmds, _, _ = struct.unpack_from("<8I", thin, 0)
    offset = 32
    platform = None
    entryoff = None
    dylibs: List[str] = []
    install_name = None
    sections: List[Tuple[str, int, int]] = []
    for _ in range(ncmds):
        cmd, cmdsize = struct.unpack_from("<II", thin, offset)
        body = thin[offset : offset + cmdsize]
        if cmd == LC_SEGMENT_64:
            nsects = struct.unpack_from("<I", body, 64)[0]
            for i in range(nsects):
                sect_base = 72 + 80 * i
                sectname = body[sect_base : sect_base + 16].split(b"\0", 1)[0].decode("utf-8", "replace")
                segname = body[sect_base + 16 : sect_base + 32].split(b"\0", 1)[0].decode("utf-8", "replace")
                size, fileoff = struct.unpack_from("<QI", body, sect_base + 40)
                if fileoff > 0 and size > 0:
                    sections.append((f"{segname},{sectname}", fileoff, size))
        elif cmd == LC_BUILD_VERSION:
            platform = struct.unpack_from("<I", body, 8)[0]
        elif cmd == LC_VERSION_MIN_MACOSX and platform is None:
            platform = PLATFORM_MACOS
        elif cmd == LC_MAIN:
            entryoff = struct.unpack_from("<Q", body, 8)[0]
        elif cmd in ALL_DYLIB_COMMANDS:
            nameoff = struct.unpack_from("<I", body, 8)[0]
            name = body[nameoff:].split(b"\0", 1)[0].decode("utf-8")
            if cmd == LC_ID_DYLIB:
                install_name = name
            else:
                dylibs.append(name)
        offset += cmdsize
    return MachOInfo(
        filetype=filetype,
        platform=platform,
        entryoff=entryoff,
        dylibs=dylibs,
        install_name=install_name,
        sections=sections,
    )


def sections_sha256(data: bytes) -> str:
    """Compute SHA-256 across all non-zero-offset section bytes (ignores header/signature)."""
    thin = extract_arm64_slice(data)
    info = inspect_arm64(thin)
    h = hashlib.sha256()
    for _, fileoff, size in info.sections:
        h.update(thin[fileoff : fileoff + size])
    return h.hexdigest()


def flatten_framework_path(path: str) -> str:
    """Convert macOS versioned framework paths to flat iOS framework paths."""
    return re.sub(r"(\.framework)/Versions/[^/]+/", r"\1/", path)


def retarget_to_ios(
    source_bytes: bytes,
    dependency_map: Optional[Dict[str, str]] = None,
    *,
    preserve_executable: bool = True,
    install_name: Optional[str] = None,
    platform: int = PLATFORM_IOS,
    minos: Tuple[int, int, int] = (15, 0, 0),
    sdk: Tuple[int, int, int] = (18, 0, 0),
) -> Tuple[bytes, dict]:
    """Retarget a thin or universal macOS arm64 Mach-O image to iOS (platform 2).

    Returns (retargeted_bytes, report_dict). Raises ValueError if header padding
    is exceeded or if ANY code/data section byte changes.
    """
    thin = extract_arm64_slice(source_bytes)
    image = bytearray(thin)
    magic, cpu, subcpu, filetype, ncmds, sizeofcmds, flags, reserved = struct.unpack_from("<8I", image, 0)
    if magic != MH_MAGIC_64 or cpu != CPU_TYPE_ARM64 or filetype not in (MH_EXECUTE, MH_DYLIB):
        raise ValueError("Expected arm64 MH_EXECUTE or MH_DYLIB")

    dep_map = dependency_map or {}
    commands: List[bytearray] = []
    changes: List[dict] = []
    sections: List[Tuple[str, int, int]] = []
    first_section = len(image)
    saw_build_version = False
    saw_id_dylib = False

    offset = 32
    for _ in range(ncmds):
        cmd, cmdsize = struct.unpack_from("<II", image, offset)
        if cmdsize < 8 or offset + cmdsize > 32 + sizeofcmds:
            raise ValueError("Malformed Mach-O load command table")
        body = bytearray(image[offset : offset + cmdsize])

        if cmd == LC_SEGMENT_64:
            nsects = struct.unpack_from("<I", body, 64)[0]
            for i in range(nsects):
                sect_base = 72 + 80 * i
                sect_size, sect_off = struct.unpack_from("<QI", body, sect_base + 40)
                if sect_off:
                    first_section = min(first_section, sect_off)
                    sect_name = bytes(body[sect_base : sect_base + 16]).split(b"\0", 1)[0].decode("utf-8", "replace")
                    seg_name = bytes(body[sect_base + 16 : sect_base + 32]).split(b"\0", 1)[0].decode("utf-8", "replace")
                    sections.append((f"{seg_name},{sect_name}", sect_off, sect_size))

        if cmd == LC_MAIN and not preserve_executable:
            changes.append({"removed": "LC_MAIN"})
            offset += cmdsize
            continue

        if cmd == LC_VERSION_MIN_MACOSX:
            # Upgrade legacy LC_VERSION_MIN_MACOSX to LC_BUILD_VERSION(platform).
            body = bytearray(
                struct.pack(
                    "<6I",
                    LC_BUILD_VERSION,
                    24,
                    platform,
                    _encode_version(*minos),
                    _encode_version(*sdk),
                    0,
                )
            )
            saw_build_version = True
            changes.append({"upgraded": f"LC_VERSION_MIN_MACOSX->LC_BUILD_VERSION({platform})"})

        elif cmd == LC_BUILD_VERSION:
            struct.pack_into("<III", body, 8, platform, _encode_version(*minos), _encode_version(*sdk))
            saw_build_version = True
            changes.append({"platform": platform, "minos": f"{minos[0]}.{minos[1]}"})

        elif cmd in ALL_DYLIB_COMMANDS:
            nameoff = struct.unpack_from("<I", body, 8)[0]
            old = bytes(body[nameoff:]).split(b"\0", 1)[0].decode("utf-8")
            if cmd == LC_ID_DYLIB:
                saw_id_dylib = True
                new = install_name if install_name else old
            else:
                flat = flatten_framework_path(old)
                new = dep_map.get(old, dep_map.get(flat, flat))
            if new != old:
                encoded = new.encode("utf-8") + b"\0"
                body = body[:nameoff] + encoded
                body += b"\0" * (_align8(len(body)) - len(body))
                struct.pack_into("<I", body, 4, len(body))
                changes.append({"old": old, "new": new})

        commands.append(body)
        offset += cmdsize

    if not saw_build_version:
        commands.append(
            bytearray(
                struct.pack(
                    "<6I",
                    LC_BUILD_VERSION,
                    24,
                    platform,
                    _encode_version(*minos),
                    _encode_version(*sdk),
                    0,
                )
            )
        )
        changes.append({"added": f"LC_BUILD_VERSION({platform})"})

    if filetype == MH_EXECUTE and not preserve_executable and not saw_id_dylib:
        name = (install_name or "@rpath/Retargeted.dylib").encode("utf-8") + b"\0"
        size = _align8(24 + len(name))
        commands.append(bytearray(struct.pack("<6I", LC_ID_DYLIB, size, 24, 0, 0x10000, 0x10000) + name + b"\0" * (size - 24 - len(name))))
        changes.append({"added": f"LC_ID_DYLIB({install_name or '@rpath/Retargeted.dylib'})"})

    blob = b"".join(commands)
    if 32 + len(blob) > first_section:
        raise ValueError(
            f"Retargeted load commands ({32 + len(blob)} B) exceed existing Mach-O header padding ({first_section} B)"
        )

    image[32 : 32 + sizeofcmds] = b"\0" * sizeofcmds
    image[32 : 32 + len(blob)] = blob

    target_type = filetype if preserve_executable else MH_DYLIB
    target_flags = flags if preserve_executable else (flags & ~0x200000)
    struct.pack_into("<8I", image, 0, magic, cpu, subcpu, target_type, len(commands), len(blob), target_flags, reserved)

    result_bytes = bytes(image)
    # Cryptographic guarantee: zero code/data bytes modified.
    section_report = []
    for name, start, length in sections:
        before = thin[start : start + length]
        after = result_bytes[start : start + length]
        if before != after:
            raise ValueError(f"Section integrity violation: {name}")
        section_report.append({"name": name, "bytes": length, "sha256": hashlib.sha256(before).hexdigest()})

    report = {
        "source_sha256": hashlib.sha256(source_bytes).hexdigest(),
        "thin_sha256": hashlib.sha256(thin).hexdigest(),
        "output_sha256": hashlib.sha256(result_bytes).hexdigest(),
        "sections_sha256": sections_sha256(result_bytes),
        "sections_verified": len(section_report),
        "instructions_changed": False,
        "changes": changes,
    }
    return result_bytes, report


def retarget_file(
    source: Path,
    destination: Path,
    dependency_map: Optional[Dict[str, str]] = None,
    *,
    preserve_executable: bool = True,
    install_name: Optional[str] = None,
    platform: int = PLATFORM_IOS,
) -> dict:
    """Retarget a Mach-O file on disk without modifying the source."""
    out_bytes, report = retarget_to_ios(
        source.read_bytes(),
        dependency_map=dependency_map,
        preserve_executable=preserve_executable,
        install_name=install_name,
        platform=platform,
    )
    destination.parent.mkdir(parents=True, exist_ok=True)
    destination.write_bytes(out_bytes)
    destination.chmod(0o755)
    return report
