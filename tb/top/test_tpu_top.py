"""Full-system cocotb verification suite for tpu_top (Milestone M4).

Covers:
  - F34/F37/E1-E3 : Bit-exact GEMM vs NumPy golden across edge shapes, strides,
                    partial tiles, poisoned pads, and all N%8 tail WSTRB masks.
  - E10-E15       : All PPU single-rounding requantization & ReLU corner cases.
  - F38/E16       : Dual non-integer clocks (100/333 MHz + phase; 200/150 MHz + phase)
                    including -DCDC_JITTER builds.
  - F39/E7        : Heavy random AXI4 + AXI4-Lite backpressure on all 10 channels
                    with Core + CDC + AXI + Top SVA live (--assert).
  - F68/E17       : Controlled Ping-Pong MAC Utilization A/B measurement on full tpu_top.
  - E18           : CG_DISABLE=0 vs CG_DISABLE=1 bit-exact & cycle-exact equivalence.
  - F35/F36       : End-to-end 3-layer quantized INT8 Tiny-CNN inference (im2col Conv1 ->
                    MaxPool -> im2col Conv2 -> MaxPool -> FC) cross-checked against
                    NumPy golden, independent pure-Python integer reference, and
                    optional PyTorch integer path.
  - F13/F62/F63/  : CSR reset/WSTRB/unmapped SLVERR, config validation errors (zero AXI),
    E4/E5/E6/E8/    4KB boundary crossing & MAX_BURST splitting, RRESP=SLVERR &
    E9/E19-E24/E27  BRESP=DECERR continue-and-flag, IRQ mask/W1C, START ignored while
                    BUSY, D10 config snapshot isolation, back-to-back jobs, and mid-job
                    aresetn reset recovery.
"""

from __future__ import annotations

import os
import sys
from pathlib import Path
import numpy as np
import cocotb
from cocotb.triggers import RisingEdge, Timer
from cocotbext.axi import AxiResp

REPO_ROOT = Path(__file__).resolve().parents[2]
if str(REPO_ROOT) not in sys.path:
    sys.path.insert(0, str(REPO_ROOT))

from tb.golden.golden_model import ceil_div, gemm_requant  # noqa: E402
from tb.common import (
    TpuSystemEnv,
    REG_ID,
    REG_HWCFG,
    REG_CTRL,
    REG_CFG,
    REG_STATUS,
    REG_IRQ_EN,
    REG_IRQ_STATUS,
    REG_DIM_M,
    REG_DIM_N,
    REG_DIM_K,
    REG_A_ADDR,
    REG_A_STRIDE,
    REG_W_ADDR,
    REG_W_STRIDE,
    REG_BIAS_ADDR,
    REG_C_ADDR,
    REG_C_STRIDE,
    REG_RQ_MULT,
    REG_RQ_SHIFT,
    REG_RQ_ZP,
    REG_SCRATCH,
    ID_EXPECTED,
    HWCFG_EXPECTED,
    ERR_NONE,
    ERR_CFG,
    ERR_RD_RESP,
    ERR_WR_RESP,
    IRQ_DONE_BIT,
    IRQ_ERR_BIT,
    align_up,
    random_pause_gen,
    write_matrix_int8,
    write_bias_int32,
    fill_guard_region,
    read_matrix_c_and_check_guards,
    build_tiny_cnn_model,
    tiny_cnn_forward_numpy,
    tiny_cnn_forward_pure_int,
    tiny_cnn_forward_torch,
    run_tiny_cnn_on_tpu,
)


def _is_icarus() -> bool:
    return os.environ.get("SIM", "verilator").lower() == "icarus"


# =============================================================================
# 1. CSR Smoke, WSTRB, Unmapped SLVERR, Config Validation & IRQ (E3,E4,E19-E22)
# =============================================================================
@cocotb.test()
async def test_csr_smoke_and_validation(dut):
    env = TpuSystemEnv(dut, aclk_ns=10.0, core_clk_ns=3.003, core_phase_ns=1.37)
    await env.setup()

    # Reset values: ID, HWCFG, CFG, STATUS, SCRATCH
    assert await env.csr.read32(REG_ID) == ID_EXPECTED
    assert await env.csr.read32(REG_HWCFG) == HWCFG_EXPECTED
    assert await env.csr.read32(REG_CFG) == 0x2  # PINGPONG_EN=1 default
    st = await env.csr.read_status()
    assert st["raw"] == 0 and int(dut.irq.value) == 0

    # SCRATCH R/W + partial byte WSTRB (E20)
    await env.csr.write32(REG_SCRATCH, 0x1122_3344)
    assert await env.csr.read32(REG_SCRATCH) == 0x1122_3344
    resp = await env.axil.write(REG_SCRATCH, bytes([0xAA]))
    assert resp.resp == AxiResp.OKAY
    assert await env.csr.read32(REG_SCRATCH) == 0x1122_33AA
    resp = await env.axil.write(REG_SCRATCH + 2, bytes([0xBB]))
    assert resp.resp == AxiResp.OKAY
    assert await env.csr.read32(REG_SCRATCH) == 0x11BB_33AA

    # Unmapped CSR reads/writes -> SLVERR, RDATA=0 (E19)
    for bad_addr in (0x01C, 0x02C, 0x080, 0x800, 0xFFC):
        rdata = await env.csr.read32(bad_addr, expected_resp=AxiResp.SLVERR)
        assert rdata == 0, f"Unmapped read @0x{bad_addr:03x} returned non-zero 0x{rdata:08x}"
        await env.csr.write32(bad_addr, 0xDEAD_BEEF, expected_resp=AxiResp.SLVERR)

    # Config validation errors -> ERR_CODE=1, IRQ_STATUS.ERR=1, ZERO AXI4 traffic (F63, E3, E4)
    invalid_cases = [
        # (name, M, N, K, a_addr, a_str, w_addr, w_str, b_addr, c_addr, c_str)
        ("M=0", 0, 8, 8, 0x1000, 8, 0x2000, 8, 0x3000, 0x4000, 8),
        ("K=256_N=128_wgt_ovf_E3", 16, 128, 256, 0x1000, 256, 0x2000, 128, 0x3000, 0x4000, 128),
        ("unaligned_A_ADDR_E4", 8, 8, 8, 0x1004, 8, 0x2000, 8, 0x3000, 0x4000, 8),
        ("small_A_STRIDE_E4", 8, 8, 9, 0x1000, 8, 0x2000, 8, 0x3000, 0x4000, 8),
        ("K=257_act_ovf", 16, 8, 257, 0x1000, 264, 0x2000, 8, 0x3000, 0x4000, 8),
        ("N=129_out_ovf", 16, 129, 8, 0x1000, 8, 0x2000, 136, 0x3000, 0x4000, 136),
    ]
    env.ram.clear_logs()
    await env.csr.write32(REG_IRQ_EN, 0x0)  # mask IRQ initially (E22)
    for name, m, n, k, aa, astr, wa, wstr, ba, ca, cstr in invalid_cases:
        await env.csr.clear_irq(IRQ_DONE_BIT | IRQ_ERR_BIT)
        await env.csr.program_job(
            dim_m=m, dim_n=n, dim_k=k,
            a_addr=aa, a_stride=astr, w_addr=wa, w_stride=wstr,
            bias_addr=ba, c_addr=ca, c_stride=cstr,
            rq_mult=1, rq_shift=0, rq_zp=0,
        )
        await env.csr.start()
        for _ in range(8):
            await RisingEdge(dut.aclk)
        st = await env.csr.read_status()
        assert st["busy"] == 0, f"{name}: BUSY should stay 0"
        assert st["err"] == 1 and st["err_code"] == ERR_CFG, f"{name}: bad status {st}"
        irq_st = await env.csr.read32(REG_IRQ_STATUS)
        assert (irq_st & IRQ_ERR_BIT) != 0, f"{name}: IRQ_STATUS.ERR not set"
        assert int(dut.irq.value) == 0, f"{name}: irq pin must stay 0 when masked"

    # Zero AXI4 transactions across all invalid starts
    assert len(env.ram.read_if.burst_log) == 0, "AXI4 AR fired on invalid config!"
    assert len(env.ram.write_if.burst_log) == 0, "AXI4 AW fired on invalid config!"

    # Verify IRQ masking & W1C (E22)
    await env.csr.write32(REG_IRQ_EN, IRQ_ERR_BIT)
    await RisingEdge(dut.aclk)
    assert int(dut.irq.value) == 1, "irq pin did not assert after enabling ERR_IE"
    await env.csr.clear_irq(IRQ_ERR_BIT)
    await RisingEdge(dut.aclk)
    assert int(dut.irq.value) == 0, "irq pin did not deassert after W1C"


# =============================================================================
# 2. Edge Shapes, Strides, Partial Tiles & All N%8 WSTRB Tails (E1-E3)
# =============================================================================
@cocotb.test()
async def test_gemm_edge_shapes_and_wstrb_tails(dut):
    env = TpuSystemEnv(dut, aclk_ns=10.0, core_clk_ns=3.003, core_phase_ns=0.73)
    await env.setup()
    rng = np.random.default_rng(101)

    # Core edge shapes: E1 (1x1x1), 8x8x8, E2 (17x9x9), non-minimal strides,
    # and E3 capacity corners (32x8x256 full Act SRAM, 32x128x8 full Out halves)
    shapes = [
        (1, 1, 1, None, None, None, 1, 0, 0, False),
        (8, 8, 8, None, None, None, 2048, 12, -5, True),
        (17, 9, 9, 32, 32, 32, 4096, 13, 12, True),
        (19, 13, 21, 40, 24, 32, 3000, 14, -20, False),
    ]
    if not _is_icarus():
        # Include full-capacity E3 stress shapes on Verilator (very fast)
        shapes.extend([
            (32, 8, 256, None, None, None, 1024, 15, 0, False),
            (32, 128, 8, None, None, None, 2048, 11, -10, True),
        ])
    else:
        # Lighter multi-M-block capacity check for 4-state Icarus runtime
        shapes.append((18, 32, 32, None, None, None, 1024, 12, -4, True))

    for idx, (m, n, k, astr, wstr, cstr, mult, sh, zp, relu) in enumerate(shapes):
        A = rng.integers(-128, 128, size=(m, k), dtype=np.int8)
        W = rng.integers(-128, 128, size=(k, n), dtype=np.int8)
        bias = rng.integers(-20000, 20000, size=(n,), dtype=np.int32)
        _, st, perf = await env.run_gemm(
            A, W, bias,
            rq_mult=mult, rq_shift=sh, rq_zp=zp, relu_en=relu,
            a_stride=astr, w_stride=wstr, c_stride=cstr,
            poison_pad=True, check_golden=True, check_guards=True,
            use_irq=(idx % 2 == 0), rng=rng,
        )
        assert st["err"] == 0 and st["done"] == 1
        exp_rd = k * ceil_div(n, 8) + ceil_div(n, 2) + m * ceil_div(k, 8)
        exp_wr = m * ceil_div(n, 8)
        assert perf["dma_rd_beats"] == exp_rd, f"RD beats mismatch: {perf['dma_rd_beats']} != {exp_rd}"
        assert perf["dma_wr_beats"] == exp_wr, f"WR beats mismatch: {perf['dma_wr_beats']} != {exp_wr}"

    # Sweep EVERY N % 8 in 0..7 to verify every tail WSTRB mask (0xFF, 0x01..0x7F)
    for n_rem in range(8):
        n = 8 + n_rem if n_rem != 0 else 8
        m, k = 5, 11
        A = rng.integers(-64, 64, size=(m, k), dtype=np.int8)
        W = rng.integers(-64, 64, size=(k, n), dtype=np.int8)
        bias = rng.integers(-5000, 5000, size=(n,), dtype=np.int32)
        env.ram.clear_logs()
        _, st, _ = await env.run_gemm(
            A, W, bias,
            rq_mult=4096, rq_shift=13, rq_zp=0, relu_en=False,
            c_stride=align_up(n, 8) + 8,
            poison_pad=True, check_golden=True, check_guards=True, rng=rng,
        )
        assert st["err"] == 0
        expected_tail_strb = 0xFF if (n % 8 == 0) else ((1 << (n % 8)) - 1)
        last_wstrbs = [b[2][-1] for b in env.ram.write_if.burst_log]
        assert expected_tail_strb in last_wstrbs, (
            f"N={n}: expected tail WSTRB 0x{expected_tail_strb:02x} not seen in {last_wstrbs}"
        )


# =============================================================================
# 3. Requantization & ReLU Corner Cases (E10-E15)
# =============================================================================
@cocotb.test()
async def test_requant_and_relu_corners(dut):
    env = TpuSystemEnv(dut, aclk_ns=10.0, core_clk_ns=3.003, core_phase_ns=0.41)
    await env.setup()

    # E10: sh = 0 (no rounding, direct prod + zp clamp)
    A = np.array([[3, -4], [100, -100]], dtype=np.int8)
    W = np.array([[2, 1], [-1, 2]], dtype=np.int8)
    b = np.array([5, -3], dtype=np.int32)
    await env.run_gemm(A, W, b, rq_mult=1, rq_shift=0, rq_zp=0, relu_en=False)

    # E11: worst-case sh=63, mult=2^31-1, acc=-2^31 (no int64 overflow!)
    A_ext = np.array([[1], [-1], [0]], dtype=np.int8)
    W_ext = np.array([[1, -1]], dtype=np.int8)
    b_ext = np.array([-(1 << 31), (1 << 31) - 1], dtype=np.int32)
    await env.run_gemm(A_ext, W_ext, b_ext, rq_mult=(1 << 31) - 1, rq_shift=63, rq_zp=0, relu_en=False)

    # E12: mult = 0 -> C = clamp(zp)
    await env.run_gemm(A, W, b, rq_mult=0, rq_shift=10, rq_zp=17, relu_en=False)
    await env.run_gemm(A, W, b, rq_mult=0, rq_shift=10, rq_zp=-25, relu_en=True)

    # E13: ReLU floor zp = -128 vs zp = +10
    A_r = np.array([[10], [-10], [0], [1], [-1]], dtype=np.int8)
    W_r = np.array([[5, -5, 1, -1]], dtype=np.int8)
    b_r = np.array([0, 0, -20, 20], dtype=np.int32)
    await env.run_gemm(A_r, W_r, b_r, rq_mult=1, rq_shift=0, rq_zp=-128, relu_en=True)
    await env.run_gemm(A_r, W_r, b_r, rq_mult=1, rq_shift=0, rq_zp=10, relu_en=True)

    # E14 & E15: Saturation (+127/-128) and exact round-half-up (-5 -> -2, -3 -> -1, 3 -> 2, 5 -> 3)
    A_rnd = np.array([[1], [1], [1], [1], [1], [1], [1]], dtype=np.int8)
    W_rnd = np.array([[0, 0]], dtype=np.int8)
    # Test odd/even negative & positive half-way values with sh=1, mult=1
    for vals in [[-5, -4], [-3, 3], [4, 5], [-1000, 1000]]:
        b_rnd = np.array(vals, dtype=np.int32)
        C_hw, _, _ = await env.run_gemm(A_rnd[:2], W_rnd, b_rnd, rq_mult=1, rq_shift=1, rq_zp=0, relu_en=False)
        if vals == [-5, -4]:
            assert int(C_hw[0, 0]) == -2 and int(C_hw[0, 1]) == -2  # E15: -2.5 -> -2


# =============================================================================
# 4. 4KB Boundary Crossing & MAX_BURST Splitting (E5, E6)
# =============================================================================
@cocotb.test()
async def test_4kb_boundary_and_max_burst(dut):
    env = TpuSystemEnv(dut, aclk_ns=10.0, core_clk_ns=3.003, core_phase_ns=0.91)
    await env.setup()
    rng = np.random.default_rng(4096)

    # E5: A_ADDR = 0x10FF8 (KT=4 -> 1 word @0x10FF8 + 3 words @0x11000)
    #     W_ADDR = 0x20FF0 (NT=4 -> 2 words @0x20FF0 + 2 words @0x21000)
    #     BIAS   = 0x30FF8 (16 words -> 1 word @0x30FF8 + 15 words @0x31000)
    #     C_ADDR = 0x40FF8 (NT=4 -> 1 word @0x40FF8 + 3 words @0x41000)
    m, n, k = 4, 30, 29  # KT=4, NT=4, BIAS=15
    A = rng.integers(-60, 60, size=(m, k), dtype=np.int8)
    W = rng.integers(-60, 60, size=(k, n), dtype=np.int8)
    bias = rng.integers(-1000, 1000, size=(n,), dtype=np.int32)
    env.ram.clear_logs()
    _, st, _ = await env.run_gemm(
        A, W, bias,
        rq_mult=2048, rq_shift=12, rq_zp=-3, relu_en=True,
        a_addr=0x0001_0FF8, a_stride=32,
        w_addr=0x0002_0FF0, w_stride=32,
        bias_addr=0x0003_0FF8,
        c_addr=0x0004_0FF8, c_stride=32,
        check_golden=True, check_guards=True, rng=rng,
    )
    assert st["err"] == 0
    # Verify exact 4KB splits occurred in burst logs
    rd_bursts = env.ram.read_if.burst_log
    wr_bursts = [(a, l) for a, l, _ in env.ram.write_if.burst_log]
    assert (0x0001_0FF8, 1) in rd_bursts and (0x0001_1000, 3) in rd_bursts, (
        f"Expected A 4KB split (0x10FF8,1)+(0x11000,3), got {rd_bursts}"
    )
    assert (0x0004_0FF8, 1) in wr_bursts and (0x0004_1000, 3) in wr_bursts, (
        f"Expected C 4KB split (0x40FF8,1)+(0x41000,3), got {wr_bursts}"
    )

    # E6: Row of 32 words (K=256) with MAX_BURST=16 -> split into 2 bursts of 16
    m2, n2, k2 = 2, 8, 256
    A2 = rng.integers(-32, 32, size=(m2, k2), dtype=np.int8)
    W2 = rng.integers(-32, 32, size=(k2, n2), dtype=np.int8)
    b2 = rng.integers(-500, 500, size=(n2,), dtype=np.int32)
    env.ram.clear_logs()
    _, st2, _ = await env.run_gemm(
        A2, W2, b2,
        rq_mult=1024, rq_shift=13, rq_zp=0, relu_en=False,
        a_addr=0x0005_0000, w_addr=0x0006_0000, bias_addr=0x0007_0000, c_addr=0x0008_0000,
        check_golden=True, check_guards=True, rng=rng,
    )
    assert st2["err"] == 0
    assert (0x0005_0000, 16) in env.ram.read_if.burst_log
    assert (0x0005_0080, 16) in env.ram.read_if.burst_log


# =============================================================================
# 5. AXI4 RRESP=SLVERR & BRESP=DECERR Error Handling (F13, E8, E9)
# =============================================================================
@cocotb.test()
async def test_axi_error_handling(dut):
    env = TpuSystemEnv(dut, aclk_ns=10.0, core_clk_ns=3.003, core_phase_ns=0.55)
    await env.setup()
    rng = np.random.default_rng(808)

    m, n, k = 8, 8, 16
    A = rng.integers(-30, 30, size=(m, k), dtype=np.int8)
    W = rng.integers(-30, 30, size=(k, n), dtype=np.int8)
    bias = rng.integers(-200, 200, size=(n,), dtype=np.int32)

    # E8: Inject RRESP=SLVERR on W row 2 (+ second error on A row 0 -> first error kept)
    w_addr = 0x0002_0000
    a_addr = 0x0001_0000
    bad_w_addr = w_addr + 2 * 8
    env.ram.clear_errors()
    env.ram.read_if.error_addrs[bad_w_addr] = AxiResp.SLVERR
    env.ram.read_if.error_addrs[a_addr] = AxiResp.DECERR
    await env.csr.clear_irq(IRQ_DONE_BIT | IRQ_ERR_BIT)
    await env.csr.write32(REG_IRQ_EN, IRQ_DONE_BIT | IRQ_ERR_BIT)

    _, st_rd, perf_rd = await env.run_gemm(
        A, W, bias,
        rq_mult=2048, rq_shift=11, rq_zp=0, relu_en=False,
        a_addr=a_addr, w_addr=w_addr, bias_addr=0x0003_0000, c_addr=0x0004_0000,
        check_golden=True, check_guards=True, use_irq=False,
    )
    assert st_rd["busy"] == 0 and st_rd["done"] == 1
    assert st_rd["err"] == 1 and st_rd["err_code"] == ERR_RD_RESP
    assert st_rd["err_resp"] == int(AxiResp.SLVERR)
    assert perf_rd["err_addr"] == bad_w_addr, (
        f"Expected first ERR_ADDR=0x{bad_w_addr:08x}, got 0x{perf_rd['err_addr']:08x}"
    )
    irq_st = await env.csr.read32(REG_IRQ_STATUS)
    assert (irq_st & (IRQ_DONE_BIT | IRQ_ERR_BIT)) == (IRQ_DONE_BIT | IRQ_ERR_BIT)
    assert int(dut.irq.value) == 1

    # E9: Inject BRESP=DECERR on C row 3
    env.ram.clear_errors()
    c_addr = 0x0005_0000
    bad_c_addr = c_addr + 3 * 8
    env.ram.write_if.error_addrs[bad_c_addr] = AxiResp.DECERR
    await env.csr.clear_irq(IRQ_DONE_BIT | IRQ_ERR_BIT)

    _, st_wr, perf_wr = await env.run_gemm(
        A, W, bias,
        rq_mult=2048, rq_shift=11, rq_zp=0, relu_en=False,
        a_addr=a_addr, w_addr=w_addr, bias_addr=0x0003_0000, c_addr=c_addr,
        check_golden=True, check_guards=True, use_irq=False,
    )
    assert st_wr["busy"] == 0 and st_wr["done"] == 1
    assert st_wr["err"] == 1 and st_wr["err_code"] == ERR_WR_RESP
    assert st_wr["err_resp"] == int(AxiResp.DECERR)
    assert perf_wr["err_addr"] == bad_c_addr

    # Clean follow-up job clears sticky STATUS.ERR / ERR_CODE / ERR_ADDR
    env.ram.clear_errors()
    await env.csr.clear_irq(IRQ_DONE_BIT | IRQ_ERR_BIT)
    _, st_ok, perf_ok = await env.run_gemm(
        A, W, bias,
        rq_mult=2048, rq_shift=11, rq_zp=0, relu_en=False,
        a_addr=a_addr, w_addr=w_addr, bias_addr=0x0003_0000, c_addr=0x0006_0000,
        check_golden=True, check_guards=True, use_irq=True,
    )
    assert st_ok["err"] == 0 and st_ok["err_code"] == ERR_NONE and perf_ok["err_addr"] == 0


# =============================================================================
# 6. START While BUSY, Snapshot Isolation, Back-to-Back & Mid-Job Reset
#    (F62, D10, E23, E24, E27)
# =============================================================================
@cocotb.test()
async def test_busy_snapshot_back_to_back_and_reset(dut):
    env = TpuSystemEnv(dut, aclk_ns=10.0, core_clk_ns=3.003, core_phase_ns=1.05)
    await env.setup()
    rng = np.random.default_rng(6262)

    # Job 1: 32x16x32 with realistic read latency so it stays BUSY long enough to poke CSRs
    env.ram.set_latency(read_cycles=4, write_cycles=2)
    m1, n1, k1 = 32, 16, 32
    A1 = rng.integers(-64, 64, size=(m1, k1), dtype=np.int8)
    W1 = rng.integers(-64, 64, size=(k1, n1), dtype=np.int8)
    b1 = rng.integers(-500, 500, size=(n1,), dtype=np.int32)
    write_matrix_int8(env.ram, 0x0001_0000, 32, A1)
    write_matrix_int8(env.ram, 0x0002_0000, 16, W1)
    write_bias_int32(env.ram, 0x0003_0000, b1)
    fill_guard_region(env.ram, 0x0004_0000, 16, m1)

    await env.csr.program_job(
        dim_m=m1, dim_n=n1, dim_k=k1,
        a_addr=0x0001_0000, a_stride=32, w_addr=0x0002_0000, w_stride=16,
        bias_addr=0x0003_0000, c_addr=0x0004_0000, c_stride=16,
        rq_mult=2048, rq_shift=13, rq_zp=-4, relu_en=True,
    )
    await env.csr.start()

    # Wait a few cycles until core_busy_sync propagates, then overwrite CSRs & poke START
    seen_busy = False
    seen_core_busy = False
    for _ in range(40):
        st = await env.csr.read_status()
        if st["busy"] == 1:
            seen_busy = True
        if st["core_busy"] == 1:
            seen_core_busy = True
            break
    assert seen_busy, "STATUS.BUSY never observed high"
    assert seen_core_busy, "STATUS.CORE_BUSY never observed high via u_core_busy_sync"

    # Overwrite CSRs with Job 2 parameters while Job 1 is BUSY (D10 snapshot isolation)
    # and issue spurious START while BUSY (E23: must be ignored!)
    m2, n2, k2 = 9, 11, 13
    A2 = rng.integers(-64, 64, size=(m2, k2), dtype=np.int8)
    W2 = rng.integers(-64, 64, size=(k2, n2), dtype=np.int8)
    b2 = rng.integers(-500, 500, size=(n2,), dtype=np.int32)
    write_matrix_int8(env.ram, 0x0005_0000, 16, A2)
    write_matrix_int8(env.ram, 0x0006_0000, 16, W2)
    write_bias_int32(env.ram, 0x0007_0000, b2)
    fill_guard_region(env.ram, 0x0008_0000, 16, m2)

    await env.csr.program_job(
        dim_m=m2, dim_n=n2, dim_k=k2,
        a_addr=0x0005_0000, a_stride=16, w_addr=0x0006_0000, w_stride=16,
        bias_addr=0x0007_0000, c_addr=0x0008_0000, c_stride=16,
        rq_mult=3000, rq_shift=13, rq_zp=5, relu_en=False,
    )
    await env.csr.start()  # E23: ignored while BUSY!

    # Wait for Job 1 to complete and verify Job 1 output is 100% uncorrupted
    st1 = await env.csr.wait_done(dut.aclk)
    assert st1["busy"] == 0 and st1["done"] == 1 and st1["err"] == 0
    C1_hw = read_matrix_c_and_check_guards(env.ram, 0x0004_0000, 16, m1, n1)
    C1_ref = gemm_requant(A1, W1, b1, 2048, 13, -4, True)
    assert np.array_equal(C1_hw, C1_ref), "Job 1 corrupted by CSR writes while BUSY!"

    # Immediately launch Job 2 (CSRs already hold Job 2 config!) — E24 back-to-back
    await env.csr.start()
    st2 = await env.csr.wait_done(dut.aclk)
    assert st2["busy"] == 0 and st2["done"] == 1 and st2["err"] == 0
    C2_hw = read_matrix_c_and_check_guards(env.ram, 0x0008_0000, 16, m2, n2)
    C2_ref = gemm_requant(A2, W2, b2, 3000, 13, 5, False)
    assert np.array_equal(C2_hw, C2_ref), "Back-to-back Job 2 mismatch!"

    # E27: Mid-job asynchronous aresetn recovery
    await env.csr.program_job(
        dim_m=m1, dim_n=n1, dim_k=k1,
        a_addr=0x0001_0000, a_stride=32, w_addr=0x0002_0000, w_stride=16,
        bias_addr=0x0003_0000, c_addr=0x0004_0000, c_stride=16,
        rq_mult=2048, rq_shift=13, rq_zp=-4, relu_en=True,
    )
    await env.csr.start()
    for _ in range(25):
        await RisingEdge(dut.aclk)
    # Assert aresetn mid-flight!
    env.ram.set_latency(read_cycles=0, write_cycles=0)
    await env.reset(hold_bus_cycles=8, post_cycles=8)
    st_rst = await env.csr.read_status()
    assert st_rst["raw"] == 0 and int(dut.irq.value) == 0

    # Verify fresh job after mid-flight reset succeeds bit-exact
    await env.run_gemm(
        A2, W2, b2, rq_mult=3000, rq_shift=13, rq_zp=5, relu_en=False,
        check_golden=True, check_guards=True, use_irq=True,
    )


# =============================================================================
# 7. Dual Non-Integer Clocks: Bus Faster Than Core (200 MHz vs 150 MHz) (F38/E16)
# =============================================================================
@cocotb.test()
async def test_dual_clock_bus_faster_than_core(dut):
    env = TpuSystemEnv(dut, aclk_ns=5.0, core_clk_ns=6.667, core_phase_ns=2.11)
    await env.setup()
    rng = np.random.default_rng(200150)

    for m, n, k in [(1, 1, 1), (17, 9, 9), (32, 12, 24), (20, 16, 15)]:
        A = rng.integers(-100, 100, size=(m, k), dtype=np.int8)
        W = rng.integers(-100, 100, size=(k, n), dtype=np.int8)
        bias = rng.integers(-8000, 8000, size=(n,), dtype=np.int32)
        _, st, _ = await env.run_gemm(
            A, W, bias,
            rq_mult=3100, rq_shift=14, rq_zp=-7, relu_en=(m % 2 == 0),
            poison_pad=True, check_golden=True, check_guards=True,
            use_irq=True, rng=rng,
        )
        assert st["err"] == 0 and st["done"] == 1


# =============================================================================
# 8. Heavy Random AXI4 + AXI4-Lite Backpressure on All 10 Channels (F39/E7)
# =============================================================================
@cocotb.test()
async def test_heavy_random_backpressure_all_channels(dut):
    env = TpuSystemEnv(dut, aclk_ns=10.0, core_clk_ns=3.003, core_phase_ns=1.63)
    await env.setup()
    rng = np.random.default_rng(3939)

    env.set_backpressure(
        axi_ar_gen=random_pause_gen(11, 0.45, max_run=8),
        axi_r_gen=random_pause_gen(12, 0.45, max_run=6),
        axi_aw_gen=random_pause_gen(13, 0.45, max_run=8),
        axi_w_gen=random_pause_gen(14, 0.45, max_run=6),
        axi_b_gen=random_pause_gen(15, 0.45, max_run=8),
        axil_aw_gen=random_pause_gen(21, 0.40, max_run=5),
        axil_w_gen=random_pause_gen(22, 0.40, max_run=5),
        axil_b_gen=random_pause_gen(23, 0.40, max_run=5),
        axil_ar_gen=random_pause_gen(24, 0.40, max_run=5),
        axil_r_gen=random_pause_gen(25, 0.40, max_run=5),
    )

    for idx, (m, n, k) in enumerate([(17, 9, 9), (25, 13, 27), (35, 16, 17)]):
        A = rng.integers(-128, 128, size=(m, k), dtype=np.int8)
        W = rng.integers(-128, 128, size=(k, n), dtype=np.int8)
        bias = rng.integers(-10000, 10000, size=(n,), dtype=np.int32)
        _, st, _ = await env.run_gemm(
            A, W, bias,
            rq_mult=2500, rq_shift=14, rq_zp=3, relu_en=(idx % 2 == 1),
            a_addr=0x0001_0FF8 if idx == 0 else 0x0001_0000,
            c_addr=0x0008_0FF8 if idx == 0 else 0x0008_0000,
            poison_pad=True, check_golden=True, check_guards=True,
            use_irq=True, rng=rng, timeout_cycles=400000,
        )
        assert st["err"] == 0 and st["done"] == 1

    env.clear_backpressure()


# =============================================================================
# 9. Ping-Pong MAC Utilization A/B Measurement on Full tpu_top (F68/E17)
# =============================================================================
@cocotb.test()
async def test_pingpong_mac_utilization_ab(dut):
    # Realistic dual-clock system: 100 MHz AXI bus, 333 MHz core, 4-cycle DRAM latency
    env = TpuSystemEnv(
        dut,
        aclk_ns=10.0,
        core_clk_ns=3.003,
        core_phase_ns=0.89,
        read_latency_cycles=4,
        write_latency_cycles=2,
    )
    await env.setup()
    rng = np.random.default_rng(6817)

    workloads = [
        ("64x16x32", 64, 16, 32),
        ("64x8x64", 64, 8, 64),
    ]
    for label, m, n, k in workloads:
        A = rng.integers(-80, 80, size=(m, k), dtype=np.int8)
        W = rng.integers(-80, 80, size=(k, n), dtype=np.int8)
        bias = rng.integers(-2000, 2000, size=(n,), dtype=np.int32)

        C_off, st_off, perf_off = await env.run_gemm(
            A, W, bias,
            rq_mult=2048, rq_shift=13, rq_zp=-4, relu_en=True,
            pingpong_en=False, check_golden=True, check_guards=True, rng=rng,
        )
        C_on, st_on, perf_on = await env.run_gemm(
            A, W, bias,
            rq_mult=2048, rq_shift=13, rq_zp=-4, relu_en=True,
            pingpong_en=True, check_golden=True, check_guards=True, rng=rng,
        )
        assert st_off["err"] == 0 and st_on["err"] == 0
        assert np.array_equal(C_off, C_on), f"{label}: PINGPONG_EN=0 vs 1 output mismatch!"

        util_off = perf_off["mac_util"] * 100.0
        util_on = perf_on["mac_util"] * 100.0
        speedup = perf_off["perf_cycles"] / perf_on["perf_cycles"]
        bus_speedup = perf_off["perf_bus_cycles"] / perf_on["perf_bus_cycles"]

        cocotb.log.info(
            f"[PINGPONG-AB {label}] "
            f"OFF: core_cyc={perf_off['perf_cycles']} active={perf_off['perf_active']} "
            f"stall={perf_off['perf_stall']} util={util_off:.2f}% bus_cyc={perf_off['perf_bus_cycles']} | "
            f"ON: core_cyc={perf_on['perf_cycles']} active={perf_on['perf_active']} "
            f"stall={perf_on['perf_stall']} util={util_on:.2f}% bus_cyc={perf_on['perf_bus_cycles']} | "
            f"core_speedup={speedup:.3f}x bus_speedup={bus_speedup:.3f}x"
        )

        assert perf_on["perf_active"] == perf_off["perf_active"], "Active MAC cycles must match"
        assert perf_on["perf_cycles"] < perf_off["perf_cycles"], (
            f"{label}: expected lower core cycles with ping-pong ON"
        )
        assert perf_on["perf_stall"] < perf_off["perf_stall"], (
            f"{label}: expected lower stall cycles with ping-pong ON"
        )
        assert perf_on["mac_util"] > perf_off["mac_util"], (
            f"{label}: expected higher MAC utilization with ping-pong ON"
        )
        assert perf_on["perf_bus_cycles"] < perf_off["perf_bus_cycles"], (
            f"{label}: expected lower bus cycles with ping-pong ON"
        )


@cocotb.test()
async def test_pingpong_mac_utilization_balanced_200_400(dut):
    # Synthesis target clock ratio: aclk = 200 MHz (5.0 ns), core_clk = 400 MHz (2.5 ns),
    # realistic 4-cycle DRAM read latency (20 ns), multi-M-block compute/DMA balanced workloads.
    env = TpuSystemEnv(
        dut,
        aclk_ns=5.0,
        core_clk_ns=2.5,
        core_phase_ns=0.63,
        read_latency_cycles=4,
        write_latency_cycles=2,
    )
    await env.setup()
    rng = np.random.default_rng(200400)

    workloads = [
        ("96x32x16@200/400MHz", 96, 32, 16),
        ("64x32x32@200/400MHz", 64, 32, 32),
        ("64x16x64@200/400MHz", 64, 16, 64),
    ]
    for label, m, n, k in workloads:
        A = rng.integers(-80, 80, size=(m, k), dtype=np.int8)
        W = rng.integers(-80, 80, size=(k, n), dtype=np.int8)
        bias = rng.integers(-2000, 2000, size=(n,), dtype=np.int32)

        C_off, st_off, perf_off = await env.run_gemm(
            A, W, bias,
            rq_mult=2048, rq_shift=13, rq_zp=-4, relu_en=True,
            pingpong_en=False, check_golden=True, check_guards=True, rng=rng,
        )
        C_on, st_on, perf_on = await env.run_gemm(
            A, W, bias,
            rq_mult=2048, rq_shift=13, rq_zp=-4, relu_en=True,
            pingpong_en=True, check_golden=True, check_guards=True, rng=rng,
        )
        assert st_off["err"] == 0 and st_on["err"] == 0
        assert np.array_equal(C_off, C_on), f"{label}: PINGPONG_EN=0 vs 1 output mismatch!"

        util_off = perf_off["mac_util"] * 100.0
        util_on = perf_on["mac_util"] * 100.0
        speedup = perf_off["perf_cycles"] / perf_on["perf_cycles"]
        bus_speedup = perf_off["perf_bus_cycles"] / perf_on["perf_bus_cycles"]

        cocotb.log.info(
            f"[PINGPONG-AB {label}] "
            f"OFF: core_cyc={perf_off['perf_cycles']} active={perf_off['perf_active']} "
            f"stall={perf_off['perf_stall']} util={util_off:.2f}% bus_cyc={perf_off['perf_bus_cycles']} | "
            f"ON: core_cyc={perf_on['perf_cycles']} active={perf_on['perf_active']} "
            f"stall={perf_on['perf_stall']} util={util_on:.2f}% bus_cyc={perf_on['perf_bus_cycles']} | "
            f"core_speedup={speedup:.3f}x bus_speedup={bus_speedup:.3f}x"
        )

        assert perf_on["perf_active"] == perf_off["perf_active"]
        assert perf_on["perf_cycles"] < perf_off["perf_cycles"]
        assert perf_on["perf_stall"] < perf_off["perf_stall"]
        assert perf_on["mac_util"] > perf_off["mac_util"]
        assert perf_on["perf_bus_cycles"] < perf_off["perf_bus_cycles"]


# =============================================================================
# 10. CG_DISABLE=0 vs CG_DISABLE=1 Equivalence (E18)
# =============================================================================
@cocotb.test()
async def test_cg_disable_equivalence(dut):
    # Phase-locked integer clock ratio (100 MHz bus / 400 MHz core = 4:1) eliminates
    # asynchronous CDC phase beat between back-to-back runs so perf counters match
    # to the exact cycle, verifying CG_DISABLE=0 vs 1 is functionally & timing invisible.
    env = TpuSystemEnv(dut, aclk_ns=10.0, core_clk_ns=2.5, core_phase_ns=0.0)
    await env.setup()
    rng = np.random.default_rng(1818)

    # Test both partial-N (exercises per-column ICG gating) and full-N shapes
    for m, n, k in [(19, 5, 13), (24, 16, 24)]:
        A = rng.integers(-90, 90, size=(m, k), dtype=np.int8)
        W = rng.integers(-90, 90, size=(k, n), dtype=np.int8)
        bias = rng.integers(-3000, 3000, size=(n,), dtype=np.int32)

        await env.reset()
        C_cg_on, _, perf_cg_on = await env.run_gemm(
            A, W, bias,
            rq_mult=2048, rq_shift=13, rq_zp=-2, relu_en=True,
            cg_disable=False, check_golden=True, check_guards=True,
        )
        await env.reset()
        C_cg_off, _, perf_cg_off = await env.run_gemm(
            A, W, bias,
            rq_mult=2048, rq_shift=13, rq_zp=-2, relu_en=True,
            cg_disable=True, check_golden=True, check_guards=True,
        )
        assert np.array_equal(C_cg_on, C_cg_off), f"CG_DISABLE mismatch for ({m},{n},{k})"
        assert perf_cg_on["perf_active"] == perf_cg_off["perf_active"]
        assert perf_cg_on["perf_cycles"] == perf_cg_off["perf_cycles"]
        assert perf_cg_on["perf_stall"] == perf_cg_off["perf_stall"]
        assert perf_cg_on["perf_bus_cycles"] == perf_cg_off["perf_bus_cycles"]


# =============================================================================
# 11. End-to-End Quantized INT8 Tiny-CNN Inference Demo (F35, F36)
# =============================================================================
@cocotb.test()
async def test_tiny_cnn_end_to_end(dut):
    env = TpuSystemEnv(dut, aclk_ns=10.0, core_clk_ns=3.003, core_phase_ns=1.21)
    await env.setup()

    rng = np.random.default_rng(3636)
    model = build_tiny_cnn_model(seed=2026)
    x_img = rng.integers(-64, 64, size=(4, 10, 10), dtype=np.int8)

    # Golden references: NumPy im2col + independent pure-Python integer + optional PyTorch
    ref_np = tiny_cnn_forward_numpy(x_img, model)
    ref_int = tiny_cnn_forward_pure_int(x_img, model)
    ref_torch = tiny_cnn_forward_torch(x_img, model)

    for key in ("conv1", "pool1", "conv2", "pool2", "logits"):
        assert np.array_equal(ref_np[key], ref_int[key]), f"NumPy vs Pure-Int mismatch on {key}"
        if ref_torch is not None:
            assert np.array_equal(ref_np[key], ref_torch[key]), f"NumPy vs Torch mismatch on {key}"

    # Run full 3-layer Tiny-CNN on tpu_top over AXI4-Lite + AXI4 DRAM
    hw_out, stats = await run_tiny_cnn_on_tpu(env, x_img, model, pingpong_en=True, cg_disable=False)

    for key in ("conv1", "pool1", "conv2", "pool2", "logits"):
        assert np.array_equal(hw_out[key], ref_np[key]), f"tpu_top vs NumPy mismatch on {key}"
        assert np.array_equal(hw_out[key], ref_int[key]), f"tpu_top vs Pure-Int mismatch on {key}"

    pred_hw = int(np.argmax(hw_out["logits"][0]))
    pred_ref = int(np.argmax(ref_int["logits"][0]))
    assert pred_hw == pred_ref

    total_core_cyc = sum(s["perf_cycles"] for s in stats)
    total_bus_cyc = sum(s["perf_bus_cycles"] for s in stats)
    cocotb.log.info(
        f"[TINY-CNN] Bit-exact PASS across all 3 layers (torch_checked={ref_torch is not None}) | "
        f"logits={hw_out['logits'][0].tolist()} pred_class={pred_hw} | "
        f"total_core_cycles={total_core_cyc} total_bus_cycles={total_bus_cyc}"
    )
    for s in stats:
        cocotb.log.info(
            f"[TINY-CNN LAYER] {s['layer']} shape={s['shape']} "
            f"core_cyc={s['perf_cycles']} active={s['perf_active']} stall={s['perf_stall']} "
            f"util={s['mac_util']*100:.2f}% bus_cyc={s['perf_bus_cycles']} "
            f"rd_beats={s['dma_rd_beats']} wr_beats={s['dma_wr_beats']}"
        )
