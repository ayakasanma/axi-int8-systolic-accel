"""Tier 4 — Multi-Clock, Jitter, Ping-Pong & Multi-Layer Workload Suite (tpu_top).

Verifies strictly through external top-level pins (designed to run under default
Verilator, -DCDC_JITTER=1, -DICG_AS_ENABLE=1, and 4-state Icarus):
  1. Extreme non-integer dual-clock ratios with non-zero phase offsets:
       - 100 MHz / 333 MHz (3.33x faster core)
       -  50 MHz / 389 MHz (7.78x faster core — prime-ish ratio)
       - 317 MHz / 100 MHz (3.17x faster bus than core)
       - 200 MHz / 150 MHz (4:3 ratio with phase offset)
  2. Controlled Ping-Pong MAC utilization A/B (PINGPONG_EN=0 vs 1) and
     ICG clock-gating equivalence (CG_DISABLE=0 vs 1, bit-exact & cycle-exact).
  3. 30 back-to-back randomized GEMM jobs with ZERO reset between jobs,
     random shapes/strides/addresses/requant/CFG knobs, mid-job CSR config
     overwrites while BUSY==1 (snapshot isolation D10), and spurious START
     writes while BUSY==1 (ignored E23).
  4. Independent 3-layer quantized INT8 CNN/MLP inference pipeline
     (Conv1 3->10 + MaxPool + Conv2 10->13 + MaxPool + FC 117->9) verified
     bit-exact against a direct 6-loop integer convolution oracle (NO im2col).
"""

from __future__ import annotations

import random
import numpy as np
import cocotb
from cocotb.triggers import RisingEdge

from tests.e2e.axi_bfm import (
    Axi4BackpressureProfile,
    CSR_A_ADDR,
    CSR_A_STRIDE,
    CSR_BIAS_ADDR,
    CSR_C_ADDR,
    CSR_C_STRIDE,
    CSR_CFG,
    CSR_CTRL,
    CSR_DIM_K,
    CSR_DIM_M,
    CSR_DIM_N,
    CSR_IRQ_STATUS,
    CSR_RQ_MULT,
    CSR_RQ_SHIFT,
    CSR_RQ_ZP,
    CSR_STATUS,
    CSR_W_ADDR,
    CSR_W_STRIDE,
    IRQ_DONE,
    IRQ_ERR,
    STATUS_BUSY,
)
from tests.e2e.harness import (
    TpuOpaqueEnv,
    pack_and_load_tensors,
    program_job_csrs,
    run_gemm_job_and_verify,
    verify_c_and_sentinels,
    wait_job_done,
)
from tests.e2e.oracle import (
    build_independent_cnn_model,
    ceil_div,
    cnn_direct_oracle,
    conv_weight_to_kn,
    expected_dma_beats,
    gemm_oracle,
    im2col_chw,
    maxpool2d_oracle,
    roundup8,
    validate_cfg_spec,
)


async def _run_clock_ratio_suite(
    dut,
    *,
    label: str,
    aclk_ps: int,
    core_clk_ps: int,
    phase_ps: int,
    seed: int,
) -> None:
    """Run multi-shape bit-exact GEMM + 4KB straddling + random backpressure at a given clock ratio."""
    bp = Axi4BackpressureProfile(
        ar_stall_prob=0.35,
        r_first_latency=2,
        r_gap_prob=0.30,
        r_max_gap=3,
        aw_stall_prob=0.35,
        w_stall_prob=0.30,
        b_latency=2,
        b_max_extra_latency=3,
        seed=seed,
    )
    env = TpuOpaqueEnv(
        dut,
        aclk_period_ps=aclk_ps,
        core_clk_period_ps=core_clk_ps,
        core_phase_ps=phase_ps,
        slave_profile=bp,
    )
    await env.start()
    try:
        rng = np.random.default_rng(seed)
        # Exercise single-block, multi-block, partial KT/NT, 4KB-straddling bases, and ping-pong on/off
        jobs = [
            (19, 13, 21, 0x0001_0FF8, 0x0002_1FF0, 0x0003_2FF8, 0x0004_3FF8, True, False),
            (33, 25, 17, 0x0005_0000, 0x0006_0000, 0x0007_0000, 0x0008_0000, False, True),
        ]
        for idx, (M, N, K, aa, wa, ba, ca, pp, relu) in enumerate(jobs):
            A = rng.integers(-128, 128, size=(M, K), dtype=np.int8)
            W = rng.integers(-128, 128, size=(K, N), dtype=np.int8)
            bias = rng.integers(-15_000, 15_001, size=(N,), dtype=np.int32)
            res, _ = await run_gemm_job_and_verify(
                env,
                A=A, W=W, bias=bias,
                a_addr=aa, a_stride=roundup8(K) + 8,
                w_addr=wa, w_stride=roundup8(N) + 8,
                bias_addr=ba,
                c_addr=ca, c_stride=roundup8(N) + 8,
                rq_mult=0x0095_3A71,
                rq_shift=27,
                rq_zp=-6 if relu else 2,
                relu_en=relu,
                pingpong_en=pp,
                poison_seed=seed + idx,
                label=f"{label}_job{idx}_{M}x{N}x{K}",
            )
            assert res.perf_cycles > 0 and res.perf_active > 0 and res.perf_bus_cycles > 0
    finally:
        env.stop()


@cocotb.test()
async def test_t4_clock_ratio_100_333_mhz(dut) -> None:
    """100 MHz aclk / 333 MHz core_clk (3.33x faster core) + phase offset + backpressure."""
    await _run_clock_ratio_suite(
        dut, label="clk_100_333", aclk_ps=10_000, core_clk_ps=3_003, phase_ps=771, seed=0x4001
    )


@cocotb.test()
async def test_t4_clock_ratio_50_389_mhz(dut) -> None:
    """50 MHz aclk / 389 MHz core_clk (7.78x faster core — prime-ish ratio) + phase offset."""
    await _run_clock_ratio_suite(
        dut, label="clk_50_389", aclk_ps=20_000, core_clk_ps=2_571, phase_ps=1_133, seed=0x4002
    )


@cocotb.test()
async def test_t4_clock_ratio_317_100_mhz(dut) -> None:
    """317 MHz aclk / 100 MHz core_clk (3.17x faster bus than core) + phase offset."""
    await _run_clock_ratio_suite(
        dut, label="clk_317_100", aclk_ps=3_155, core_clk_ps=10_000, phase_ps=2_417, seed=0x4003
    )


@cocotb.test()
async def test_t4_clock_ratio_200_150_mhz(dut) -> None:
    """200 MHz aclk / 150 MHz core_clk (4:3 ratio with phase offset) + backpressure."""
    await _run_clock_ratio_suite(
        dut, label="clk_200_150", aclk_ps=5_000, core_clk_ps=6_667, phase_ps=1_891, seed=0x4004
    )


@cocotb.test()
async def test_t4_pingpong_ab_and_cg_equivalence(dut) -> None:
    """Verify PINGPONG_EN=0 vs 1 MAC utilization gain AND CG_DISABLE=0 vs 1 bit/cycle equivalence."""
    # Fixed deterministic DRAM latency for controlled A/B comparison at 200 / 400 MHz
    profile = Axi4BackpressureProfile(r_first_latency=4, b_latency=2)
    env = TpuOpaqueEnv(
        dut,
        aclk_period_ps=5_000,
        core_clk_period_ps=2_500,
        core_phase_ps=0,
        slave_profile=profile,
    )
    await env.start()
    try:
        rng = np.random.default_rng(0x2027_0405)

        # 1. Ping-Pong A/B on 64x16x64 (4 M-blocks, 128 Act words/M-block > FIFO_DEPTH=32)
        M, N, K = 64, 16, 64
        A = rng.integers(-128, 128, size=(M, K), dtype=np.int8)
        W = rng.integers(-128, 128, size=(K, N), dtype=np.int8)
        bias = rng.integers(-8000, 8001, size=(N,), dtype=np.int32)

        res_pp0, c_pp0 = await run_gemm_job_and_verify(
            env, A=A, W=W, bias=bias, rq_mult=0x0055_7711, rq_shift=28, rq_zp=-4,
            relu_en=True, pingpong_en=False, cg_disable=False, label="pp0_64x16x64",
        )
        res_pp1, c_pp1 = await run_gemm_job_and_verify(
            env, A=A, W=W, bias=bias, rq_mult=0x0055_7711, rq_shift=28, rq_zp=-4,
            relu_en=True, pingpong_en=True, cg_disable=False, label="pp1_64x16x64",
        )
        assert np.array_equal(c_pp0, c_pp1), "PINGPONG_EN=0 vs 1 output mismatch!"
        assert res_pp1.perf_active == res_pp0.perf_active, "Active MAC cycles must match!"
        assert res_pp1.perf_stall < res_pp0.perf_stall, (
            f"Expected PINGPONG_EN=1 to reduce stalls: pp0={res_pp0.perf_stall} vs pp1={res_pp1.perf_stall}"
        )
        assert res_pp1.mac_util > res_pp0.mac_util, (
            f"Expected PINGPONG_EN=1 to lift MAC util: pp0={res_pp0.mac_util:.4f} vs pp1={res_pp1.mac_util:.4f}"
        )
        cocotb.log.info(
            f"[T4 PingPong A/B 64x16x64 @ 200/400MHz] "
            f"PP0: cyc={res_pp0.perf_cycles} stall={res_pp0.perf_stall} util={res_pp0.mac_util*100:.2f}% | "
            f"PP1: cyc={res_pp1.perf_cycles} stall={res_pp1.perf_stall} util={res_pp1.mac_util*100:.2f}% "
            f"(speedup={res_pp0.perf_cycles/res_pp1.perf_cycles:.3f}x)"
        )

        # 2. CG_DISABLE=0 vs CG_DISABLE=1 bit-exact AND cycle-exact equivalence (on partial N=13 -> col ICG active!)
        A2 = rng.integers(-128, 128, size=(19, 25), dtype=np.int8)
        W2 = rng.integers(-128, 128, size=(25, 13), dtype=np.int8)
        b2 = rng.integers(-5000, 5001, size=(13,), dtype=np.int32)

        res_cg0, c_cg0 = await run_gemm_job_and_verify(
            env, A=A2, W=W2, bias=b2, rq_mult=0x0077_1234, rq_shift=27, rq_zp=5,
            relu_en=True, pingpong_en=True, cg_disable=False, label="cg_enable_0",
        )
        res_cg1, c_cg1 = await run_gemm_job_and_verify(
            env, A=A2, W=W2, bias=b2, rq_mult=0x0077_1234, rq_shift=27, rq_zp=5,
            relu_en=True, pingpong_en=True, cg_disable=True, label="cg_disable_1",
        )
        assert np.array_equal(c_cg0, c_cg1), "CG_DISABLE=0 vs 1 output mismatch!"
        assert res_cg0.perf_cycles == res_cg1.perf_cycles, (
            f"CG_DISABLE altered core cycles: {res_cg0.perf_cycles} vs {res_cg1.perf_cycles}"
        )
        assert res_cg0.perf_active == res_cg1.perf_active
        assert res_cg0.perf_stall == res_cg1.perf_stall
    finally:
        env.stop()


@cocotb.test()
async def test_t4_30_randomized_jobs_snapshot_and_spurious_start(dut) -> None:
    """30 back-to-back randomized GEMM jobs (zero reset) + mid-job CSR corruption (D10) + spurious START (E23)."""
    bp = Axi4BackpressureProfile(
        ar_stall_prob=0.25,
        r_first_latency=3,
        r_gap_prob=0.25,
        r_max_gap=2,
        aw_stall_prob=0.25,
        w_stall_prob=0.25,
        b_latency=3,
        b_max_extra_latency=2,
        seed=0x2027_3030,
    )
    env = TpuOpaqueEnv(
        dut,
        aclk_period_ps=10_000,
        core_clk_period_ps=3_003,
        core_phase_ps=1_237,
        slave_profile=bp,
    )
    await env.start()
    try:
        py_rng = random.Random(20270101)
        np_rng = np.random.default_rng(20270101)

        snapshot_hammered_jobs = 0

        for job_idx in range(30):
            # Sample valid legal random dimensions respecting all SRAM capacity bounds
            while True:
                if job_idx < 5:
                    # Ensure early jobs are medium-large for guaranteed BUSY snapshot hammer
                    M = py_rng.randint(16, 36)
                    N = py_rng.randint(9, 32)
                    K = py_rng.randint(16, 64)
                else:
                    M = py_rng.choice([1, 2, 7, 8, 15, 16, 17, 24, 33, 40, py_rng.randint(1, 44)])
                    N = py_rng.choice([1, 3, 7, 8, 9, 13, 16, 25, 32, 48, 64, py_rng.randint(1, 64)])
                    K = py_rng.choice([1, 5, 8, 9, 16, 19, 32, 48, 64, 96, 128, py_rng.randint(1, 128)])
                if validate_cfg_spec(
                    dim_m=M, dim_n=N, dim_k=K,
                    a_addr=0, a_stride=roundup8(K),
                    w_addr=0, w_stride=roundup8(N),
                    bias_addr=0, c_addr=0, c_stride=roundup8(N),
                ):
                    break

            a_stride = roundup8(K) + py_rng.choice([0, 8, 16])
            w_stride = roundup8(N) + py_rng.choice([0, 8, 16])
            c_stride = roundup8(N) + py_rng.choice([0, 8, 16])

            # Non-overlapping base addresses, mixing regular and 4KB-straddling offsets
            off_a = py_rng.choice([0x0000, 0x0FF8, 0x0FF0])
            off_w = py_rng.choice([0x0000, 0x0FF0, 0x0FF8])
            off_b = py_rng.choice([0x0000, 0x0FF8])
            off_c = py_rng.choice([0x0000, 0x0FF8, 0x0FE8])
            a_addr = 0x0010_0000 + off_a
            w_addr = 0x0020_0000 + off_w
            bias_addr = 0x0030_0000 + off_b
            c_addr = 0x0040_0000 + off_c

            relu_en = bool(py_rng.randint(0, 1))
            pingpong_en = bool(py_rng.randint(0, 1))
            cg_disable = bool(py_rng.randint(0, 1))
            rq_mult = py_rng.choice([0, 1, py_rng.randint(1, 0x7FFF_FFFF)])
            rq_shift = py_rng.choice([0, 1, 24, 27, 30, 31, py_rng.randint(0, 35)])
            rq_zp = py_rng.randint(-128, 127)

            A = np_rng.integers(-128, 128, size=(M, K), dtype=np.int8)
            W = np_rng.integers(-128, 128, size=(K, N), dtype=np.int8)
            bias = np_rng.integers(-50_000, 50_001, size=(N,), dtype=np.int32)
            expected_C = gemm_oracle(A, W, bias, rq_mult, rq_shift, rq_zp, relu_en)
            exp_rd, exp_wr = expected_dma_beats(M, N, K)

            env.mem.clear_memory()
            sentinels = pack_and_load_tensors(
                env.mem, A=A, W=W, bias=bias,
                a_addr=a_addr, a_stride=a_stride,
                w_addr=w_addr, w_stride=w_stride,
                bias_addr=bias_addr, c_addr=c_addr, c_stride=c_stride,
                poison_seed=0x7000 + job_idx,
            )

            env.mon.reset_stats()
            env.mem.reset_counters()
            await program_job_csrs(
                env.axil,
                M=M, N=N, K=K,
                a_addr=a_addr, a_stride=a_stride,
                w_addr=w_addr, w_stride=w_stride,
                bias_addr=bias_addr, c_addr=c_addr, c_stride=c_stride,
                rq_mult=rq_mult, rq_shift=rq_shift, rq_zp=rq_zp,
                relu_en=relu_en, pingpong_en=pingpong_en, cg_disable=cg_disable,
                irq_en=(IRQ_DONE | IRQ_ERR),
            )
            await env.axil.write(CSR_CTRL, 1)

            # For jobs with enough work (>= 40 expected read beats), hammer live CSRs + spurious START while BUSY==1!
            # Using guaranteed BUSY window: hold a brief extra R latency only if needed? No —
            # with >= 40 read beats and r_first_latency=3, job runs > 150 aclk cycles while CSR hammer takes ~35 cycles!
            if exp_rd >= 30:
                st_before = await env.axil.read(CSR_STATUS)
                if (st_before & STATUS_BUSY) != 0:
                    # Overwrite EVERY config CSR with illegal/corrupted garbage!
                    await env.axil.write(CSR_DIM_M, 0)              # illegal M=0!
                    await env.axil.write(CSR_DIM_N, 999)            # illegal Out overflow!
                    await env.axil.write(CSR_DIM_K, 999)            # illegal Act overflow!
                    await env.axil.write(CSR_A_ADDR, 0xDEAD_BEE5)   # unaligned!
                    await env.axil.write(CSR_W_ADDR, 0xCAFE_BAB3)   # unaligned!
                    await env.axil.write(CSR_BIAS_ADDR, 0x1111_1111)
                    await env.axil.write(CSR_C_ADDR, 0x2222_2227)
                    await env.axil.write(CSR_A_STRIDE, 0)
                    await env.axil.write(CSR_W_STRIDE, 0)
                    await env.axil.write(CSR_C_STRIDE, 0)
                    await env.axil.write(CSR_RQ_MULT, 0x7FFF_FFFF ^ rq_mult)
                    await env.axil.write(CSR_RQ_SHIFT, (rq_shift + 17) & 0x3F)
                    await env.axil.write(CSR_RQ_ZP, (rq_zp ^ 0x55) & 0xFF)
                    await env.axil.write(CSR_CFG, 0x7 ^ ((1 if relu_en else 0) | (2 if pingpong_en else 0) | (4 if cg_disable else 0)))

                    # Confirm still BUSY before issuing spurious CTRL.START = 1 (avoids any race!)
                    st_mid = await env.axil.read(CSR_STATUS)
                    if (st_mid & STATUS_BUSY) != 0:
                        await env.axil.write(CSR_CTRL, 1)
                        await env.axil.write(CSR_CTRL, 1)
                        st_post = await env.axil.read(CSR_STATUS)
                        assert (st_post & STATUS_BUSY) != 0 or (st_post & 0x4) == 0, (
                            f"[job {job_idx}] Spurious START while BUSY triggered ERR!"
                        )
                        snapshot_hammered_jobs += 1

            res = await wait_job_done(env, use_irq_wait=False)
            assert res.busy == 0 and res.done == 1, f"[job {job_idx}] Failed to complete: 0x{res.status:08X}"
            assert res.err == 0 and res.err_code == 0, (
                f"[job {job_idx}] Unexpected ERR={res.err} code={res.err_code} (snapshot/spurious-START violation!)"
            )
            assert res.dma_rd_beats == exp_rd and res.dma_wr_beats == exp_wr
            assert env.mon.r_beats == exp_rd and env.mon.w_beats == exp_wr
            assert res.perf_cycles > 0 and res.perf_active > 0 and res.perf_bus_cycles > 0
            env.mon.assert_clean()

            verify_c_and_sentinels(
                env.mem,
                expected_C=expected_C,
                c_addr=c_addr,
                c_stride=c_stride,
                sentinel_map=sentinels,
                label=f"rand30_job{job_idx}_{M}x{N}x{K}_pp{int(pingpong_en)}_cg{int(cg_disable)}",
            )

            await env.axil.write(CSR_IRQ_STATUS, IRQ_DONE)
            await RisingEdge(dut.aclk)
            assert int(dut.irq.value) == 0

        assert snapshot_hammered_jobs >= 15, (
            f"Expected >=15 jobs hammered while BUSY==1, only got {snapshot_hammered_jobs}"
        )
        cocotb.log.info(
            f"[T4 30-Job Randomized Sweep] 30/30 PASS (zero reset); "
            f"{snapshot_hammered_jobs}/30 verified live CSR-corruption D10 + spurious-START E23 while BUSY==1"
        )
    finally:
        env.stop()


@cocotb.test()
async def test_t4_independent_multilayer_cnn_pipeline(dut) -> None:
    """Independent 3-layer quantized CNN/MLP (Conv1+Pool1+Conv2+Pool2+FC) vs direct 6-loop oracle."""
    bp = Axi4BackpressureProfile(
        ar_stall_prob=0.20,
        r_first_latency=2,
        r_gap_prob=0.20,
        r_max_gap=2,
        aw_stall_prob=0.20,
        w_stall_prob=0.20,
        b_latency=2,
        b_max_extra_latency=2,
        seed=0x2027_C111,
    )
    env = TpuOpaqueEnv(
        dut,
        aclk_period_ps=10_000,
        core_clk_period_ps=3_003,
        core_phase_ps=919,
        slave_profile=bp,
    )
    await env.start()
    try:
        x, conv1, conv2, fc = build_independent_cnn_model()
        ref = cnn_direct_oracle(x, conv1, conv2, fc)

        # ---- Layer 1: Conv1 (3x3, 3->10, pad=1) => GEMM (144, 10, 27) ----
        A1 = im2col_chw(x, 3, 3, pad=conv1.pad, stride=conv1.stride)
        W1 = conv_weight_to_kn(conv1.weight)
        res1, C1 = await run_gemm_job_and_verify(
            env,
            A=A1, W=W1, bias=conv1.bias,
            a_addr=0x0001_0FF8, a_stride=roundup8(A1.shape[1]) + 8,
            w_addr=0x0002_1FF0, w_stride=roundup8(W1.shape[1]) + 8,
            bias_addr=0x0003_2FF8,
            c_addr=0x0004_3FF8, c_stride=roundup8(W1.shape[1]) + 8,
            rq_mult=conv1.rq_mult, rq_shift=conv1.rq_shift,
            rq_zp=conv1.rq_zp, relu_en=conv1.relu_en,
            poison_seed=0xC001, label="cnn_conv1_144x10x27",
        )
        y1_hw = C1.T.reshape(10, 12, 12)
        assert np.array_equal(y1_hw, ref["conv1"]), "Conv1 HW output diverged from direct 6-loop oracle!"

        p1_hw = maxpool2d_oracle(y1_hw, kernel=2, stride=2)
        assert np.array_equal(p1_hw, ref["pool1"])

        # ---- Layer 2: Conv2 (3x3, 10->13, pad=1) => GEMM (36, 13, 90) ----
        A2 = im2col_chw(p1_hw, 3, 3, pad=conv2.pad, stride=conv2.stride)
        W2 = conv_weight_to_kn(conv2.weight)
        res2, C2 = await run_gemm_job_and_verify(
            env,
            A=A2, W=W2, bias=conv2.bias,
            a_addr=0x0005_0FF8, a_stride=roundup8(A2.shape[1]) + 8,
            w_addr=0x0006_1FF0, w_stride=roundup8(W2.shape[1]) + 8,
            bias_addr=0x0007_2FF8,
            c_addr=0x0008_3FF8, c_stride=roundup8(W2.shape[1]) + 8,
            rq_mult=conv2.rq_mult, rq_shift=conv2.rq_shift,
            rq_zp=conv2.rq_zp, relu_en=conv2.relu_en,
            poison_seed=0xC002, label="cnn_conv2_36x13x90",
        )
        y2_hw = C2.T.reshape(13, 6, 6)
        assert np.array_equal(y2_hw, ref["conv2"]), "Conv2 HW output diverged from direct 6-loop oracle!"

        p2_hw = maxpool2d_oracle(y2_hw, kernel=2, stride=2)
        assert np.array_equal(p2_hw, ref["pool2"])

        # ---- Layer 3: FC (117 -> 9) => GEMM (1, 9, 117) ----
        A3 = p2_hw.reshape(1, -1).astype(np.int8)
        res3, C3 = await run_gemm_job_and_verify(
            env,
            A=A3, W=fc.weight, bias=fc.bias,
            a_addr=0x0009_0FF8, a_stride=roundup8(A3.shape[1]) + 8,
            w_addr=0x000A_1FF0, w_stride=roundup8(fc.weight.shape[1]) + 8,
            bias_addr=0x000B_2FF8,
            c_addr=0x000C_3FF8, c_stride=roundup8(fc.weight.shape[1]) + 8,
            rq_mult=fc.rq_mult, rq_shift=fc.rq_shift,
            rq_zp=fc.rq_zp, relu_en=fc.relu_en,
            poison_seed=0xC003, label="cnn_fc_1x9x117",
        )
        assert np.array_equal(C3, ref["logits"]), "FC logits diverged from direct integer oracle!"

        cocotb.log.info(
            f"[T4 Independent 3-Layer CNN] BIT-EXACT PASS | "
            f"Conv1({res1.perf_cycles} cyc) + Conv2({res2.perf_cycles} cyc) + FC({res3.perf_cycles} cyc) | "
            f"logits={C3[0].tolist()}"
        )
    finally:
        env.stop()
