#!/usr/bin/env python3
"""Wi-Fi multifactorial benchmark & configuration controller for AoE2Pad on M4 iPad Pro.

Runs on MacBook Neo (same Wi-Fi LAN as iPad Pro M4) using pymobiledevice3's
HouseArrestService over local TCP lockdown — zero rebuilds needed to sweep
RenderScale x GraphicsPreset x MaxDrawables x MetalUseThreadedEncoding!
"""
from __future__ import annotations

import argparse
import asyncio
import json
import os
import plistlib
import re
import socket
import sys
import time
from pathlib import Path
from typing import Any, Dict, List

BUNDLE_ID = os.environ.get("AOE2PAD_BUNDLE_ID", "com.aoe2pad.game")
UDID = os.environ.get("AOE2PAD_UDID", "")
IPAD_HOST = os.environ.get("AOE2PAD_IPAD_HOST", "iPad.local.")
PAIR_PATH = Path.home() / f".cache/aoe2pad/{UDID}.plist"
PREFS_XML = "/Library/Application Support/Feral Interactive/Age Of Empires II/Preferences Data"
APP_PLIST = f"/Library/Preferences/{BUNDLE_ID}.plist"
TUNING_TXT = "/Documents/aoe2pad-tuning.txt"
BENCH_JSON = "/Library/Caches/AoE2PadBench/report.json"
STEAM_CONN_LOG = "/Library/Application Support/Steam/logs/connection_log.txt"

THERMAL_RANK = {"nominal": 0, "fair": 1, "serious": 2, "critical": 3, "unknown": 0}


def patch_xml_int(xml: str, name: str, val: int) -> str:
    pat = rf'(<value name="{re.escape(name)}" type="integer">)[0-9]+(</value>)'
    return re.sub(pat, rf"\g<1>{val}\g<2>", xml)


def upsert_xml_int(xml: str, parent_key: str, name: str, val: int) -> str:
    pat = rf'(<value name="{re.escape(name)}" type="integer">)[0-9]+(</value>)'
    if re.search(pat, xml):
        return re.sub(pat, rf"\g<1>{val}\g<2>", xml)
    if parent_key == "Direct3D/Config":
        anchor = r'(<key name="Direct3D">\s*<key name="Config">\s*)'
    else:
        anchor = rf'(<key name="{re.escape(parent_key)}">\s*)'
    ins = rf'\g<1><value name="{name}" type="integer">{val}</value>\n                        '
    return re.sub(anchor, ins, xml, count=1)


def extract_xml_int(xml: str, name: str, default: int = -1) -> int:
    m = re.search(rf'<value name="{re.escape(name)}" type="integer">([0-9]+)</value>', xml)
    return int(m.group(1)) if m else default


async def open_house_arrest():
    from pymobiledevice3 import lockdown
    from pymobiledevice3.services.house_arrest import HouseArrestService

    pair = plistlib.loads(PAIR_PATH.read_bytes())
    ip = socket.gethostbyname(IPAD_HOST)
    lc = await lockdown.create_using_tcp(hostname=ip, identifier=UDID, pair_record=pair)
    ha = await HouseArrestService.create(lc, bundle_id=BUNDLE_ID)
    return lc, ha


async def cmd_configure(args: argparse.Namespace) -> None:
    lc, ha = await open_house_arrest()
    try:
        # 1. Update plain Documents/aoe2pad-tuning.txt (bypasses iOS cfprefsd cache!) + app plist
        tuning: Dict[str, str] = {}
        try:
            for line in (await ha.get_file_contents(TUNING_TXT)).decode("utf-8", "replace").splitlines():
                if "=" in line:
                    k, v = line.split("=", 1)
                    tuning[k.strip()] = v.strip()
        except Exception:
            pass
        if args.scale is not None:
            tuning["scale"] = str(args.scale)
        if args.max_drawables is not None:
            tuning["max_drawables"] = str(int(args.max_drawables))
        await ha.set_file_contents(TUNING_TXT, ("\n".join(f"{k}={v}" for k, v in sorted(tuning.items())) + "\n").encode("utf-8"))

        raw_plist = await ha.get_file_contents(APP_PLIST)
        prefs = plistlib.loads(raw_plist)
        if args.scale is not None:
            prefs["Aoe2PadRenderScale"] = str(args.scale)
        if args.max_drawables is not None:
            prefs["Aoe2PadMaxDrawables"] = int(args.max_drawables)
        if args.show_launcher is not None:
            prefs["Aoe2PadShowLauncher"] = bool(args.show_launcher)
        await ha.set_file_contents(APP_PLIST, plistlib.dumps(prefs, fmt=plistlib.FMT_BINARY))

        # 2. Update Feral Preferences Data (exact 4:3 backing pixels + preset + Metal knobs)
        # Note: 13" M4 iPad Pro in "More Space" uses 1600x1200 pt (Default uses 1376x1032 pt).
        raw_xml = (await ha.get_file_contents(PREFS_XML)).decode("utf-8", "replace")
        scale = float(args.scale) if args.scale is not None else float(tuning.get("scale", prefs.get("Aoe2PadRenderScale", "1.5")) or "1.5")
        pix_w = round(args.pt_w * scale)
        pix_h = round(args.pt_h * scale)
        xml = raw_xml
        xml = patch_xml_int(xml, "CrashCounter", 0)
        xml = patch_xml_int(xml, "GameOptionsDialogShouldShow", 0)
        xml = patch_xml_int(xml, "QuitIntentional", 1)
        xml = patch_xml_int(xml, "FullScreen", 1)
        xml = patch_xml_int(xml, "ScreenW", pix_w)
        xml = patch_xml_int(xml, "ScreenH", pix_h)
        if args.preset is not None:
            xml = upsert_xml_int(xml, "Age of Empires II DE", "Graphics Preset", int(args.preset))
        if args.threaded_encoding is not None:
            xml = upsert_xml_int(xml, "Direct3D/Config", "MetalUseThreadedEncoding", int(args.threaded_encoding))
        if args.residency_sets is not None:
            xml = upsert_xml_int(xml, "Direct3D/Config", "MetalUseResidencySets", int(args.residency_sets))
        if args.pass_batching is not None:
            xml = upsert_xml_int(xml, "Direct3D/Config", "MetalUsePassBatching", int(args.pass_batching))
        if args.placement_heaps is not None:
            xml = upsert_xml_int(xml, "Direct3D/Config", "MetalUsePlacementHeaps", int(args.placement_heaps))
        if args.uma is not None:
            xml = upsert_xml_int(xml, "Direct3D/Config", "EnableCacheCoherentUMA", int(args.uma))
        if args.ui_scale is not None:
            xml = patch_xml_int(xml, "UI Scale", int(args.ui_scale))
        if args.reset_pc_rating:
            xml = patch_xml_int(xml, "PC Rating", 0)
        if args.extra_cmd is not None:
            xml = patch_xml_int(xml, "ExtraCommandLineEnabled", 1 if args.extra_cmd else 0)
            xml = re.sub(
                r'(<value name="ExtraCommandLine" type="string">)[^<]*(</value>)',
                rf"\g<1>{args.extra_cmd}\g<2>",
                xml,
            )
        await ha.set_file_contents(PREFS_XML, xml.encode("utf-8"))
        print(
            json.dumps(
                {
                    "configured": True,
                    "render_scale": scale,
                    "target_res": f"{pix_w}x{pix_h}",
                    "aspect": round(pix_w / pix_h, 4),
                    "graphics_preset": args.preset,
                    "max_drawables": args.max_drawables,
                    "threaded_encoding": args.threaded_encoding,
                    "residency_sets": args.residency_sets,
                    "pass_batching": args.pass_batching,
                    "placement_heaps": args.placement_heaps,
                    "uma": args.uma,
                },
                indent=2,
            )
        )
    finally:
        await ha.close()
        await lc.close()


def summarize_report(report: Dict[str, Any], label: str, pc_rating_raw: int = -1, preset: int = -1) -> Dict[str, Any]:
    samples: List[Dict[str, Any]] = report.get("samples", [])
    active = [s for s in samples if float(s.get("fps", 0)) > 1.0]
    steady = active[3:] if len(active) > 6 else active
    if not steady:
        return {"label": label, "status": "no_frames", "samples": len(samples)}

    match_samples = [s for s in steady if int(s.get("match", 0)) > 0]
    if not match_samples:
        # Fallback heuristic for Build 11 reports without match flag: RAM > 5200 MB or FPS < 105
        match_samples = [s for s in steady if float(s.get("ram_mb", 0)) > 5200.0 or float(s.get("fps", 120)) < 105.0]
    menu_samples = [s for s in steady if s not in match_samples]

    fps_vals = [float(s["fps"]) for s in steady]
    m_fps = [float(s["fps"]) for s in match_samples]
    m_p50 = [float(s["p50_ms"]) for s in match_samples if float(s.get("p50_ms", 0)) > 0]
    m_p95 = [float(s["p95_ms"]) for s in match_samples if float(s.get("p95_ms", 0)) > 0]
    m_p99 = [float(s["p99_ms"]) for s in match_samples if float(s.get("p99_ms", 0)) > 0]
    p50_vals = [float(s["p50_ms"]) for s in steady if float(s.get("p50_ms", 0)) > 0]
    p95_vals = [float(s["p95_ms"]) for s in steady if float(s.get("p95_ms", 0)) > 0]
    p99_vals = [float(s["p99_ms"]) for s in steady if float(s.get("p99_ms", 0)) > 0]
    ram_vals = [float(s["ram_mb"]) for s in steady]
    avail_vals = [float(s["avail_mb"]) for s in steady]
    dw = int(steady[-1].get("drawable_w", 0))
    dh = int(steady[-1].get("drawable_h", 0))
    worst_thermal = max((str(s.get("thermal", "unknown")) for s in steady), key=lambda x: THERMAL_RANK.get(x, 0))

    slope = 0.0
    if len(match_samples) >= 5:
        dt_min = (float(match_samples[-1]["t_sec"]) - float(match_samples[0]["t_sec"])) / 60.0
        if dt_min > 0.15:
            slope = (float(match_samples[-1]["ram_mb"]) - float(match_samples[0]["ram_mb"])) / dt_min

    avg_fps = sum(fps_vals) / len(fps_vals)
    peak_ram = float(report.get("peak_ram_mb", max(ram_vals)))
    min_avail = min(avail_vals)
    aspect = round(dw / dh, 4) if dh > 0 else 0.0
    pc_score = round(pc_rating_raw / 1000.0, 2) if pc_rating_raw > 0 else None

    return {
        "label": label,
        "timestamp": time.strftime("%Y-%m-%d %H:%M:%S"),
        "render_scale": report.get("render_scale"),
        "drawable": f"{dw}x{dh}",
        "aspect": aspect,
        "graphics_preset": preset,
        "pc_rating_score": pc_score,
        "total_frames": report.get("total_frames"),
        "samples": len(steady),
        "match_samples": len(match_samples),
        "steam_ready_sec": round(float(report.get("steam_ready_sec", -1)), 2),
        "first_frame_sec": round(float(report.get("first_frame_sec", -1)), 2),
        "menu_fps": round(sum(float(s["fps"]) for s in menu_samples) / len(menu_samples), 1) if menu_samples else None,
        "avg_fps": round(avg_fps, 1),
        "match_avg_fps": round(sum(m_fps) / len(m_fps), 1) if m_fps else None,
        "match_min_fps": round(min(m_fps), 1) if m_fps else None,
        "match_p50_ms": round(sum(m_p50) / len(m_p50), 2) if m_p50 else 0.0,
        "match_p95_ms": round(max(m_p95), 2) if m_p95 else 0.0,
        "match_p99_ms": round(max(m_p99), 2) if m_p99 else 0.0,
        "p50_ms": round(sum(p50_vals) / len(p50_vals), 2) if p50_vals else 0.0,
        "p95_ms": round(max(p95_vals), 2) if p95_vals else 0.0,
        "p99_ms": round(max(p99_vals), 2) if p99_vals else 0.0,
        "mean_ram_mb": round(sum(ram_vals) / len(ram_vals), 1),
        "peak_ram_mb": round(peak_ram, 1),
        "min_avail_mb": round(min_avail, 1),
        "ram_slope_mb_per_min": round(slope, 2),
        "thermal": worst_thermal,
    }


async def cmd_pull(args: argparse.Namespace) -> None:
    lc, ha = await open_house_arrest()
    try:
        raw = await ha.get_file_contents(BENCH_JSON)
        report = json.loads(raw.decode("utf-8"))
        xml = (await ha.get_file_contents(PREFS_XML)).decode("utf-8", "replace")
        pc_rating = extract_xml_int(xml, "PC Rating", -1)
        preset = extract_xml_int(xml, "Graphics Preset", -1)
        summary = summarize_report(report, args.label, pc_rating_raw=pc_rating, preset=preset)
        print(json.dumps(summary, indent=2))
        if args.raw_out:
            rp = Path(args.raw_out)
            rp.parent.mkdir(parents=True, exist_ok=True)
            rp.write_bytes(raw)
        if args.save:
            out = Path(args.save)
            out.parent.mkdir(parents=True, exist_ok=True)
            rows = json.loads(out.read_text(encoding="utf-8")) if out.exists() else []
            rows.append(summary)
            out.write_text(json.dumps(rows, indent=2) + "\n", encoding="utf-8")
        if args.steam_log:
            try:
                slog = (await ha.get_file_contents(STEAM_CONN_LOG)).decode("utf-8", "replace")
                print("\n--- Steam connection_log.txt (tail 25) ---")
                print("\n".join(slog.splitlines()[-25:]))
            except Exception as e:
                print(f"Steam log unavailable: {e}")
    finally:
        await ha.close()
        await lc.close()


async def cmd_watch(args: argparse.Namespace) -> None:
    """Wait up to --timeout seconds for a fresh Ranked Benchmark completion over Wi-Fi."""
    deadline = time.time() + args.timeout
    seen_new_boot = False
    baseline_frames = args.prev_frames
    last_frames = -1
    saw_match = False
    while time.time() < deadline:
        try:
            lc, ha = await open_house_arrest()
            try:
                raw = await ha.get_file_contents(BENCH_JSON)
                report = json.loads(raw.decode("utf-8"))
                xml = (await ha.get_file_contents(PREFS_XML)).decode("utf-8", "replace")
                pc_rating = extract_xml_int(xml, "PC Rating", -1)
                preset = extract_xml_int(xml, "Graphics Preset", -1)
            finally:
                await ha.close()
                await lc.close()

            frames = int(report.get("total_frames", 0))
            samples = report.get("samples", [])
            if not seen_new_boot and (frames != baseline_frames or (baseline_frames == 0 and frames > 0)):
                if frames < baseline_frames or baseline_frames == 0 or (samples and float(samples[-1].get("t_sec", 999)) < 30.0):
                    seen_new_boot = True
                    print(f"[watch] New launch detected! res={samples[-1].get('drawable_w',0) if samples else 0}x{samples[-1].get('drawable_h',0) if samples else 0} scale={report.get('render_scale')}", flush=True)
            if seen_new_boot and samples:
                s = samples[-1]
                in_match = int(s.get("match", 0)) > 0 or float(s.get("ram_mb", 0)) > 5200.0
                if in_match:
                    saw_match = True
                print(f"[watch] t={s.get('t_sec',0):.0f}s fps={s.get('fps',0):.1f} p50={s.get('p50_ms',0):.1f}ms ram={s.get('ram_mb',0):.0f}MB match={int(in_match)} pc_rating={pc_rating}", flush=True)
                if pc_rating > 0 and saw_match:
                    print(f"[watch] Ranked Benchmark COMPLETE! PC Rating = {pc_rating / 1000.0:.2f}", flush=True)
                    summary = summarize_report(report, args.label, pc_rating_raw=pc_rating, preset=preset)
                    print(json.dumps(summary, indent=2), flush=True)
                    if args.raw_out:
                        rp = Path(args.raw_out)
                        rp.parent.mkdir(parents=True, exist_ok=True)
                        rp.write_bytes(raw)
                    if args.save:
                        out = Path(args.save)
                        out.parent.mkdir(parents=True, exist_ok=True)
                        rows = json.loads(out.read_text(encoding="utf-8")) if out.exists() else []
                        rows.append(summary)
                        out.write_text(json.dumps(rows, indent=2) + "\n", encoding="utf-8")
                    return
                if saw_match and frames == last_frames and last_frames > 0:
                    await asyncio.sleep(2.0)
                    lc2, ha2 = await open_house_arrest()
                    try:
                        raw = await ha2.get_file_contents(BENCH_JSON)
                        report = json.loads(raw.decode("utf-8"))
                        xml = (await ha2.get_file_contents(PREFS_XML)).decode("utf-8", "replace")
                        pc_rating = extract_xml_int(xml, "PC Rating", -1)
                        preset = extract_xml_int(xml, "Graphics Preset", -1)
                    finally:
                        await ha2.close()
                        await lc2.close()
                    print(f"[watch] App paused/closed after match (pc_rating={pc_rating}); saving telemetry.", flush=True)
                    summary = summarize_report(report, args.label, pc_rating_raw=pc_rating, preset=preset)
                    print(json.dumps(summary, indent=2), flush=True)
                    if args.raw_out:
                        rp = Path(args.raw_out)
                        rp.parent.mkdir(parents=True, exist_ok=True)
                        rp.write_bytes(raw)
                    if args.save:
                        out = Path(args.save)
                        out.parent.mkdir(parents=True, exist_ok=True)
                        rows = json.loads(out.read_text(encoding="utf-8")) if out.exists() else []
                        rows.append(summary)
                        out.write_text(json.dumps(rows, indent=2) + "\n", encoding="utf-8")
                    return
                last_frames = frames
        except Exception as e:
            print(f"[watch] poll retry: {e}", flush=True)
        await asyncio.sleep(5.0)
    print("[watch] Timeout reached without benchmark completion.", flush=True)
    sys.exit(2)


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    sub = ap.add_subparsers(dest="cmd", required=True)

    c = sub.add_parser("configure")
    c.add_argument("--scale", type=float, default=None)
    c.add_argument("--pt-w", type=int, default=1600)
    c.add_argument("--pt-h", type=int, default=1200)
    c.add_argument("--preset", type=int, default=None)
    c.add_argument("--max-drawables", type=int, default=None)
    c.add_argument("--threaded-encoding", type=int, default=None)
    c.add_argument("--residency-sets", type=int, default=None)
    c.add_argument("--pass-batching", type=int, default=None)
    c.add_argument("--placement-heaps", type=int, default=None)
    c.add_argument("--uma", type=int, default=None)
    c.add_argument("--reset-pc-rating", action="store_true")
    c.add_argument("--ui-scale", type=int, default=None)
    c.add_argument("--extra-cmd", type=str, default=None)
    c.add_argument("--show-launcher", type=int, default=None)

    p = sub.add_parser("pull")
    p.add_argument("--label", default="run")
    p.add_argument("--save", default=None)
    p.add_argument("--raw-out", default=None)
    p.add_argument("--steam-log", action="store_true")

    w = sub.add_parser("watch")
    w.add_argument("--label", default="run")
    w.add_argument("--save", default=None)
    w.add_argument("--raw-out", default=None)
    w.add_argument("--prev-frames", type=int, default=0)
    w.add_argument("--timeout", type=int, default=300)

    args = ap.parse_args()
    if args.cmd == "configure":
        asyncio.run(cmd_configure(args))
    elif args.cmd == "pull":
        asyncio.run(cmd_pull(args))
    elif args.cmd == "watch":
        asyncio.run(cmd_watch(args))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
