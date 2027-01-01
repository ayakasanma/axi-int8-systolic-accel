"""Pytest runner for M3 AXI bus-side (tpu_bus_side) cocotb unit tests."""

import os
from pathlib import Path
from cocotb_tools.runner import get_runner

REPO_ROOT = Path(__file__).resolve().parents[3]
TB_DIR = Path(__file__).resolve().parent


def test_tpu_bus_side():
    sim = os.environ.get("SIM", "verilator").lower()
    runner = get_runner(sim)

    sources = [
        REPO_ROOT / "rtl" / "axi" / "axi4_lite_csr.sv",
        REPO_ROOT / "rtl" / "axi" / "axi4_dma.sv",
        REPO_ROOT / "rtl" / "axi" / "tpu_bus_side.sv",
        REPO_ROOT / "rtl" / "sva" / "axi_sva.sv",
        TB_DIR / "tb_tpu_bus_side.sv",
    ]

    build_args = []
    if sim == "verilator":
        build_args = ["--assert", "-Wall"]
    elif sim == "icarus":
        build_args = ["-g2012"]

    build_dir = TB_DIR / f"sim_build_{sim}"

    runner.build(
        sources=sources,
        hdl_toplevel="tb_tpu_bus_side",
        build_dir=build_dir,
        build_args=build_args,
        always=True,
    )

    runner.test(
        hdl_toplevel="tb_tpu_bus_side",
        test_module="test_tpu_bus_side",
        extra_env={"PYTHONPATH": str(TB_DIR)},
        build_dir=build_dir,
    )
