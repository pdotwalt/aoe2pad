#!/usr/bin/env python3
"""Resumable AFC uploader for pushing AgeOfEmpires2Data into AoE2Pad's Documents/ on iPadOS.

Usage:
  python push_data_windows.py --udid <IPAD_UDID> --bundle-id <BUNDLE_ID> --src <PATH_TO_AgeOfEmpires2Data>
"""
from __future__ import annotations

import argparse
import asyncio
import os
import time
from pathlib import Path

from pymobiledevice3.exceptions import AfcFileNotFoundError
from pymobiledevice3.lockdown import create_using_usbmux
from pymobiledevice3.services.house_arrest import HouseArrestService


async def sync_dir(udid: str, bundle_id: str, src_dir: Path, dst_root: str) -> None:
    lockdown = await create_using_usbmux(serial=udid)
    async with await HouseArrestService.create(lockdown, bundle_id, documents_only=True) as afc:
        files = sorted(p for p in src_dir.rglob("*") if p.is_file())
        total_bytes = sum(p.stat().st_size for p in files)
        print(f"Syncing {len(files)} files ({total_bytes / 1e9:.2f} GB) -> {bundle_id}:{dst_root}")

        created_dirs: set[str] = set()
        async def ensure_dir(remote_dir: str) -> None:
            if remote_dir in created_dirs:
                return
            parts = remote_dir.strip("/").split("/")
            cur = ""
            for part in parts:
                cur += "/" + part
                if cur not in created_dirs:
                    try:
                        await afc.makedirs(cur)
                    except Exception:
                        pass
                    created_dirs.add(cur)

        await ensure_dir(dst_root)

        sent_bytes = 0
        skipped_files = 0
        uploaded_files = 0
        t0 = time.monotonic()
        last_report = t0

        for idx, local_path in enumerate(files, 1):
            rel = local_path.relative_to(src_dir).as_posix()
            remote_path = f"{dst_root.rstrip('/')}/{rel}"
            remote_parent = remote_path.rsplit("/", 1)[0]
            await ensure_dir(remote_parent)

            local_size = local_path.stat().st_size
            try:
                st = await afc.stat(remote_path)
                if int(st.get("st_size", -1)) == local_size:
                    skipped_files += 1
                    sent_bytes += local_size
                    continue
            except AfcFileNotFoundError:
                pass
            except Exception:
                pass

            await afc.push(str(local_path), remote_path)
            uploaded_files += 1
            sent_bytes += local_size

            now = time.monotonic()
            if now - last_report >= 5.0 or idx == len(files):
                elapsed = max(0.1, now - t0)
                mbps = (sent_bytes / 1e6) / elapsed
                pct = 100.0 * sent_bytes / max(1, total_bytes)
                print(
                    f"[{pct:5.1f}%] {idx}/{len(files)} files "
                    f"(uploaded={uploaded_files}, skipped={skipped_files}) "
                    f"{sent_bytes / 1e9:.2f}/{total_bytes / 1e9:.2f} GB @ {mbps:.1f} MB/s",
                    flush=True,
                )
                last_report = now

        print(f"DONE: {uploaded_files} uploaded, {skipped_files} skipped, {sent_bytes / 1e9:.2f} GB total.")


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--udid", default=os.environ.get("AOE2PAD_UDID", ""), required=not os.environ.get("AOE2PAD_UDID"))
    ap.add_argument("--bundle-id", default=os.environ.get("AOE2PAD_BUNDLE_ID", "com.aoe2pad.game"))
    ap.add_argument("--src", type=Path, required=True)
    ap.add_argument("--dst", default="/Documents/AgeOfEmpires2Data")
    args = ap.parse_args()
    if not args.src.is_dir():
        raise SystemExit(f"Source directory not found: {args.src}")
    asyncio.run(sync_dir(args.udid, args.bundle_id, args.src, args.dst))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
