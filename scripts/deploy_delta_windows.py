#!/usr/bin/env python3
"""Patch unsigned IPA with Mac dylib delta, sign on Windows, push tiny signed delta to Mac, and Wi-Fi install."""
from __future__ import annotations

import hashlib
import json
import os
import shutil
import subprocess
import sys
import tarfile
import tempfile
import zipfile
from pathlib import Path

BASE_DIR = Path(os.environ.get("AOE2PAD_WORK_DIR", r"D:\aoe2pad"))
UNSIGNED_IPA = BASE_DIR / "AoE2Pad-unsigned.ipa"
SIGNED_IPA = BASE_DIR / "AoE2Pad-signed.ipa"
BASE_SIGNED_IPA = BASE_DIR / "AoE2Pad-base-signed.ipa"
RESIGN_PY = Path(os.environ.get("AOE2PAD_RESIGN_PY", "resign.py"))
OVERRIDES = Path(os.environ.get("AOE2PAD_OVERRIDES", "overrides.json"))
MAC_HOST = os.environ.get("AOE2PAD_MAC_HOST", "mac")
MAC_PYTHON = os.environ.get("AOE2PAD_MAC_PYTHON", "python3")
IPAD_UDID = os.environ.get("AOE2PAD_UDID", "")
IPAD_HOST = os.environ.get("AOE2PAD_IPAD_HOST", "iPad.local.")


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def patch_unsigned_ipa(delta_tgz: Path) -> None:
    updates = {}
    with tarfile.open(delta_tgz, "r:gz") as tf:
        for m in tf.getmembers():
            if m.isfile():
                rel = m.name.lstrip("./")
                updates[f"Payload/AoE2Pad.app/{rel}"] = tf.extractfile(m).read()
    tmp = UNSIGNED_IPA.with_suffix(".tmp.ipa")
    with zipfile.ZipFile(UNSIGNED_IPA, "r") as zin, zipfile.ZipFile(tmp, "w", compression=zipfile.ZIP_DEFLATED, compresslevel=1) as zout:
        seen = set()
        for item in zin.infolist():
            seen.add(item.filename)
            data = updates.get(item.filename)
            if data is not None:
                zi = zipfile.ZipInfo(item.filename)
                zi.compress_type = zipfile.ZIP_DEFLATED
                zi.create_system = 3
                zi.external_attr = item.external_attr or (0o100755 << 16)
                zout.writestr(zi, data)
            else:
                zout.writestr(item, zin.read(item.filename))
        for name, data in updates.items():
            if name not in seen:
                zi = zipfile.ZipInfo(name)
                zi.compress_type = zipfile.ZIP_DEFLATED
                zi.create_system = 3
                zi.external_attr = 0o100755 << 16
                zout.writestr(zi, data)
    os.replace(tmp, UNSIGNED_IPA)
    print(f"[1/4] Patched {UNSIGNED_IPA.name} with {len(updates)} file(s): {list(updates.keys())}", flush=True)


def resign_ipa() -> None:
    work = BASE_DIR / "_resign_work"
    cmd = [sys.executable, "-X", "utf8", "-I", str(RESIGN_PY), str(UNSIGNED_IPA), str(SIGNED_IPA), str(work), str(OVERRIDES)]
    res = subprocess.run(cmd, check=True)
    shutil.rmtree(work, ignore_errors=True)
    print(f"[2/4] Signed {SIGNED_IPA.name} ({SIGNED_IPA.stat().st_size / 1e6:.2f} MB)", flush=True)


def build_signed_delta(out_tgz: Path) -> str:
    """Create tiny signed delta against BASE_SIGNED_IPA (using Mach-O tail patches for unchanged code)."""
    with zipfile.ZipFile(BASE_SIGNED_IPA, "r") as zbase, zipfile.ZipFile(SIGNED_IPA, "r") as znew:
        base_map = {i.filename: i for i in zbase.infolist()}
        changed = []
        tail_patches = {}
        attrs = {}
        order = []
        with tempfile.TemporaryDirectory() as td:
            tdp = Path(td)
            for item in znew.infolist():
                name = item.filename
                order.append(name)
                attrs[name] = item.external_attr
                b = base_map.get(name)
                if b is not None and b.CRC == item.CRC and b.file_size == item.file_size:
                    continue
                new_data = znew.read(name)
                if b is not None and len(new_data) > 65536:
                    old_data = zbase.read(name)
                    # Find first differing byte (Mach-O code signature lives in the last ~16-64 KB).
                    limit = min(len(old_data), len(new_data))
                    prefix = 0
                    step = 4096
                    while prefix + step <= limit and old_data[prefix:prefix + step] == new_data[prefix:prefix + step]:
                        prefix += step
                    while prefix < limit and old_data[prefix] == new_data[prefix]:
                        prefix += 1
                    if prefix > len(new_data) * 0.75:
                        tail = new_data[prefix:]
                        fp = tdp / "tails" / name
                        fp.parent.mkdir(parents=True, exist_ok=True)
                        fp.write_bytes(tail)
                        tail_patches[name] = prefix
                        continue
                changed.append(name)
                fp = tdp / "files" / name
                fp.parent.mkdir(parents=True, exist_ok=True)
                fp.write_bytes(new_data)

            manifest = {"order": order, "attrs": attrs, "changed": changed, "tail_patches": tail_patches}
            (tdp / "manifest.json").write_text(json.dumps(manifest), encoding="utf-8")
            with tarfile.open(out_tgz, "w:gz") as tf:
                tf.add(tdp / "manifest.json", arcname="manifest.json")
                for name in changed:
                    tf.add(tdp / "files" / name, arcname=f"files/{name}")
                for name in tail_patches:
                    tf.add(tdp / "tails" / name, arcname=f"tails/{name}")
    print(f"[3/4] Packed signed delta {out_tgz.name} ({out_tgz.stat().st_size / 1e6:.2f} MB, {len(changed)} full + {len(tail_patches)} tail-patched)", flush=True)
    return str(len(changed) + len(tail_patches))


def deploy_to_ipad_via_mac(signed_delta: Path) -> None:
    if not IPAD_UDID:
        raise SystemExit("Set AOE2PAD_UDID env var for Wi-Fi deploy")
    subprocess.run(["scp", str(signed_delta), f"{MAC_HOST}:/tmp/{signed_delta.name}"], check=True)
    remote_script = f"""
set -e
{MAC_PYTHON} - <<'PY'
import asyncio, json, os, plistlib, socket, tarfile, time, zipfile
from pathlib import Path
from pymobiledevice3 import lockdown
from pymobiledevice3.services.afc import AfcService
from pymobiledevice3.services.installation_proxy import InstallationProxyService

BASE = Path.home() / ".cache/aoe2pad/base-signed.ipa"
DELTA = Path("/tmp/{signed_delta.name}")
OUT = Path("/tmp/AoE2Pad-new-signed.ipa")

t0 = time.time()
with tarfile.open(DELTA, "r:gz") as tf:
    manifest = json.loads(tf.extractfile("manifest.json").read().decode("utf-8"))
    changed_data = {{}}
    for name in manifest["changed"]:
        changed_data[name] = tf.extractfile(f"files/{{name}}").read()
    tail_data = {{}}
    for name, off in manifest.get("tail_patches", {{}}).items():
        tail_data[name] = (int(off), tf.extractfile(f"tails/{{name}}").read())

with zipfile.ZipFile(BASE, "r") as zbase, zipfile.ZipFile(OUT, "w", compression=zipfile.ZIP_DEFLATED, compresslevel=1) as zout:
    for name in manifest["order"]:
        if name in changed_data:
            data = changed_data[name]
        elif name in tail_data:
            off, tail = tail_data[name]
            data = zbase.read(name)[:off] + tail
        else:
            data = zbase.read(name)
        zi = zipfile.ZipInfo(name)
        zi.compress_type = zipfile.ZIP_DEFLATED
        zi.create_system = 3
        zi.external_attr = int(manifest["attrs"].get(name, 0o100644 << 16))
        zout.writestr(zi, data)

os.replace(OUT, BASE)
print(f"[mac] Reconstructed {{BASE}} ({{BASE.stat().st_size / 1e6:.2f}} MB) in {{time.time()-t0:.1f}}s", flush=True)

UDID = "{IPAD_UDID}"
PAIR = Path.home() / f".cache/aoe2pad/{{UDID}}.plist"
REMOTE_PKG = "/PublicStaging/AoE2Pad.ipa"

async def install():
    pair = plistlib.loads(PAIR.read_bytes())
    ip = socket.gethostbyname("{IPAD_HOST}")
    lc = await lockdown.create_using_tcp(hostname=ip, identifier=UDID, pair_record=pair)
    try:
        t1 = time.time()
        async with AfcService(lc) as afc:
            await afc.makedirs("/PublicStaging")
            await afc.push(str(BASE), REMOTE_PKG)
        t2 = time.time()
        print(f"[mac] Uploaded IPA over Wi-Fi in {{t2-t1:.1f}}s", flush=True)

        async with InstallationProxyService(lc) as ipx:
            await ipx.service.send_plist({{
                "Command": "Install",
                "PackagePath": REMOTE_PKG,
                "ClientOptions": {{"PackageType": "Developer"}},
            }})
            while True:
                msg = await ipx.service.recv_plist()
                if not msg:
                    break
                if "Error" in msg:
                    raise RuntimeError(msg)
                if msg.get("Status") == "Complete":
                    break
        print(f"[mac] 0-tap Wi-Fi install COMPLETE in {{time.time()-t1:.1f}}s total!", flush=True)
    finally:
        await lc.close()

asyncio.run(install())
PY
"""
    subprocess.run(["ssh", MAC_HOST, "tr -d '\\r' | bash -s"], input=remote_script.encode("utf-8"), check=True)
    shutil.copy2(SIGNED_IPA, BASE_SIGNED_IPA)
    print("[4/4] Synced base-signed.ipa on Windows & Mac — Build LIVE on iPad Pro M4!", flush=True)


def main() -> int:
    if len(sys.argv) < 2:
        print("Usage: deploy_delta_windows.py <delta.tgz>")
        return 2
    delta_tgz = Path(sys.argv[1]).resolve()
    signed_delta = delta_tgz.with_name(delta_tgz.stem + "-signed.tgz")
    patch_unsigned_ipa(delta_tgz)
    resign_ipa()
    build_signed_delta(signed_delta)
    deploy_to_ipad_via_mac(signed_delta)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
