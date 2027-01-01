"""Tier 5 — Adversarial Hardening Suite (tpu_top).

Deliberately attacks `tpu_top` through external pins with extreme edge scenarios
while ALL 70 concurrent SVA assertions are active:
  1. Asymmetric extreme backpressure torture:
       - ARREADY stalled 15 cycles on every AR
       - RVALID throttled to 1 beat every 8 cycles (7 idle cycles between beats)
       - AWREADY held LOW until 3 cycles AFTER WLAST handshakes (forcing W-before-AW
         completion on EVERY SINGLE write burst!)
       - BVALID delayed 20 cycles after BOTH AW and WLAST complete
       - Simultaneous AXI4-Lite CSR polling/scratch storm with random stalls
  2. Reverse asymmetric backpressure under fast-bus / slow-core (317 MHz / 100 MHz):
       - 12-cycle AR stalls + fast R bursts + immediate AW + 9-cycle WREADY stalls + 18-cycle B delay
  3. Mid-flight asynchronous `aresetn` assertion at 5 distinct opaque-box phases:
       - Phase 1: During W read burst
       - Phase 2: During A read burst
       - Phase 3: During systolic compute (post-M-block-0 A read, pre-C write)
       - Phase 4: Mid-burst during C write (m_axi_wvalid==1 && m_axi_wlast==0)
       - Phase 5: During DONE handshake (immediately after final C B response)
     Followed after EVERY reset by full CSR reset audit + clean full GEMM recovery
     proving zero residual state corruption or async-FIFO pointer desync.
"""

from __future__ import annotations

import random
import numpy as np
import cocotb
from cocotb.triggers import RisingEdge

from tests.e2e.axi_bfm import (
    Axi4BackpressureProfile,
    CSR_CFG,
    CSR_CTRL,
    CSR_DMA_RD_BEATS,
    CSR_DMA_WR_BEATS,
    CSR_ID,
    CSR_IRQ_STATUS,
    CSR_SCRATCH,
    CSR_STATUS,
    EXP_ID,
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
)
from tests.e2e.oracle import expected_dma_beats, gemm_oracle, roundup8


@cocotb.test()
async def test_t5_asymmetric_extreme_backpressure_w_before_aw(dut) -> None:
    """Extreme asymmetric backpressure forcing W-before-AW completion + concurrent AXI-Lite storm."""
    extreme_bp = Axi4BackpressureProfile(
        ar_stall_cycles=15,
        r_first_latency=4,
        r_inter_beat_gap=7,        # 1 R beat every 8 cycles!
        defer_aw_until_wlast=True, # Hold AWREADY=0 until AFTER WLAST handshakes!
        aw_post_wlast_delay=3,     # Wait 3 more cycles after WLAST before accepting AW!
        w_stall_cycles=0,          # Let W burst stream cleanly ahead of AW
        b_latency=20,              # Delay BVALID 20 cycles after AW+WLAST!
        seed=0x5001,
    )
    env = TpuOpaqueEnv(
        dut,
        aclk_period_ps=10_000,     # 100 MHz
        core_clk_period_ps=3_003,  # 333 MHz
        core_phase_ps=1_337,
        slave_profile=extreme_bp,
    )
    await env.start()
    try:
        # Also enable randomized AXI4-Lite BREADY/RREADY backpressure during the storm
        env.axil.set_random_backpressure(seed=0x5002, bready_stall_prob=0.5, rready_stall_prob=0.5, max_stall=5)

        rng = np.random.default_rng(0x2027_0501)
        M, N, K = 20, 19, 25
        a_addr, a_stride = 0x0001_0FF8, roundup8(K) + 8
        w_addr, w_stride = 0x0002_1FF0, roundup8(N) + 8
        bias_addr = 0x0003_2FF8
        c_addr, c_stride = 0x0004_3FF8, roundup8(N) + 8

        A = rng.integers(-128, 128, size=(M, K), dtype=np.int8)
        W = rng.integers(-128, 128, size=(K, N), dtype=np.int8)
        bias = rng.integers(-20_000, 20_001, size=(N,), dtype=np.int32)
        expected_C = gemm_oracle(A, W, bias, 0x007A_31D5, 27, -7, True)
        exp_rd, exp_wr = expected_dma_beats(M, N, K)

        sentinels = pack_and_load_tensors(
            env.mem, A=A, W=W, bias=bias,
            a_addr=a_addr, a_stride=a_stride,
            w_addr=w_addr, w_stride=w_stride,
            bias_addr=bias_addr, c_addr=c_addr, c_stride=c_stride,
            poison_seed=0x5501,
        )

        env.mon.reset_stats()
        env.mem.reset_counters()
        await program_job_csrs(
            env.axil,
            M=M, N=N, K=K,
            a_addr=a_addr, a_stride=a_stride,
            w_addr=w_addr, w_stride=w_stride,
            bias_addr=bias_addr, c_addr=c_addr, c_stride=c_stride,
            rq_mult=0x007A_31D5, rq_shift=27, rq_zp=-7,
            relu_en=True, pingpong_en=True, cg_disable=False,
            irq_en=(IRQ_DONE | IRQ_ERR),
        )
        await env.axil.write(CSR_CTRL, 1)

        # Concurrent AXI4-Lite polling & scratch-RW storm while extreme DMA backpressure runs!
        py_rng = random.Random(0x5502)
        prev_rd = 0
        prev_wr = 0
        polls = 0
        while True:
            polls += 1
            assert polls < 50_000, "Extreme backpressure job timed out!"
            status = await env.axil.read(CSR_STATUS)
            rd_now = await env.axil.read(CSR_DMA_RD_BEATS)
            wr_now = await env.axil.read(CSR_DMA_WR_BEATS)
            assert rd_now >= prev_rd, f"DMA_RD_BEATS decreased: {prev_rd} -> {rd_now}"
            assert wr_now >= prev_wr, f"DMA_WR_BEATS decreased: {prev_wr} -> {wr_now}"
            prev_rd, prev_wr = rd_now, wr_now

            # Interleave skewed SCRATCH writes/reads
            if polls % 5 == 0:
                pat = py_rng.getrandbits(32)
                mode = py_rng.choice(["aw_first", "w_first", "simultaneous"])
                await env.axil.write(CSR_SCRATCH, pat, mode=mode, skew_cycles=2)
                assert await env.axil.read(CSR_SCRATCH) == pat

            if (status & STATUS_BUSY) == 0 and (status & 0x2) != 0:
                break

        assert (status & 0x4) == 0, f"Unexpected STATUS.ERR under extreme backpressure: 0x{status:08X}"
        assert await env.axil.read(CSR_DMA_RD_BEATS) == exp_rd
        assert await env.axil.read(CSR_DMA_WR_BEATS) == exp_wr
        assert env.mon.r_beats == exp_rd and env.mon.w_beats == exp_wr
        assert env.mon.aw_bursts == env.mon.b_resps
        # Strictly verify that W-before-AW completion actually occurred on EVERY single write burst!
        assert env.mon.w_before_aw_completions == env.mon.aw_bursts and env.mon.aw_bursts > 0, (
            f"Expected every AW burst to complete W-before-AW: "
            f"w_before_aw={env.mon.w_before_aw_completions}, aw_bursts={env.mon.aw_bursts}"
        )
        env.mon.assert_clean()

        verify_c_and_sentinels(
            env.mem,
            expected_C=expected_C,
            c_addr=c_addr,
            c_stride=c_stride,
            sentinel_map=sentinels,
            label="t5_extreme_w_before_aw",
        )
        cocotb.log.info(
            f"[T5 Extreme Asymmetric Backpressure] PASS | "
            f"w_before_aw_completions={env.mon.w_before_aw_completions}/{env.mon.aw_bursts}, "
            f"ar_4kb_exact={env.mon.ar_4kb_exact_count}, aw_4kb_exact={env.mon.aw_4kb_exact_count}, "
            f"axil_polls={polls}"
        )
    finally:
        env.stop()


@cocotb.test()
async def test_t5_reverse_asymmetric_backpressure_fast_bus(dut) -> None:
    """Reverse asymmetric stalls (12-cyc AR stall, fast R, 9-cyc WREADY stall, 18-cyc B) @ 317/100 MHz."""
    rev_bp = Axi4BackpressureProfile(
        ar_stall_cycles=12,
        r_first_latency=1,
        r_inter_beat_gap=0,  # Full-rate R burst right after long AR stall
        aw_stall_cycles=0,   # Immediate AW acceptance
        w_stall_cycles=9,    # Every W beat stalled 9 cycles (AW-before-W extreme!)
        b_latency=18,
        seed=0x5003,
    )
    env = TpuOpaqueEnv(
        dut,
        aclk_period_ps=3_155,      # 317 MHz bus
        core_clk_period_ps=10_000, # 100 MHz core
        core_phase_ps=2_111,
        slave_profile=rev_bp,
    )
    await env.start()
    try:
        rng = np.random.default_rng(0x2027_0502)
        M, N, K = 18, 17, 25
        A = rng.integers(-128, 128, size=(M, K), dtype=np.int8)
        W = rng.integers(-128, 128, size=(K, N), dtype=np.int8)
        bias = rng.integers(-15_000, 15_001, size=(N,), dtype=np.int32)

        await run_gemm_job_and_verify(
            env,
            A=A, W=W, bias=bias,
            a_addr=0x0001_0FF8, a_stride=roundup8(K) + 8,
            w_addr=0x0002_1FF0, w_stride=roundup8(N) + 8,
            bias_addr=0x0003_2FF8,
            c_addr=0x0004_3FF8, c_stride=roundup8(N) + 8,
            rq_mult=0x0088_5533, rq_shift=27, rq_zp=4,
            relu_en=False, pingpong_en=True,
            poison_seed=0x5503,
            label="t5_rev_asym_317_100",
        )
    finally:
        env.stop()


@cocotb.test()
async def test_t5_midflight_async_reset_five_phases(dut) -> None:
    """Assert asynchronous aresetn at 5 distinct mid-flight phases and verify clean full GEMM recovery."""
    # Modest deterministic latency gives crisp, unambiguous external-pin windows for all 5 phases
    profile = Axi4BackpressureProfile(
        r_first_latency=3,
        r_inter_beat_gap=1,
        w_stall_cycles=2,
        b_latency=3,
    )
    env = TpuOpaqueEnv(
        dut,
        aclk_period_ps=10_000,     # 100 MHz
        core_clk_period_ps=3_003,  # 333 MHz
        core_phase_ps=771,
        slave_profile=profile,
    )
    await env.start()
    try:
        rng = np.random.default_rng(0x2027_0503)

        # Victim job dimensions: M=32 (2 M-blocks), N=16 (NT=2), K=32 (KT=4)
        #   W words    = 32 * 2 = 64 beats
        #   Bias words = 16 / 2 =  8 beats
        #   A words    = 32 * 4 = 128 beats (64 per M-block)
        #   C words    = 32 * 2 = 64 beats across 32 two-beat bursts
        VM, VN, VK = 32, 16, 32
        v_a_addr, v_a_str = 0x0001_0000, roundup8(VK)
        v_w_addr, v_w_str = 0x0002_0000, roundup8(VN)
        v_b_addr = 0x0003_0000
        v_c_addr, v_c_str = 0x0004_0000, roundup8(VN)

        A_vic = rng.integers(-128, 128, size=(VM, VK), dtype=np.int8)
        W_vic = rng.integers(-128, 128, size=(VK, VN), dtype=np.int8)
        b_vic = rng.integers(-5000, 5001, size=(VN,), dtype=np.int32)

        phases = [
            ("phase1_during_W_read", 1370),
            ("phase2_during_A_read", 830),
            ("phase3_during_compute", 1910),
            ("phase4_during_C_write_burst", 610),
            ("phase5_during_DONE_handshake", 1430),
        ]

        for p_idx, (phase_name, skew_ps) in enumerate(phases):
            env.mem.clear_memory()
            pack_and_load_tensors(
                env.mem, A=A_vic, W=W_vic, bias=b_vic,
                a_addr=v_a_addr, a_stride=v_a_str,
                w_addr=v_w_addr, w_stride=v_w_str,
                bias_addr=v_b_addr, c_addr=v_c_addr, c_stride=v_c_str,
                poison_seed=0x8100 + p_idx,
            )
            env.mon.reset_stats()
            env.mem.reset_counters()

            # Write a non-zero SCRATCH value too so we confirm reset wipes it cleanly
            await env.axil.write(CSR_SCRATCH, 0xCAFE_0000 + p_idx)
            await program_job_csrs(
                env.axil,
                M=VM, N=VN, K=VK,
                a_addr=v_a_addr, a_stride=v_a_str,
                w_addr=v_w_addr, w_stride=v_w_str,
                bias_addr=v_b_addr, c_addr=v_c_addr, c_stride=v_c_str,
                rq_mult=0x0080_1234, rq_shift=27, rq_zp=0,
                relu_en=False, pingpong_en=True,
                irq_en=(IRQ_DONE | IRQ_ERR),
            )
            await env.axil.write(CSR_CTRL, 1)

            # Wait strictly on EXTERNAL PINS until the target phase is active
            timeout = 40_000
            if phase_name == "phase1_during_W_read":
                for _ in range(timeout):
                    await RisingEdge(dut.aclk)
                    if env.mon.r_beats >= 3:
                        assert env.mon.r_beats < 64, "Overshot W-read phase!"
                        break
                else:
                    raise TimeoutError(f"[{phase_name}] Never observed W read beats")

            elif phase_name == "phase2_during_A_read":
                # W (64) + Bias (8) = 72 beats; trigger mid-way into A reads (>= 76)
                for _ in range(timeout):
                    await RisingEdge(dut.aclk)
                    if env.mon.r_beats >= 76:
                        assert env.mon.r_beats < 72 + 128, "Overshot A-read phase!"
                        break
                else:
                    raise TimeoutError(f"[{phase_name}] Never observed A read beats")

            elif phase_name == "phase3_during_compute":
                # Wait until W (64) + Bias (8) + M-block 0 A (64) = 136 beats read, while AW==0
                for _ in range(timeout):
                    await RisingEdge(dut.aclk)
                    if env.mon.r_beats >= 136:
                        break
                else:
                    raise TimeoutError(f"[{phase_name}] Never reached post-M-block-0 read point")
                # Let systolic array compute for 10 aclk cycles (~33 core_clk cycles) before resetting
                for _ in range(10):
                    await RisingEdge(dut.aclk)
                    if env.mon.aw_bursts > 0:
                        break

            elif phase_name == "phase4_during_C_write_burst":
                # Catch literally the middle of a multi-beat C write burst: WVALID==1 && WLAST==0!
                for _ in range(timeout):
                    await RisingEdge(dut.aclk)
                    if int(dut.m_axi_wvalid.value) == 1 and int(dut.m_axi_wlast.value) == 0:
                        break
                else:
                    raise TimeoutError(f"[{phase_name}] Never observed mid-burst C W beat (wlast==0)")

            elif phase_name == "phase5_during_DONE_handshake":
                # Wait until all 32 C write B responses have handshaked (DONE handshake window!)
                for _ in range(timeout):
                    await RisingEdge(dut.aclk)
                    if env.mon.b_resps >= VM:
                        break
                else:
                    raise TimeoutError(f"[{phase_name}] Never reached final C B response")

            # Assert asynchronous aresetn off-edge from both clocks and recover cleanly!
            await env.async_reset_recover(assert_delay_ps=skew_ps, hold_slow_cycles=6, deassert_skew_ps=617)
            env.mon.assert_clean()

            # Audit clean reset state of CSRs and IRQ immediately after recovery
            assert int(dut.irq.value) == 0, f"[{phase_name}] irq remained high after async reset!"
            assert await env.axil.read(CSR_ID) == EXP_ID
            assert await env.axil.read(CSR_CFG) == 0x2, f"[{phase_name}] CFG did not reset to 0x2"
            assert await env.axil.read(CSR_STATUS) == 0, f"[{phase_name}] STATUS not 0 after reset"
            assert await env.axil.read(CSR_IRQ_STATUS) == 0, f"[{phase_name}] IRQ_STATUS not 0 after reset"
            assert await env.axil.read(CSR_DMA_RD_BEATS) == 0, f"[{phase_name}] DMA_RD_BEATS not 0 after reset"
            assert await env.axil.read(CSR_DMA_WR_BEATS) == 0, f"[{phase_name}] DMA_WR_BEATS not 0 after reset"
            assert await env.axil.read(CSR_SCRATCH) == 0, f"[{phase_name}] SCRATCH not 0 after reset"

            # Execute a completely fresh, non-trivial recovery GEMM job with DIFFERENT shape & verify bit-exact!
            RM, RN, RK = 19, 13, 21
            A_rec = rng.integers(-128, 128, size=(RM, RK), dtype=np.int8)
            W_rec = rng.integers(-128, 128, size=(RK, RN), dtype=np.int8)
            b_rec = rng.integers(-10_000, 10_001, size=(RN,), dtype=np.int32)

            env.mem.clear_memory()
            res_rec, _ = await run_gemm_job_and_verify(
                env,
                A=A_rec, W=W_rec, bias=b_rec,
                a_addr=0x0005_0FF8, a_stride=roundup8(RK) + 8,
                w_addr=0x0006_1FF0, w_stride=roundup8(RN) + 8,
                bias_addr=0x0007_2FF8,
                c_addr=0x0008_3FF8, c_stride=roundup8(RN) + 8,
                rq_mult=0x0099_7755, rq_shift=27, rq_zp=-4,
                relu_en=True, pingpong_en=True,
                poison_seed=0x8200 + p_idx,
                label=f"recovery_after_{phase_name}",
            )
            assert res_rec.err == 0 and res_rec.done == 1
            cocotb.log.info(
                f"[T5 Mid-Flight Async Reset: {phase_name}] "
                f"clean reset + bit-exact {RM}x{RN}x{RK} recovery PASS (core_cyc={res_rec.perf_cycles})"
            )
    finally:
        env.stop()
