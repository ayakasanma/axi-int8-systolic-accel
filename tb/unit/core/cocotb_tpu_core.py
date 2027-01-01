"""cocotb unit testbench for Milestone M1: tpu_core.

Directly drives tpu_core's normative ports (cfg, done, FWFT IN FIFO, OUT FIFO)
and checks bit-exact equality against tb/golden/golden_model.py.
"""

from __future__ import annotations

import os
import sys
from pathlib import Path
from typing import Callable, Dict, List, Optional, Tuple

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import ClockCycles, FallingEdge, RisingEdge, ReadOnly
import numpy as np

# Ensure repository root is importable for tb.golden
REPO_ROOT = Path(__file__).resolve().parents[3]
if str(REPO_ROOT) not in sys.path:
    sys.path.insert(0, str(REPO_ROOT))

from tb.golden.golden_model import (  # noqa: E402
    ceil_div,
    gemm_requant,
    pack_cfg,
    pack_in_stream,
    unpack_done,
    unpack_out_stream,
    validate_shape,
)


ACC_ROWS = 16
BUF_DEPTH = 512


async def init_and_reset(dut, cycles: int = 5) -> None:
    """Start core_clk (333 MHz = 3 ns period) and perform async active-low reset."""
    cocotb.start_soon(Clock(dut.core_clk, 3, unit="ns").start())
    dut.core_rst_n.value = 0
    dut.cfg_valid.value = 0
    dut.cfg_data.value = 0
    dut.done_ready.value = 0
    dut.in_data.value = 0
    dut.in_valid.value = 0
    dut.out_ready.value = 0
    await ClockCycles(dut.core_clk, cycles)
    dut.core_rst_n.value = 1
    await RisingEdge(dut.core_clk)


async def run_gemm_job(
    dut,
    A: np.ndarray,
    W: np.ndarray,
    bias: np.ndarray,
    rq_mult: int,
    rq_shift: int,
    rq_zp: int,
    relu_en: bool,
    pingpong_en: bool = True,
    cg_disable: bool = False,
    in_stall_fn: Optional[Callable[[int], bool]] = None,
    out_stall_fn: Optional[Callable[[int], bool]] = None,
    done_delay: int = 0,
    poison_pad: bool = True,
    rng: Optional[np.random.Generator] = None,
    inject_busy_cfg: bool = False,
    timeout_cycles: int = 100000,
) -> Tuple[np.ndarray, Dict[str, int]]:
    """Run one complete GEMM job through tpu_core and verify bit-exact output."""
    M, K = A.shape
    K2, N = W.shape
    assert K == K2 and bias.shape == (N,)
    assert validate_shape(M, N, K, ACC_ROWS, BUF_DEPTH), f"Invalid shape {(M, N, K)}"

    in_words = pack_in_stream(A, W, bias, acc_rows=ACC_ROWS, poison_pad=poison_pad, rng=rng)
    nt_tot = ceil_div(N, 8)
    expected_out_words = M * nt_tot
    expected_C = gemm_requant(A, W, bias, rq_mult, rq_shift, rq_zp, relu_en)

    cfg_word = pack_cfg(
        dim_m=M,
        dim_n=N,
        dim_k=K,
        rq_mult=rq_mult,
        rq_shift=rq_shift,
        rq_zp=rq_zp,
        relu_en=relu_en,
        pingpong_en=pingpong_en,
        cg_disable=cg_disable,
    )

    # Launch cfg_valid for 1 cycle
    assert int(dut.core_busy.value) == 0, "core_busy should be 0 before job start"
    dut.cfg_valid.value = 1
    dut.cfg_data.value = cfg_word
    dut.done_ready.value = 0
    await RisingEdge(dut.core_clk)
    dut.cfg_valid.value = 0

    in_idx = 0
    out_words: List[int] = []
    done_seen = False
    done_hold_cnt = 0
    captured_done_word: Optional[int] = None

    # Pre-drive first cycle of IN/OUT
    for cyc in range(timeout_cycles):
        # Decide FWFT IN valid/data for this cycle
        in_stall = False if in_stall_fn is None else bool(in_stall_fn(cyc))
        if in_idx < len(in_words) and not in_stall:
            dut.in_valid.value = 1
            dut.in_data.value = in_words[in_idx]
        else:
            dut.in_valid.value = 0
            dut.in_data.value = 0

        # Decide OUT ready for this cycle
        out_stall = False if out_stall_fn is None else bool(out_stall_fn(cyc))
        dut.out_ready.value = 0 if out_stall else 1

        # Optional spurious cfg_valid pulse mid-job while busy (must be ignored)
        if inject_busy_cfg and cyc == 5:
            dut.cfg_valid.value = 1
            dut.cfg_data.value = cfg_word ^ 0x55555555
        else:
            dut.cfg_valid.value = 0

        # Decide done_ready
        if done_seen and done_hold_cnt >= done_delay:
            dut.done_ready.value = 1
        else:
            dut.done_ready.value = 0

        await ReadOnly()

        in_v = int(dut.in_valid.value)
        in_r = int(dut.in_ready.value)
        out_v = int(dut.out_valid.value)
        out_r = int(dut.out_ready.value)
        d_v = int(dut.done_valid.value)
        d_r = int(dut.done_ready.value)
        busy = int(dut.core_busy.value)

        # Contract checks
        assert busy == 1, f"core_busy dropped prematurely at cycle {cyc}"
        if d_v:
            assert len(out_words) == expected_out_words, (
                f"done_valid asserted early: got {len(out_words)}/{expected_out_words} C words"
            )
            cur_done = int(dut.done_data.value)
            if not done_seen:
                done_seen = True
                captured_done_word = cur_done
                done_hold_cnt = 0
            else:
                assert cur_done == captured_done_word, (
                    f"done_data changed while waiting for done_ready: "
                    f"0x{captured_done_word:024x} -> 0x{cur_done:024x}"
                )
                done_hold_cnt += 1

        # Observe handshakes at clock edge
        await RisingEdge(dut.core_clk)

        if in_v and in_r:
            in_idx += 1
        if out_v and out_r:
            out_words.append(int(dut.out_data.value))
        if d_v and d_r:
            break
    else:
        raise TimeoutError(
            f"Job timed out after {timeout_cycles} cycles: "
            f"in={in_idx}/{len(in_words)}, out={len(out_words)}/{expected_out_words}, done={done_seen}"
        )

    # Clear drivers right after done handshake and verify idle on next cycle
    dut.in_valid.value = 0
    dut.out_ready.value = 0
    dut.done_ready.value = 0
    dut.cfg_valid.value = 0

    await ReadOnly()
    assert int(dut.core_busy.value) == 0, "core_busy did not clear after done handshake"
    assert int(dut.done_valid.value) == 0, "done_valid did not clear after done handshake"
    # Leave ReadOnly phase before returning so back-to-back calls can drive cfg_valid
    # for the very next RisingEdge (0 idle cycles between jobs).
    await FallingEdge(dut.core_clk)
    assert in_idx == len(in_words), f"IN words mismatch: consumed {in_idx}, expected {len(in_words)}"
    assert len(out_words) == expected_out_words, (
        f"OUT words mismatch: got {len(out_words)}, expected {expected_out_words}"
    )

    got_C = unpack_out_stream(out_words, M, N, acc_rows=ACC_ROWS, check_zero_pad=True)
    if not np.array_equal(got_C, expected_C):
        diff = np.argwhere(got_C != expected_C)
        first = diff[0]
        r0, c0 = int(first[0]), int(first[1])
        raise AssertionError(
            f"Bit-exact mismatch for shape ({M},{N},{K}): {len(diff)} diffs; "
            f"first at ({r0},{c0}) got={int(got_C[r0,c0])} expected={int(expected_C[r0,c0])}"
        )

    assert captured_done_word is not None
    perf = unpack_done(captured_done_word)
    expected_active = M * ceil_div(N, 8) * ceil_div(K, 8)
    assert perf["perf_active"] == expected_active, (
        f"perf_active={perf['perf_active']} != expected {expected_active}"
    )
    assert perf["perf_cycles"] >= perf["perf_active"]
    return got_C, perf


# =============================================================================
# Edge-case & Functional Test Suite
# =============================================================================


@cocotb.test()
async def test_e1_1x1x1(dut):
    """E1: Minimal 1x1x1 GEMM with poisoned tail bytes and zero-pad verification."""
    await init_and_reset(dut)
    A = np.array([[-13]], dtype=np.int8)
    W = np.array([[7]], dtype=np.int8)
    bias = np.array([100], dtype=np.int32)
    _, perf = await run_gemm_job(
        dut, A, W, bias,
        rq_mult=1, rq_shift=0, rq_zp=0, relu_en=False,
        done_delay=3, poison_pad=True,
    )
    dut._log.info(f"E1 (1x1x1) PASS perf={perf}")


@cocotb.test()
async def test_e2_partial_tiles_17x9x9(dut):
    """E2: Partial tiles in M=17, N=9, K=9 with poison pad and random backpressure."""
    await init_and_reset(dut)
    rng = np.random.default_rng(202)
    A = rng.integers(-128, 128, size=(17, 9), dtype=np.int8)
    W = rng.integers(-128, 128, size=(9, 9), dtype=np.int8)
    bias = rng.integers(-5000, 5000, size=(9,), dtype=np.int32)

    in_rng = np.random.default_rng(203)
    out_rng = np.random.default_rng(204)
    _, perf = await run_gemm_job(
        dut, A, W, bias,
        rq_mult=13421773, rq_shift=27, rq_zp=-5, relu_en=False,
        in_stall_fn=lambda _: bool(in_rng.random() < 0.35),
        out_stall_fn=lambda _: bool(out_rng.random() < 0.45),
        done_delay=4, poison_pad=True, rng=rng,
    )
    dut._log.info(f"E2 (17x9x9) PASS perf={perf}")


@cocotb.test()
async def test_e3_max_capacity(dut):
    """E3: Maximum buffer capacities: K=256,N=8 (full 512 Act) and N=128,K=8 (full 256 Out half)."""
    await init_and_reset(dut)
    rng = np.random.default_rng(303)

    # Full Act buffer (16 * 32 = 512 words per M-block), 2 M-blocks (M=32)
    A1 = rng.integers(-128, 128, size=(32, 256), dtype=np.int8)
    W1 = rng.integers(-128, 128, size=(256, 8), dtype=np.int8)
    b1 = rng.integers(-50000, 50000, size=(8,), dtype=np.int32)
    _, perf1 = await run_gemm_job(
        dut, A1, W1, b1,
        rq_mult=1048576, rq_shift=28, rq_zp=3, relu_en=True,
        done_delay=2, poison_pad=True, rng=rng,
    )
    dut._log.info(f"E3a (32x8x256, full Act SRAM) PASS perf={perf1}")

    # Full Out half buffer (16 * 16 = 256 words per half), 2 M-blocks (M=32)
    A2 = rng.integers(-128, 128, size=(32, 8), dtype=np.int8)
    W2 = rng.integers(-128, 128, size=(8, 128), dtype=np.int8)
    b2 = rng.integers(-50000, 50000, size=(128,), dtype=np.int32)
    _, perf2 = await run_gemm_job(
        dut, A2, W2, b2,
        rq_mult=524288, rq_shift=24, rq_zp=-12, relu_en=False,
        done_delay=2, poison_pad=True, rng=rng,
    )
    dut._log.info(f"E3b (32x128x8, full Out SRAM halves) PASS perf={perf2}")


@cocotb.test()
async def test_e10_to_e15_requant_edge_cases(dut):
    """E10-E15: All requantization, rounding, overflow-free sh=63, ReLU, saturation, and int32 wrap cases."""
    await init_and_reset(dut)

    # E10: sh=0 (no rounding), plus int32 wrap-around via extreme biases + MAC
    A = np.array([[1], [-1], [127], [-128]], dtype=np.int8)
    W = np.array([[1, -1, 127, -128, 5, -5, 0, 1]], dtype=np.int8)
    bias_wrap = np.array(
        [0, 10, -20, 50, 0x7FFFFFFF, -0x80000000, 1000000, -1000000], dtype=np.int32
    )
    await run_gemm_job(dut, A, W, bias_wrap, rq_mult=1, rq_shift=0, rq_zp=0, relu_en=False)

    # E11: sh=63, mult=2^31-1, extreme acc=-2^31 and +2^31-1 (no int64 overflow!)
    A_z = np.array([[0], [1], [-1], [1]], dtype=np.int8)
    W_z = np.array([[0, 0, 1, -1, 0, 0, 0, 0]], dtype=np.int8)
    b_ext = np.array(
        [-0x80000000, 0x7FFFFFFF, -0x80000000, 0x7FFFFFFF, -1, 1, -0x40000000, 0x40000000],
        dtype=np.int32,
    )
    await run_gemm_job(
        dut, A_z, W_z, b_ext,
        rq_mult=(1 << 31) - 1, rq_shift=63, rq_zp=0, relu_en=False,
    )
    await run_gemm_job(
        dut, A_z, W_z, b_ext,
        rq_mult=(1 << 31) - 1, rq_shift=63, rq_zp=-15, relu_en=True,
    )

    # E12: mult=0 -> output always equals zp (with and without ReLU)
    for zp in [-128, -50, 0, 42, 127]:
        for relu in [False, True]:
            await run_gemm_job(
                dut, A, W, bias_wrap,
                rq_mult=0, rq_shift=15, rq_zp=zp, relu_en=relu,
            )

    # E13: ReLU floor with zp=-128, zp=-10, zp=+10, zp=+127
    A_r = np.array([[1], [-1]], dtype=np.int8)
    W_r = np.array([[10, -10, 0, 50, -50, 127, -128, 1]], dtype=np.int8)
    b_r = np.array([-200, -5, 0, 5, 200, -1000, 1000, -1], dtype=np.int32)
    for zp in [-128, -10, 10, 127]:
        await run_gemm_job(
            dut, A_r, W_r, b_r,
            rq_mult=1, rq_shift=0, rq_zp=zp, relu_en=True,
        )

    # E14: Saturation +127 / -128
    await run_gemm_job(
        dut, A_r, W_r, b_r,
        rq_mult=100000, rq_shift=1, rq_zp=5, relu_en=False,
    )

    # E15: Round-half-up toward +inf on exact negative/positive half-way values
    # With A=0, W=0, acc = bias = [-5, -4, -3, -1, 1, 3, 4, 5], mult=1, sh=1:
    # prod/2 = [-2.5, -2.0, -1.5, -0.5, +0.5, +1.5, +2.0, +2.5]
    # expected = [-2, -2, -1, 0, +1, +2, +2, +3]
    A_h = np.zeros((1, 1), dtype=np.int8)
    W_h = np.zeros((1, 8), dtype=np.int8)
    b_h = np.array([-5, -4, -3, -1, 1, 3, 4, 5], dtype=np.int32)
    C_h, _ = await run_gemm_job(
        dut, A_h, W_h, b_h,
        rq_mult=1, rq_shift=1, rq_zp=0, relu_en=False,
    )
    assert list(C_h[0]) == [-2, -2, -1, 0, 1, 2, 2, 3], f"E15 rounding mismatch: {list(C_h[0])}"

    # Quarter-steps with sh=2: [-11, -10, -9, -7, -6, -5, 5, 6] / 4
    # = [-2.75, -2.5, -2.25, -1.75, -1.5, -1.25, 1.25, 1.5]
    # expected = [-3, -2, -2, -2, -1, -1, 1, 2]
    b_q = np.array([-11, -10, -9, -7, -6, -5, 5, 6], dtype=np.int32)
    C_q, _ = await run_gemm_job(
        dut, A_h, W_h, b_q,
        rq_mult=1, rq_shift=2, rq_zp=0, relu_en=False,
    )
    assert list(C_q[0]) == [-3, -2, -2, -2, -1, -1, 1, 2], f"E15 sh=2 mismatch: {list(C_q[0])}"
    dut._log.info("E10-E15 requant edge cases: ALL PASS")


@cocotb.test()
async def test_e17_pingpong_utilization(dut):
    """E17: PINGPONG_EN=1 vs 0 under DMA-throttled IN stream proves higher MAC utilization."""
    await init_and_reset(dut)
    rng = np.random.default_rng(1717)
    # 4 M-blocks (M=64), KT=8 (K=64), NT=1 (N=8): Act fill per block = 128 words.
    # Throttled IN at 1 beat per 3 cycles -> 384 cycles/block, overlapping compute!
    A = rng.integers(-128, 128, size=(64, 64), dtype=np.int8)
    W = rng.integers(-128, 128, size=(64, 8), dtype=np.int8)
    bias = rng.integers(-20000, 20000, size=(8,), dtype=np.int32)

    # Deterministic 1-beat-per-3-cycles DMA throttle (models bus 100 MHz vs core 333 MHz)
    throttle = lambda cyc: (cyc % 3) != 0

    C_off, perf_off = await run_gemm_job(
        dut, A, W, bias,
        rq_mult=2097152, rq_shift=26, rq_zp=0, relu_en=False,
        pingpong_en=False, in_stall_fn=throttle,
    )
    C_on, perf_on = await run_gemm_job(
        dut, A, W, bias,
        rq_mult=2097152, rq_shift=26, rq_zp=0, relu_en=False,
        pingpong_en=True, in_stall_fn=throttle,
    )

    assert np.array_equal(C_off, C_on), "PINGPONG_EN=0 vs 1 produced different C!"
    assert perf_on["perf_active"] == perf_off["perf_active"]

    util_off = perf_off["perf_active"] / perf_off["perf_cycles"]
    util_on = perf_on["perf_active"] / perf_on["perf_cycles"]
    speedup = perf_off["perf_cycles"] / perf_on["perf_cycles"]
    dut._log.info(
        f"E17 Ping-Pong A/B: OFF cycles={perf_off['perf_cycles']} stall={perf_off['perf_stall']} "
        f"util={util_off:.4f} | ON cycles={perf_on['perf_cycles']} stall={perf_on['perf_stall']} "
        f"util={util_on:.4f} | speedup={speedup:.3f}x"
    )
    assert perf_on["perf_cycles"] < perf_off["perf_cycles"], (
        f"Expected PINGPONG_EN=1 fewer cycles than 0: {perf_on} vs {perf_off}"
    )
    assert perf_on["perf_stall"] < perf_off["perf_stall"], (
        f"Expected PINGPONG_EN=1 fewer stalls than 0: {perf_on} vs {perf_off}"
    )
    assert util_on > util_off, f"Expected higher utilization with ping-pong: {util_on} vs {util_off}"


@cocotb.test()
async def test_e18_cg_disable_equivalence(dut):
    """E18: CG_DISABLE=0 vs 1 produces 100% bit-identical outputs and identical perf counts."""
    await init_and_reset(dut)
    rng = np.random.default_rng(1818)
    for (M, N, K) in [(19, 11, 17), (16, 16, 16), (5, 3, 25)]:
        A = rng.integers(-128, 128, size=(M, K), dtype=np.int8)
        W = rng.integers(-128, 128, size=(K, N), dtype=np.int8)
        bias = rng.integers(-10000, 10000, size=(N,), dtype=np.int32)
        C_cg_on, perf_cg_on = await run_gemm_job(
            dut, A, W, bias,
            rq_mult=8388608, rq_shift=27, rq_zp=-4, relu_en=True,
            cg_disable=False, poison_pad=True, rng=rng,
        )
        C_cg_off, perf_cg_off = await run_gemm_job(
            dut, A, W, bias,
            rq_mult=8388608, rq_shift=27, rq_zp=-4, relu_en=True,
            cg_disable=True, poison_pad=True, rng=rng,
        )
        assert np.array_equal(C_cg_on, C_cg_off), f"CG_DISABLE mismatch for {(M, N, K)}"
        assert perf_cg_on == perf_cg_off, (
            f"CG_DISABLE changed perf counters for {(M, N, K)}: {perf_cg_on} vs {perf_cg_off}"
        )
    dut._log.info("E18 CG_DISABLE=0 vs 1: 100% identical outputs & perf counts")


@cocotb.test()
async def test_random_shapes_and_backpressure(dut):
    """24 randomized valid shapes with random requant params, poison padding, and random stalls."""
    await init_and_reset(dut)
    rng = np.random.default_rng(4242)

    # Candidate valid shapes spanning single/multi M-blocks, partial tiles, high K, high N
    shapes = [
        (1, 2, 1),
        (2, 1, 7),
        (7, 8, 8),
        (8, 7, 15),
        (9, 13, 16),
        (15, 16, 17),
        (16, 1, 33),
        (16, 24, 24),
        (17, 17, 17),
        (23, 5, 40),
        (31, 15, 25),
        (32, 32, 16),
        (33, 9, 9),
        (35, 19, 12),
        (48, 8, 32),
        (50, 11, 20),
        (3, 63, 7),
        (18, 41, 11),
        (16, 8, 128),
        (12, 64, 16),
        (20, 7, 64),
        (6, 29, 31),
        (40, 12, 18),
        (25, 21, 27),
    ]

    for idx, (M, N, K) in enumerate(shapes):
        assert validate_shape(M, N, K, ACC_ROWS, BUF_DEPTH)
        A = rng.integers(-128, 128, size=(M, K), dtype=np.int8)
        W = rng.integers(-128, 128, size=(K, N), dtype=np.int8)
        bias = rng.integers(-100000, 100000, size=(N,), dtype=np.int32)

        rq_mult = int(rng.integers(0, 1 << 31))
        rq_shift = int(rng.integers(18, 38)) if rq_mult > 0 else int(rng.integers(0, 64))
        rq_zp = int(rng.integers(-128, 128))
        relu_en = bool(rng.integers(0, 2))
        pingpong_en = bool(rng.integers(0, 2))
        cg_disable = bool(rng.integers(0, 2))

        in_p = float(rng.uniform(0.0, 0.5))
        out_p = float(rng.uniform(0.0, 0.5))
        done_d = int(rng.integers(0, 8))
        stall_rng = np.random.default_rng(10000 + idx)

        await run_gemm_job(
            dut, A, W, bias,
            rq_mult=rq_mult, rq_shift=rq_shift, rq_zp=rq_zp, relu_en=relu_en,
            pingpong_en=pingpong_en, cg_disable=cg_disable,
            in_stall_fn=lambda _, p=in_p, r=stall_rng: bool(r.random() < p),
            out_stall_fn=lambda _, p=out_p, r=stall_rng: bool(r.random() < p),
            done_delay=done_d, poison_pad=True, rng=rng,
        )
    dut._log.info(f"Randomized shapes ({len(shapes)} jobs): ALL PASS")


@cocotb.test()
async def test_back_to_back_and_busy_cfg_ignored(dut):
    """Back-to-back jobs with 0 idle cycles between done handshake and next cfg_valid, plus busy cfg ignored."""
    await init_and_reset(dut)
    rng = np.random.default_rng(6262)

    jobs = [
        (4, 5, 6, False, True, False),
        (17, 9, 10, True, False, True),
        (16, 16, 8, False, True, False),
        (2, 11, 20, True, True, True),
    ]
    for (M, N, K, relu, pp, cg_dis) in jobs:
        A = rng.integers(-128, 128, size=(M, K), dtype=np.int8)
        W = rng.integers(-128, 128, size=(K, N), dtype=np.int8)
        bias = rng.integers(-5000, 5000, size=(N,), dtype=np.int32)
        await run_gemm_job(
            dut, A, W, bias,
            rq_mult=4194304, rq_shift=25, rq_zp=2, relu_en=relu,
            pingpong_en=pp, cg_disable=cg_dis,
            done_delay=0, poison_pad=True, rng=rng,
            inject_busy_cfg=True,
        )
    dut._log.info("Back-to-back jobs + spurious busy cfg_valid ignored: PASS")


@cocotb.test()
async def test_mid_job_reset_recovery(dut):
    """E27 (core): Assert async core_rst_n mid-job, verify clean reset state and subsequent job accuracy."""
    await init_and_reset(dut)
    rng = np.random.default_rng(2727)

    # Start a multi-block job and abort mid-stream
    A_abort = rng.integers(-128, 128, size=(32, 16), dtype=np.int8)
    W_abort = rng.integers(-128, 128, size=(16, 16), dtype=np.int8)
    b_abort = rng.integers(-1000, 1000, size=(16,), dtype=np.int32)
    in_words = pack_in_stream(A_abort, W_abort, b_abort, acc_rows=ACC_ROWS)
    cfg_word = pack_cfg(32, 16, 16, 1048576, 22, 0, False, True, False)

    dut.cfg_valid.value = 1
    dut.cfg_data.value = cfg_word
    await RisingEdge(dut.core_clk)
    dut.cfg_valid.value = 0

    # Feed ~60 words so compute pipeline is actively running (WLOAD / STREAM / ARR_DRAIN)
    idx = 0
    for _ in range(90):
        dut.in_valid.value = 1 if idx < len(in_words) else 0
        dut.in_data.value = in_words[idx] if idx < len(in_words) else 0
        dut.out_ready.value = 1
        await ReadOnly()
        in_fire = int(dut.in_valid.value) and int(dut.in_ready.value)
        await RisingEdge(dut.core_clk)
        if in_fire:
            idx += 1

    assert int(dut.core_busy.value) == 1, "Expected core_busy == 1 before mid-job reset"

    # Assert async active-low reset mid-job
    dut.core_rst_n.value = 0
    dut.in_valid.value = 0
    dut.out_ready.value = 0
    dut.done_ready.value = 0
    await ClockCycles(dut.core_clk, 4)

    await ReadOnly()
    assert int(dut.core_busy.value) == 0, "core_busy not cleared by reset"
    assert int(dut.done_valid.value) == 0, "done_valid not cleared by reset"
    assert int(dut.out_valid.value) == 0, "out_valid not cleared by reset"
    assert int(dut.in_ready.value) == 0, "in_ready not cleared by reset"

    # Release reset and run a completely different job to completion
    await RisingEdge(dut.core_clk)
    dut.core_rst_n.value = 1
    await RisingEdge(dut.core_clk)

    A_ok = rng.integers(-128, 128, size=(19, 13), dtype=np.int8)
    W_ok = rng.integers(-128, 128, size=(13, 11), dtype=np.int8)
    b_ok = rng.integers(-5000, 5000, size=(11,), dtype=np.int32)
    await run_gemm_job(
        dut, A_ok, W_ok, b_ok,
        rq_mult=8388608, rq_shift=26, rq_zp=-7, relu_en=True,
        done_delay=2, poison_pad=True, rng=rng,
    )
    dut._log.info("Mid-job reset and clean recovery: PASS")
