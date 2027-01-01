"""Tier 1 — Contract & CSR Opaque-Box Compliance Suite (tpu_top).

Verifies strictly through external top-level pins:
  1. Complete reset-state audit of EVERY register 0x000..0x07C, ID, HWCFG bitfields,
     RO write immunity, and reserved-bit RAZ/WI masking.
  2. All unmapped CSR holes (0x01C, 0x02C, 0x04C, 0x05C) and out-of-range offsets
     (0x080..0xFFC) return SLVERR + RDATA=0 on read and SLVERR + no side-effects on write.
  3. Full byte-granularity WSTRB matrix (0x1,0x2,0x4,0x8,0x3,0xC,0x5,0xA,0x0,0xF)
     on RW registers, CTRL.START byte-0 gating, and RW1C IRQ_STATUS + IRQ_EN masking.
  4. AXI4-Lite AW-before-W (1..5 cycles), W-before-AW (1..5 cycles), simultaneous AW+W,
     with deterministic & randomized BREADY/RREADY stalls.
  5. Comprehensive START config validation negative matrix (25+ illegal cases) asserting
     ERR_CODE=1, IRQ_STATUS.ERR=1, BUSY=0, and STRICTLY ZERO m_axi_arvalid/awvalid pulses.
"""

from __future__ import annotations

import random
import numpy as np
import cocotb
from cocotb.triggers import RisingEdge

from tests.e2e.axi_bfm import (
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
    CSR_DMA_RD_BEATS,
    CSR_DMA_WR_BEATS,
    CSR_ERR_ADDR,
    CSR_HWCFG,
    CSR_ID,
    CSR_IRQ_EN,
    CSR_IRQ_STATUS,
    CSR_PERF_ACTIVE,
    CSR_PERF_BUS_CYCLES,
    CSR_PERF_CYCLES,
    CSR_PERF_STALL,
    CSR_RQ_MULT,
    CSR_RQ_SHIFT,
    CSR_RQ_ZP,
    CSR_SCRATCH,
    CSR_STATUS,
    CSR_W_ADDR,
    CSR_W_STRIDE,
    ERR_CFG,
    EXP_HWCFG,
    EXP_ID,
    IRQ_DONE,
    IRQ_ERR,
    RESP_OKAY,
    RESP_SLVERR,
    STATUS_BUSY,
    STATUS_ERR,
)
from tests.e2e.harness import TpuOpaqueEnv, program_job_csrs, run_gemm_job_and_verify
from tests.e2e.oracle import validate_cfg_spec


MAPPED_RESET_TABLE = {
    CSR_ID: EXP_ID,
    CSR_HWCFG: EXP_HWCFG,
    CSR_CTRL: 0x0000_0000,
    CSR_CFG: 0x0000_0002,
    CSR_STATUS: 0x0000_0000,
    CSR_IRQ_EN: 0x0000_0000,
    CSR_IRQ_STATUS: 0x0000_0000,
    CSR_DIM_M: 0x0000_0000,
    CSR_DIM_N: 0x0000_0000,
    CSR_DIM_K: 0x0000_0000,
    CSR_A_ADDR: 0x0000_0000,
    CSR_A_STRIDE: 0x0000_0000,
    CSR_W_ADDR: 0x0000_0000,
    CSR_W_STRIDE: 0x0000_0000,
    CSR_BIAS_ADDR: 0x0000_0000,
    CSR_C_ADDR: 0x0000_0000,
    CSR_C_STRIDE: 0x0000_0000,
    CSR_RQ_MULT: 0x0000_0000,
    CSR_RQ_SHIFT: 0x0000_0000,
    CSR_RQ_ZP: 0x0000_0000,
    CSR_PERF_CYCLES: 0x0000_0000,
    CSR_PERF_ACTIVE: 0x0000_0000,
    CSR_PERF_STALL: 0x0000_0000,
    CSR_PERF_BUS_CYCLES: 0x0000_0000,
    CSR_ERR_ADDR: 0x0000_0000,
    CSR_DMA_RD_BEATS: 0x0000_0000,
    CSR_DMA_WR_BEATS: 0x0000_0000,
    CSR_SCRATCH: 0x0000_0000,
}

RO_REGS = (
    CSR_ID,
    CSR_HWCFG,
    CSR_STATUS,
    CSR_PERF_CYCLES,
    CSR_PERF_ACTIVE,
    CSR_PERF_STALL,
    CSR_PERF_BUS_CYCLES,
    CSR_ERR_ADDR,
    CSR_DMA_RD_BEATS,
    CSR_DMA_WR_BEATS,
)

UNMAPPED_HOLES = (0x01C, 0x02C, 0x04C, 0x05C)


@cocotb.test()
async def test_t1_reset_state_and_ro_mask_audit(dut) -> None:
    """Audit reset value of EVERY word in 0x000..0x07C, HWCFG fields, RO immunity, and RAZ/WI masks."""
    env = TpuOpaqueEnv(dut)
    await env.start()
    try:
        assert int(dut.irq.value) == 0, "irq must be 0 after reset"

        # Walk EVERY 4-byte aligned address in 0x000..0x07C
        for off in range(0x000, 0x080, 4):
            rdata, rresp = await env.axil.read_raw(off)
            if off in MAPPED_RESET_TABLE:
                assert rresp == RESP_OKAY, f"Mapped CSR 0x{off:03X} returned RRESP={rresp}"
                exp = MAPPED_RESET_TABLE[off]
                assert rdata == exp, f"Reset mismatch at 0x{off:03X}: got 0x{rdata:08X}, exp 0x{exp:08X}"
            else:
                assert off in UNMAPPED_HOLES, f"Unexpected unmapped offset 0x{off:03X}"
                assert rresp == RESP_SLVERR, f"Hole 0x{off:03X} expected SLVERR, got {rresp}"
                assert rdata == 0, f"Hole 0x{off:03X} expected RDATA=0, got 0x{rdata:08X}"

        # Exact HWCFG bitfield verification (docs/spec.md Section 4)
        hwcfg = await env.axil.read(CSR_HWCFG)
        assert (hwcfg & 0xFF) == 8, f"HWCFG.ARRAY_DIM={(hwcfg & 0xFF)} != 8"
        assert ((hwcfg >> 8) & 0xFF) == 16, f"HWCFG.ACC_ROWS={((hwcfg >> 8) & 0xFF)} != 16"
        assert ((hwcfg >> 16) & 0xF) == 9, f"HWCFG.log2(ACT)={((hwcfg >> 16) & 0xF)} != 9"
        assert ((hwcfg >> 20) & 0xF) == 9, f"HWCFG.log2(WGT)={((hwcfg >> 20) & 0xF)} != 9"
        assert ((hwcfg >> 24) & 0xF) == 9, f"HWCFG.log2(OUT)={((hwcfg >> 24) & 0xF)} != 9"
        assert ((hwcfg >> 28) & 0xF) == 5, f"HWCFG.log2(FIFO)={((hwcfg >> 28) & 0xF)} != 5"

        # RO registers ignore writes (return OKAY, retain value)
        for off in RO_REGS:
            before = await env.axil.read(off)
            await env.axil.write(off, 0xFFFF_FFFF, expect_resp=RESP_OKAY)
            after = await env.axil.read(off)
            assert after == before, f"RO register 0x{off:03X} mutated: 0x{before:08X} -> 0x{after:08X}"

        # Sub-word RW register field masking (upper reserved bits RAZ/WI)
        field_masks = [
            (CSR_CFG, 0x0000_0007),
            (CSR_IRQ_EN, 0x0000_0003),
            (CSR_DIM_M, 0x0000_FFFF),
            (CSR_DIM_N, 0x0000_FFFF),
            (CSR_DIM_K, 0x0000_FFFF),
            (CSR_RQ_MULT, 0x7FFF_FFFF),
            (CSR_RQ_SHIFT, 0x0000_003F),
            (CSR_RQ_ZP, 0x0000_00FF),
        ]
        for off, mask in field_masks:
            await env.axil.write(off, 0xFFFF_FFFF)
            got = await env.axil.read(off)
            assert got == mask, f"Mask mismatch @ 0x{off:03X}: got 0x{got:08X}, exp 0x{mask:08X}"

        # CTRL is WO/RAZ (writing bit 0=0 should not start anything and read back 0)
        await env.axil.write(CSR_CTRL, 0xFFFF_FFFE)
        assert await env.axil.read(CSR_CTRL) == 0, "CTRL must read as zero (RAZ)"
        assert env.mon.any_arvalid_pulse is False and env.mon.any_awvalid_pulse is False
        env.mon.assert_clean()
    finally:
        env.stop()


@cocotb.test()
async def test_t1_unmapped_holes_slverr(dut) -> None:
    """Every unmapped hole and out-of-range offset returns SLVERR + RDATA=0 and causes zero side-effects."""
    env = TpuOpaqueEnv(dut)
    await env.start()
    try:
        # Seed neighboring mapped registers with unique canary values
        canaries = {
            CSR_IRQ_EN: 0x0000_0001,
            CSR_DIM_M: 0x0000_1234,
            CSR_DIM_K: 0x0000_5678,
            CSR_A_ADDR: 0xCAFE_BAB8,
            CSR_C_STRIDE: 0x0000_0400,
            CSR_RQ_MULT: 0x1357_9BDF,
            CSR_RQ_ZP: 0x0000_00A5,
            CSR_SCRATCH: 0xDECA_FBAD,
        }
        for reg, val in canaries.items():
            await env.axil.write(reg, val)

        unmapped_addrs = [
            0x01C, 0x02C, 0x04C, 0x05C,  # internal holes
            0x01D, 0x02E, 0x04F, 0x05D,  # non-word-aligned aliases of holes
            0x080, 0x084, 0x088, 0x0FC,  # immediately above SCRATCH
            0x100, 0x200, 0x400, 0x7FC,
            0x800, 0xC00, 0xFF8, 0xFFC, 0xFFF,
        ]
        for addr in unmapped_addrs:
            rdata, rresp = await env.axil.read_raw(addr)
            assert rresp == RESP_SLVERR, f"Read @ unmapped 0x{addr:03X}: exp SLVERR, got {rresp}"
            assert rdata == 0, f"Read @ unmapped 0x{addr:03X}: exp RDATA=0, got 0x{rdata:08X}"

            bresp = await env.axil.write_raw(addr, 0xDEAD_BEEF, wstrb=0xF)
            assert bresp == RESP_SLVERR, f"Write @ unmapped 0x{addr:03X}: exp SLVERR, got {bresp}"

        # Confirm zero side-effects on any neighboring mapped register
        for reg, exp in canaries.items():
            got = await env.axil.read(reg)
            assert got == exp, f"Side-effect on CSR 0x{reg:03X}: got 0x{got:08X}, exp 0x{exp:08X}"

        assert env.mon.any_arvalid_pulse is False and env.mon.any_awvalid_pulse is False
        env.mon.assert_clean()
    finally:
        env.stop()


@cocotb.test()
async def test_t1_wstrb_byte_granularity_and_irq_w1c(dut) -> None:
    """Verify full WSTRB matrix on RW regs, CTRL.START byte-0 gating, and W1C IRQ_STATUS + IRQ_EN."""
    env = TpuOpaqueEnv(dut)
    await env.start()
    try:
        strb_patterns = [0x1, 0x2, 0x4, 0x8, 0x3, 0xC, 0x5, 0xA, 0x0, 0xF]

        # Test all byte-granularity WSTRB patterns on 32-bit RW registers
        for reg in (CSR_SCRATCH, CSR_A_ADDR, CSR_W_ADDR, CSR_C_ADDR):
            cur = 0x1122_3344
            await env.axil.write(reg, cur, wstrb=0xF)
            assert await env.axil.read(reg) == cur

            for idx, strb in enumerate(strb_patterns):
                wval = ((0xA0 + idx) << 24) | ((0xB0 + idx) << 16) | ((0xC0 + idx) << 8) | (0xD0 + idx)
                await env.axil.write(reg, wval, wstrb=strb)
                for b in range(4):
                    if (strb >> b) & 1:
                        cur = (cur & ~(0xFF << (8 * b))) | (wval & (0xFF << (8 * b)))
                got = await env.axil.read(reg)
                assert got == cur, (
                    f"WSTRB=0x{strb:X} mismatch on 0x{reg:03X}: got 0x{got:08X}, exp 0x{cur:08X}"
                )

        # Test partial WSTRB on 16-bit DIM_M and 31-bit RQ_MULT
        await env.axil.write(CSR_DIM_M, 0x0000_1234, wstrb=0xF)
        await env.axil.write(CSR_DIM_M, 0xABCD_EF56, wstrb=0x1)
        assert await env.axil.read(CSR_DIM_M) == 0x0000_1256
        await env.axil.write(CSR_DIM_M, 0xABCD_7899, wstrb=0x2)
        assert await env.axil.read(CSR_DIM_M) == 0x0000_7856
        await env.axil.write(CSR_DIM_M, 0xFFFF_FFFF, wstrb=0xC)  # upper bytes unimplemented
        assert await env.axil.read(CSR_DIM_M) == 0x0000_7856

        await env.axil.write(CSR_RQ_MULT, 0x1122_3344, wstrb=0xF)
        await env.axil.write(CSR_RQ_MULT, 0xFF00_0000, wstrb=0x8)  # bit 31 must stay 0!
        assert await env.axil.read(CSR_RQ_MULT) == 0x7F22_3344

        # CTRL.START with wstrb[0]==0 must NOT trigger validation/start even when DIM_M=0
        await env.axil.write(CSR_DIM_M, 0)
        await env.axil.write(CSR_IRQ_EN, 0)
        await env.axil.write(CSR_CTRL, 0xFFFF_FFFF, wstrb=0xE)
        for _ in range(5):
            await RisingEdge(dut.aclk)
        assert (await env.axil.read(CSR_STATUS) & STATUS_ERR) == 0, "CTRL.START fired despite wstrb[0]==0!"
        assert await env.axil.read(CSR_IRQ_STATUS) == 0

        # Now trigger IRQ_STATUS.ERR=1 via legal wstrb[0]=1 on illegal config (M=0), with IRQ_EN=0 (E22)
        await env.axil.write(CSR_CTRL, 0x0000_0001, wstrb=0x1)
        await RisingEdge(dut.aclk)
        assert (await env.axil.read(CSR_IRQ_STATUS)) == IRQ_ERR
        assert int(dut.irq.value) == 0, "irq must remain 0 when IRQ_EN==0!"

        # Enabling IRQ_EN.ERR_IE raises level-high irq immediately
        await env.axil.write(CSR_IRQ_EN, IRQ_ERR)
        await RisingEdge(dut.aclk)
        assert int(dut.irq.value) == 1, "irq must assert when IRQ_STATUS & IRQ_EN != 0!"

        # W1C on IRQ_STATUS with wstrb[0]==0 must NOT clear ERR
        for strb in (0x0, 0x2, 0x4, 0x8, 0xC, 0xA, 0xE):
            await env.axil.write(CSR_IRQ_STATUS, 0xFFFF_FFFF, wstrb=strb)
            await RisingEdge(dut.aclk)
            assert (await env.axil.read(CSR_IRQ_STATUS)) == IRQ_ERR, (
                f"IRQ_STATUS cleared unexpectedly with WSTRB=0x{strb:X}"
            )
            assert int(dut.irq.value) == 1

        # W1C writing bit 0 only (DONE) must NOT clear bit 1 (ERR)
        await env.axil.write(CSR_IRQ_STATUS, IRQ_DONE, wstrb=0x1)
        await RisingEdge(dut.aclk)
        assert (await env.axil.read(CSR_IRQ_STATUS)) == IRQ_ERR
        assert int(dut.irq.value) == 1

        # W1C writing bit 1 (ERR) with wstrb[0]==1 clears ERR and drops irq
        for strb in (0x1,):
            await env.axil.write(CSR_IRQ_STATUS, IRQ_ERR, wstrb=strb)
        await RisingEdge(dut.aclk)
        assert (await env.axil.read(CSR_IRQ_STATUS)) == 0
        assert int(dut.irq.value) == 0, "irq failed to drop after W1C clear"

        env.mon.assert_clean()
    finally:
        env.stop()


@cocotb.test()
async def test_t1_axil_aw_w_ordering_and_stalls(dut) -> None:
    """Exercise AW-before-W (1..5 cyc), W-before-AW (1..5 cyc), simultaneous, and BREADY/RREADY stalls."""
    env = TpuOpaqueEnv(dut)
    await env.start()
    try:
        rng = random.Random(0xA11E_0001)
        test_regs = [CSR_SCRATCH, CSR_A_ADDR, CSR_W_ADDR, CSR_BIAS_ADDR, CSR_C_ADDR]
        shadow = {r: 0 for r in test_regs}

        # Deterministic skew sweep: 1..5 cycles in BOTH directions + simultaneous
        for skew in range(1, 6):
            for mode in ("aw_first", "w_first", "simultaneous"):
                reg = test_regs[(skew + (0 if mode == "aw_first" else 1 if mode == "w_first" else 2)) % len(test_regs)]
                val = rng.getrandbits(32)
                b_stall = rng.randint(0, 6)
                r_stall = rng.randint(0, 6)
                await env.axil.write(
                    reg,
                    val,
                    wstrb=0xF,
                    mode=mode,
                    skew_cycles=skew if mode != "simultaneous" else 0,
                    bready_delay=b_stall,
                )
                shadow[reg] = val
                got = await env.axil.read(reg, rready_delay=r_stall)
                assert got == val, f"Mismatch mode={mode} skew={skew}: got 0x{got:08X}, exp 0x{val:08X}"

        # Randomized burst of 40 mixed ordering/strobe/stall transactions incl. SLVERR
        for i in range(40):
            mode = rng.choice(["aw_first", "w_first", "simultaneous"])
            skew = rng.randint(1, 5) if mode != "simultaneous" else 0
            b_stall = rng.randint(0, 5)
            r_stall = rng.randint(0, 5)
            if i % 7 == 0:
                # Unmapped SLVERR with skew and BREADY/RREADY stalls
                hole = rng.choice([0x01C, 0x02C, 0x04C, 0x05C, 0x080, 0xFFC])
                bresp = await env.axil.write_raw(
                    hole, 0x5555_AAAA, wstrb=0xF, mode=mode, skew_cycles=skew, bready_delay=b_stall
                )
                assert bresp == RESP_SLVERR
                rdata, rresp = await env.axil.read_raw(hole, rready_delay=r_stall)
                assert rresp == RESP_SLVERR and rdata == 0
            else:
                reg = rng.choice(test_regs)
                val = rng.getrandbits(32)
                strb = rng.choice([0x1, 0x2, 0x4, 0x8, 0x3, 0xC, 0x5, 0xA, 0xF])
                await env.axil.write(
                    reg, val, wstrb=strb, mode=mode, skew_cycles=skew, bready_delay=b_stall
                )
                cur = shadow[reg]
                for b in range(4):
                    if (strb >> b) & 1:
                        cur = (cur & ~(0xFF << (8 * b))) | (val & (0xFF << (8 * b)))
                shadow[reg] = cur
                got = await env.axil.read(reg, rready_delay=r_stall)
                assert got == cur

        env.mon.assert_clean()
    finally:
        env.stop()


@cocotb.test()
async def test_t1_start_config_validation_negative_matrix(dut) -> None:
    """Verify EVERY illegal START config triggers ERR_CODE=1, IRQ_STATUS.ERR=1, BUSY=0, ZERO AXI pulses."""
    env = TpuOpaqueEnv(dut)
    await env.start()
    try:
        base = dict(
            M=8, N=8, K=8,
            a_addr=0x0001_0000, a_stride=8,
            w_addr=0x0002_0000, w_stride=8,
            bias_addr=0x0003_0000,
            c_addr=0x0004_0000, c_stride=8,
        )

        # Every single illegal condition enumerated systematically
        illegal_cases = [
            ("M=0", dict(M=0)),
            ("N=0", dict(N=0)),
            ("K=0", dict(K=0)),
            ("M=N=K=0", dict(M=0, N=0, K=0)),
            ("Act_overflow_K257", dict(K=257, a_stride=264)),
            ("Act_overflow_K264", dict(K=264, a_stride=264)),
            ("Out_overflow_N129", dict(N=129, w_stride=136, c_stride=136)),
            ("Out_overflow_N136", dict(N=136, w_stride=136, c_stride=136)),
            ("Wgt_overflow_K256_N16", dict(K=256, N=16, a_stride=256, w_stride=16, c_stride=16)),
            ("Wgt_overflow_K256_N128", dict(K=256, N=128, a_stride=256, w_stride=128, c_stride=128)),
            ("Wgt_bias_overflow_K64_N64", dict(K=64, N=64, a_stride=64, w_stride=64, c_stride=64)),
            ("Wgt_bias_overflow_K57_N64", dict(K=57, N=64, a_stride=64, w_stride=64, c_stride=64)),
            ("Wgt_bias_overflow_K128_N32", dict(K=128, N=32, a_stride=128, w_stride=32, c_stride=32)),
            ("Wgt_bias_overflow_K32_N128", dict(K=32, N=128, a_stride=32, w_stride=128, c_stride=128)),
            ("A_ADDR_unaligned_+1", dict(a_addr=0x0001_0001)),
            ("A_ADDR_unaligned_+4", dict(a_addr=0x0001_0004)),
            ("A_ADDR_unaligned_+7", dict(a_addr=0x0001_0007)),
            ("W_ADDR_unaligned_+2", dict(w_addr=0x0002_0002)),
            ("W_ADDR_unaligned_+4", dict(w_addr=0x0002_0004)),
            ("BIAS_ADDR_unaligned_+4", dict(bias_addr=0x0003_0004)),
            ("C_ADDR_unaligned_+6", dict(c_addr=0x0004_0006)),
            ("A_STRIDE_unaligned_12", dict(a_stride=12)),
            ("W_STRIDE_unaligned_10", dict(w_stride=10)),
            ("C_STRIDE_unaligned_14", dict(c_stride=14)),
            ("A_STRIDE_lt_roundup8_K9", dict(K=9, a_stride=8)),
            ("A_STRIDE_zero", dict(a_stride=0)),
            ("W_STRIDE_lt_roundup8_N9", dict(N=9, w_stride=8, c_stride=16)),
            ("W_STRIDE_zero", dict(w_stride=0)),
            ("C_STRIDE_lt_roundup8_N9", dict(N=9, w_stride=16, c_stride=8)),
            ("C_STRIDE_zero", dict(c_stride=0)),
            ("u16_wrap_trap_65535", dict(M=65535, N=65535, K=65535, a_stride=65536, w_stride=65536, c_stride=65536)),
        ]

        for name, overrides in illegal_cases:
            cfg = {**base, **overrides}
            # Cross-check with our independent spec validator
            assert not validate_cfg_spec(
                dim_m=cfg["M"], dim_n=cfg["N"], dim_k=cfg["K"],
                a_addr=cfg["a_addr"], a_stride=cfg["a_stride"],
                w_addr=cfg["w_addr"], w_stride=cfg["w_stride"],
                bias_addr=cfg["bias_addr"], c_addr=cfg["c_addr"], c_stride=cfg["c_stride"],
            ), f"Internal test bug: {name} should be illegal per spec!"

            env.mon.reset_stats()
            await program_job_csrs(
                env.axil,
                M=cfg["M"], N=cfg["N"], K=cfg["K"],
                a_addr=cfg["a_addr"], a_stride=cfg["a_stride"],
                w_addr=cfg["w_addr"], w_stride=cfg["w_stride"],
                bias_addr=cfg["bias_addr"], c_addr=cfg["c_addr"], c_stride=cfg["c_stride"],
                rq_mult=1, rq_shift=0, rq_zp=0,
                irq_en=(IRQ_DONE | IRQ_ERR),
            )
            await env.axil.write(CSR_CTRL, 1)

            # Monitor pins across 16 cycles: STRICTLY ZERO AXI4 traffic permitted
            for _ in range(16):
                await RisingEdge(dut.aclk)
                assert int(dut.m_axi_arvalid.value) == 0, f"[{name}] Spurious m_axi_arvalid pulse!"
                assert int(dut.m_axi_awvalid.value) == 0, f"[{name}] Spurious m_axi_awvalid pulse!"

            status = await env.axil.read(CSR_STATUS)
            irq_st = await env.axil.read(CSR_IRQ_STATUS)
            rd_beats = await env.axil.read(CSR_DMA_RD_BEATS)
            wr_beats = await env.axil.read(CSR_DMA_WR_BEATS)

            assert (status & STATUS_BUSY) == 0, f"[{name}] BUSY asserted on illegal config!"
            assert (status & STATUS_ERR) != 0, f"[{name}] STATUS.ERR not set!"
            assert ((status >> 4) & 0xF) == ERR_CFG, f"[{name}] ERR_CODE={((status >> 4) & 0xF)} != 1"
            assert (irq_st & IRQ_ERR) == IRQ_ERR, f"[{name}] IRQ_STATUS.ERR not set!"
            assert (irq_st & IRQ_DONE) == 0, f"[{name}] Spurious IRQ_STATUS.DONE set!"
            assert int(dut.irq.value) == 1, f"[{name}] irq output did not assert!"
            assert rd_beats == 0 and wr_beats == 0, f"[{name}] Non-zero DMA beats ({rd_beats}, {wr_beats})"
            assert not env.mon.any_arvalid_pulse and not env.mon.any_awvalid_pulse, (
                f"[{name}] Monitor saw AR/AW valid pulse on rejected START!"
            )

            # Clear ERR IRQ and verify irq drops
            await env.axil.write(CSR_IRQ_STATUS, IRQ_ERR)
            await RisingEdge(dut.aclk)
            assert int(dut.irq.value) == 0, f"[{name}] irq stayed high after W1C clear"

        # Now run a clean valid job after all 31 rejections to confirm ERR/ERR_CODE clear on accepted START
        A = np.array([[5, -3], [7, 2]], dtype=np.int8)
        W = np.array([[4, -1], [-2, 6]], dtype=np.int8)
        bias = np.array([10, -5], dtype=np.int32)
        res, _ = await run_gemm_job_and_verify(
            env, A=A, W=W, bias=bias, rq_mult=1, rq_shift=0, rq_zp=0, label="post_reject_recovery"
        )
        assert res.err == 0 and res.err_code == 0 and res.done == 1
        env.mon.assert_clean()
    finally:
        env.stop()
