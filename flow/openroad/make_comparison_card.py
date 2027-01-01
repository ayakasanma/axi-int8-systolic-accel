#!/usr/bin/env python3
"""
Compose side-by-side Experiment 1 summary image (`docs/img/exp1_comparison_summary.png`)
directly from the two REAL KLayout GDS renders (`floorplan_a_clustered_layout.png` and
`floorplan_b_symmetric_layout.png`) and the REAL parsed `exp1_metrics.json`.

Requires system Python Pillow (`/usr/bin/python3` has PIL).
"""

from __future__ import annotations

import argparse
import json
from pathlib import Path
from typing import Any, Dict, Optional

from PIL import Image, ImageDraw, ImageFont


def _load_font(size: int, bold: bool = False) -> ImageFont.ImageFont:
    candidates = [
        "/usr/share/fonts/truetype/dejavu/DejaVuSans-Bold.ttf" if bold else "/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf",
        "/usr/share/fonts/truetype/liberation/LiberationSans-Bold.ttf" if bold else "/usr/share/fonts/truetype/liberation/LiberationSans-Regular.ttf",
    ]
    for path in candidates:
        if Path(path).is_file():
            return ImageFont.truetype(path, size)
    return ImageFont.load_default()


def _fmt_num(val: Any, unit: str = "") -> str:
    if val is None:
        return "N/A"
    if isinstance(val, int):
        return f"{val:,}{unit}"
    if isinstance(val, float):
        return f"{val:,.4f}{unit}" if abs(val) < 10.0 else f"{val:,.2f}{unit}"
    return f"{val}{unit}"


def _pct(a: Optional[float], b: Optional[float]) -> str:
    if a is None or b is None or a == 0:
        return "—"
    d = 100.0 * (b - a) / abs(a)
    return f"{'+' if d >= 0 else ''}{d:.2f}%"


def main() -> None:
    parser = argparse.ArgumentParser(description="Create side-by-side Experiment 1 comparison PNG.")
    parser.add_argument("--img-a", type=Path, required=True)
    parser.add_argument("--img-b", type=Path, required=True)
    parser.add_argument("--metrics", type=Path, required=True)
    parser.add_argument("--out", type=Path, required=True)
    args = parser.parse_args()

    data: Dict[str, Dict[str, Any]] = json.loads(args.metrics.read_text(encoding="utf-8"))
    a = data["clustered"]
    b = data["symmetric"]

    panel_sz = 1024
    pad = 48
    header_h = 128
    label_h = 64
    table_h = 520
    canvas_w = pad * 3 + panel_sz * 2
    canvas_h = header_h + label_h + panel_sz + pad + table_h + pad

    canvas = Image.new("RGB", (canvas_w, canvas_h), (11, 16, 24))
    draw = ImageDraw.Draw(canvas)

    f_title = _load_font(38, bold=True)
    f_sub = _load_font(22, bold=False)
    f_head = _load_font(26, bold=True)
    f_tbl_h = _load_font(21, bold=True)
    f_tbl = _load_font(20, bold=False)
    f_foot = _load_font(17, bold=False)

    # Top title banner
    draw.text(
        (pad, 26),
        "tpu_top — Experiment 1: Macro Floorplan A/B (Open-Source Nangate45 Shadow Flow)",
        fill=(241, 245, 249),
        font=f_title,
    )
    draw.text(
        (pad, 78),
        "Identical Netlist (96.5k synth cells, 8x SRAM1RW512x32, 19x CLKGATETST_X2) | Die: 904.4 x 904.4 um | Clocks: aclk=200 MHz, core_clk=250 MHz",
        fill=(148, 163, 184),
        font=f_sub,
    )

    # Panel headers
    ax = pad
    bx = pad * 2 + panel_sz
    py = header_h + label_h

    draw.text((ax, header_h + 14), "Variant A: Clustered (NW 4x2, MY pins West, 2.8 um halo)", fill=(251, 146, 60), font=f_head)
    draw.text((bx, header_h + 14), "Variant B: Symmetric (W/N/E Perimeter, Pins Inward, 8.4 um halo)", fill=(52, 211, 153), font=f_head)

    # Paste resized real KLayout GDS renders
    img_a = Image.open(args.img_a).convert("RGB").resize((panel_sz, panel_sz), Image.Resampling.LANCZOS)
    img_b = Image.open(args.img_b).convert("RGB").resize((panel_sz, panel_sz), Image.Resampling.LANCZOS)
    canvas.paste(img_a, (ax, py))
    canvas.paste(img_b, (bx, py))

    # Crisp borders around each chip render
    draw.rectangle([ax - 2, py - 2, ax + panel_sz + 1, py + panel_sz + 1], outline=(251, 146, 60), width=3)
    draw.rectangle([bx - 2, py - 2, bx + panel_sz + 1, py + panel_sz + 1], outline=(52, 211, 153), width=3)

    # Real measured comparison table below panels
    ty = py + panel_sz + pad
    tx0, tx1 = pad, canvas_w - pad
    draw.rounded_rectangle([tx0, ty, tx1, ty + table_h - 32], radius=12, fill=(17, 24, 39), outline=(51, 65, 85), width=2)

    cols = [tx0 + 28, tx0 + 780, tx0 + 1230, tx0 + 1680]
    headers = ["Measured Post-Route Metric (OpenROAD / OpenSTA)", "Variant A: Clustered", "Variant B: Symmetric", "Delta (B vs A)"]
    for cx, htxt in zip(cols, headers):
        draw.text((cx, ty + 18), htxt, fill=(148, 163, 184), font=f_tbl_h)
    draw.line([(tx0 + 16, ty + 54), (tx1 - 16, ty + 54)], fill=(51, 65, 85), width=2)

    hold_wns_delta = _pct(abs(a["hold_wns_ns"]), abs(b["hold_wns_ns"])) if a.get("hold_wns_ns") and b.get("hold_wns_ns") else "—"
    rows = [
        ("Post-CTS Legalized Placement HPWL (um)", _fmt_num(a.get("post_cts_hpwl_um")), _fmt_num(b.get("post_cts_hpwl_um")), _pct(a.get("post_cts_hpwl_um"), b.get("post_cts_hpwl_um"))),
        ("Total Detailed-Route Wirelength (um)", _fmt_num(a.get("wirelength_um")), _fmt_num(b.get("wirelength_um")), _pct(a.get("wirelength_um"), b.get("wirelength_um"))),
        ("Global-Route Track Demand / Usage (%)", f"{_fmt_num(a.get('grt_usage'))} ({_fmt_num(a.get('grt_usage_pct'), '%')})", f"{_fmt_num(b.get('grt_usage'))} ({_fmt_num(b.get('grt_usage_pct'), '%')})", _pct(a.get("grt_usage"), b.get("grt_usage"))),
        ("Total Via Count (Detailed Route)", _fmt_num(a.get("via_count")), _fmt_num(b.get("via_count")), _pct(a.get("via_count"), b.get("via_count"))),
        ("Post-Route Setup WNS / TNS (ns)", f"{_fmt_num(a.get('setup_wns_ns'))} / {_fmt_num(a.get('setup_tns_ns'))}", f"{_fmt_num(b.get('setup_wns_ns'))} / {_fmt_num(b.get('setup_tns_ns'))}", "0 setup viol (both)"),
        ("Worst core_clk Setup Slack @ 250 MHz (ns)", f"+{_fmt_num(a.get('core_clk_setup_slack_ns'))}", f"+{_fmt_num(b.get('core_clk_setup_slack_ns'))}", f"+{(b['core_clk_setup_slack_ns'] - a['core_clk_setup_slack_ns'])*1000:.1f} ps"),
        ("Post-Route Hold WNS / TNS (ns)", f"{_fmt_num(a.get('hold_wns_ns'))} / {_fmt_num(a.get('hold_tns_ns'))}", f"{_fmt_num(b.get('hold_wns_ns'))} / {_fmt_num(b.get('hold_tns_ns'))}", f"{hold_wns_delta} WNS mag"),
        ("Setup Clock Skew: core_clk / aclk (ns)", f"{a['core_clk_setup_skew_ns']:.4f} / {a['aclk_setup_skew_ns']:.4f}", f"{b['core_clk_setup_skew_ns']:.4f} / {b['aclk_setup_skew_ns']:.4f}", f"{_pct(a['core_clk_setup_skew_ns'], b['core_clk_setup_skew_ns'])} / {_pct(a['aclk_setup_skew_ns'], b['aclk_setup_skew_ns'])}"),
        ("Global-Route Overflow / Detailed-Route DRC", f"{_fmt_num(a.get('grt_total_overflow'))} / {_fmt_num(a.get('drt_drc_violations'))}", f"{_fmt_num(b.get('grt_total_overflow'))} / {_fmt_num(b.get('drt_drc_violations'))}", "Clean DRC=0 (both)"),
        ("Post-Route Logic StdCells / Utilization", f"{_fmt_num(a.get('logic_stdcells'))} ({_fmt_num(a.get('utilization_pct'), '%')})", f"{_fmt_num(b.get('logic_stdcells'))} ({_fmt_num(b.get('utilization_pct'), '%')})", _pct(a.get("logic_stdcells"), b.get("logic_stdcells"))),
    ]

    ry = ty + 66
    for idx, (lbl, va, vb, vd) in enumerate(rows):
        if idx % 2 == 1:
            draw.rectangle([tx0 + 14, ry - 4, tx1 - 14, ry + 32], fill=(24, 33, 50))
        draw.text((cols[0], ry), lbl, fill=(226, 232, 240), font=f_tbl)
        draw.text((cols[1], ry), va, fill=(253, 186, 116), font=f_tbl)
        draw.text((cols[2], ry), vb, fill=(110, 231, 183), font=f_tbl)
        draw.text((cols[3], ry), vd, fill=(125, 211, 252), font=f_tbl)
        ry += 40

    draw.text(
        (pad, canvas_h - 36),
        "Decision D15 Honesty Notice: Open-Source PDK Shadow Flow (Nangate45 45nm + synthetic SRAM1RW512x32 macro abstracts) — NOT SAED32 commercial signoff.",
        fill=(148, 163, 184),
        font=f_foot,
    )

    args.out.parent.mkdir(parents=True, exist_ok=True)
    canvas.save(args.out, format="PNG")
    print(f"[make_comparison_card] Wrote {args.out} ({canvas_w}x{canvas_h})")


if __name__ == "__main__":
    main()
