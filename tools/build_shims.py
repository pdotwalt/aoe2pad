#!/usr/bin/env python3
"""Standalone iPadOS runtime shim compiler (zero proprietary game binaries needed).

Uses `tools/shim_symbols.json` (public Apple macOS SDK symbol names) to compile
`SteamIPCShim.dylib` and `AoeCompat_*.dylib` on any macOS host or GitHub Actions
`macos-15` runner, verifies every expected symbol is exported, and packs a delta
tarball (`Frameworks/*.dylib`) ready to patch into an unsigned IPA.
"""
from __future__ import annotations

import argparse
import json
import re
import shutil
import subprocess
import sys
import tarfile
from pathlib import Path
from typing import List, Set

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "tools"))

import build_app
import sdk_survey


def nm_defined_exports(dylib: Path) -> Set[str]:
    proc = subprocess.run(["xcrun", "nm", "-gU", str(dylib)], capture_output=True, text=True, check=True)
    out: Set[str] = set()
    for line in proc.stdout.splitlines():
        parts = line.split()
        if parts:
            out.add(parts[-1])
    return out


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--manifest", type=Path, default=ROOT / "tools/shim_symbols.json")
    ap.add_argument("--out-tgz", type=Path, required=True)
    ap.add_argument("--work-dir", type=Path, default=ROOT / "build/shims-work")
    ap.add_argument("--only", type=str, default="", help="Comma-separated lib_names to build (default: all)")
    ap.add_argument("--simulator", action="store_true")
    args = ap.parse_args()

    manifest = json.loads(args.manifest.read_text(encoding="utf-8"))
    only_set = {x.strip() for x in args.only.split(",") if x.strip()}

    sdk_name = "iphonesimulator" if args.simulator else "iphoneos"
    clang_target = "arm64-apple-ios15.0-simulator" if args.simulator else "arm64-apple-ios15.0"
    sdk_path = Path(build_app.run_cmd(["xcrun", "--sdk", sdk_name, "--show-sdk-path"]).stdout.strip())
    sdk_index = sdk_survey.IOSSDKIndex(sdk_path)
    sdk_classes = sdk_index.declared_objc_classes()

    work = args.work_dir.resolve()
    if work.exists():
        shutil.rmtree(work)
    fw_dir = work / "Frameworks"
    fw_dir.mkdir(parents=True, exist_ok=True)

    # 1. Extract real public macOS NSString* constants for all symbols in manifest.
    all_syms: Set[str] = set()
    for entry in manifest:
        all_syms.update(entry["symbols"])
    print(f"[1/4] Extracting real macOS public string constants ({len(all_syms)} symbols)...", flush=True)
    constants = sdk_survey.extract_macos_string_constants(all_syms)
    print(f"      Extracted {len(constants)} constants.", flush=True)

    # 2. Always compile SteamIPCShim.dylib first (AppKit links against it).
    print("[2/4] Compiling SteamIPCShim.dylib...", flush=True)
    inc_common = str(ROOT / "runtime/common")
    inc_steam = str(ROOT / "runtime/steam")
    ipc_shim = fw_dir / "SteamIPCShim.dylib"
    build_app.run_cmd([
        "xcrun", "clang", "-O2", "-target", clang_target, "-isysroot", str(sdk_path),
        "-dynamiclib", str(ROOT / "runtime/steam/SteamIPCHost.c"),
        f"-Wl,-reexport_library,{sdk_path}/usr/lib/libSystem.tbd",
        "-Wl,-install_name,@executable_path/Frameworks/SteamIPCShim.dylib",
        "-o", str(ipc_shim),
    ])

    appkit_sources = [
        ROOT / "runtime/common/BenchmarkHarness.m",
        ROOT / "runtime/appkit/AppLifecycle.m",
        ROOT / "runtime/appkit/WindowViewHost.m",
        ROOT / "runtime/appkit/GameBridge.m",
        ROOT / "runtime/appkit/TesterLink.m",
        ROOT / "runtime/appkit/ScreenCompat.m",
        ROOT / "runtime/appkit/EventCompat.m",
        ROOT / "runtime/appkit/AppKitMisc.m",
        ROOT / "runtime/system/AudioCompat.m",
        ROOT / "runtime/system/CalendarLocaleCompat.mm",
        ROOT / "runtime/system/SteamFileBridge.m",
        ROOT / "runtime/steam/SteamEngineHost.c",
        ROOT / "runtime/steam/SteamAuth.m",
        ROOT / "runtime/steam/SteamRoute.m",
        ROOT / "runtime/host/DataDownloader.m",
        ROOT / "runtime/host/AppDelegate.m",
    ]
    metal_sources = [ROOT / "runtime/graphics/MetalCompat.m"]
    cg_sources = [ROOT / "runtime/graphics/CoreGraphicsCompat.m", ROOT / "runtime/steam/SteamClientCompat.m"]
    cv_sources = [ROOT / "runtime/graphics/CoreVideoCompat.m"]
    misc_sources = [ROOT / "runtime/system/MiscSystemCompat.m"]
    steam_client_sources = [ROOT / "runtime/steam/SteamClientCompat.m"]

    # Always build AppKit before CoreGraphics.
    ordered = sorted(manifest, key=lambda x: (0 if x["lib_name"] == "AppKit" else 1, x["lib_name"]))
    built_files: List[Path] = []
    if not only_set or "SteamIPCShim" in only_set:
        built_files.append(ipc_shim)

    # If this Xcode's iPhoneOS.sdk CoreAudio.tbd lacks macOS HAL symbols (present on iPadOS 27 runtime),
    # synthesize a minimal TBD pointing to /System/Library/Frameworks/CoreAudio.framework/CoreAudio
    # so __DATA,__interpose binds cleanly at load time with exact two-level namespace.
    ca_exports = sdk_index.exported_symbols("/System/Library/Frameworks/CoreAudio.framework/CoreAudio") or set()
    coreaudio_link_flags = ["-framework", "CoreAudio"]
    if "_AudioObjectGetPropertyData" not in ca_exports:
        ca_tbd = work / "CoreAudioHAL.tbd"
        ca_tbd.write_text(
            "--- !tapi-tbd\n"
            "tbd-version: 4\n"
            f"targets: [ {sdk_index.target_arch} ]\n"
            "install-name: '/System/Library/Frameworks/CoreAudio.framework/CoreAudio'\n"
            "exports:\n"
            f"  - targets: [ {sdk_index.target_arch} ]\n"
            "    symbols: [\n"
            "      _AudioObjectGetPropertyData,\n"
            "      _AudioObjectGetPropertyDataSize,\n"
            "      _AudioObjectSetPropertyData,\n"
            "      _AudioObjectHasProperty,\n"
            "      _AudioObjectAddPropertyListener,\n"
            "      _AudioObjectRemovePropertyListener\n"
            "    ]\n"
            "...\n",
            encoding="utf-8",
        )
        coreaudio_link_flags = [str(ca_tbd)]

    print("[3/4] Compiling AoeCompat_*.dylib shims...", flush=True)
    for entry in ordered:
        lib_name = entry["lib_name"]
        need_for_dep = (lib_name == "AppKit" and "CoreGraphics" in only_set)
        if only_set and lib_name not in only_set and not need_for_dep:
            continue

        dylib_name = f"AoeCompat_{lib_name}.dylib"
        install_name = f"@executable_path/Frameworks/{dylib_name}"
        extra_srcs: List[Path] = []
        extra_flags: List[str] = []

        if lib_name == "AppKit":
            extra_srcs = appkit_sources
            extra_flags = [
                str(ipc_shim),
                "-framework", "UIKit", "-framework", "QuartzCore", "-framework", "GameController",
                "-framework", "Metal", "-framework", "CoreGraphics", "-framework", "AudioToolbox",
                "-framework", "AVFoundation", *coreaudio_link_flags, "-framework", "CoreImage",
                "-framework", "ImageIO", "-framework", "Security", "-framework", "Network", "-framework", "ReplayKit",
                "-framework", "CoreMedia", "-framework", "CoreVideo", "-lc++", "-lz",
                "-Wl,-alias,_OBJC_CLASS_$_AoeNSColor,_OBJC_CLASS_$_NSColor",
                "-Wl,-alias,_OBJC_METACLASS_$_AoeNSColor,_OBJC_METACLASS_$_NSColor",
            ]
        elif lib_name == "Metal":
            extra_srcs = metal_sources
            extra_flags = ["-framework", "Metal", "-framework", "UIKit"]
        elif lib_name == "CoreGraphics":
            extra_srcs = cg_sources
            extra_flags = [
                "-framework", "UIKit", "-framework", "Metal", "-framework", "GameController",
                str(fw_dir / "AoeCompat_AppKit.dylib"),
            ]
        elif lib_name == "CoreVideo":
            extra_srcs = cv_sources
            extra_flags = ["-framework", "UIKit", "-framework", "QuartzCore"]
        elif lib_name in ("CoreServices", "Carbon", "Security"):
            extra_srcs = misc_sources
            if lib_name == "Security":
                extra_flags = ["-framework", "Security"]
        elif lib_name in ("ApplicationServices", "DiskArbitration"):
            extra_srcs = steam_client_sources
            extra_flags = ["-framework", "UIKit", "-framework", "CoreGraphics"]
        elif lib_name == "CoreAudio":
            extra_srcs = [ROOT / "runtime/system/AudioCompat.m"]
            extra_flags = ["-framework", "AudioToolbox", "-framework", "AVFoundation", "-framework", "CoreAudio"]
        elif lib_name == "AudioUnit":
            extra_flags = ["-Wl,-reexport_framework,AudioToolbox"]

        impl_syms, impl_classes = build_app.scan_implemented(extra_srcs)
        stub_src = work / f"stub_{lib_name}.m"
        stub_src.write_text(
            build_app.emit_stub_source(lib_name, entry["symbols"], impl_syms, impl_classes, sdk_classes, constants),
            encoding="utf-8",
        )

        obj_files: List[str] = []
        for idx, src in enumerate([stub_src, *extra_srcs]):
            obj = work / f"{lib_name}_{idx}_{src.stem}.o"
            cc = [
                "xcrun", "clang", "-O2", "-target", clang_target, "-isysroot", str(sdk_path),
                "-I", inc_common, "-I", inc_steam, "-I", str(ROOT / "runtime/appkit"),
            ]
            if src.suffix == ".mm":
                cc += ["-fobjc-arc", "-std=c++17"]
            elif src.suffix == ".m":
                cc += ["-fobjc-arc"]
            else:
                cc += ["-std=c11"]
            cc += ["-c", str(src), "-o", str(obj)]
            build_app.run_cmd(cc)
            obj_files.append(str(obj))

        out_dylib = fw_dir / dylib_name
        cmd = [
            "xcrun", "clang", "-O2", "-target", clang_target, "-isysroot", str(sdk_path),
            "-dynamiclib", *obj_files,
            "-framework", "Foundation",
            f"-Wl,-install_name,{install_name}",
            "-Wl,-compatibility_version,1000.0",
            *extra_flags,
            "-o", str(out_dylib),
        ]
        for reex in entry.get("reexports", []):
            fw_m = re.search(r"/([^/]+)\.framework/", reex)
            if fw_m:
                flag = f"-Wl,-reexport_framework,{fw_m.group(1)}"
                if flag not in cmd:
                    cmd.append(flag)
            else:
                tbd = sdk_index._resolve_tbd(reex)
                if tbd:
                    cmd.append(f"-Wl,-reexport_library,{tbd}")
        build_app.run_cmd(cmd)

        # Verify every expected symbol in the manifest is actually exported.
        exported = nm_defined_exports(out_dylib)
        missing = [s for s in entry["symbols"] if s not in exported]
        if missing:
            raise SystemExit(f"ERROR: {dylib_name} missing expected exports: {missing}")

        if not only_set or lib_name in only_set:
            built_files.append(out_dylib)
        print(f"      OK {dylib_name} ({out_dylib.stat().st_size / 1024:.1f} KB, {len(exported)} exports)", flush=True)

    args.out_tgz.parent.mkdir(parents=True, exist_ok=True)
    with tarfile.open(args.out_tgz, "w:gz") as tf:
        for p in built_files:
            tf.add(p, arcname=f"Frameworks/{p.name}")
    print(f"[4/4] Packed {args.out_tgz} ({args.out_tgz.stat().st_size / 1024:.1f} KB, {len(built_files)} dylibs)", flush=True)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
