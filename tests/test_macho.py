#!/usr/bin/env python3
"""Unit tests for pure-Python Mach-O arm64 parsing & header-only iOS retargeting."""
import hashlib
import struct
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "tools"))
import macho


def build_synthetic_macho(
    *,
    filetype: int = macho.MH_EXECUTE,
    use_legacy_min_macosx: bool = False,
    dylibs=None,
    entryoff: int = 0x4120,
) -> bytes:
    """Build a valid minimal arm64 Mach-O with padding, __TEXT/__text section, and load commands."""
    dylibs = dylibs or [
        "/System/Library/Frameworks/AppKit.framework/Versions/C/AppKit",
        "/usr/lib/libSystem.B.dylib",
    ]
    section_offset = 0x1000
    text_bytes = bytes((i * 37 + 13) & 0xFF for i in range(256))

    cmds = []
    # LC_SEGMENT_64 (__TEXT with 1 section __text)
    seg_hdr = struct.pack(
        "<II16sQQQQiiii",
        macho.LC_SEGMENT_64,
        72 + 80,
        b"__TEXT".ljust(16, b"\0"),
        0x100000000,
        0x4000,
        0,
        section_offset + len(text_bytes),
        5,
        5,
        1,
        0,
    )
    sect_hdr = struct.pack(
        "<16s16sQQIIIIIIII",
        b"__text".ljust(16, b"\0"),
        b"__TEXT".ljust(16, b"\0"),
        0x100001000,
        len(text_bytes),
        section_offset,
        2,
        0,
        0,
        0x80000400,
        0,
        0,
        0,
    )
    cmds.append(seg_hdr + sect_hdr)

    if use_legacy_min_macosx:
        cmds.append(struct.pack("<IIII", macho.LC_VERSION_MIN_MACOSX, 16, 0x000D0000, 0x000E0000))
    else:
        cmds.append(struct.pack("<6I", macho.LC_BUILD_VERSION, 24, macho.PLATFORM_MACOS, 0x000E0000, 0x000E0000, 0))

    if filetype == macho.MH_EXECUTE:
        cmds.append(struct.pack("<IIQQ", macho.LC_MAIN, 24, entryoff, 0))

    for d in dylibs:
        enc = d.encode() + b"\0"
        sz = macho._align8(24 + len(enc))
        cmds.append(struct.pack("<6I", macho.LC_LOAD_DYLIB, sz, 24, 0, 0x10000, 0x10000) + enc + b"\0" * (sz - 24 - len(enc)))

    blob = b"".join(cmds)
    header = struct.pack(
        "<8I",
        macho.MH_MAGIC_64,
        macho.CPU_TYPE_ARM64,
        0,
        filetype,
        len(cmds),
        len(blob),
        0x200085,
        0,
    )
    pad = b"\0" * (section_offset - len(header) - len(blob))
    return header + blob + pad + text_bytes


def wrap_in_fat(arm64_slice: bytes) -> bytes:
    """Wrap an arm64 slice plus a dummy x86_64 slice in a universal fat binary."""
    dummy_x86 = b"\xcf\xfa\xed\xfe" + b"\0" * 124
    off1 = 0x1000
    off2 = 0x2000
    fat_hdr = struct.pack(">II", macho.FAT_MAGIC, 2)
    arch1 = struct.pack(">iiIII", 0x01000007, 3, off1, len(dummy_x86), 12)
    arch2 = struct.pack(">iiIII", macho.CPU_TYPE_ARM64, 0, off2, len(arm64_slice), 12)
    out = bytearray(off2 + len(arm64_slice))
    out[: len(fat_hdr) + 40] = fat_hdr + arch1 + arch2
    out[off1 : off1 + len(dummy_x86)] = dummy_x86
    out[off2 : off2 + len(arm64_slice)] = arm64_slice
    return bytes(out)


class TestMachO(unittest.TestCase):
    def test_retarget_executable_preserves_sections_and_entry(self):
        raw = build_synthetic_macho()
        before_sec_hash = macho.sections_sha256(raw)
        dep_map = {
            "/System/Library/Frameworks/AppKit.framework/AppKit": "@executable_path/Frameworks/AoeCompat_AppKit.dylib"
        }
        out, report = macho.retarget_to_ios(raw, dep_map, preserve_executable=True)
        info = macho.inspect_arm64(out)

        self.assertEqual(info.filetype, macho.MH_EXECUTE)
        self.assertEqual(info.platform, macho.PLATFORM_IOS)
        self.assertEqual(info.entryoff, 0x4120)
        self.assertIn("@executable_path/Frameworks/AoeCompat_AppKit.dylib", info.dylibs)
        self.assertIn("/usr/lib/libSystem.B.dylib", info.dylibs)
        self.assertEqual(macho.sections_sha256(out), before_sec_hash)
        self.assertFalse(report["instructions_changed"])

    def test_fat_thinning_and_legacy_version_upgrade(self):
        thin = build_synthetic_macho(filetype=macho.MH_DYLIB, use_legacy_min_macosx=True)
        fat = wrap_in_fat(thin)
        self.assertTrue(macho.is_macho_bytes(fat))
        out, _ = macho.retarget_to_ios(fat, preserve_executable=False)
        info = macho.inspect_arm64(out)
        self.assertEqual(info.platform, macho.PLATFORM_IOS)
        self.assertEqual(macho.sections_sha256(out), macho.sections_sha256(thin))

    def test_convert_executable_to_dylib(self):
        raw = build_synthetic_macho(filetype=macho.MH_EXECUTE)
        out, _ = macho.retarget_to_ios(raw, preserve_executable=False, install_name="@rpath/Converted.dylib")
        info = macho.inspect_arm64(out)
        self.assertEqual(info.filetype, macho.MH_DYLIB)
        self.assertIsNone(info.entryoff)
        self.assertEqual(info.install_name, "@rpath/Converted.dylib")


if __name__ == "__main__":
    unittest.main()
