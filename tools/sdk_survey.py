#!/usr/bin/env python3
"""Zero-Simulator static iPhoneOS SDK symbol differ and macOS constant extractor.

Replaces AgePad's slow Simulator-booting survey probes by statically parsing
Xcode's iPhoneOS.sdk `.tbd` stub files (TBD v4 / v5) and headers.
"""
from __future__ import annotations

import json
import re
import subprocess
import tempfile
from collections import defaultdict
from pathlib import Path
from typing import Dict, Iterable, List, Optional, Set, Tuple

# Public macOS frameworks to search when extracting real NSString* constants.
MACOS_CONSTANT_FRAMEWORKS = [
    "AppKit",
    "Foundation",
    "CoreFoundation",
    "CoreServices",
    "ApplicationServices",
    "Carbon",
    "QuartzCore",
    "Metal",
    "MetalFX",
    "AudioToolbox",
    "AVFoundation",
    "Security",
    "ScriptingBridge",
    "IOBluetooth",
    "DiskArbitration",
    "OpenGL",
    "CoreGraphics",
]

# CoreVideo and Security exist on iOS, but these specific macOS symbols must
# always be shimmed even if the framework itself is present.
FORCED_MISSING_SYMBOLS = {
    "/System/Library/Frameworks/CoreVideo.framework/CoreVideo": {
        "_CVDisplayLinkCreateWithActiveCGDisplays",
        "_CVDisplayLinkRelease",
        "_CVDisplayLinkSetCurrentCGDisplay",
        "_CVDisplayLinkSetOutputCallback",
        "_CVDisplayLinkStart",
        "_CVDisplayLinkStop",
    },
    "/System/Library/Frameworks/Security.framework/Security": {
        "_SecTrustCopyAnchorCertificates",
    },
}


def _strip_quotes(token: str) -> str:
    token = token.strip()
    if len(token) >= 2 and token[0] == token[-1] and token[0] in ("'", '"'):
        return token[1:-1]
    return token


def _split_yaml_list(text: str) -> List[str]:
    """Parse a YAML flow sequence `[ a, 'b', "c" ]` without external dependencies."""
    inner = text.strip()
    if inner.startswith("["):
        inner = inner[1:]
    if inner.endswith("]"):
        inner = inner[:-1]
    items: List[str] = []
    cur: List[str] = []
    quote: Optional[str] = None
    for ch in inner:
        if quote:
            if ch == quote:
                quote = None
            cur.append(ch)
        else:
            if ch in ("'", '"'):
                quote = ch
                cur.append(ch)
            elif ch == ",":
                tok = _strip_quotes("".join(cur))
                if tok:
                    items.append(tok)
                cur = []
            else:
                cur.append(ch)
    tok = _strip_quotes("".join(cur))
    if tok:
        items.append(tok)
    return items


def parse_tbd_exports(tbd_text: str, target_arch: str = "arm64-ios") -> Tuple[Set[str], List[str]]:
    """Parse a TBD v4/v5 file and return (exported_symbols, reexported_install_names).

    Supports both JSON-style TBD v5 and YAML-style TBD v4 (flow lists and
    multi-line indented lists).
    """
    stripped = tbd_text.lstrip()
    # TBD v5 can be pure JSON (Xcode 16+ sometimes emits JSON documents).
    if stripped.startswith("{"):
        return _parse_tbd_json(json.loads(stripped), target_arch)

    exported: Set[str] = set()
    reexports: List[str] = []

    for doc in re.split(r"(?m)^---\s*!tapi-tbd[^\n]*\n?", tbd_text):
        doc = doc.strip()
        if not doc or doc == "...":
            continue
        if doc.startswith("{"):
            syms, reex = _parse_tbd_json(json.loads(doc), target_arch)
            exported.update(syms)
            reexports.extend(reex)
            continue

        # Parse YAML sections: exports:, reexported-libraries:, and top-level targets:
        lines = doc.splitlines()
        section = None  # 'exports' | 'reexported-libraries' | None
        block_active = True
        current_key = None
        bracket_buf: Optional[List[str]] = None
        bracket_key: Optional[str] = None

        def flush_list(key: str, values: List[str]) -> None:
            nonlocal block_active
            if key == "targets":
                block_active = any(
                    v == target_arch or v == "arm64e-ios" or (target_arch == "arm64-ios" and v == "arm64-ios")
                    for v in values
                )
            elif not block_active:
                return
            elif key == "symbols" and section == "exports":
                exported.update(values)
            elif key == "objc-classes" and section == "exports":
                for cls in values:
                    name = cls[1:] if (cls.startswith("_") and not cls.startswith("_Tt")) else cls
                    exported.add(f"_OBJC_CLASS_$_{name}")
                    exported.add(f"_OBJC_METACLASS_$_{name}")
            elif key == "objc-eh-types" and section == "exports":
                for cls in values:
                    name = cls[1:] if (cls.startswith("_") and not cls.startswith("_Tt")) else cls
                    exported.add(f"_OBJC_EHTYPE_$_{name}")
            elif key == "objc-ivars" and section == "exports":
                for ivar in values:
                    exported.add(f"_OBJC_IVAR_$_{ivar}")
            elif key == "libraries" and section == "reexported-libraries":
                reexports.extend(values)

        for raw in lines:
            line = raw.rstrip()
            if not line or line.lstrip().startswith("#") or line.strip() == "...":
                continue

            if bracket_buf is not None:
                bracket_buf.append(line.strip())
                if "]" in line:
                    joined = " ".join(bracket_buf)
                    assert bracket_key is not None
                    flush_list(bracket_key, _split_yaml_list(joined))
                    bracket_buf = None
                    bracket_key = None
                continue

            indent = len(line) - len(line.lstrip(" "))
            content = line.strip()

            if indent == 0 and content.endswith(":"):
                key = content[:-1].strip()
                section = key if key in ("exports", "reexported-libraries") else None
                block_active = True
                current_key = None
                continue

            if section is None:
                continue

            if content.startswith("- "):
                content = content[2:].strip()
                if content.startswith("targets:"):
                    block_active = True
                elif current_key and ":" not in content:
                    flush_list(current_key, [_strip_quotes(content)])
                    continue

            if ":" in content:
                key, rest = content.split(":", 1)
                key = key.strip()
                rest = rest.strip()
                current_key = key
                if rest.startswith("["):
                    if "]" in rest:
                        flush_list(key, _split_yaml_list(rest))
                    else:
                        bracket_buf = [rest]
                        bracket_key = key
                elif rest:
                    flush_list(key, [_strip_quotes(rest)])
            elif current_key and content.startswith("- "):
                flush_list(current_key, [_strip_quotes(content[2:])])

    return exported, reexports


def _parse_tbd_json(doc: dict, target_arch: str) -> Tuple[Set[str], List[str]]:
    exported: Set[str] = set()
    reexports: List[str] = []
    main = doc.get("main_library", doc)
    for item in main.get("exported_symbols", []):
        targets = item.get("targets", [target_arch])
        if target_arch not in targets and "arm64-ios" not in targets:
            continue
        data = item.get("data", item)
        for sym in data.get("global", []) + data.get("weak", []) + data.get("thread_local", []):
            exported.add(sym)
        for cls in data.get("objc_class", []):
            name = cls
            exported.add(f"_OBJC_CLASS_$_{name}")
            exported.add(f"_OBJC_METACLASS_$_{name}")
        for cls in data.get("objc_eh_type", []):
            exported.add(f"_OBJC_EHTYPE_$_{cls}")
        for ivar in data.get("objc_ivar", []):
            exported.add(f"_OBJC_IVAR_$_{ivar}")
    for item in main.get("reexported_libraries", []):
        targets = item.get("targets", [target_arch])
        if target_arch not in targets and "arm64-ios" not in targets:
            continue
        reexports.extend(item.get("names", item.get("libraries", [])))
    return exported, reexports


class IOSSDKIndex:
    """Lazy, cached static index of symbols exported by an iPhoneOS.sdk."""

    def __init__(self, sdk_path: Path):
        self.sdk = sdk_path.resolve()
        self.target_arch = "arm64-ios-simulator" if "Simulator" in str(self.sdk) else "arm64-ios"
        self._cache: Dict[str, Optional[Set[str]]] = {}

    def _resolve_tbd(self, install_path: str) -> Optional[Path]:
        """Map an iOS install path like `/System/Library/Frameworks/Metal.framework/Metal` to its `.tbd`."""
        rel = install_path.lstrip("/")
        base = self.sdk / rel
        candidates = [
            base.with_suffix(".tbd"),
            Path(str(base) + ".tbd"),
        ]
        # Strip .dylib suffix if present (e.g. libSystem.B.dylib -> libSystem.B.tbd)
        if rel.endswith(".dylib"):
            candidates.insert(0, self.sdk / (rel[:-6] + ".tbd"))
        for cand in candidates:
            if cand.is_file():
                return cand
        return None

    def library_exists(self, install_path: str) -> bool:
        return self._resolve_tbd(install_path) is not None

    def exported_symbols(self, install_path: str, _visited: Optional[Set[str]] = None) -> Optional[Set[str]]:
        if install_path in self._cache:
            return self._cache[install_path]
        visited = _visited if _visited is not None else set()
        if install_path in visited:
            return set()
        visited.add(install_path)

        tbd = self._resolve_tbd(install_path)
        if tbd is None:
            self._cache[install_path] = None
            return None

        syms, reexports = parse_tbd_exports(tbd.read_text(encoding="utf-8", errors="replace"), self.target_arch)
        for child in reexports:
            child_syms = self.exported_symbols(child, visited)
            if child_syms:
                syms.update(child_syms)
        self._cache[install_path] = syms
        return syms

    def declared_objc_classes(self) -> Set[str]:
        """Scan SDK Objective-C headers for already-declared `@interface` class names."""
        found: Set[str] = set()
        for root in (self.sdk / "System/Library/Frameworks", self.sdk / "usr/include"):
            if not root.is_dir():
                continue
            for hdr in root.rglob("*.h"):
                try:
                    text = hdr.read_text(encoding="utf-8", errors="replace")
                except OSError:
                    continue
                for m in re.finditer(r"^\s*@interface\s+([A-Za-z_][A-Za-z0-9_]*)\b", text, re.M):
                    found.add(m.group(1))
        return found


def nm_undefined_by_library(binary: Path) -> Dict[str, Set[str]]:
    """Run `xcrun nm -arch arm64 -m -u` and group undefined symbols by library basename."""
    out = subprocess.check_output(["xcrun", "nm", "-arch", "arm64", "-m", "-u", str(binary)], text=True)
    grouped: Dict[str, Set[str]] = defaultdict(set)
    for line in out.splitlines():
        m = re.search(r"external (\S+) \(from ([^)]+)\)", line)
        if m:
            sym, lib = m.group(1), m.group(2)
            if sym != "dyld_stub_binder":
                grouped[lib].add(sym)
    return grouped


def survey_binaries_against_sdk(
    binaries: Iterable[Path],
    sdk_index: IOSSDKIndex,
    framework_paths_by_basename: Dict[str, str],
) -> List[dict]:
    """Statically compute missing symbols per system library across one or more Mach-O binaries."""
    imports_by_path: Dict[str, Set[str]] = defaultdict(set)
    for binary in binaries:
        by_lib = nm_undefined_by_library(binary)
        for lib_name, syms in by_lib.items():
            full_path = framework_paths_by_basename.get(lib_name)
            if full_path and full_path.startswith(("/System/", "/usr/")):
                imports_by_path[full_path].update(syms)

    # Ensure any referenced system library absent from iPhoneOS.sdk (e.g. Cocoa,
    # OpenAL, OpenGL umbrella/linked frameworks with 0 direct imports) is still shimmed.
    for path in set(framework_paths_by_basename.values()):
        if path.startswith(("/System/", "/usr/")) and not sdk_index.library_exists(path):
            imports_by_path.setdefault(path, set())

    # Ensure forced libraries are surveyed even if all symbols matched or framework exists.
    for path, forced in FORCED_MISSING_SYMBOLS.items():
        if path in imports_by_path:
            imports_by_path[path].update(forced)

    results: List[dict] = []
    for path in sorted(imports_by_path):
        syms = imports_by_path[path]
        available = sdk_index.exported_symbols(path)
        loaded = available is not None
        if available is None:
            missing = sorted(syms)
        else:
            missing = sorted((syms - available) | (FORCED_MISSING_SYMBOLS.get(path, set()) & syms))
        results.append(
            {
                "path": path,
                "loaded": loaded,
                "import_count": len(syms),
                "missing_symbols": missing,
            }
        )
    return results


_CONST_READER_M = r"""
#import <Foundation/Foundation.h>
#include <dlfcn.h>
#include <mach/mach.h>
#include <stdio.h>

static int is_readable_data(void *ptr) {
    vm_address_t addr = (vm_address_t)ptr;
    vm_size_t size = 0;
    vm_region_basic_info_data_64_t info;
    mach_msg_type_number_t count = VM_REGION_BASIC_INFO_COUNT_64;
    mach_port_t obj = MACH_PORT_NULL;
    if (vm_region_64(mach_task_self(), &addr, &size, VM_REGION_BASIC_INFO_64,
                     (vm_region_info_t)&info, &count, &obj) != KERN_SUCCESS) return 0;
    if (obj != MACH_PORT_NULL) mach_port_deallocate(mach_task_self(), obj);
    // Reject executable text pointers so we never dereference a function.
    return (info.protection & VM_PROT_READ) && !(info.protection & VM_PROT_EXECUTE);
}

int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc < 3) return 2;
        void *handle = dlopen(argv[1], RTLD_LAZY | RTLD_LOCAL);
        if (!handle) return 1;
        const char *sym = argv[2];
        if (sym[0] == '_') sym++;
        void *addr = dlsym(handle, sym);
        if (!addr || !is_readable_data(addr)) return 1;
        id obj = *(const __unsafe_unretained id *)addr;
        if (!obj || !is_readable_data((__bridge void *)obj)) return 1;
        if ([obj isKindOfClass:NSString.class]) {
            NSData *json = [NSJSONSerialization dataWithJSONObject:@[obj] options:0 error:nil];
            if (json) {
                fwrite(json.bytes, 1, json.length, stdout);
                return 0;
            }
        }
    }
    return 1;
}
"""


def extract_macos_string_constants(symbols: Iterable[str]) -> Dict[str, str]:
    """Read real public NSString* constant values from host macOS frameworks (runs in <1s)."""
    candidates = sorted(
        {
            s
            for s in symbols
            if s.startswith(("_k", "_NS", "_CG", "_MTL"))
            and not s.startswith(("_OBJC_", "__swift_"))
        }
    )
    if not candidates:
        return {}
    found: Dict[str, str] = {}
    with tempfile.TemporaryDirectory() as tmp:
        src = Path(tmp) / "read_const.m"
        exe = Path(tmp) / "read_const"
        src.write_text(_CONST_READER_M, encoding="utf-8")
        subprocess.run(
            ["xcrun", "clang", "-O2", "-fobjc-arc", str(src), "-framework", "Foundation", "-o", str(exe)],
            check=True,
        )
        fw_paths = [f"/System/Library/Frameworks/{fw}.framework/{fw}" for fw in MACOS_CONSTANT_FRAMEWORKS]
        for sym in candidates:
            for fw in fw_paths:
                # Bytes, not text: a symbol that only looks like an NSString can print garbage,
                # which means "not a constant" and must not abort the build.
                proc = subprocess.run([str(exe), fw, sym], capture_output=True)
                if proc.returncode == 0 and proc.stdout.startswith(b"["):
                    try:
                        found[sym] = json.loads(proc.stdout.decode("utf-8"))[0]
                        break
                    except ValueError:
                        pass
    return found
