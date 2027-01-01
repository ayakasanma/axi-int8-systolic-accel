"""pytest runner for Milestone M1 (tpu_core) cocotb verification.

Runs the full cocotb_tpu_core test suite against tpu_core under:
  1) Default behavioral latch-based ICG (+ core_sva assertions on Verilator)
  2) ICG_AS_ENABLE mode (+ core_sva assertions on Verilator)

Honors SIM env var (default: verilator; also supports icarus).
"""

from __future__ import annotations

import os
from pathlib import Path
import pytest
from cocotb_tools.runner import get_runner

REPO_ROOT = Path(__file__).resolve().parents[3]
TB_DIR = Path(__file__).resolve().parent

CORE_RTL_SOURCES = [
    REPO_ROOT / "rtl/pkg/tpu_pkg.sv",
    REPO_ROOT / "tb/models/saed32_sram_stub.v",
    REPO_ROOT / "rtl/mem/sram_sp.sv",
    REPO_ROOT / "rtl/core/icg_cell.sv",
    REPO_ROOT / "rtl/core/pe.sv",
    REPO_ROOT / "rtl/core/skew_buf.sv",
    REPO_ROOT / "rtl/core/deskew_buf.sv",
    REPO_ROOT / "rtl/core/systolic_array.sv",
    REPO_ROOT / "rtl/core/acc_buf.sv",
    REPO_ROOT / "rtl/core/ppu.sv",
    REPO_ROOT / "rtl/core/buf_fill.sv",
    REPO_ROOT / "rtl/core/out_drain.sv",
    REPO_ROOT / "rtl/core/tpu_ctrl.sv",
    REPO_ROOT / "rtl/core/tpu_core.sv",
    REPO_ROOT / "rtl/sva/core_sva.sv",
]


def _run_tpu_core_suite(icg_mode: str, testcase: str | None = None) -> None:
    sim = os.environ.get("SIM", "verilator").lower()
    runner = get_runner(sim)

    defines = {}
    if icg_mode == "enable":
        defines["ICG_AS_ENABLE"] = "1"

    build_args: list[str] = []
    if sim == "verilator":
        build_args = [
            "--assert",
            "-Wall",
            "-Wno-DECLFILENAME",
            "-j",
            "4",
        ]
    elif sim == "icarus":
        build_args = ["-g2012"]

    build_dir = TB_DIR / f"sim_build_{sim}_{icg_mode}"

    runner.build(
        sources=[str(p) for p in CORE_RTL_SOURCES],
        hdl_toplevel="tpu_core",
        build_dir=str(build_dir),
        defines=defines,
        build_args=build_args,
        timescale=("1ns", "1ps"),
        always=False,
    )

    runner.test(
        hdl_toplevel="tpu_core",
        test_module="cocotb_tpu_core",
        test_dir=str(TB_DIR),
        build_dir=str(build_dir),
        testcase=testcase,
        extra_env={"PYTHONPATH": f"{REPO_ROOT}:{TB_DIR}"},
    )


def test_tpu_core_behavioral_icg() -> None:
    """Full tpu_core test suite with latch-based behavioral ICG and active SVA."""
    _run_tpu_core_suite(icg_mode="latch")


def test_tpu_core_icg_as_enable() -> None:
    """Full tpu_core test suite with ICG_AS_ENABLE fallback and active SVA."""
    _run_tpu_core_suite(icg_mode="enable")
