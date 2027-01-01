"""Tier 3 — Protocol, 4KB Boundary & Error-Injection Stress Suite (tpu_top).

Verifies strictly through external top-level pins:
  1. Pathological simultaneous 4KB-straddling bases on ALL FOUR buffers
     (A_ADDR=0x0FF8, W_ADDR=0x1FF0, BIAS_ADDR=0x2FF8, C_ADDR=0x3FF8) with
     multi-burst rows (K=256 and N=128) and non-minimal strides, checking
     EXACT burst-by-burst (addr, len) plans against spec Section 5.2, zero
     4KB crossings, exact WLAST/WSTRB, and exact DMA_RD_BEATS/DMA_WR_BEATS.
  2. AXI error storm:
       - SLVERR on R channel (+ second DECERR verifying first-error latch)
       - DECERR on B channel (+ second SLVERR verifying first-error latch)
       - Combined R + B error in a single job
       - Clean recovery job with NO reset verifying STATUS.ERR/ERR_CODE/ERR_ADDR
         clear cleanly on next accepted START and output C is 100% bit-exact.
"""

from __future__ import annotations

from typing import List, Tuple
import numpy as np
import cocotb
from cocotb.triggers import RisingEdge

from tests.e2e.axi_bfm import (
    CSR_CTRL,
    CSR_IRQ_STATUS,
    ERR_NONE,
    ERR_RD_RESP,
    ERR_WR_RESP,
    IRQ_DONE,
    IRQ_ERR,
    RESP_DECERR,
    RESP_SLVERR,
)
from tests.e2e.harness import (
    TpuOpaqueEnv,
    pack_and_load_tensors,
    program_job_csrs,
    run_gemm_job_and_verify,
    wait_job_done,
)
from tests.e2e.oracle import ceil_div, expected_burst_plan, expected_dma_beats, roundup8


def _expected_full_ar_aw_plans(
    *,
    M: int,
    N: int,
    K: int,
    a_addr: int,
    a_stride: int,
    w_addr: int,
    w_stride: int,
    bias_addr: int,
    c_addr: int,
    c_stride: int,
    max_burst: int = 16,
) -> Tuple[List[Tuple[int, int]], List[Tuple[int, int]]]:
    """Compute exact expected AR and AW burst plans [(addr, beats), ...] per spec Section 5.2."""
    kt = ceil_div(K, 8)
    nt = ceil_div(N, 8)
    bias_words = ceil_div(N, 2)

    ar_plan: List[Tuple[int, int]] = []
    for k in range(K):
        ar_plan.extend(expected_burst_plan(w_addr + k * w_stride, nt, max_burst=max_burst))
    ar_plan.extend(expected_burst_plan(bias_addr, bias_words, max_burst=max_burst))
    for m in range(M):
        ar_plan.extend(expected_burst_plan(a_addr + m * a_stride, kt, max_burst=max_burst))

    aw_plan: List[Tuple[int, int]] = []
    for m in range(M):
        aw_plan.extend(expected_burst_plan(c_addr + m * c_stride, nt, max_burst=max_burst))

    return ar_plan, aw_plan


@cocotb.test()
async def test_t3_pathological_4kb_all_four_buffers(dut) -> None:
    """Simultaneous 4KB-straddling bases on A/W/BIAS/C with K=256, N=128, and non-minimal strides."""
    env = TpuOpaqueEnv(dut)
    await env.start()
    try:
        rng = np.random.default_rng(0x2027_0301)

        # Job 1: Exact 0x0FF8 / 0x1FF0 / 0x2FF8 / 0x3FF8 simultaneous 4KB straddling,
        #        multi-burst A rows (K=256 => 32 words/row, splits at 0x1000 & MAX_BURST=16)
        #        and non-minimal strides on A, W, C!
        # Non-overlap check:
        #   A: 0x0FF8 + 4*264 = 0x1418 (< 0x1FF0)
        #   W: 0x1FF0 + 256*16 = 0x2FF0 (< 0x2FF8)
        #   BIAS: 0x2FF8 + 4*8 = 0x3018 (< 0x3FF8)
        #   C: 0x3FF8 + 4*16 = 0x4038
        cases = [
            dict(
                label="4kb_exact_bases_K256_N8",
                M=4, N=8, K=256,
                a_addr=0x0000_0FF8, a_stride=264,
                w_addr=0x0000_1FF0, w_stride=16,
                bias_addr=0x0000_2FF8,
                c_addr=0x0000_3FF8, c_stride=16,
                rq_mult=0x0040_1235, rq_shift=29, rq_zp=-5, relu=False,
            ),
            # Job 2: Exact 0x0FF8 / 0x1FF0 / 0x2FF8 / 0x3FF8 with partial tail WSTRB=0x7F (N=15) & K=33
            #   A: 0x0FF8 + 3*48 = 0x1088 (< 0x1FF0)
            #   W: 0x1FF0 + 33*24 = 0x2308 (< 0x2FF8)
            #   BIAS: 0x2FF8 + 8*8 = 0x3038 (< 0x3FF8)
            #   C: 0x3FF8 + 3*24 = 0x4040
            dict(
                label="4kb_exact_bases_N15_K33_tail",
                M=3, N=15, K=33,
                a_addr=0x0000_0FF8, a_stride=48,
                w_addr=0x0000_1FF0, w_stride=24,
                bias_addr=0x0000_2FF8,
                c_addr=0x0000_3FF8, c_stride=24,
                rq_mult=0x0111_2223, rq_shift=27, rq_zp=7, relu=True,
            ),
            # Job 3: Multi-burst W/Bias/C rows with N=128 (16 words/row, 64 bias words => 5 bursts!),
            #        all four buffers straddling 4KB pages with non-minimal strides!
            #   A: 0x0001_0FF8 + 4*32 = 0x11078
            #   W: 0x0001_1FF0 + 24*136 = 0x12CB0
            #   BIAS: 0x0001_3FF8 + 64*8 = 0x141F8
            #   C: 0x0001_5FF8 + 4*136 = 0x16218
            dict(
                label="4kb_all4_multi_burst_N128_K24",
                M=4, N=128, K=24,
                a_addr=0x0001_0FF8, a_stride=32,
                w_addr=0x0001_1FF0, w_stride=136,
                bias_addr=0x0001_3FF8,
                c_addr=0x0001_5FF8, c_stride=136,
                rq_mult=0x0088_4421, rq_shift=28, rq_zp=-2, relu=False,
            ),
            # Job 4: Bit-31-set high 32-bit unsigned addresses straddling 4KB boundaries
            #        (catches any accidental signed 32-bit address comparison/stride overflow!)
            dict(
                label="4kb_high32_unsigned_bit31_set",
                M=5, N=17, K=25,
                a_addr=0x8000_0FF8, a_stride=40,
                w_addr=0xC000_1FF0, w_stride=32,
                bias_addr=0xE000_2FF8,
                c_addr=0xFFFF_EFF8, c_stride=32,
                rq_mult=0x00AA_5513, rq_shift=27, rq_zp=-9, relu=True,
            ),
        ]

        for idx, c in enumerate(cases):
            env.mem.clear_memory()
            A = rng.integers(-128, 128, size=(c["M"], c["K"]), dtype=np.int8)
            W = rng.integers(-128, 128, size=(c["K"], c["N"]), dtype=np.int8)
            bias = rng.integers(-10_000, 10_001, size=(c["N"],), dtype=np.int32)

            await run_gemm_job_and_verify(
                env,
                A=A, W=W, bias=bias,
                a_addr=c["a_addr"], a_stride=c["a_stride"],
                w_addr=c["w_addr"], w_stride=c["w_stride"],
                bias_addr=c["bias_addr"],
                c_addr=c["c_addr"], c_stride=c["c_stride"],
                rq_mult=c["rq_mult"], rq_shift=c["rq_shift"],
                rq_zp=c["rq_zp"], relu_en=c["relu"],
                poison_seed=0x6000 + idx,
                label=c["label"],
            )

            exp_ar, exp_aw = _expected_full_ar_aw_plans(
                M=c["M"], N=c["N"], K=c["K"],
                a_addr=c["a_addr"], a_stride=c["a_stride"],
                w_addr=c["w_addr"], w_stride=c["w_stride"],
                bias_addr=c["bias_addr"],
                c_addr=c["c_addr"], c_stride=c["c_stride"],
            )
            assert env.mon.ar_log == exp_ar, (
                f"[{c['label']}] AR burst plan mismatch!\n"
                f"  first diff: got={env.mon.ar_log[:8]} exp={exp_ar[:8]}"
            )
            assert env.mon.aw_log == exp_aw, (
                f"[{c['label']}] AW burst plan mismatch!\n"
                f"  got={env.mon.aw_log[:8]} exp={exp_aw[:8]}"
            )
            # Confirm we actually hit exact 4KB-boundary ending bursts on BOTH AR and AW!
            assert env.mon.ar_4kb_exact_count > 0, f"[{c['label']}] Expected AR bursts hitting exact 4KB edge"
            assert env.mon.aw_4kb_exact_count > 0, f"[{c['label']}] Expected AW bursts hitting exact 4KB edge"
    finally:
        env.stop()


@cocotb.test()
async def test_t3_axi_error_storm_and_clean_recovery(dut) -> None:
    """Inject R SLVERR, B DECERR, combined R+B errors (first-error latch), then verify clean recovery."""
    env = TpuOpaqueEnv(dut)
    await env.start()
    try:
        rng = np.random.default_rng(0x2027_0302)
        M, N, K = 6, 12, 16
        a_addr, a_stride = 0x0002_0000, roundup8(K)
        w_addr, w_stride = 0x0003_0000, roundup8(N)
        bias_addr = 0x0004_0000
        c_addr, c_stride = 0x0005_0000, roundup8(N)

        A = rng.integers(-64, 64, size=(M, K), dtype=np.int8)
        W = rng.integers(-64, 64, size=(K, N), dtype=np.int8)
        bias = rng.integers(-2000, 2001, size=(N,), dtype=np.int32)
        exp_rd, exp_wr = expected_dma_beats(M, N, K)

        # ------------------------------------------------------------------
        # Subtest A: SLVERR on R channel (W row 3) + second DECERR on A row 1
        #            -> job completes, ERR_CODE=2, ERR_RESP=2 (SLVERR), ERR_ADDR = W row 3
        # ------------------------------------------------------------------
        pack_and_load_tensors(
            env.mem, A=A, W=W, bias=bias,
            a_addr=a_addr, a_stride=a_stride, w_addr=w_addr, w_stride=w_stride,
            bias_addr=bias_addr, c_addr=c_addr, c_stride=c_stride,
        )
        first_r_bad_addr = w_addr + 3 * w_stride
        second_r_bad_addr = a_addr + 1 * a_stride
        env.mem.clear_error_injections()
        env.mem.inject_r_error(resp=RESP_SLVERR, match_addr=first_r_bad_addr, match_beat_idx=1)
        env.mem.inject_r_error(resp=RESP_DECERR, match_addr=second_r_bad_addr, match_beat_idx=0)

        env.mon.reset_stats()
        env.mem.reset_counters()
        await program_job_csrs(
            env.axil, M=M, N=N, K=K,
            a_addr=a_addr, a_stride=a_stride, w_addr=w_addr, w_stride=w_stride,
            bias_addr=bias_addr, c_addr=c_addr, c_stride=c_stride,
            rq_mult=0x0100_0000, rq_shift=26, rq_zp=0, irq_en=(IRQ_DONE | IRQ_ERR),
        )
        await env.axil.write(CSR_CTRL, 1)
        res_r = await wait_job_done(env, use_irq_wait=False)

        assert res_r.busy == 0 and res_r.done == 1, f"R-error job did not complete cleanly: 0x{res_r.status:08X}"
        assert res_r.err == 1, "STATUS.ERR not set on R SLVERR"
        assert res_r.err_code == ERR_RD_RESP, f"Expected ERR_CODE=2, got {res_r.err_code}"
        assert res_r.err_resp == RESP_SLVERR, f"Expected ERR_RESP=SLVERR(2), got {res_r.err_resp}"
        assert res_r.err_addr == first_r_bad_addr, (
            f"First-error latch mismatch: ERR_ADDR=0x{res_r.err_addr:08X} != 0x{first_r_bad_addr:08X}"
        )
        assert (res_r.irq_status & IRQ_ERR) == IRQ_ERR, "IRQ_STATUS.ERR not set"
        assert (res_r.irq_status & IRQ_DONE) == IRQ_DONE, "IRQ_STATUS.DONE not set"
        assert int(dut.irq.value) == 1, "irq pin not asserted"
        assert res_r.dma_rd_beats == exp_rd and res_r.dma_wr_beats == exp_wr
        assert env.mon.r_beats == exp_rd and env.mon.w_beats == exp_wr
        env.mon.assert_clean()

        await env.axil.write(CSR_IRQ_STATUS, IRQ_DONE | IRQ_ERR)
        await RisingEdge(dut.aclk)
        assert int(dut.irq.value) == 0

        # ------------------------------------------------------------------
        # Subtest B: DECERR on B channel (C row 2) + second SLVERR on C row 4
        #            -> job completes, ERR_CODE=3, ERR_RESP=3 (DECERR), ERR_ADDR = C row 2
        # ------------------------------------------------------------------
        first_b_bad_addr = c_addr + 2 * c_stride
        second_b_bad_addr = c_addr + 4 * c_stride
        env.mem.clear_error_injections()
        env.mem.inject_b_error(resp=RESP_DECERR, match_addr=first_b_bad_addr)
        env.mem.inject_b_error(resp=RESP_SLVERR, match_addr=second_b_bad_addr)

        env.mon.reset_stats()
        env.mem.reset_counters()
        await env.axil.write(CSR_CTRL, 1)
        res_b = await wait_job_done(env, use_irq_wait=False)

        assert res_b.busy == 0 and res_b.done == 1, f"B-error job did not complete cleanly: 0x{res_b.status:08X}"
        assert res_b.err == 1, "STATUS.ERR not set on B DECERR"
        assert res_b.err_code == ERR_WR_RESP, f"Expected ERR_CODE=3, got {res_b.err_code}"
        assert res_b.err_resp == RESP_DECERR, f"Expected ERR_RESP=DECERR(3), got {res_b.err_resp}"
        assert res_b.err_addr == first_b_bad_addr, (
            f"First-error latch mismatch on B: ERR_ADDR=0x{res_b.err_addr:08X} != 0x{first_b_bad_addr:08X}"
        )
        assert (res_b.irq_status & IRQ_ERR) == IRQ_ERR and (res_b.irq_status & IRQ_DONE) == IRQ_DONE
        assert res_b.dma_rd_beats == exp_rd and res_b.dma_wr_beats == exp_wr
        env.mon.assert_clean()

        await env.axil.write(CSR_IRQ_STATUS, IRQ_DONE | IRQ_ERR)

        # ------------------------------------------------------------------
        # Subtest C: Combined R DECERR (early) + B SLVERR (late) in same job
        #            -> R error occurs first and must stay latched!
        # ------------------------------------------------------------------
        combo_r_addr = bias_addr
        combo_b_addr = c_addr
        env.mem.clear_error_injections()
        env.mem.inject_r_error(resp=RESP_DECERR, match_addr=combo_r_addr, match_beat_idx=0)
        env.mem.inject_b_error(resp=RESP_SLVERR, match_addr=combo_b_addr)

        env.mon.reset_stats()
        env.mem.reset_counters()
        await env.axil.write(CSR_CTRL, 1)
        res_c = await wait_job_done(env, use_irq_wait=False)

        assert res_c.busy == 0 and res_c.done == 1 and res_c.err == 1
        assert res_c.err_code == ERR_RD_RESP, f"Expected earlier R error to win, got code={res_c.err_code}"
        assert res_c.err_resp == RESP_DECERR, f"Expected earlier R DECERR to win, got resp={res_c.err_resp}"
        assert res_c.err_addr == combo_r_addr
        env.mon.assert_clean()

        await env.axil.write(CSR_IRQ_STATUS, IRQ_DONE | IRQ_ERR)

        # ------------------------------------------------------------------
        # Subtest C2: BRESP=SLVERR on the EXACT FINAL C burst of the job
        #             (simultaneous wr_done + wr_err edge case!)
        # ------------------------------------------------------------------
        final_b_addr = c_addr + (M - 1) * c_stride
        env.mem.clear_error_injections()
        env.mem.inject_b_error(resp=RESP_SLVERR, match_addr=final_b_addr)

        env.mon.reset_stats()
        env.mem.reset_counters()
        await env.axil.write(CSR_CTRL, 1)
        res_c2 = await wait_job_done(env, use_irq_wait=False)

        assert res_c2.busy == 0 and res_c2.done == 1 and res_c2.err == 1
        assert res_c2.err_code == ERR_WR_RESP, f"Final-burst B SLVERR missed: code={res_c2.err_code}"
        assert res_c2.err_resp == RESP_SLVERR, f"Final-burst B SLVERR resp mismatch: {res_c2.err_resp}"
        assert res_c2.err_addr == final_b_addr
        assert (res_c2.irq_status & (IRQ_DONE | IRQ_ERR)) == (IRQ_DONE | IRQ_ERR)
        env.mon.assert_clean()

        await env.axil.write(CSR_IRQ_STATUS, IRQ_DONE | IRQ_ERR)

        # ------------------------------------------------------------------
        # Subtest D: Clean recovery job (ZERO reset!) -> ERR/ERR_CODE/ERR_ADDR
        #            clear cleanly on accepted START and output C is 100% bit-exact!
        # ------------------------------------------------------------------
        env.mem.clear_error_injections()
        A_clean = rng.integers(-128, 128, size=(10, 19), dtype=np.int8)
        W_clean = rng.integers(-128, 128, size=(19, 13), dtype=np.int8)
        bias_clean = rng.integers(-5000, 5001, size=(13,), dtype=np.int32)

        res_clean, _ = await run_gemm_job_and_verify(
            env,
            A=A_clean, W=W_clean, bias=bias_clean,
            a_addr=0x0006_0000, w_addr=0x0007_0000, bias_addr=0x0008_0000, c_addr=0x0009_0000,
            a_stride=roundup8(19) + 8, w_stride=roundup8(13) + 8, c_stride=roundup8(13) + 8,
            rq_mult=0x00A0_3311, rq_shift=27, rq_zp=-3, relu_en=True,
            label="post_error_storm_clean_recovery",
        )
        assert res_clean.err == 0 and res_clean.err_code == ERR_NONE and res_clean.err_resp == 0
        assert res_clean.err_addr == 0, f"ERR_ADDR failed to clear on next accepted START: 0x{res_clean.err_addr:08X}"
        env.mon.assert_clean()
    finally:
        env.stop()
