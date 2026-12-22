#!/usr/bin/env python3
"""Unit tests for static iPhoneOS.sdk .tbd parser & runtime symbol scanner."""
import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "tools"))

import sdk_survey
import build_app

SAMPLE_TBD_V4 = """--- !tapi-tbd
tbd-version:     4
targets:         [ armv7-ios, arm64-ios, arm64e-ios ]
install-name:    '/System/Library/Frameworks/Metal.framework/Metal'
reexported-libraries:
  - targets:         [ arm64-ios, arm64e-ios ]
    libraries:       [ '/usr/lib/libSystem.B.dylib' ]
exports:
  - targets:         [ arm64-ios, arm64e-ios ]
    symbols:         [ _MTLCreateSystemDefaultDevice, '_MTLCopyAllDevices' ]
    objc-classes:    [ MTLTextureDescriptor, MTLRenderPipelineDescriptor ]
...
"""

SAMPLE_TBD_V5_JSON = """{
  "tapi_tbd_version": 5,
  "main_library": {
    "exported_symbols": [
      {
        "targets": ["arm64-ios"],
        "data": {
          "global": ["_CGDisplayBounds"],
          "objc_class": ["NSObject"]
        }
      }
    ],
    "reexported_libraries": [
      {
        "targets": ["arm64-ios"],
        "names": ["/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation"]
      }
    ]
  }
}"""


class TestSDKSurvey(unittest.TestCase):
    def test_parse_tbd_v4_yaml(self):
        syms, reex = sdk_survey.parse_tbd_exports(SAMPLE_TBD_V4)
        self.assertIn("_MTLCreateSystemDefaultDevice", syms)
        self.assertIn("_MTLCopyAllDevices", syms)
        self.assertIn("_OBJC_CLASS_$_MTLTextureDescriptor", syms)
        self.assertIn("_OBJC_METACLASS_$_MTLTextureDescriptor", syms)
        self.assertEqual(reex, ["/usr/lib/libSystem.B.dylib"])

    def test_parse_tbd_v5_json(self):
        syms, reex = sdk_survey.parse_tbd_exports(SAMPLE_TBD_V5_JSON)
        self.assertIn("_CGDisplayBounds", syms)
        self.assertIn("_OBJC_CLASS_$_NSObject", syms)
        self.assertEqual(reex, ["/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation"])

    def test_runtime_implemented_scanner_detects_core_shims(self):
        appkit_files = [
            ROOT / "runtime/appkit/AppLifecycle.m",
            ROOT / "runtime/appkit/WindowViewHost.m",
            ROOT / "runtime/appkit/ScreenCompat.m",
            ROOT / "runtime/appkit/EventCompat.m",
            ROOT / "runtime/appkit/AppKitMisc.m",
        ]
        syms, classes = build_app.scan_implemented(appkit_files)
        for cls in ("NSApplication", "NSWindow", "NSView", "NSScreen", "NSEvent", "NSColor", "NSAlert", "NSCursor", "NSImage", "NSMenu"):
            self.assertIn(cls, classes, f"Missing detected ObjC class {cls}")
        self.assertIn("_NSApplicationMain", syms)
        self.assertIn("_NSApp", syms)

        cv_syms, _ = build_app.scan_implemented([ROOT / "runtime/graphics/CoreVideoCompat.m"])
        self.assertIn("_CVDisplayLinkCreateWithActiveCGDisplays", cv_syms)
        self.assertIn("_CVDisplayLinkStart", cv_syms)

        metal_syms, _ = build_app.scan_implemented([ROOT / "runtime/graphics/MetalCompat.m"])
        self.assertIn("_MTLCopyAllDevicesWithObserver", metal_syms)
        self.assertIn("_MTLRemoveDeviceObserver", metal_syms)

    def test_emit_stub_skips_implemented_symbols(self):
        code = build_app.emit_stub_source(
            "AppKit",
            ["_NSApplicationMain", "_OBJC_CLASS_$_NSWindow", "_OBJC_CLASS_$_NSDockTile", "_NSAppKitVersionNumber", "_SomeMissingMacFunc"],
            {"_NSApplicationMain", "_OBJC_CLASS_$_NSWindow", "_OBJC_METACLASS_$_NSWindow"},
            {"NSWindow"},
            set(),
            {"_NSAppKitVersionNumber": "2487"},
        )
        self.assertNotIn("NSApplicationMain", code)
        self.assertNotIn("AOE_DIAGNOSTIC_CLASS(NSWindow)", code)
        self.assertIn("AOE_DIAGNOSTIC_CLASS(NSDockTile)", code)
        self.assertIn('__asm__("_NSAppKitVersionNumber") = @"2487"', code)
        self.assertIn('__asm__("_SomeMissingMacFunc")', code)


if __name__ == "__main__":
    unittest.main()
