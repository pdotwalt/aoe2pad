#!/usr/bin/env python3
"""Zero-Simulator end-to-end iPadOS builder for AoE2Pad.

Runs directly on your MacBook Neo (Apple Silicon Mac + Xcode):
  1. Statically surveys Feral's AoE2:DE + Valve's steamclient.dylib against
     Xcode's iPhoneOS.sdk `.tbd` files (NO iOS Simulator required!).
  2. Extracts real macOS public NSString* constants in <1 second.
  3. Compiles the lean hardware-first iPadOS shims (AppKit, Metal, CoreGraphics,
     CoreVideo, Audio, Calendar/Locale, Dual-Mode Steam).
  4. Header-retargets Feral's arm64 binary & Steam libraries to iOS (verifying
     100% byte-identical code/data sections).
  5. Generates Settings.bundle (Render Scale 1.0x/1.5x/2.0x, Steam Mode, etc.),
     embeds your provisioning profile with increased-memory-limit, and signs.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import plistlib
import re
import shutil
import subprocess
import sys
from pathlib import Path
from typing import Dict, List, Optional, Set, Tuple

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "tools"))

import macho
import sdk_survey

STEAM_DEFAULT_GAME = Path.home() / "Library/Application Support/Steam/steamapps/common/AoE2DE"
STEAM_DEFAULT_CLIENT = Path.home() / "Library/Application Support/Steam/Steam.AppBundle/Steam/Contents/MacOS"
STEAM_DEFAULT_ACF = Path.home() / "Library/Application Support/Steam/steamapps/appmanifest_813780.acf"


def run_cmd(cmd: List[str], *, check: bool = True) -> subprocess.CompletedProcess:
    proc = subprocess.run([str(c) for c in cmd], capture_output=True, text=True)
    if check and proc.returncode != 0:
        sys.stderr.write(f"Command failed ({proc.returncode}): {' '.join(map(str, cmd))}\n")
        if proc.stdout:
            sys.stderr.write(proc.stdout + "\n")
        if proc.stderr:
            sys.stderr.write(proc.stderr + "\n")
        raise SystemExit(proc.returncode)
    return proc


def scan_implemented(files: List[Path]) -> Tuple[Set[str], Set[str]]:
    """Return (implemented_c_symbols, implemented_objc_classes) across runtime source files."""
    syms: Set[str] = set()
    classes: Set[str] = set()
    for path in files:
        text = path.read_text(encoding="utf-8", errors="replace")
        # __asm__("_SymbolName")
        syms.update(re.findall(r'__asm__\s*\(\s*"(_[A-Za-z0-9_$]+)"\s*\)', text))
        # Plain C function definitions
        for m in re.finditer(r"^(?!static\b)[A-Za-z_][A-Za-z0-9_ \t\*<>]*?\b([A-Za-z_][A-Za-z0-9_]*)\s*\([^;{}()]*\)\s*\{", text, re.M):
            syms.add("_" + m.group(1))
        # Global variables like `NSApplication *NSApp;`
        for m in re.finditer(r"^\s*NSApplication\s*\*\s*(NSApp)\s*;", text, re.M):
            syms.add("_" + m.group(1))
        # @implementation ClassName (excluding categories)
        for m in re.finditer(r"^\s*@implementation\s+([A-Za-z_][A-Za-z0-9_]*)\b(?!\s*\()", text, re.M):
            cls = m.group(1)
            classes.add(cls)
            syms.add(f"_OBJC_CLASS_$_{cls}")
            syms.add(f"_OBJC_METACLASS_$_{cls}")
    # NSColor is implemented as AoeNSColor and aliased at link time.
    if "AoeNSColor" in classes:
        classes.add("NSColor")
        syms.add("_OBJC_CLASS_$_NSColor")
        syms.add("_OBJC_METACLASS_$_NSColor")
    return syms, classes


def collect_steam_closure(steam_macos_dir: Path) -> Dict[Path, str]:
    """Walk LC_LOAD_DYLIB dependencies starting from steamclient.dylib."""
    entry = steam_macos_dir / "steamclient.dylib"
    if not entry.is_file():
        raise SystemExit(f"Steam for Mac not found at {entry}")
    visited: Dict[Path, str] = {}
    queue: List[Path] = [entry.resolve()]
    while queue:
        cur = queue.pop(0)
        if cur in visited or not cur.is_file():
            continue
        raw = cur.read_bytes()
        if not macho.is_macho_bytes(raw):
            continue
        out_name = cur.name if cur.name.endswith(".dylib") else cur.name + ".dylib"
        visited[cur] = out_name
        info = macho.inspect_arm64(raw)
        for dep in info.dylibs:
            if dep.startswith(("/System/", "/usr/")):
                continue
            rel = dep
            for pfx in ("@loader_path/", "@executable_path/", "@rpath/"):
                if rel.startswith(pfx):
                    rel = rel[len(pfx) :]
                    break
            candidates = [
                (cur.parent / rel).resolve(),
                (steam_macos_dir / rel).resolve(),
                (steam_macos_dir.parent / rel).resolve(),
                (steam_macos_dir.parent / "Frameworks" / rel).resolve(),
            ]
            for c in candidates:
                if c.is_file() and c not in visited:
                    queue.append(c)
                    break
    return visited


def emit_stub_source(
    lib_name: str,
    missing_symbols: List[str],
    implemented_syms: Set[str],
    implemented_classes: Set[str],
    sdk_classes: Set[str],
    constants: Dict[str, str],
) -> str:
    """Emit Objective-C stub file for missing macOS symbols not yet implemented."""
    lines = ['#import <objc/runtime.h>', '#include "AoeCompat.h"']
    diag_classes: Set[str] = set()
    for i, sym in enumerate(sorted(set(missing_symbols))):
        if sym in implemented_syms:
            continue
        if sym.startswith("_OBJC_METACLASS_$_"):
            continue
        if sym.startswith("_OBJC_CLASS_$_"):
            cls = sym.split("$_", 1)[1]
            # Always emit missing ObjC classes from the SDK .tbd diff — even if declared
            # in iPhoneOS.sdk headers with API_UNAVAILABLE(ios) (e.g. AVCaptureScreenInput).
            if cls not in implemented_classes:
                diag_classes.add(cls)
            continue
        if sym in constants:
            lines.append(f'NSString *const AoeData{i} __asm__({json.dumps(sym)}) = @{json.dumps(constants[sym])};')
        elif (
            sym.startswith(("_k", "__swift_FORCE_LOAD"))
            or sym.endswith(("Notification", "DocumentType", "Template", "RunLoopMode", "DocumentAttribute", "Key"))
        ):
            lines.append(f'void *AoeData{i} __asm__({json.dumps(sym)}) = 0;')
        else:
            lines.append(f'__attribute__((noreturn)) void AoeStub{i}(void) __asm__({json.dumps(sym)});')
            lines.append(f'void AoeStub{i}(void) {{ AoeUnsupported({json.dumps(sym)}); }}')
    for cls in sorted(diag_classes):
        lines.append(f"AOE_DIAGNOSTIC_CLASS({cls})")
    return "\n".join(lines) + "\n"


def sanitize_appmanifest(acf_path: Path) -> str:
    text = acf_path.read_text(encoding="utf-8", errors="replace")
    lines = [l for l in text.splitlines() if not re.search(r'"(LastOwner|LastPlayed|LastUpdated)"', l)]
    cleaned = re.sub(r'("AutoUpdateBehavior"\s+)"\d+"', r'\1"1"', "\n".join(lines) + "\n")
    if '"813780"' not in cleaned:
        raise SystemExit(f"Expected AoE2:DE (813780) in {acf_path}")
    return cleaned


def build_settings_bundle(app_dir: Path) -> None:
    bundle = app_dir / "Settings.bundle"
    bundle.mkdir(exist_ok=True)
    specifiers = [
        {
            "Type": "PSGroupSpecifier",
            "Title": "Display & Performance (M4 iPad Pro)",
            "FooterText": "Auto selects 1.5x Retina on 8 GB iPads (recommended for full matches) and 2.0x on 16 GB models. Restart app after changing.",
        },
        {
            "Type": "PSMultiValueSpecifier",
            "Title": "Render Scale",
            "Key": "Aoe2PadRenderScale",
            "DefaultValue": "auto",
            "Titles": ["Auto (1.5x on 8 GB)", "1.0x (Max Battery)", "1.5x (Sharp M4)", "2.0x (Native Retina)"],
            "Values": ["auto", "1.0", "1.5", "2.0"],
        },
        {
            "Type": "PSToggleSwitchSpecifier",
            "Title": "Play Intro Movies",
            "Key": "Aoe2PadPlayIntro",
            "DefaultValue": False,
        },
        {
            "Type": "PSGroupSpecifier",
            "Title": "Controls",
            "FooterText": "Touch shortcut strip auto-hides whenever a Bluetooth/USB mouse or keyboard is active.",
        },
        {
            "Type": "PSToggleSwitchSpecifier",
            "Title": "Always Show Touch Side Strip",
            "Key": "Aoe2PadAlwaysShowTouchStrip",
            "DefaultValue": False,
        },
        {
            "Type": "PSGroupSpecifier",
            "Title": "Steam Multiplayer",
            "FooterText": "Standalone mode runs Valve's engine on-device (online & offline). Enable Stock Mac Relay to route through unmodified Steam on your MacBook Neo over Wi-Fi/Tailscale.",
        },
        {
            "Type": "PSToggleSwitchSpecifier",
            "Title": "Use Stock MacBook Neo Relay",
            "Key": "Aoe2PadUseMacRelay",
            "DefaultValue": False,
        },
        {
            "Type": "PSTextFieldSpecifier",
            "Title": "Steam Device Name",
            "Key": "Aoe2PadSteamDeviceName",
            "DefaultValue": "MacBook",
            "AutocapitalizationType": "None",
            "AutocorrectionType": "No",
        },
        {
            "Type": "PSTitleValueSpecifier",
            "Title": "Signed in as",
            "Key": "Aoe2PadSteamAccountName",
            "DefaultValue": "Not signed in",
        },
        {
            "Type": "PSToggleSwitchSpecifier",
            "Title": "Sign out of Steam on next launch",
            "Key": "Aoe2PadSteamSignOut",
            "DefaultValue": False,
        },
    ]
    (bundle / "Root.plist").write_bytes(plistlib.dumps({"PreferenceSpecifiers": specifiers}))


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--game-dir", type=Path, default=STEAM_DEFAULT_GAME, help="Steam AoE2DE folder")
    ap.add_argument("--steam-dir", type=Path, default=STEAM_DEFAULT_CLIENT, help="Steam Contents/MacOS folder")
    ap.add_argument("--acf", type=Path, default=STEAM_DEFAULT_ACF, help="appmanifest_813780.acf path")
    ap.add_argument("--output", type=Path, required=True, help="Output .app bundle path")
    ap.add_argument("--bundle-id", default="com.aoe2pad.game", help="iOS CFBundleIdentifier")
    ap.add_argument("--profile", type=Path, help="Provisioning profile (.mobileprovision)")
    ap.add_argument("--identity", help="Code signing identity SHA-1 or name")
    ap.add_argument("--work-dir", type=Path, help="Intermediate build directory")
    ap.add_argument("--simulator", action="store_true", help="Build arm64 iOS Simulator bundle for MacBook verification")
    args = ap.parse_args()

    game_app = args.game_dir.expanduser().resolve() / "Age Of Empires II.app"
    game_exe = game_app / "Contents/MacOS/Age Of Empires II"
    if not game_exe.is_file():
        raise SystemExit(f"Mac AoE2:DE executable not found at {game_exe}")
    steam_dir = args.steam_dir.expanduser().resolve()
    sdk_name = "iphonesimulator" if args.simulator else "iphoneos"
    clang_target = "arm64-apple-ios15.0-simulator" if args.simulator else "arm64-apple-ios15.0"
    target_platform = macho.PLATFORM_IOSSIMULATOR if args.simulator else macho.PLATFORM_IOS
    sdk_path = Path(run_cmd(["xcrun", "--sdk", sdk_name, "--show-sdk-path"]).stdout.strip())

    out_app = args.output.resolve()
    work = (args.work_dir or (out_app.parent / "work")).resolve()
    if out_app.exists():
        shutil.rmtree(out_app)
    work.mkdir(parents=True, exist_ok=True)
    out_app.mkdir(parents=True)
    frameworks = out_app / "Frameworks"
    frameworks.mkdir()

    # 1. Discover all Mach-O binaries in Feral's bundle + Valve's Steam client closure.
    print("[1/5] Statically surveying Feral AoE2:DE + Steam imports against iPhoneOS.sdk (zero Simulator)…")
    game_vendors: List[Tuple[Path, str]] = []
    libsteam_orig: Optional[Path] = None
    for p in sorted((game_app / "Contents/Frameworks").rglob("*")):
        if p.is_symlink() or not p.is_file():
            continue
        if not macho.is_macho_bytes(p.read_bytes()[:8]):
            continue
        if p.name == "libsteam_api.dylib":
            libsteam_orig = p
            continue
        game_vendors.append((p, f"Vendor_{p.name}" + ("" if p.name.endswith(".dylib") else ".dylib")))
    if not libsteam_orig:
        raise SystemExit("libsteam_api.dylib not found inside Age Of Empires II.app/Contents/Frameworks")

    steam_closure = collect_steam_closure(steam_dir)
    all_binaries = [game_exe, libsteam_orig] + [p for p, _ in game_vendors] + list(steam_closure.keys())

    # Map library basename -> canonical flattened iOS system path.
    fw_paths_by_base: Dict[str, str] = {}
    for b in all_binaries:
        info = macho.inspect_arm64(b.read_bytes())
        for dep in info.dylibs:
            if dep.startswith(("/System/", "/usr/")):
                flat = macho.flatten_framework_path(dep)
                base = Path(flat).name
                fw_paths_by_base.setdefault(base, flat)
                if base.endswith(".dylib"):
                    fw_paths_by_base.setdefault(base[:-6], flat)

    sdk_index = sdk_survey.IOSSDKIndex(sdk_path)
    survey = sdk_survey.survey_binaries_against_sdk(all_binaries, sdk_index, fw_paths_by_base)
    sdk_classes = sdk_index.declared_objc_classes()

    all_missing: Set[str] = set()
    for item in survey:
        all_missing.update(item["missing_symbols"])
    print(f"      Surveyed {len(all_binaries)} binaries -> {len(all_missing)} missing macOS symbols across "
          f"{sum(1 for x in survey if x['missing_symbols'] or not x['loaded'])} frameworks.")

    print("[2/5] Extracting real macOS public string constants…")
    constants = sdk_survey.extract_macos_string_constants(all_missing)
    print(f"      Extracted {len(constants)} constants.")

    # 2. Compile SteamIPCShim.dylib first.
    print("[3/5] Compiling lean iPadOS runtime shims…")
    inc_common = str(ROOT / "runtime/common")
    inc_steam = str(ROOT / "runtime/steam")
    ipc_shim = frameworks / "SteamIPCShim.dylib"
    run_cmd([
        "xcrun", "clang", "-O2", "-target", clang_target, "-isysroot", str(sdk_path),
        "-dynamiclib", str(ROOT / "runtime/steam/SteamIPCHost.c"),
        f"-Wl,-reexport_library,{sdk_path}/usr/lib/libSystem.tbd",
        "-Wl,-install_name,@executable_path/Frameworks/SteamIPCShim.dylib",
        "-o", str(ipc_shim),
    ])

    # Source lists per boundary library.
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

    dep_map: Dict[str, str] = {}
    # Build AppKit first so CoreGraphics can link against it.
    ordered_survey = sorted(
        [x for x in survey if not x["loaded"] or x["missing_symbols"]],
        key=lambda x: (0 if Path(x["path"]).name == "AppKit" else 1, x["path"]),
    )

    for item in ordered_survey:
        sys_path = item["path"]
        lib_name = Path(sys_path).name.replace(".dylib", "").replace(".", "_")
        dylib_name = f"AoeCompat_{lib_name}.dylib"
        install_name = f"@executable_path/Frameworks/{dylib_name}"
        dep_map[sys_path] = install_name
        # Also map unflattened macOS path variants.
        if ".framework/" in sys_path:
            for ver in ("A", "B", "C", "Current"):
                ver_path = re.sub(r"(\.framework)/", rf"\1/Versions/{ver}/", sys_path)
                dep_map[ver_path] = install_name

        extra_srcs: List[Path] = []
        extra_flags: List[str] = []
        if lib_name == "AppKit":
            extra_srcs = appkit_sources
            extra_flags = [
                str(ipc_shim),
                "-framework", "UIKit", "-framework", "QuartzCore", "-framework", "GameController",
                "-framework", "Metal", "-framework", "CoreGraphics", "-framework", "AudioToolbox",
                "-framework", "AVFoundation", "-framework", "CoreAudio", "-framework", "CoreImage",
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
            extra_flags = ["-framework", "UIKit", "-framework", "Metal", "-framework", "GameController", str(frameworks / "AoeCompat_AppKit.dylib")]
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

        impl_syms, impl_classes = scan_implemented(extra_srcs)
        stub_src = work / f"stub_{lib_name}.m"
        stub_src.write_text(
            emit_stub_source(lib_name, item["missing_symbols"], impl_syms, impl_classes, sdk_classes, constants),
            encoding="utf-8",
        )

        # Compile each translation unit with exact per-language flags (.c / .m / .mm).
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
            run_cmd(cc)
            obj_files.append(str(obj))

        cmd = [
            "xcrun", "clang", "-O2", "-target", clang_target, "-isysroot", str(sdk_path),
            "-dynamiclib", *obj_files,
            "-framework", "Foundation",
            f"-Wl,-install_name,{install_name}",
            "-Wl,-compatibility_version,1000.0",
            *extra_flags,
            "-o", str(frameworks / dylib_name),
        ]
        if item["loaded"]:
            fw_m = re.search(r"/([^/]+)\.framework/", sys_path)
            if fw_m:
                cmd.append(f"-Wl,-reexport_framework,{fw_m.group(1)}")
            else:
                tbd = sdk_index._resolve_tbd(sys_path)
                if tbd:
                    cmd.append(f"-Wl,-reexport_library,{tbd}")
        run_cmd(cmd)

    # 3. Retarget Feral executable, vendor frameworks, and Steam libraries (header-only!).
    print("[4/5] Header-retargeting Feral AoE2:DE + Steam libraries to iOS (verifying byte-identical sections)…")
    game_dep_map = dict(dep_map)
    for pfx in ("@rpath/", "@executable_path/../Frameworks/", "@loader_path/"):
        game_dep_map[pfx + "libsteam_api.dylib"] = "@executable_path/Frameworks/libsteam_api_ios.dylib"
    for src, dst_name in game_vendors:
        rel = src.relative_to(game_app / "Contents/Frameworks").as_posix()
        flat = macho.flatten_framework_path(rel)
        for pfx in ("@rpath/", "@executable_path/../Frameworks/", "@loader_path/"):
            game_dep_map[pfx + rel] = f"@executable_path/Frameworks/{dst_name}"
            game_dep_map[pfx + flat] = f"@executable_path/Frameworks/{dst_name}"

    for src, dst_name in game_vendors:
        macho.retarget_file(src, frameworks / dst_name, game_dep_map, preserve_executable=False,
                            install_name=f"@executable_path/Frameworks/{dst_name}", platform=target_platform)

    # Wrap untouched libsteam_api.dylib for Feral's XXH64 read check; retarget iOS load copy.
    (out_app / "OriginalSteamAPI.wrapped").write_bytes(b"AOE2PAD-MOD-001\n" + libsteam_orig.read_bytes())
    steam_api_map = dict(game_dep_map)
    steam_api_map["/usr/lib/libSystem.B.dylib"] = "@executable_path/Frameworks/SteamIPCShim.dylib"
    macho.retarget_file(libsteam_orig, frameworks / "libsteam_api_ios.dylib", steam_api_map,
                        preserve_executable=False, install_name="@executable_path/Frameworks/libsteam_api_ios.dylib",
                        platform=target_platform)

    # Main game executable (byte-identical __TEXT / __DATA!).
    # Route libSystem through SteamIPCShim.dylib so macOS _syslog$DARWIN_EXTSN resolves on iOS.
    game_exe_map = dict(game_dep_map)
    game_exe_map["/usr/lib/libSystem.B.dylib"] = "@executable_path/Frameworks/SteamIPCShim.dylib"
    game_exe_map["/System/Library/Frameworks/IOKit.framework/IOKit"] = "/System/Library/Frameworks/IOKit.framework/Versions/A/IOKit"
    exe_report = macho.retarget_file(game_exe, out_app / "AoE2Pad", game_exe_map, preserve_executable=True, platform=target_platform)
    print(f"      AoE2Pad main executable verified: {exe_report['sections_verified']} sections byte-identical.")

    # Valve Steam client closure (routed through SteamIPCShim.dylib).
    steam_map = dict(dep_map)
    steam_map["/usr/lib/libSystem.B.dylib"] = "@executable_path/Frameworks/SteamIPCShim.dylib"
    steam_by_name = {src.name: dst_name for src, dst_name in steam_closure.items()}
    for src, dst_name in steam_closure.items():
        for pfx in ("@loader_path/", "@executable_path/", "@rpath/"):
            steam_map[pfx + src.name] = f"@executable_path/Frameworks/{dst_name}"
            try:
                rel = src.relative_to(steam_dir).as_posix()
                steam_map[pfx + rel] = f"@executable_path/Frameworks/{dst_name}"
            except ValueError:
                pass
        # Also rewrite any nested relative @-paths (e.g. @loader_path/Resources/breakpadUtilities.dylib).
        for dep in macho.inspect_arm64(src.read_bytes()).dylibs:
            if dep.startswith("@"):
                base = dep.rsplit("/", 1)[-1]
                if base in steam_by_name:
                    steam_map[dep] = f"@executable_path/Frameworks/{steam_by_name[base]}"
    for src, dst_name in steam_closure.items():
        macho.retarget_file(src, frameworks / dst_name, steam_map, preserve_executable=False,
                            install_name=f"@executable_path/Frameworks/{dst_name}", platform=target_platform)

    # Copy Feral Contents/Resources (including UNMODIFIED feral.metallib!).
    res_src = game_app / "Contents/Resources"
    if res_src.is_dir():
        for item in res_src.iterdir():
            dst = out_app / item.name
            if item.is_dir():
                shutil.copytree(item, dst, dirs_exist_ok=True)
            else:
                shutil.copy2(item, dst)
    for localized in out_app.rglob("InfoPlist.strings"):
        localized.unlink()

    if args.acf.expanduser().is_file():
        (out_app / "SteamAppManifest_813780.acf").write_text(
            sanitize_appmanifest(args.acf.expanduser()), encoding="utf-8"
        )

    # 4. Write Info.plist, AoE2PadConfig.json, and Settings.bundle.
    game_info = plistlib.loads((game_app / "Contents/Info.plist").read_bytes())
    (out_app / "AoE2PadConfig.json").write_text(
        json.dumps({"principal_class": game_info.get("NSPrincipalClass", "CFeralNSApplication")}, indent=2) + "\n",
        encoding="utf-8",
    )
    info = dict(game_info)
    for mac_key in (
        "NSMainNibFile", "NSPrincipalClass", "LSMinimumSystemVersion",
        "CFBundleIconFile", "NSHighResolutionCapable",
        "DTSDKBuild", "DTPlatformBuild", "NSSupportsAutomaticGraphicsSwitching", "SUPublicDSAKeyFile",
    ):
        info.pop(mac_key, None)

    # Generate crisp iPadOS app icons from Feral's bundled GameIcons/icon_512x512.png.
    icon_src = out_app / "GameIcons/icon_512x512.png"
    if icon_src.is_file():
        icon_sizes = {
            "AppIcon76x76~ipad.png": 76,
            "AppIcon76x76@2x~ipad.png": 152,
            "AppIcon83.5x83.5@2x~ipad.png": 167,
            "AppIcon60x60@2x.png": 120,
            "AppIcon40x40@2x~ipad.png": 80,
            "AppIcon29x29@2x~ipad.png": 58,
        }
        for fname, px in icon_sizes.items():
            run_cmd(["sips", "-s", "format", "png", "-z", str(px), str(px), str(icon_src), "--out", str(out_app / fname)])
        icon_dict = {
            "CFBundlePrimaryIcon": {
                "CFBundleIconFiles": ["AppIcon29x29", "AppIcon40x40", "AppIcon60x60", "AppIcon76x76", "AppIcon83.5x83.5"],
                "UIPrerenderedIcon": False,
            }
        }
        info["CFBundleIcons"] = icon_dict
        info["CFBundleIcons~ipad"] = icon_dict

    info.update(
        {
            "CFBundleExecutable": "AoE2Pad",
            "CFBundleIdentifier": args.bundle_id,
            "CFBundleDisplayName": "AoE2Pad",
            "CFBundleName": "AoE2Pad",
            "CFBundleSupportedPlatforms": ["iPhoneSimulator" if args.simulator else "iPhoneOS"],
            "DTPlatformName": "iphonesimulator" if args.simulator else "iphoneos",
            "DTPlatformVersion": "27.2",
            "DTSDKName": "iphonesimulator27.3" if args.simulator else "iphoneos27.2",
            "MinimumOSVersion": "15.0",
            "UIDeviceFamily": [2],
            "UIStatusBarHidden": True,
            "UIViewControllerBasedStatusBarAppearance": True,
            "LSRequiresIPhoneOS": True,
            "UIFileSharingEnabled": True,
            "LSSupportsOpeningDocumentsInPlace": True,
            "UIApplicationSupportsIndirectInputEvents": True,
            "UIRequiresFullScreen": True,
            "UILaunchScreen": {},
            "CADisableMinimumFrameDurationOnPhone": True,
            "UISupportedInterfaceOrientations": [
                "UIInterfaceOrientationLandscapeLeft",
                "UIInterfaceOrientationLandscapeRight",
            ],
            "UISupportedInterfaceOrientations~ipad": [
                "UIInterfaceOrientationLandscapeLeft",
                "UIInterfaceOrientationLandscapeRight",
            ],
            "NSLocalNetworkUsageDescription": "AoE2Pad can optionally connect to unmodified Steam on your MacBook Neo over local Wi-Fi or Tailscale.",
        }
    )
    (out_app / "Info.plist").write_bytes(plistlib.dumps(info))
    build_settings_bundle(out_app)

    # 5. Sign with increased-memory-limit (+ extended-virtual-addressing if granted).
    if args.profile and args.identity:
        print("[5/5] Signing iPadOS app with increased-memory-limit entitlements…")
        prof = args.profile.expanduser().resolve()
        decoded = plistlib.loads(subprocess.check_output(["security", "cms", "-D", "-i", str(prof)]))
        team = decoded["TeamIdentifier"][0]
        prof_ent = decoded.get("Entitlements", {})
        ent = {
            "application-identifier": f"{team}.{args.bundle_id}",
            "com.apple.developer.team-identifier": team,
            "get-task-allow": True,
        }
        for key in (
            "com.apple.developer.kernel.increased-memory-limit",
            "com.apple.developer.kernel.extended-virtual-addressing",
        ):
            if prof_ent.get(key):
                ent[key] = True
                print(f"      Entitlement enabled: {key}")
        shutil.copy2(prof, out_app / "embedded.mobileprovision")
        ent_path = work / "entitlements.plist"
        ent_path.write_bytes(plistlib.dumps(ent))

        for dylib in sorted(frameworks.glob("*.dylib")):
            run_cmd(["codesign", "--force", "--sign", args.identity, str(dylib)])
        run_cmd(["codesign", "--force", "--sign", args.identity, "--entitlements", str(ent_path), str(out_app)])
        run_cmd(["codesign", "--verify", "--deep", "--strict", str(out_app)])
        print(f"SUCCESS: Signed {out_app}")
    elif args.simulator:
        for dylib in sorted(frameworks.glob("*.dylib")):
            run_cmd(["codesign", "--force", "--sign", "-", str(dylib)])
        run_cmd(["codesign", "--force", "--sign", "-", str(out_app)])
        print(f"[5/5] Built & ad-hoc signed Simulator bundle at {out_app}")
    else:
        print(f"[5/5] Built unsigned bundle at {out_app} (pass --profile and --identity to sign).")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
