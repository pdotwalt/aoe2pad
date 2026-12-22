#!/usr/bin/env python3
"""Unit tests for automated M4 iPad Pro benchmark parser & 8 GB gate evaluator."""
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts"))
import benchmark_ipad


class TestBenchmarkEvaluator(unittest.TestCase):
    def test_tick_regex_and_passing_8gb_gates(self):
        lines = [
            "AOE2BENCH_TICK t=16.0 fps=119.8 p50=8.32ms p95=9.10ms p99=11.40ms ram_mb=4620 peak_mb=4850 avail_mb=2600 res=2064x1548 thermal=nominal first_frame=18.50s",
            "AOE2BENCH_TICK t=36.0 fps=120.0 p50=8.33ms p95=8.90ms p99=10.80ms ram_mb=4621 peak_mb=4850 avail_mb=2599 res=2064x1548 thermal=nominal first_frame=18.50s",
            "AOE2BENCH_TICK t=56.0 fps=119.5 p50=8.34ms p95=9.20ms p99=12.10ms ram_mb=4621 peak_mb=4850 avail_mb=2599 res=2064x1548 thermal=fair first_frame=18.50s",
            "AOE2BENCH_TICK t=76.0 fps=119.9 p50=8.33ms p95=9.05ms p99=11.00ms ram_mb=4622 peak_mb=4850 avail_mb=2598 res=2064x1548 thermal=fair first_frame=18.50s",
            "AOE2BENCH_TICK t=96.0 fps=119.7 p50=8.33ms p95=9.15ms p99=11.50ms ram_mb=4623 peak_mb=4850 avail_mb=2597 res=2064x1548 thermal=fair first_frame=18.50s",
        ]
        ticks = [benchmark_ipad.TICK_RE.search(l).groupdict() for l in lines]
        res = benchmark_ipad.evaluate_ticks("1.5", ticks)
        self.assertTrue(res.passed_8gb_gates, res.gate_notes)
        self.assertEqual(res.resolution, "2064x1548")
        self.assertAlmostEqual(res.avg_fps, 119.8, delta=0.2)
        self.assertLess(res.ram_slope_mb_per_min, 15.0)

    def test_detects_memory_leak_and_thermal_throttle(self):
        ticks = [
            {"t": str(15 + i * 10), "fps": "85.0", "p50": "11.5", "p95": "16.0", "p99": "24.0",
             "ram": str(4800 + i * 40), "peak": "6400", "avail": "600", "w": "2752", "h": "2064",
             "thermal": "serious", "ff": "22.0"}
            for i in range(6)
        ]
        res = benchmark_ipad.evaluate_ticks("2.0", ticks)
        self.assertFalse(res.passed_8gb_gates)
        joined = " ".join(res.gate_notes)
        self.assertIn("memory leak", joined)
        self.assertIn("thermal", joined)
        self.assertIn("peak RAM", joined)


if __name__ == "__main__":
    unittest.main()
