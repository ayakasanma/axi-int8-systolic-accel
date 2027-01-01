#!/usr/bin/env python3
"""
flow/scripts/utils/collect_qor.py
Unified QoR / Timing / Power / Floorplan / Signoff Report Parser & Comparator.

Parses commercial Synopsys/Cadence report outputs under `flow/runs/<tag>/reports/`:
  - DC / ICC2 / PT QoR & Area (`syn/qor.rpt`, `pnr/qor.rpt`, `sta_ss/qor.rpt`, `sta_ff/qor.rpt`)
  - Routing wirelength, congestion overflow %, and DRC/LVS (`pnr/routing.rpt`, `pnr/congestion.rpt`, `pnr/drc.rpt`, `pnr/lvs.rpt`)
  - PrimeTime signoff constraints, ignored exceptions, and custom D11 Gray-pointer skew (`sta_*/constraints_all_viol.rpt`, `exceptions_ignored.rpt`, `cdc_skew.rpt`)
  - PrimeTime PX SAIF power & Vt group breakdown (`power/power_summary.rpt`, `power/power_groups.rpt`, `power/vth.rpt`, `power/clock_gating.rpt`)
  - Formality LEC (`fm_syn/verify.rpt`, `fm_pnr/verify.rpt`)
  - ICV Physical Verification (`pv/drc_summary.rpt`)

Emits structured JSON and clean Markdown summary/comparison tables.
"""

from __future__ import annotations

import argparse
import json
import re
from pathlib import Path
from typing import Any, Dict, List, Optional, Tuple


UNIT_TO_MW = {
    "w": 1e3,
    "mw": 1.0,
    "uw": 1e-3,
    "nw": 1e-6,
    "pw": 1e-9,
}


def _read_text(path: Path) -> str:
    if not path.is_file():
        return ""
    return path.read_text(encoding="utf-8", errors="replace")


def _to_mw(val_str: str, unit_str: str) -> float:
    val = float(val_str)
    scale = UNIT_TO_MW.get(unit_str.strip().lower(), 1.0)
    return round(val * scale, 6)


def parse_qor_report(text: str) -> Dict[str, Any]:
    """Parse DC / ICC2 / PrimeTime `report_qor` output."""
    out: Dict[str, Any] = {}
    if not text:
        return out

    # Overall Design WNS / TNS / Violating paths (Setup & Hold)
    m = re.search(r"Design\s+WNS:\s*([+-]?\d+(?:\.\d+)?)\s+TNS:\s*([+-]?\d+(?:\.\d+)?)\s+Number of Violating Paths:\s*(\d+)", text)
    if m:
        out["setup_wns_ns"] = float(m.group(1))
        out["setup_tns_ns"] = float(m.group(2))
        out["setup_viol_paths"] = int(m.group(3))

    m = re.search(r"Design\s+\(Hold\)\s+WNS:\s*([+-]?\d+(?:\.\d+)?)\s+TNS:\s*([+-]?\d+(?:\.\d+)?)\s+Number of Violating Paths:\s*(\d+)", text)
    if m:
        out["hold_wns_ns"] = float(m.group(1))
        out["hold_tns_ns"] = float(m.group(2))
        out["hold_viol_paths"] = int(m.group(3))

    # Fallback single-group format if Design WNS line absent
    if "setup_wns_ns" not in out:
        m = re.search(r"Critical Path Slack:\s*([+-]?\d+(?:\.\d+)?)", text)
        if m:
            out["setup_wns_ns"] = float(m.group(1))
    if "setup_tns_ns" not in out:
        m = re.search(r"Total Negative Slack:\s*([+-]?\d+(?:\.\d+)?)", text)
        if m:
            out["setup_tns_ns"] = float(m.group(1))
    if "setup_viol_paths" not in out:
        m = re.search(r"No\. of Violating Paths:\s*(\d+)", text)
        if m:
            out["setup_viol_paths"] = int(m.group(1))

    # Area & cell counts
    area_patterns = [
        ("cell_area_um2", r"(?:Cell Area|Total Cell Area):\s*([0-9]+(?:\.[0-9]+)?)"),
        ("design_area_um2", r"Design Area:\s*([0-9]+(?:\.[0-9]+)?)"),
        ("macro_area_um2", r"Macro/Black Box Area:\s*([0-9]+(?:\.[0-9]+)?)"),
        ("leaf_cell_count", r"Leaf Cell Count:\s*(\d+)"),
        ("seq_cell_count", r"Sequential Cell Count:\s*(\d+)"),
        ("macro_count", r"Macro Count:\s*(\d+)"),
    ]
    for key, pat in area_patterns:
        m = re.search(pat, text)
        if m:
            out[key] = int(m.group(1)) if key.endswith("_count") else float(m.group(1))

    # Design rule violations (max_tran / max_cap)
    m = re.search(r"Max Trans Violations:\s*(\d+)", text)
    if m:
        out["max_tran_viols"] = int(m.group(1))
    m = re.search(r"Max Cap Violations:\s*(\d+)", text)
    if m:
        out["max_cap_viols"] = int(m.group(1))

    return out


def parse_routing_report(text: str) -> Dict[str, Any]:
    """Parse ICC2 `report_design -routing` or Innovus routing summary."""
    out: Dict[str, Any] = {}
    if not text:
        return out
    m = re.search(r"Total Wire Length\s*[:=]\s*([0-9]+(?:\.[0-9]+)?)\s*(um|mm)?", text, re.IGNORECASE)
    if m:
        val = float(m.group(1))
        if (m.group(2) or "um").lower() == "mm":
            val *= 1000.0
        out["wirelength_um"] = round(val, 2)
    m = re.search(r"Total (?:Number of )?Vias?(?:\s+Count)?\s*[:=]\s*(\d+)", text, re.IGNORECASE)
    if m:
        out["via_count"] = int(m.group(1))
    return out


def parse_congestion_report(text: str) -> Dict[str, Any]:
    """Parse ICC2 / Innovus global routing congestion overflow %."""
    out: Dict[str, Any] = {}
    if not text:
        return out
    # Match ICC2 style: "Both Dirs: Overflow = 142 Max = 3 (0.42%)"
    m = re.search(r"Both Dirs\s*:\s*Overflow\s*=\s*(\d+).*?\(\s*([0-9]+(?:\.[0-9]+)?)%\s*\)", text)
    if m:
        out["congestion_overflow_cnt"] = int(m.group(1))
        out["congestion_overflow_pct"] = float(m.group(2))
        return out
    # Alternate format: "Overflow: 0.42%" or "Total Overflow %: 0.42%"
    m = re.search(r"(?:Total\s+)?Overflow(?:\s*%)?\s*[:=]\s*([0-9]+(?:\.[0-9]+)?)%", text, re.IGNORECASE)
    if m:
        out["congestion_overflow_pct"] = float(m.group(1))
    return out


def parse_drc_lvs_report(text: str) -> Dict[str, Any]:
    """Parse ICC2 check_routes / check_lvs / ICV DRC summary."""
    out: Dict[str, Any] = {}
    if not text:
        return out
    for pat in [
        r"Total number of DRCs\s*[:=]\s*(\d+)",
        r"TOTAL DRC ERRORS\s*[:=]\s*(\d+)",
        r"Total Violations\s*[:=]\s*(\d+)",
    ]:
        m = re.search(pat, text, re.IGNORECASE)
        if m:
            out["drc_errors"] = int(m.group(1))
            break
    if "drc_errors" not in out and re.search(r"\bDRC\s+CLEAN\b", text, re.IGNORECASE):
        out["drc_errors"] = 0

    for pat in [
        r"Total LVS errors\s*[:=]\s*(\d+)",
        r"Total (?:short|open|connectivity) violations\s*[:=]\s*(\d+)",
    ]:
        m = re.search(pat, text, re.IGNORECASE)
        if m:
            out["lvs_errors"] = int(m.group(1))
            break
    if "lvs_errors" not in out and re.search(r"\bLVS\s+CLEAN\b", text, re.IGNORECASE):
        out["lvs_errors"] = 0
    return out


def parse_power_report(summary_text: str, groups_text: str = "") -> Dict[str, Any]:
    """Parse PrimeTime PX / DC `report_power` (normalized to mW)."""
    out: Dict[str, Any] = {}
    if summary_text:
        patterns = [
            ("internal_power_mw", r"Cell Internal Power\s*=\s*([0-9.eE+-]+)\s*([a-zA-Z]+)"),
            ("switching_power_mw", r"Net Switching Power\s*=\s*([0-9.eE+-]+)\s*([a-zA-Z]+)"),
            ("dynamic_power_mw", r"Total Dynamic Power\s*=\s*([0-9.eE+-]+)\s*([a-zA-Z]+)"),
            ("leakage_power_mw", r"Cell Leakage Power\s*=\s*([0-9.eE+-]+)\s*([a-zA-Z]+)"),
            ("total_power_mw", r"Total Power\s*=\s*([0-9.eE+-]+)\s*([a-zA-Z]+)"),
        ]
        for key, pat in patterns:
            m = re.search(pat, summary_text)
            if m:
                out[key] = _to_mw(m.group(1), m.group(2))

        if "total_power_mw" not in out and "dynamic_power_mw" in out and "leakage_power_mw" in out:
            out["total_power_mw"] = round(out["dynamic_power_mw"] + out["leakage_power_mw"], 6)

    # Parse PrimeTime PX `report_power -groups` table (assumes W or mW header)
    if groups_text:
        unit_scale = 1000.0  # PrimeTime PX defaults to Watts unless mW specified
        um = re.search(r"Dynamic Power Units\s*=\s*1([a-zA-Z]+)", groups_text)
        if um:
            unit_scale = UNIT_TO_MW.get(um.group(1).lower(), 1000.0)
        for grp in ("clock_network", "register", "combinational", "memory"):
            # Row format: clock_network   int_p   sw_p   leak_p   total_p   pct
            gm = re.search(
                rf"^\s*{grp}\s+([0-9.eE+-]+)\s+([0-9.eE+-]+)\s+([0-9.eE+-]+)\s+([0-9.eE+-]+)",
                groups_text,
                re.MULTILINE,
            )
            if gm:
                out[f"grp_{grp}_dyn_mw"] = round((float(gm.group(1)) + float(gm.group(2))) * unit_scale, 6)
                out[f"grp_{grp}_total_mw"] = round(float(gm.group(4)) * unit_scale, 6)

        if "grp_clock_network_dyn_mw" in out and "grp_register_dyn_mw" in out:
            out["clk_plus_reg_dyn_mw"] = round(
                out["grp_clock_network_dyn_mw"] + out["grp_register_dyn_mw"], 6
            )

    return out


def parse_clock_gating_report(text: str) -> Dict[str, Any]:
    """Parse DC / PT `report_clock_gating`."""
    out: Dict[str, Any] = {}
    if not text:
        return out
    m = re.search(r"Number of Clock Gating Elements\s*[:|]\s*(\d+)", text)
    if m:
        out["icg_count"] = int(m.group(1))
    m = re.search(r"Number of Gated Registers\s*[:|]\s*(\d+)\s*\(\s*([0-9.]+)%\s*\)", text)
    if m:
        out["gated_regs"] = int(m.group(1))
        out["gated_regs_pct"] = float(m.group(2))
    return out


def parse_vth_report(text: str) -> Dict[str, Any]:
    """Parse DC / ICC2 / PT `report_threshold_voltage_group`."""
    out: Dict[str, Any] = {}
    if not text:
        return out
    for vt in ("HVT", "RVT", "LVT"):
        m = re.search(rf"^\s*{vt}\s+(\d+)\s+\(\s*([0-9.]+)%\s*\)", text, re.MULTILINE)
        if m:
            out[f"vt_{vt.lower()}_cells"] = int(m.group(1))
            out[f"vt_{vt.lower()}_pct"] = float(m.group(2))
    return out


def parse_cdc_skew_report(text: str) -> Dict[str, Any]:
    """Parse custom PrimeTime `pt_cdc_skew.tcl` output."""
    out: Dict[str, Any] = {}
    if not text:
        return out
    m = re.search(r"CDC_SKEW_STATUS:\s*(PASS|FAIL)", text)
    if m:
        out["cdc_skew_status"] = m.group(1)
    skews = [
        float(sm.group(1))
        for sm in re.finditer(r"^\s*u_(?:in|out)_fifo_\w+\s+\d+\s+[0-9.]+\s+[0-9.]+\s+([0-9.]+)\s+[0-9.]+\s+(?:PASS|FAIL)", text, re.MULTILINE)
    ]
    if skews:
        out["cdc_worst_skew_ns"] = max(skews)
    return out


def parse_exceptions_ignored(text: str) -> Dict[str, Any]:
    """Parse PrimeTime `report_exceptions -ignored`."""
    out: Dict[str, Any] = {}
    if not text:
        return out
    if re.search(r"No ignored exceptions|0 ignored exceptions", text, re.IGNORECASE):
        out["ignored_exceptions"] = 0
        return out
    # Count non-header/non-comment lines mentioning set_max_delay/set_false_path/set_clock_groups
    hits = re.findall(r"^\s*(?:set_max_delay|set_false_path|set_multicycle_path|set_clock_groups)\b", text, re.MULTILINE)
    out["ignored_exceptions"] = len(hits)
    return out


def parse_formality_report(text: str) -> str:
    if not text:
        return "N/A"
    if re.search(r"Verification\s+SUCCEEDED", text, re.IGNORECASE):
        return "PASS"
    if re.search(r"Verification\s+FAILED", text, re.IGNORECASE):
        return "FAIL"
    return "UNKNOWN"


def collect_run(run_dir: Path, label: str = "") -> Dict[str, Any]:
    """Collect all available metrics from a flow run directory."""
    rpt = run_dir / "reports"
    data: Dict[str, Any] = {
        "label": label or run_dir.name,
        "run_dir": str(run_dir),
    }

    # 1. Synthesis
    syn_qor = parse_qor_report(_read_text(rpt / "syn" / "qor.rpt"))
    syn_cg = parse_clock_gating_report(_read_text(rpt / "syn" / "clock_gating.rpt"))
    syn_vt = parse_vth_report(_read_text(rpt / "syn" / "vth.rpt"))
    if syn_qor or syn_cg or syn_vt:
        data["syn"] = {**syn_qor, **syn_cg, **syn_vt}

    # 2. PnR
    pnr_qor = parse_qor_report(_read_text(rpt / "pnr" / "qor.rpt"))
    pnr_rt = parse_routing_report(_read_text(rpt / "pnr" / "routing.rpt"))
    pnr_cg = parse_congestion_report(_read_text(rpt / "pnr" / "congestion.rpt"))
    pnr_drc = parse_drc_lvs_report(_read_text(rpt / "pnr" / "drc.rpt"))
    pnr_lvs = parse_drc_lvs_report(_read_text(rpt / "pnr" / "lvs.rpt"))
    pnr_vt = parse_vth_report(_read_text(rpt / "pnr" / "vth.rpt"))
    if any([pnr_qor, pnr_rt, pnr_cg, pnr_drc, pnr_lvs, pnr_vt]):
        data["pnr"] = {**pnr_qor, **pnr_rt, **pnr_cg, **pnr_drc, **pnr_lvs, **pnr_vt}

    # 3. Signoff STA (SS setup & FF hold)
    sta_ss = {
        **parse_qor_report(_read_text(rpt / "sta_ss" / "qor.rpt")),
        **parse_cdc_skew_report(_read_text(rpt / "sta_ss" / "cdc_skew.rpt")),
        **parse_exceptions_ignored(_read_text(rpt / "sta_ss" / "exceptions_ignored.rpt")),
    }
    sta_ff = {
        **parse_qor_report(_read_text(rpt / "sta_ff" / "qor.rpt")),
        **parse_cdc_skew_report(_read_text(rpt / "sta_ff" / "cdc_skew.rpt")),
        **parse_exceptions_ignored(_read_text(rpt / "sta_ff" / "exceptions_ignored.rpt")),
    }
    if sta_ss:
        data["sta_ss"] = sta_ss
    if sta_ff:
        data["sta_ff"] = sta_ff

    # 4. PrimeTime PX Post-Route SAIF Power
    pwr = {
        **parse_power_report(
            _read_text(rpt / "power" / "power_summary.rpt"),
            _read_text(rpt / "power" / "power_groups.rpt"),
        ),
        **parse_vth_report(_read_text(rpt / "power" / "vth.rpt")),
        **parse_clock_gating_report(_read_text(rpt / "power" / "clock_gating.rpt")),
    }
    if pwr:
        data["power"] = pwr

    # 5. Formality LEC & Physical Verification
    fm_syn = parse_formality_report(_read_text(rpt / "fm_syn" / "verify.rpt"))
    fm_pnr = parse_formality_report(_read_text(rpt / "fm_pnr" / "verify.rpt"))
    pv_drc = parse_drc_lvs_report(_read_text(rpt / "pv" / "drc_summary.rpt"))
    pv_lvs = parse_drc_lvs_report(_read_text(rpt / "pv" / "lvs_summary.rpt"))
    data["signoff"] = {
        "fm_rtl2gate": fm_syn,
        "fm_rtl2pnr": fm_pnr,
        "icv_drc_errors": pv_drc.get("drc_errors", data.get("pnr", {}).get("drc_errors")),
        "lvs_errors": pv_lvs.get("lvs_errors", data.get("pnr", {}).get("lvs_errors")),
    }

    return data


def _lookup(d: Dict[str, Any], path: str) -> Any:
    cur: Any = d
    for part in path.split("."):
        if not isinstance(cur, dict) or part not in cur:
            return None
        cur = cur[part]
    return cur


def _fmt_val(v: Any, digits: int = 3) -> str:
    if v is None:
        return "N/A"
    if isinstance(v, float):
        return f"{v:.{digits}f}"
    return str(v)


def _fmt_delta(base: Any, opt: Any, digits: int = 3) -> Tuple[str, str]:
    if not isinstance(base, (int, float)) or not isinstance(opt, (int, float)):
        return ("—", "—")
    diff = opt - base
    diff_str = f"{diff:+.{digits}f}" if isinstance(diff, float) else f"{diff:+d}"
    if base == 0:
        pct_str = "—"
    else:
        pct = ((opt - base) / abs(base)) * 100.0
        pct_str = f"{pct:+.1f}%"
    return (diff_str, pct_str)


METRIC_SPECS: Dict[str, List[Tuple[str, str, int]]] = {
    "exp1": [
        ("Post-Route Setup WNS (ns)", "pnr.setup_wns_ns", 3),
        ("Post-Route Setup TNS (ns)", "pnr.setup_tns_ns", 3),
        ("Signoff SS WNS (ns)", "sta_ss.setup_wns_ns", 3),
        ("Total Wirelength (um)", "pnr.wirelength_um", 1),
        ("Via Count", "pnr.via_count", 0),
        ("Routing Congestion Overflow (%)", "pnr.congestion_overflow_pct", 2),
        ("Route DRC Violations", "pnr.drc_errors", 0),
    ],
    "exp2": [
        ("Total Power (mW)", "power.total_power_mw", 3),
        ("Leakage Power (mW)", "power.leakage_power_mw", 3),
        ("Dynamic Power (mW)", "power.dynamic_power_mw", 3),
        ("Clock + Register Dynamic Power (mW)", "power.clk_plus_reg_dyn_mw", 3),
        ("Clock Network Dynamic Power (mW)", "power.grp_clock_network_dyn_mw", 3),
        ("Register Dynamic Power (mW)", "power.grp_register_dyn_mw", 3),
        ("ICG Cell Count", "power.icg_count", 0),
        ("Gated Registers (%)", "power.gated_regs_pct", 1),
        ("HVT Cell Share (%)", "power.vt_hvt_pct", 1),
        ("RVT Cell Share (%)", "power.vt_rvt_pct", 1),
        ("LVT Cell Share (%)", "power.vt_lvt_pct", 1),
    ],
    "exp3": [
        ("SS/Cmax Setup WNS (ns)", "sta_ss.setup_wns_ns", 3),
        ("SS/Cmax Setup Violating Paths", "sta_ss.setup_viol_paths", 0),
        ("SS/Cmax Max-Transition Viols", "sta_ss.max_tran_viols", 0),
        ("SS/Cmax Max-Capacitance Viols", "sta_ss.max_cap_viols", 0),
        ("FF/Cmin Hold WNS (ns)", "sta_ff.hold_wns_ns", 3),
        ("FF/Cmin Hold Violating Paths", "sta_ff.hold_viol_paths", 0),
        ("Ignored SDC Exceptions (D11)", "sta_ss.ignored_exceptions", 0),
        ("CDC Gray-Pointer Skew Status", "sta_ss.cdc_skew_status", 0),
        ("CDC Worst Gray-Pointer Skew (ns)", "sta_ss.cdc_worst_skew_ns", 4),
        ("Formality RTL vs Gate LEC", "signoff.fm_rtl2gate", 0),
        ("Formality RTL vs Post-Route LEC", "signoff.fm_rtl2pnr", 0),
        ("ICV Signoff DRC Errors", "signoff.icv_drc_errors", 0),
        ("LVS / Connectivity Errors", "signoff.lvs_errors", 0),
        ("Post-Route SAIF Total Power (mW)", "power.total_power_mw", 3),
    ],
}


def render_markdown(runs: List[Dict[str, Any]], mode: str = "full") -> str:
    if mode in METRIC_SPECS:
        metrics = METRIC_SPECS[mode]
    else:
        seen = set()
        metrics = []
        for m in METRIC_SPECS["exp1"] + METRIC_SPECS["exp2"] + METRIC_SPECS["exp3"]:
            if m[1] not in seen:
                seen.add(m[1])
                metrics.append(m)

    lines: List[str] = []
    if len(runs) == 1:
        r = runs[0]
        lines.append(f"# QoR Summary — {r['label']} (`mode={mode}`)")
        lines.append("")
        lines.append("| Metric | Value |")
        lines.append("|---|---|")
        for title, path, digits in metrics:
            val = _lookup(r, path)
            lines.append(f"| {title} | {_fmt_val(val, digits)} |")
    else:
        headers = [r["label"] for r in runs]
        lines.append(f"# QoR Comparison (`mode={mode}`)")
        lines.append("")
        if len(runs) == 2:
            lines.append(f"| Metric | {headers[0]} | {headers[1]} | Delta | % Change |")
            lines.append("|---|---|---|---|---|")
            for title, path, digits in metrics:
                v0 = _lookup(runs[0], path)
                v1 = _lookup(runs[1], path)
                delta, pct = _fmt_delta(v0, v1, digits)
                lines.append(
                    f"| {title} | {_fmt_val(v0, digits)} | {_fmt_val(v1, digits)} | {delta} | {pct} |"
                )
        else:
            lines.append("| Metric | " + " | ".join(headers) + " |")
            lines.append("|---|" + "|".join(["---"] * len(headers)) + "|")
            for title, path, digits in metrics:
                vals = [_fmt_val(_lookup(r, path), digits) for r in runs]
                lines.append(f"| {title} | " + " | ".join(vals) + " |")

    lines.append("")
    return "\n".join(lines)


def main() -> int:
    parser = argparse.ArgumentParser(description="Collect and compare SAED32 flow QoR reports.")
    parser.add_argument("--run-dir", type=Path, help="Single run directory (e.g. flow/runs/exp3)")
    parser.add_argument("--label", default="", help="Label for single run")
    parser.add_argument(
        "--compare",
        nargs="+",
        metavar="LABEL=DIR",
        help="Compare two or more run directories (e.g. Base=runs/a Opt=runs/b)",
    )
    parser.add_argument(
        "--mode",
        choices=["exp1", "exp2", "exp3", "full"],
        default="full",
        help="Metric table preset",
    )
    parser.add_argument("--json-out", type=Path, help="Write parsed metrics JSON")
    parser.add_argument("--md-out", type=Path, help="Write Markdown table")
    args = parser.parse_args()

    runs: List[Dict[str, Any]] = []
    if args.compare:
        for spec in args.compare:
            if "=" in spec:
                lbl, rpath = spec.split("=", 1)
            else:
                rpath = spec
                lbl = Path(rpath).name
            runs.append(collect_run(Path(rpath), label=lbl))
    elif args.run_dir:
        runs.append(collect_run(args.run_dir, label=args.label or args.run_dir.name))
    else:
        parser.error("Must pass either --run-dir or --compare")

    md_text = render_markdown(runs, mode=args.mode)
    payload = {"mode": args.mode, "runs": runs}

    if args.json_out:
        args.json_out.parent.mkdir(parents=True, exist_ok=True)
        args.json_out.write_text(json.dumps(payload, indent=2) + "\n", encoding="utf-8")
    if args.md_out:
        args.md_out.parent.mkdir(parents=True, exist_ok=True)
        args.md_out.write_text(md_text, encoding="utf-8")

    print(md_text)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
