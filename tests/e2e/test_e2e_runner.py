"""Pytest runner for Milestone M7 Independent Opaque-Box E2E Verification Suite.

Executes strictly opaque-box tests against `tpu_top` external pins across:
  1. Independent mathematical & CNN oracle self-verification (no RTL)
  2. Verilator 5.055 default behavioral latch ICG + ALL 70 concurrent SVA (--assert -Wall):
     ALL 5 Tiers (Tier 1..Tier 5, 21 cocotb testcases)
  3. Verilator 5.055 -DCDC_JITTER=1 + ALL 70 concurrent SVA (--assert -Wall):
     Tiers 3, 4, 5 (11 cocotb testcases)
  4. Verilator 5.055 -DICG_AS_ENABLE=1 + ALL 70 concurrent SVA (--assert -Wall):
     Tiers 2, 4 (7 cocotb testcases)
  5. Icarus Verilog 14 (4-state X-safety with uninitialized SRAM stubs):
     Representative E2E tests spanning ALL 5 Tiers (9 cocotb testcases)

Every Verilator run additionally inspects the simulator log file to guarantee
strictly ZERO `%Error` or SVA violation lines even if a simulator does not abort.
"""

from __future__ import annotations

import os
from pathlib import Path
import re
import sys
from typing import Dict, List, Optional
import xml.etree.ElementTree as ET

REPO_ROOT = Path(__file__).resolve().parents[2]
E2E_DIR = Path(__file__).resolve().parent
if str(REPO_ROOT) not in sys.path:
    sys.path.insert(0, str(REPO_ROOT))

from cocotb_tools.runner import get_runner
import numpy as np

from tests.e2e.oracle import (
    build_independent_cnn_model,
    cnn_direct_oracle,
    conv_weight_to_kn,
    expected_burst_plan,
    gemm_oracle,
    im2col_chw,
    maxpool2d_oracle,
    requant_scalar,
    validate_cfg_spec,
)

SVA_ERROR_PATTERN = re.compile(
    r"(%Error:|Assertion failed|\[top_sva\]|\[core_sva\]|"
    r"async_fifo_sva:|cdc_req_ack_sva:|rst_sync_sva:|"
    r"AXI-Lite .* unstable|AXI4 .* unstable|AXI4 .* boundary|"
    r"AXI4 .* aligned|AXI4 .* violation|AXI4 WSTRB is zero|"
    r"AXI4 WLAST|AXI4 RLAST|AXI4 BVALID|AXI4 RVALID)"
)


def _read_filelist(path: Path) -> List[Path]:
    files: List[Path] = []
    for raw in path.read_text(encoding="utf-8").splitlines():
        line = raw.strip()
        if not line or line.startswith("//") or line.startswith("#"):
            continue
        files.append(REPO_ROOT / line)
    return files


_BUILT_RUNNERS: Dict[tuple, tuple] = {}


def _get_built_runner(
    *,
    sim: str,
    build_tag: str,
    defines: Optional[Dict[str, str]] = None,
):
    key = (sim, build_tag)
    if key in _BUILT_RUNNERS:
        return _BUILT_RUNNERS[key]

    runner = get_runner(sim)
    sources = _read_filelist(REPO_ROOT / "rtl" / "filelist_sim.f")
    if sim == "verilator":
        sources.extend(_read_filelist(REPO_ROOT / "rtl" / "filelist_sva.f"))

    build_args: List[str] = []
    if sim == "verilator":
        build_args = ["--assert", "-Wall", "-j", "4"]
    elif sim == "icarus":
        build_args = ["-g2012"]

    build_dir = E2E_DIR / f"sim_build_{sim}_{build_tag}"
    runner.build(
        sources=[str(p) for p in sources],
        hdl_toplevel="tpu_top",
        build_dir=str(build_dir),
        defines=defines or {},
        build_args=build_args,
        timescale=("1ns", "1ps"),
        always=False,
    )
    _BUILT_RUNNERS[key] = (runner, build_dir)
    return runner, build_dir


def _run_e2e_module(
    *,
    sim: str,
    build_tag: str,
    test_module: str,
    defines: Optional[Dict[str, str]] = None,
    testcases: Optional[List[str]] = None,
) -> int:
    """Build (cached per sim/build_tag), run cocotb module, audit log for SVA errors, return test count."""
    runner, build_dir = _get_built_runner(sim=sim, build_tag=build_tag, defines=defines)

    results_xml = E2E_DIR / f"e2e_{sim}_{build_tag}_{test_module}.result.xml"
    log_file = build_dir / f"{test_module}.sim.log"

    runner.test(
        hdl_toplevel="tpu_top",
        hdl_toplevel_lang="verilog",
        test_module=test_module,
        test_dir=str(E2E_DIR),
        build_dir=str(build_dir),
        testcase=",".join(testcases) if testcases else None,
        results_xml=str(results_xml),
        log_file=str(log_file),
        extra_env={
            "PYTHONPATH": f"{REPO_ROOT}:{E2E_DIR}",
            "SIM": sim,
        },
    )

    # Audit simulation log for zero SVA / Verilator %Error lines
    if log_file.exists():
        log_text = log_file.read_text(encoding="utf-8", errors="replace")
        bad_lines = [ln for ln in log_text.splitlines() if SVA_ERROR_PATTERN.search(ln)]
        assert not bad_lines, (
            f"SVA / simulator error detected in {log_file}:\n" + "\n".join(bad_lines[:15])
        )

    # Verify JUnit XML has >= 1 executed testcase and 0 failures
    assert results_xml.exists(), f"Missing cocotb results XML: {results_xml}"
    tree = ET.parse(results_xml)
    tcs = list(tree.iter("testcase"))
    assert len(tcs) > 0, f"Zero testcases executed in {test_module}!"
    failures = [tc.attrib.get("name") for tc in tcs if tc.find("failure") is not None]
    assert not failures, f"Failed cocotb testcases in {test_module}: {failures}"
    return len(tcs)


# =============================================================================
# 0. Independent Oracle Unit Self-Check
# =============================================================================
def test_e2e_oracle_self_check() -> None:
    """Self-verify independent mathematical, 4KB-split, validation, and 6-loop CNN oracle."""
    # Exact round-half-up toward +infinity ties
    assert requant_scalar(1, 1, 1, 0, False) == 1
    assert requant_scalar(-1, 1, 1, 0, False) == 0
    assert requant_scalar(-3, 1, 1, 0, False) == -1
    assert requant_scalar(-5, 1, 1, 0, False) == -2
    assert requant_scalar(5, 1, 1, 0, False) == 3
    # Extreme 64-bit non-overflow (E11)
    assert requant_scalar(-(1 << 31), (1 << 31) - 1, 63, 0, False) == 0
    assert requant_scalar(-(1 << 31), (1 << 31) - 1, 62, 0, False) == -1
    assert requant_scalar((1 << 31) - 1, (1 << 31) - 1, 62, 0, False) == 1
    # mult=0 & ReLU floor
    assert requant_scalar(-999999, 0, 20, -40, True) == -40
    assert requant_scalar(-100, 1, 0, 10, True) == 10
    assert requant_scalar(-100, 1, 0, 10, False) == -90
    # 4KB burst splitting
    assert expected_burst_plan(0x0FF8, 4) == [(0x0FF8, 1), (0x1000, 3)]
    assert expected_burst_plan(0x0FF8, 32) == [(0x0FF8, 1), (0x1000, 16), (0x1080, 15)]
    # Config validation boundaries
    assert validate_cfg_spec(
        dim_m=1, dim_n=8, dim_k=256,
        a_addr=0, a_stride=256, w_addr=0, w_stride=8, bias_addr=0, c_addr=0, c_stride=8,
    )
    assert not validate_cfg_spec(
        dim_m=1, dim_n=16, dim_k=256,
        a_addr=0, a_stride=256, w_addr=0, w_stride=16, bias_addr=0, c_addr=0, c_stride=16,
    )
    # Direct 6-loop CNN oracle matches im2col lowering
    x, c1, c2, fc = build_independent_cnn_model()
    ref = cnn_direct_oracle(x, c1, c2, fc)
    A1 = im2col_chw(x, 3, 3, pad=1, stride=1)
    W1 = conv_weight_to_kn(c1.weight)
    C1 = gemm_oracle(A1, W1, c1.bias, c1.rq_mult, c1.rq_shift, c1.rq_zp, c1.relu_en).T.reshape(10, 12, 12)
    assert np.array_equal(C1, ref["conv1"])
    P1 = maxpool2d_oracle(C1)
    A2 = im2col_chw(P1, 3, 3, pad=1, stride=1)
    W2 = conv_weight_to_kn(c2.weight)
    C2 = gemm_oracle(A2, W2, c2.bias, c2.rq_mult, c2.rq_shift, c2.rq_zp, c2.relu_en).T.reshape(13, 6, 6)
    assert np.array_equal(C2, ref["conv2"])


# =============================================================================
# 1. Verilator 5.055 Default (Behavioral Latch ICG + ALL 70 Live SVA) — Tiers 1..5
# =============================================================================
def test_e2e_verilator_default_tier1_csr_contract() -> None:
    assert _run_e2e_module(sim="verilator", build_tag="default", test_module="tier1_csr_contract") == 5


def test_e2e_verilator_default_tier2_math_requant() -> None:
    assert _run_e2e_module(sim="verilator", build_tag="default", test_module="tier2_math_requant") == 4


def test_e2e_verilator_default_tier3_protocol_4kb_err() -> None:
    assert _run_e2e_module(sim="verilator", build_tag="default", test_module="tier3_protocol_4kb_err") == 2


def test_e2e_verilator_default_tier4_clocks_workload() -> None:
    assert _run_e2e_module(sim="verilator", build_tag="default", test_module="tier4_clocks_workload") == 7


def test_e2e_verilator_default_tier5_adversarial() -> None:
    assert _run_e2e_module(sim="verilator", build_tag="default", test_module="tier5_adversarial") == 3


# =============================================================================
# 2. Verilator 5.055 -DCDC_JITTER=1 (+ ALL 70 Live SVA) — Tiers 3, 4, 5
# =============================================================================
def test_e2e_verilator_cdc_jitter_tier3_4kb_err() -> None:
    assert _run_e2e_module(
        sim="verilator",
        build_tag="cdc_jitter",
        defines={"CDC_JITTER": "1"},
        test_module="tier3_protocol_4kb_err",
    ) == 2


def test_e2e_verilator_cdc_jitter_tier4_clocks_and_workload() -> None:
    assert _run_e2e_module(
        sim="verilator",
        build_tag="cdc_jitter",
        defines={"CDC_JITTER": "1"},
        test_module="tier4_clocks_workload",
        testcases=[
            "test_t4_clock_ratio_100_333_mhz",
            "test_t4_clock_ratio_50_389_mhz",
            "test_t4_clock_ratio_317_100_mhz",
            "test_t4_clock_ratio_200_150_mhz",
            "test_t4_30_randomized_jobs_snapshot_and_spurious_start",
            "test_t4_independent_multilayer_cnn_pipeline",
        ],
    ) == 6


def test_e2e_verilator_cdc_jitter_tier5_adversarial() -> None:
    assert _run_e2e_module(
        sim="verilator",
        build_tag="cdc_jitter",
        defines={"CDC_JITTER": "1"},
        test_module="tier5_adversarial",
    ) == 3


# =============================================================================
# 3. Verilator 5.055 -DICG_AS_ENABLE=1 (+ ALL 70 Live SVA) — Tiers 2 & 4
# =============================================================================
def test_e2e_verilator_icg_enable_tier2_math_requant() -> None:
    assert _run_e2e_module(
        sim="verilator",
        build_tag="icg_enable",
        defines={"ICG_AS_ENABLE": "1"},
        test_module="tier2_math_requant",
    ) == 4


def test_e2e_verilator_icg_enable_tier4_cg_and_cnn() -> None:
    assert _run_e2e_module(
        sim="verilator",
        build_tag="icg_enable",
        defines={"ICG_AS_ENABLE": "1"},
        test_module="tier4_clocks_workload",
        testcases=[
            "test_t4_clock_ratio_50_389_mhz",
            "test_t4_pingpong_ab_and_cg_equivalence",
            "test_t4_independent_multilayer_cnn_pipeline",
        ],
    ) == 3


# =============================================================================
# 4. Icarus Verilog 14 (4-State X-Safety with Uninitialized SRAM Stubs) — Tiers 1..5
# =============================================================================
def test_e2e_icarus_4state_tier1_csr() -> None:
    if os.environ.get("SKIP_ICARUS", "0") == "1":
        return
    assert _run_e2e_module(
        sim="icarus",
        build_tag="4state",
        test_module="tier1_csr_contract",
        testcases=[
            "test_t1_reset_state_and_ro_mask_audit",
            "test_t1_start_config_validation_negative_matrix",
        ],
    ) == 2


def test_e2e_icarus_4state_tier2_math() -> None:
    if os.environ.get("SKIP_ICARUS", "0") == "1":
        return
    assert _run_e2e_module(
        sim="icarus",
        build_tag="4state",
        test_module="tier2_math_requant",
        testcases=[
            "test_t2_exhaustive_edge_shapes_and_sentinels",
            "test_t2_requant_rounding_ties_shifts_mults_relu",
        ],
    ) == 2


def test_e2e_icarus_4state_tier3_4kb_err() -> None:
    if os.environ.get("SKIP_ICARUS", "0") == "1":
        return
    assert _run_e2e_module(
        sim="icarus",
        build_tag="4state",
        test_module="tier3_protocol_4kb_err",
    ) == 2


def test_e2e_icarus_4state_tier4_clocks_and_cnn() -> None:
    if os.environ.get("SKIP_ICARUS", "0") == "1":
        return
    assert _run_e2e_module(
        sim="icarus",
        build_tag="4state",
        test_module="tier4_clocks_workload",
        testcases=[
            "test_t4_clock_ratio_317_100_mhz",
            "test_t4_independent_multilayer_cnn_pipeline",
        ],
    ) == 2


def test_e2e_icarus_4state_tier5_reset_recovery() -> None:
    if os.environ.get("SKIP_ICARUS", "0") == "1":
        return
    assert _run_e2e_module(
        sim="icarus",
        build_tag="4state",
        test_module="tier5_adversarial",
        testcases=[
            "test_t5_midflight_async_reset_five_phases",
        ],
    ) == 1
