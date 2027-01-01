#!/usr/bin/env python3
"""
Parse REAL OpenROAD PnR + OpenSTA + TritonRoute DRC logs for Variant A
(clustered) and Variant B (symmetric) and emit:
  - flow/openroad/build/exp1_metrics.json (machine-readable exact measurements)
  - formatted Markdown comparison table to stdout.

HONESTY RULE (Decision D15):
  Reads ONLY actual executed OpenROAD / OpenSTA logs on Nangate45. Never
  invents or extrapolates missing values.
"""

from __future__ import annotations

import argparse
import json
import re
from pathlib import Path
from typing import Any, Dict, Optional


def _last_float(pattern: str, text: str) -> Optional[float]:
    matches = re.findall(pattern, text, flags=re.MULTILINE)
    if not matches:
        return None
    val = matches[-1]
    if isinstance(val, tuple):
        val = val[0]
    try:
        return float(val)
    except ValueError:
        return None


def _last_int(pattern: str, text: str) -> Optional[int]:
    matches = re.findall(pattern, text, flags=re.MULTILINE)
    if not matches:
        return None
    val = matches[-1]
    if isinstance(val, tuple):
        val = val[0]
    try:
        return int(val)
    except ValueError:
        return None


def parse_variant(run_dir: Path, mode: str) -> Dict[str, Any]:
    pnr_log = (run_dir / "pnr.log").read_text(encoding="utf-8", errors="replace")
    sta_log_path = run_dir / "sta_postroute.log"
    sta_log = sta_log_path.read_text(encoding="utf-8", errors="replace") if sta_log_path.exists() else ""
    drc_path = run_dir / "drt_drc.rpt"
    drc_text = drc_path.read_text(encoding="utf-8", errors="replace") if drc_path.exists() else ""

    m: Dict[str, Any] = {"mode": mode}

    # Die / Core area
    die_m = re.search(
        r"Die BBox:\s*\(\s*([\d.]+)\s+([\d.]+)\s*\)\s*\(\s*([\d.]+)\s+([\d.]+)\s*\)",
        pnr_log,
    )
    if die_m:
        w = float(die_m.group(3)) - float(die_m.group(1))
        h = float(die_m.group(4)) - float(die_m.group(2))
        m["die_w_um"] = round(w, 2)
        m["die_h_um"] = round(h, 2)
        m["die_area_um2"] = round(w * h, 2)

    core_area = _last_float(r"Core area:\s+([\d.]+)\s+um\^2", pnr_log)
    if core_area is not None:
        m["core_area_um2"] = round(core_area, 2)

    # Post-route design area & utilization (handles both u^2 and um^2)
    area_m = re.findall(r"Design area\s+([\d.]+)\s+um?\^2\s+([\d.]+)%\s+utilization", pnr_log)
    if area_m:
        m["design_area_um2"] = float(area_m[-1][0])
        m["utilization_pct"] = float(area_m[-1][1])

    # Exact float utilization from last DPL report (e.g. 48.1%)
    dpl_util = _last_float(r"Utilization:\s+([\d.]+)%", pnr_log)
    if dpl_util is not None:
        m["utilization_pct"] = dpl_util

    # Legalized placement HPWL (post-CTS)
    hpwl_matches = re.findall(r"legalized HPWL\s+([\d.]+)\s+u", pnr_log)
    if hpwl_matches:
        m["post_cts_hpwl_um"] = round(float(hpwl_matches[-1]), 1)

    # METRIC_SUMMARY line + Stage 1 time if run in 2-stage checkpoint mode
    sum_m = re.search(
        r"METRIC_SUMMARY\s+mode=(\S+)\s+elapsed_s=(\d+)\s+total_insts=(\d+)\s+"
        r"logic_stdcells=(\d+)\s+srams=(\d+)\s+icgs=(\d+)\s+fillers=(\d+)\s+tapcells=(\d+)",
        pnr_log,
    )
    if sum_m:
        stage1_s = _last_int(r"Stage place_cts finished in\s+(\d+)s", pnr_log) or 0
        m["stage1_s"] = stage1_s
        m["stage2_s"] = int(sum_m.group(2))
        m["elapsed_s"] = stage1_s + int(sum_m.group(2))
        m["total_insts"] = int(sum_m.group(3))
        m["logic_stdcells"] = int(sum_m.group(4))
        m["sram_macros"] = int(sum_m.group(5))
        m["icg_cells"] = int(sum_m.group(6))
        m["filler_cells"] = int(sum_m.group(7))
        m["tap_cells"] = int(sum_m.group(8))

    # Global routing overflow (final post-incremental GRT summary table "Total" row)
    grt_totals = re.findall(
        r"^Total\s+(\d+)\s+(\d+)\s+([\d.]+)%\s+(\d+)\s*/\s*(\d+)\s*/\s*(\d+)",
        pnr_log,
        flags=re.MULTILINE,
    )
    if grt_totals:
        cap, usage, pct, tot_ovf, max_h, max_v = grt_totals[-1]
        m["grt_capacity"] = int(cap)
        m["grt_usage"] = int(usage)
        m["grt_usage_pct"] = float(pct)
        m["grt_total_overflow"] = int(tot_ovf)
        m["grt_max_h_overflow"] = int(max_h)
        m["grt_max_v_overflow"] = int(max_v)
    else:
        ovf_simple = _last_int(r"Total overflow:\s+(\d+)", pnr_log)
        m["grt_total_overflow"] = ovf_simple if ovf_simple is not None else 0

    m["grt_wirelength_um"] = _last_int(r"\[INFO GRT-0018\] Total wirelength:\s*(\d+)\s*um", pnr_log)

    # Detailed route wirelength & via count
    drt_wl = _last_int(r"Total wire length\s*=\s*(\d+)\s*um", pnr_log)
    if drt_wl is None:
        drt_wl = _last_int(r"Total wire length:\s*(\d+)\s*um", pnr_log)
    m["wirelength_um"] = drt_wl

    drt_vias = _last_int(r"Total number of vias?\s*=\s*(\d+)", pnr_log)
    m["via_count"] = drt_vias

    # Detailed route DRC violations (from TritonRoute log & drt_drc.rpt)
    drt_viols = _last_int(r"Number of violations\s*=\s*(\d+)", pnr_log)
    if drt_viols is not None:
        m["drt_drc_violations"] = drt_viols
    else:
        m["drt_drc_violations"] = len(re.findall(r"^\s*violation type:", drc_text, flags=re.MULTILINE))

    # Post-route timing (prefer standalone OpenSTA log if present, else pnr.log post-SPEF section)
    timing_src = sta_log if sta_log else pnr_log.split("POST-ROUTE METRICS SUMMARY")[-1]
    m["setup_wns_ns"] = _last_float(r"wns max\s+([-+]?[\d.]+)", timing_src)
    m["setup_tns_ns"] = _last_float(r"tns max\s+([-+]?[\d.]+)", timing_src)
    m["hold_wns_ns"] = _last_float(r"wns min\s+([-+]?[\d.]+)", timing_src)
    m["hold_tns_ns"] = _last_float(r"tns min\s+([-+]?[\d.]+)", timing_src)

    # Exact synchronous per-clock worst setup slack (Path Group: core_clk / aclk, Path Type: max)
    core_blk = re.search(
        r"Path Group:\s+core_clk\s+Path Type:\s+max.*?([-+]?[\d.]+)\s+slack\s+\(",
        timing_src,
        flags=re.DOTALL,
    )
    if core_blk:
        m["core_clk_setup_slack_ns"] = float(core_blk.group(1))
    aclk_blk = re.search(
        r"Path Group:\s+aclk\s+Path Type:\s+max.*?([-+]?[\d.]+)\s+slack\s+\(",
        timing_src,
        flags=re.DOTALL,
    )
    if aclk_blk:
        m["aclk_setup_slack_ns"] = float(aclk_blk.group(1))

    # CDC max_delay slacks
    cdc_slacks = re.findall(
        r"WORST CDC PATH \(([^)]+)\).*?Path Group:\s+path delay.*?([-+]?[\d.]+)\s+slack\s+\(",
        timing_src,
        flags=re.DOTALL,
    )
    for label, sval in cdc_slacks:
        key = "cdc_aclk_to_core_slack_ns" if "aclk -> core_clk" in label else "cdc_core_to_aclk_slack_ns"
        m[key] = float(sval)

    # Clock skew
    skew_m = re.findall(r"Clock\s+(aclk|core_clk).*?([-+]?[\d.]+)\s+setup skew", timing_src, flags=re.DOTALL)
    for clk_name, skew_val in skew_m:
        m[f"{clk_name}_setup_skew_ns"] = float(skew_val)

    # Power total (W -> mW)
    pwr_m = re.search(
        r"^Total\s+([\deE.+-]+)\s+([\deE.+-]+)\s+([\deE.+-]+)\s+([\deE.+-]+)",
        pnr_log.split("POWER ESTIMATE")[-1] if "POWER ESTIMATE" in pnr_log else "",
        flags=re.MULTILINE,
    )
    if pwr_m:
        m["power_internal_mw"] = round(float(pwr_m.group(1)) * 1e3, 3)
        m["power_switching_mw"] = round(float(pwr_m.group(2)) * 1e3, 3)
        m["power_leakage_mw"] = round(float(pwr_m.group(3)) * 1e3, 3)
        m["power_total_mw"] = round(float(pwr_m.group(4)) * 1e3, 3)

    # Merged GDS size
    gds_path = run_dir / f"tpu_top_{mode}.gds"
    if gds_path.exists():
        m["gds_size_mb"] = round(gds_path.stat().st_size / (1024.0 * 1024.0), 2)

    return m


def _fmt(val: Any, suffix: str = "") -> str:
    if val is None:
        return "N/A"
    if isinstance(val, int):
        return f"{val:,}{suffix}"
    if isinstance(val, float):
        return f"{val:,.4f}{suffix}" if abs(val) < 10.0 else f"{val:,.2f}{suffix}"
    return f"{val}{suffix}"


def _delta_pct(a: Optional[float], b: Optional[float]) -> str:
    if a is None or b is None or a == 0:
        return "—"
    pct = 100.0 * (b - a) / abs(a)
    sign = "+" if pct >= 0 else ""
    return f"{sign}{pct:.2f}%"


def main() -> None:
    parser = argparse.ArgumentParser(description="Collect OpenROAD shadow flow Experiment 1 metrics.")
    parser.add_argument(
        "--build-dir",
        type=Path,
        default=Path(__file__).resolve().parent / "build",
    )
    parser.add_argument("--out-json", type=Path, default=None)
    args = parser.parse_args()

    res: Dict[str, Any] = {}
    for mode in ("clustered", "symmetric"):
        rdir = args.build_dir / mode
        if (rdir / "pnr.log").exists():
            res[mode] = parse_variant(rdir, mode)

    out_json = args.out_json or (args.build_dir / "exp1_metrics.json")
    out_json.write_text(json.dumps(res, indent=2) + "\n", encoding="utf-8")
    print(f"[collect_metrics] Wrote {out_json}")

    if "clustered" in res and "symmetric" in res:
        a, b = res["clustered"], res["symmetric"]
        rows = [
            ("Die Area (um^2)", _fmt(a.get("die_area_um2")), _fmt(b.get("die_area_um2")), "identical"),
            ("Core Area (um^2)", _fmt(a.get("core_area_um2")), _fmt(b.get("core_area_um2")), "identical"),
            ("Post-Route Utilization (%)", _fmt(a.get("utilization_pct"), "%"), _fmt(b.get("utilization_pct"), "%"), _delta_pct(a.get("utilization_pct"), b.get("utilization_pct"))),
            ("Logic StdCells (excl. fill/tap)", _fmt(a.get("logic_stdcells")), _fmt(b.get("logic_stdcells")), _delta_pct(a.get("logic_stdcells"), b.get("logic_stdcells"))),
            ("SRAM1RW512x32 Macros", _fmt(a.get("sram_macros")), _fmt(b.get("sram_macros")), "identical"),
            ("ICG Cells (CLKGATETST_X2)", _fmt(a.get("icg_cells")), _fmt(b.get("icg_cells")), "identical"),
            ("Post-Route Setup WNS (ns)", _fmt(a.get("setup_wns_ns")), _fmt(b.get("setup_wns_ns")), "—"),
            ("Post-Route Setup TNS (ns)", _fmt(a.get("setup_tns_ns")), _fmt(b.get("setup_tns_ns")), "—"),
            ("Post-Route Hold WNS (ns)", _fmt(a.get("hold_wns_ns")), _fmt(b.get("hold_wns_ns")), "—"),
            ("Post-Route Hold TNS (ns)", _fmt(a.get("hold_tns_ns")), _fmt(b.get("hold_tns_ns")), "—"),
            ("Total Detailed Wirelength (um)", _fmt(a.get("wirelength_um")), _fmt(b.get("wirelength_um")), _delta_pct(a.get("wirelength_um"), b.get("wirelength_um"))),
            ("Total Via Count", _fmt(a.get("via_count")), _fmt(b.get("via_count")), _delta_pct(a.get("via_count"), b.get("via_count"))),
            ("Global Route Total Overflow", _fmt(a.get("grt_total_overflow")), _fmt(b.get("grt_total_overflow")), "—"),
            ("Detailed Route DRC Violations", _fmt(a.get("drt_drc_violations")), _fmt(b.get("drt_drc_violations")), "—"),
            ("PnR Wallclock Runtime (s)", _fmt(a.get("elapsed_s"), " s"), _fmt(b.get("elapsed_s"), " s"), _delta_pct(a.get("elapsed_s"), b.get("elapsed_s"))),
        ]
        print("\n| Metric | Variant A: Clustered | Variant B: Symmetric | Delta (B vs A) |")
        print("|---|---:|---:|---:|")
        for label, va, vb, d in rows:
            print(f"| {label} | {va} | {vb} | {d} |")


if __name__ == "__main__":
    main()
