"""CSR register definitions and AXI4-Lite helper for tpu_top / tpu_bus_side."""

from __future__ import annotations

from typing import Dict
import cocotb
from cocotb.triggers import RisingEdge
from cocotbext.axi import AxiLiteMaster, AxiResp


# Normative CSR Offsets (PROJECT.md / explorer_survey_2 §4.8)
REG_ID              = 0x000
REG_HWCFG           = 0x004
REG_CTRL            = 0x008
REG_CFG             = 0x00C
REG_STATUS          = 0x010
REG_IRQ_EN          = 0x014
REG_IRQ_STATUS      = 0x018
REG_DIM_M           = 0x020
REG_DIM_N           = 0x024
REG_DIM_K           = 0x028
REG_A_ADDR          = 0x030
REG_A_STRIDE        = 0x034
REG_W_ADDR          = 0x038
REG_W_STRIDE        = 0x03C
REG_BIAS_ADDR       = 0x040
REG_C_ADDR          = 0x044
REG_C_STRIDE        = 0x048
REG_RQ_MULT         = 0x050
REG_RQ_SHIFT        = 0x054
REG_RQ_ZP           = 0x058
REG_PERF_CYCLES     = 0x060
REG_PERF_ACTIVE     = 0x064
REG_PERF_STALL      = 0x068
REG_PERF_BUS_CYCLES = 0x06C
REG_ERR_ADDR        = 0x070
REG_DMA_RD_BEATS    = 0x074
REG_DMA_WR_BEATS    = 0x078
REG_SCRATCH         = 0x07C

ID_EXPECTED    = 0x5450_0100
HWCFG_EXPECTED = 0x5999_1008  # FIFO=32(5), OUT/WGT/ACT=512(9), ACC_ROWS=16(0x10), DIM=8(0x08)

ERR_NONE    = 0
ERR_CFG     = 1
ERR_RD_RESP = 2
ERR_WR_RESP = 3

CFG_RELU_EN_BIT     = 1 << 0
CFG_PINGPONG_EN_BIT = 1 << 1
CFG_CG_DISABLE_BIT  = 1 << 2

IRQ_DONE_BIT = 1 << 0
IRQ_ERR_BIT  = 1 << 1


class TpuCsrHelper:
    """High-level CSR accessor wrapping a cocotbext-axi AxiLiteMaster."""

    def __init__(self, axil: AxiLiteMaster):
        self.axil = axil

    async def read32(self, addr: int, expected_resp: AxiResp = AxiResp.OKAY) -> int:
        resp = await self.axil.read(addr, 4)
        assert resp.resp == expected_resp, (
            f"CSR read @0x{addr:03x}: expected {expected_resp}, got {resp.resp}"
        )
        return int.from_bytes(resp.data, "little")

    async def write32(
        self,
        addr: int,
        value: int,
        expected_resp: AxiResp = AxiResp.OKAY,
    ) -> None:
        resp = await self.axil.write(addr, int(value & 0xFFFF_FFFF).to_bytes(4, "little"))
        assert resp.resp == expected_resp, (
            f"CSR write @0x{addr:03x}: expected {expected_resp}, got {resp.resp}"
        )

    async def read_status(self) -> Dict[str, int]:
        raw = await self.read32(REG_STATUS)
        return {
            "raw": raw,
            "busy": (raw >> 0) & 1,
            "done": (raw >> 1) & 1,
            "err": (raw >> 2) & 1,
            "err_code": (raw >> 4) & 0xF,
            "err_resp": (raw >> 8) & 0x3,
            "core_busy": (raw >> 16) & 1,
        }

    async def read_perf(self) -> Dict[str, float]:
        cycles = await self.read32(REG_PERF_CYCLES)
        active = await self.read32(REG_PERF_ACTIVE)
        stall = await self.read32(REG_PERF_STALL)
        bus_cycles = await self.read32(REG_PERF_BUS_CYCLES)
        rd_beats = await self.read32(REG_DMA_RD_BEATS)
        wr_beats = await self.read32(REG_DMA_WR_BEATS)
        err_addr = await self.read32(REG_ERR_ADDR)
        mac_util = (active / cycles) if cycles > 0 else 0.0
        return {
            "perf_cycles": cycles,
            "perf_active": active,
            "perf_stall": stall,
            "perf_bus_cycles": bus_cycles,
            "dma_rd_beats": rd_beats,
            "dma_wr_beats": wr_beats,
            "err_addr": err_addr,
            "mac_util": mac_util,
        }

    async def program_job(
        self,
        *,
        dim_m: int,
        dim_n: int,
        dim_k: int,
        a_addr: int,
        a_stride: int,
        w_addr: int,
        w_stride: int,
        bias_addr: int,
        c_addr: int,
        c_stride: int,
        rq_mult: int,
        rq_shift: int,
        rq_zp: int,
        relu_en: bool = False,
        pingpong_en: bool = True,
        cg_disable: bool = False,
    ) -> None:
        cfg_val = (
            (CFG_RELU_EN_BIT if relu_en else 0)
            | (CFG_PINGPONG_EN_BIT if pingpong_en else 0)
            | (CFG_CG_DISABLE_BIT if cg_disable else 0)
        )
        await self.write32(REG_CFG, cfg_val)
        await self.write32(REG_DIM_M, dim_m)
        await self.write32(REG_DIM_N, dim_n)
        await self.write32(REG_DIM_K, dim_k)
        await self.write32(REG_A_ADDR, a_addr)
        await self.write32(REG_A_STRIDE, a_stride)
        await self.write32(REG_W_ADDR, w_addr)
        await self.write32(REG_W_STRIDE, w_stride)
        await self.write32(REG_BIAS_ADDR, bias_addr)
        await self.write32(REG_C_ADDR, c_addr)
        await self.write32(REG_C_STRIDE, c_stride)
        await self.write32(REG_RQ_MULT, rq_mult & 0x7FFF_FFFF)
        await self.write32(REG_RQ_SHIFT, rq_shift & 0x3F)
        await self.write32(REG_RQ_ZP, rq_zp & 0xFF)

    async def start(self) -> None:
        await self.write32(REG_CTRL, 1)

    async def clear_irq(self, mask: int = IRQ_DONE_BIT | IRQ_ERR_BIT) -> None:
        await self.write32(REG_IRQ_STATUS, mask)

    async def wait_done(
        self,
        aclk,
        irq_sig=None,
        use_irq: bool = False,
        timeout_cycles: int = 200000,
    ) -> Dict[str, int]:
        """Wait for job completion either via IRQ pin or STATUS polling."""
        if use_irq and irq_sig is not None:
            for _ in range(timeout_cycles):
                await RisingEdge(aclk)
                if int(irq_sig.value) == 1:
                    break
            else:
                raise TimeoutError(f"Timed out waiting for IRQ after {timeout_cycles} aclk cycles")
            st = await self.read_status()
            if st["busy"] == 0:
                return st
            # Fall through to polling if ERR IRQ fired before DONE completed
        for _ in range(timeout_cycles // 8):
            st = await self.read_status()
            if st["busy"] == 0:
                return st
            for _ in range(4):
                await RisingEdge(aclk)
        raise TimeoutError(f"Timed out polling STATUS.BUSY==0 after {timeout_cycles} aclk cycles")
