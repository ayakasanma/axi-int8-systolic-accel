"""Pytest runner for Milestone M4 full-system tpu_top cocotb verification.

Executes tpu_top end-to-end across:
  1. Verilator 5.055 default behavioral latch ICG + ALL SVA live (--assert -Wall)
  2. Verilator 5.055 with -DCDC_JITTER metastability jitter + ALL SVA live
  3. Verilator 5.055 with -DICG_AS_ENABLE clock-enable mode + ALL SVA live
  4. Icarus Verilog 14 4-state simulation (proving X-safety with uninitialized SRAMs)
"""

from __future__ import annotations

import os
from pathlib import Path
from typing import List, Optional
from cocotb_tools.runner import get_runner

REPO_ROOT = Path(__file__).resolve().parents[2]
TB_DIR = Path(__file__).resolve().parent


def _read_filelist(filelist_path: Path) -> List[Path]:
    files: List[Path] = []
    for raw in filelist_path.read_text(encoding="utf-8").splitlines():
        line = raw.strip()
        if not line or line.startswith("//") or line.startswith("#"):
            continue
        files.append(REPO_ROOT / line)
    return files


def _run_top_sim(
    *,
    sim: str,
    build_tag: str,
    defines: Optional[dict] = None,
    testcases: Optional[List[str]] = None,
) -> None:
    runner = get_runner(sim)
    sources = _read_filelist(REPO_ROOT / "rtl" / "filelist_sim.f")
    if sim == "verilator":
        sources.extend(_read_filelist(REPO_ROOT / "rtl" / "filelist_sva.f"))

    build_args: List[str] = []
    if sim == "verilator":
        build_args = ["--assert", "-Wall", "-j", "4"]
    elif sim == "icarus":
        build_args = ["-g2012"]

    build_dir = TB_DIR / f"sim_build_{sim}_{build_tag}"

    runner.build(
        sources=[str(p) for p in sources],
        hdl_toplevel="tpu_top",
        build_dir=str(build_dir),
        defines=defines or {},
        build_args=build_args,
        timescale=("1ns", "1ps"),
        always=False,
    )

    testcase_arg = ",".join(testcases) if testcases else None
    runner.test(
        hdl_toplevel="tpu_top",
        test_module="test_tpu_top",
        test_dir=str(TB_DIR),
        build_dir=str(build_dir),
        testcase=testcase_arg,
        extra_env={
            "PYTHONPATH": f"{REPO_ROOT}:{TB_DIR}",
            "SIM": sim,
        },
    )


def test_tpu_top_verilator_full() -> None:
    """Full 11-test tpu_top system suite on Verilator with behavioral ICG and ALL SVA active."""
    _run_top_sim(sim="verilator", build_tag="default")


def test_tpu_top_verilator_cdc_jitter() -> None:
    """Dual-clock CDC stress + backpressure + Tiny-CNN with -DCDC_JITTER and ALL SVA active."""
    _run_top_sim(
        sim="verilator",
        build_tag="cdc_jitter",
        defines={"CDC_JITTER": "1"},
        testcases=[
            "test_gemm_edge_shapes_and_wstrb_tails",
            "test_dual_clock_bus_faster_than_core",
            "test_heavy_random_backpressure_all_channels",
            "test_tiny_cnn_end_to_end",
        ],
    )


def test_tpu_top_verilator_icg_as_enable() -> None:
    """ICG_AS_ENABLE mode equivalence + edge shapes + Tiny-CNN with ALL SVA active."""
    _run_top_sim(
        sim="verilator",
        build_tag="icg_enable",
        defines={"ICG_AS_ENABLE": "1"},
        testcases=[
            "test_gemm_edge_shapes_and_wstrb_tails",
            "test_cg_disable_equivalence",
            "test_tiny_cnn_end_to_end",
        ],
    )


def test_tpu_top_icarus_4state() -> None:
    """4-state Icarus Verilog system verification (proves X-safety on uninitialized SRAMs)."""
    if os.environ.get("SKIP_ICARUS", "0") == "1":
        return
    _run_top_sim(
        sim="icarus",
        build_tag="4state",
        testcases=[
            "test_csr_smoke_and_validation",
            "test_gemm_edge_shapes_and_wstrb_tails",
            "test_dual_clock_bus_faster_than_core",
            "test_cg_disable_equivalence",
            "test_tiny_cnn_end_to_end",
        ],
    )
