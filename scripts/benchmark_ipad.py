#!/usr/bin/env python3
"""Automated M4 iPad Pro benchmark & optimization runner (runs on MacBook Neo).

Drives AoE2Pad across render scales (1.0x, 1.5x, 2.0x), streams live Metal FPS,
p50/p95/p99 frame times, RAM footprint, Jetsam headroom, and thermal state, and
automatically evaluates 8 GB M4 iPad Pro acceptance gates.
"""
from __future__ import annotations

import argparse
import json
import re
import subprocess
import sys
import time
from dataclasses import dataclass
from pathlib import Path
from typing import Dict, List, Optional

TICK_RE = re.compile(
    r"AOE2BENCH_TICK t=(?P<t>[\d.]+) fps=(?P<fps>[\d.]+) "
    r"p50=(?P<p50>[\d.]+)ms p95=(?P<p95>[\d.]+)ms p99=(?P<p99>[\d.]+)ms "
    r"ram_mb=(?P<ram>[\d.]+) peak_mb=(?P<peak>[\d.]+) avail_mb=(?P<avail>[\d.]+) "
    r"res=(?P<w>\d+)x(?P<h>\d+) thermal=(?P<thermal>\w+) first_frame=(?P<ff>[-\d.]+)s"
)


@dataclass
class BenchSummary:
    scale: str
    samples: int
    avg_fps: float
    p95_ms: float
    p99_ms: float
    peak_ram_mb: float
    min_avail_mb: float
    ram_slope_mb_per_min: float
    first_frame_sec: float
    resolution: str
    worst_thermal: str
    passed_8gb_gates: bool
    gate_notes: List[str]


THERMAL_RANK = {"nominal": 0, "fair": 1, "serious": 2, "critical": 3, "unknown": 0}


def evaluate_ticks(scale: str, ticks: List[Dict[str, float | str]]) -> BenchSummary:
    if not ticks:
        return BenchSummary(scale, 0, 0, 0, 0, 0, 0, 0, -1, "0x0", "unknown", False, ["no benchmark samples collected"])

    # Ignore first 15s warm-up when computing steady-state FPS & leak slope.
    steady = [x for x in ticks if float(x["t"]) >= 15.0 and float(x["fps"]) > 1.0] or ticks
    avg_fps = sum(float(x["fps"]) for x in steady) / len(steady)
    p95_ms = max(float(x["p95"]) for x in steady)
    p99_ms = max(float(x["p99"]) for x in steady)
    peak_ram = max(float(x["peak"]) for x in ticks)
    min_avail = min(float(x["avail"]) for x in ticks)
    first_frame = next((float(x["ff"]) for x in ticks if float(x["ff"]) >= 0), -1.0)
    res = f"{ticks[-1]['w']}x{ticks[-1]['h']}"
    worst_thermal = max((str(x["thermal"]) for x in ticks), key=lambda s: THERMAL_RANK.get(s, 0))

    # Estimate linear memory growth rate (MB/min) over steady-state samples.
    slope = 0.0
    if len(steady) >= 5:
        t0, t1 = float(steady[0]["t"]), float(steady[-1]["t"])
        if t1 > t0 + 10.0:
            slope = (float(steady[-1]["ram"]) - float(steady[0]["ram"])) / ((t1 - t0) / 60.0)

    notes: List[str] = []
    if first_frame < 0 or first_frame > 45.0:
        notes.append(f"boot slow ({first_frame:.1f}s > 45s)")
    if avg_fps < 100.0:
        notes.append(f"fps below 100 ({avg_fps:.1f})")
    if p99_ms > 18.0:
        notes.append(f"p99 frame time high ({p99_ms:.1f}ms)")
    if peak_ram > 6200.0:
        notes.append(f"peak RAM high for 8GB iPad ({peak_ram:.0f} MB)")
    if min_avail < 800.0:
        notes.append(f"low Jetsam headroom ({min_avail:.0f} MB)")
    if slope > 5.0:
        notes.append(f"memory leak detected ({slope:.1f} MB/min)")
    if THERMAL_RANK.get(worst_thermal, 0) >= 2:
        notes.append(f"thermal throttling ({worst_thermal})")

    return BenchSummary(
        scale=scale,
        samples=len(ticks),
        avg_fps=round(avg_fps, 1),
        p95_ms=round(p95_ms, 2),
        p99_ms=round(p99_ms, 2),
        peak_ram_mb=round(peak_ram, 0),
        min_avail_mb=round(min_avail, 0),
        ram_slope_mb_per_min=round(slope, 2),
        first_frame_sec=round(first_frame, 2),
        resolution=res,
        worst_thermal=worst_thermal,
        passed_8gb_gates=(len(notes) == 0),
        gate_notes=notes or ["ALL 8 GB M4 GATES PASSED"],
    )


def run_single_scale(udid: str, bundle_id: str, scale: str, duration_sec: int, out_dir: Path) -> BenchSummary:
    env = json.dumps({"AOE2PAD_BENCHMARK": "1", "AOE2PAD_RENDER_SCALE": scale})
    cmd = [
        "xcrun", "devicectl", "device", "process", "launch",
        "--terminate-existing", "--console",
        "--device", udid,
        "--environment-variables", env,
        bundle_id,
    ]
    print(f"\n=== Benchmarking scale={scale}x for {duration_sec}s on {udid} ===", flush=True)
    proc = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    ticks: List[Dict[str, float | str]] = []
    log_lines: List[str] = []
    deadline = time.monotonic() + duration_sec
    try:
        assert proc.stdout is not None
        for line in proc.stdout:
            log_lines.append(line)
            m = TICK_RE.search(line)
            if m:
                d = m.groupdict()
                ticks.append(d)
                print(" ", line.strip(), flush=True)
            if time.monotonic() >= deadline:
                break
    finally:
        proc.terminate()
        try:
            proc.wait(timeout=5)
        except subprocess.TimeoutExpired:
            proc.kill()
    out_dir.mkdir(parents=True, exist_ok=True)
    (out_dir / f"bench_{scale}x.log").write_text("".join(log_lines), encoding="utf-8")
    summary = evaluate_ticks(scale, ticks)
    (out_dir / f"bench_{scale}x.json").write_text(json.dumps(summary.__dict__, indent=2) + "\n", encoding="utf-8")
    return summary


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--udid", required=True)
    ap.add_argument("--bundle-id", default="com.aoe2pad.game")
    ap.add_argument("--scales", nargs="+", default=["1.5", "2.0", "1.0"])
    ap.add_argument("--seconds", type=int, default=90)
    ap.add_argument("--out-dir", type=Path, default=Path("build/benchmarks"))
    args = ap.parse_args()

    results = [run_single_scale(args.udid, args.bundle_id, sc, args.seconds, args.out_dir) for sc in args.scales]
    print("\n=== M4 iPad Pro (8 GB) Benchmark Matrix ===")
    print(f"{'Scale':>6} {'Res':>11} {'AvgFPS':>7} {'p99ms':>7} {'PeakMB':>7} {'MinAvail':>9} {'MB/min':>7} {'Thermal':>8}  Result")
    for r in results:
        status = "PASS" if r.passed_8gb_gates else "WARN: " + "; ".join(r.gate_notes)
        print(f"{r.scale:>5}x {r.resolution:>11} {r.avg_fps:>7.1f} {r.p99_ms:>7.2f} {r.peak_ram_mb:>7.0f} {r.min_avail_mb:>9.0f} {r.ram_slope_mb_per_min:>7.2f} {r.worst_thermal:>8}  {status}")

    passing = sorted([r for r in results if r.passed_8gb_gates], key=lambda r: float(r.scale), reverse=True)
    if passing:
        print(f"\nRecommended optimal scale for your 8 GB M4 iPad Pro: {passing[0].scale}x ({passing[0].resolution})")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
