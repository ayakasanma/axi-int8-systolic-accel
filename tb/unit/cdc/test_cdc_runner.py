"""Pytest runner for M2 CDC & RDC primitives (Verilator + SVA, Icarus, CDC_JITTER)."""

import os
from pathlib import Path
import pytest
from cocotb_tools.runner import get_runner

TB_DIR = Path(__file__).resolve().parent
REPO_ROOT = TB_DIR.parents[2]
RTL_CDC = REPO_ROOT / "rtl" / "cdc"
RTL_SVA = REPO_ROOT / "rtl" / "sva"

CDC_SOURCES = [
    RTL_CDC / "sync_2ff.sv",
    RTL_CDC / "rst_sync.sv",
    RTL_CDC / "cdc_req_ack.sv",
    RTL_CDC / "async_fifo.sv",
    RTL_SVA / "cdc_sva.sv",
]


def _run_cocotb(
    hdl_toplevel: str,
    test_module: str,
    defines: dict | None = None,
    parameters: dict | None = None,
    build_tag: str = "",
):
    sim = os.environ.get("SIM", "verilator").lower()
    runner = get_runner(sim)

    tag = f"{hdl_toplevel}_{sim}" + (f"_{build_tag}" if build_tag else "")
    build_dir = TB_DIR / "sim_build" / tag

    build_args: list[str] = []
    if sim == "verilator":
        build_args = ["--assert", "--timing", "-Wall"]
    elif sim == "icarus":
        build_args = ["-g2012"]

    runner.build(
        sources=CDC_SOURCES,
        hdl_toplevel=hdl_toplevel,
        build_dir=build_dir,
        build_args=build_args,
        defines=defines or {},
        parameters=parameters or {},
        timescale=("1ns", "100fs"),
        always=False,
    )

    runner.test(
        hdl_toplevel=hdl_toplevel,
        test_module=test_module,
        build_dir=build_dir,
        test_dir=TB_DIR,
        results_xml=build_dir / "results.xml",
    )


def test_rst_sync():
    _run_cocotb("rst_sync", "test_rst_sync")


def test_cdc_req_ack():
    _run_cocotb("cdc_req_ack", "test_cdc_req_ack")


def test_cdc_req_ack_jitter():
    _run_cocotb(
        "cdc_req_ack",
        "test_cdc_req_ack",
        defines={"CDC_JITTER": 1},
        build_tag="jitter",
    )


def test_async_fifo():
    _run_cocotb("async_fifo", "test_async_fifo")


def test_async_fifo_jitter():
    _run_cocotb(
        "async_fifo",
        "test_async_fifo",
        defines={"CDC_JITTER": 1},
        build_tag="jitter",
    )
