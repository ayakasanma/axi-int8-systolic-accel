"""Unified dual-clock cocotb testbench driver for tpu_top."""

from __future__ import annotations

import logging
from typing import Any, Dict, Optional, Tuple
import numpy as np
import cocotb
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge, Timer
from cocotbext.axi import AxiBus, AxiLiteBus, AxiLiteMaster

from tb.golden.golden_model import gemm_requant
from tb.common.csr import TpuCsrHelper, IRQ_DONE_BIT, IRQ_ERR_BIT
from tb.common.axi_mem import (
    TracingAxiRam,
    align_up,
    fill_guard_region,
    read_matrix_c_and_check_guards,
    write_bias_int32,
    write_matrix_int8,
)


class TpuSystemEnv:
    """Reusable full-system cocotb environment for tpu_top."""

    def __init__(
        self,
        dut,
        *,
        aclk_ns: float = 10.0,
        core_clk_ns: float = 3.003,
        core_phase_ns: float = 0.0,
        mem_size: int = 2**20,
        read_latency_cycles: int = 0,
        write_latency_cycles: int = 0,
    ):
        self.dut = dut
        self.aclk_ns = aclk_ns
        self.core_clk_ns = core_clk_ns
        self.core_phase_ns = core_phase_ns

        self._aclk_task = None
        self._core_clk_task = None

        self.axil = AxiLiteMaster(
            AxiLiteBus.from_prefix(dut, "s_axil"),
            dut.aclk,
            dut.aresetn,
            reset_active_level=False,
        )
        self.ram = TracingAxiRam(
            AxiBus.from_prefix(dut, "m_axi"),
            dut.aclk,
            dut.aresetn,
            reset_active_level=False,
            size=mem_size,
            read_latency_cycles=read_latency_cycles,
            write_latency_cycles=write_latency_cycles,
        )
        self.axil.write_if.log.setLevel(logging.WARNING)
        self.axil.read_if.log.setLevel(logging.WARNING)
        self.ram.write_if.log.setLevel(logging.WARNING)
        self.ram.read_if.log.setLevel(logging.WARNING)
        self.csr = TpuCsrHelper(self.axil)

    async def start_clocks(self) -> None:
        aclk_ps = int(round(self.aclk_ns * 1000.0))
        core_ps = int(round(self.core_clk_ns * 1000.0))
        self._aclk_task = cocotb.start_soon(
            Clock(self.dut.aclk, aclk_ps, unit="ps", period_high=aclk_ps // 2).start()
        )
        if self.core_phase_ns > 0.0:
            phase_ps = int(round(self.core_phase_ns * 1000.0))

            async def _delayed_core_clk():
                self.dut.core_clk.value = 0
                await Timer(phase_ps, unit="ps")
                await Clock(
                    self.dut.core_clk, core_ps, unit="ps", period_high=core_ps // 2
                ).start()

            self._core_clk_task = cocotb.start_soon(_delayed_core_clk())
        else:
            self._core_clk_task = cocotb.start_soon(
                Clock(
                    self.dut.core_clk, core_ps, unit="ps", period_high=core_ps // 2
                ).start()
            )

    async def reset(self, hold_bus_cycles: int = 6, post_cycles: int = 6) -> None:
        self.dut.aresetn.value = 0
        for _ in range(hold_bus_cycles):
            await RisingEdge(self.dut.aclk)
        # Deassert slightly away from rising edge to emulate async reset release
        await Timer(max(0.2, self.aclk_ns * 0.25), unit="ns")
        self.dut.aresetn.value = 1
        for _ in range(post_cycles):
            await RisingEdge(self.dut.aclk)
        for _ in range(post_cycles):
            await RisingEdge(self.dut.core_clk)

    async def setup(self) -> None:
        await self.start_clocks()
        await self.reset()

    def set_backpressure(
        self,
        *,
        axi_ar_gen=None,
        axi_r_gen=None,
        axi_aw_gen=None,
        axi_w_gen=None,
        axi_b_gen=None,
        axil_aw_gen=None,
        axil_w_gen=None,
        axil_b_gen=None,
        axil_ar_gen=None,
        axil_r_gen=None,
    ) -> None:
        if axi_ar_gen is not None:
            self.ram.read_if.ar_channel.set_pause_generator(axi_ar_gen)
        if axi_r_gen is not None:
            self.ram.read_if.r_channel.set_pause_generator(axi_r_gen)
        if axi_aw_gen is not None:
            self.ram.write_if.aw_channel.set_pause_generator(axi_aw_gen)
        if axi_w_gen is not None:
            self.ram.write_if.w_channel.set_pause_generator(axi_w_gen)
        if axi_b_gen is not None:
            self.ram.write_if.b_channel.set_pause_generator(axi_b_gen)
        if axil_aw_gen is not None:
            self.axil.write_if.aw_channel.set_pause_generator(axil_aw_gen)
        if axil_w_gen is not None:
            self.axil.write_if.w_channel.set_pause_generator(axil_w_gen)
        if axil_b_gen is not None:
            self.axil.write_if.b_channel.set_pause_generator(axil_b_gen)
        if axil_ar_gen is not None:
            self.axil.read_if.ar_channel.set_pause_generator(axil_ar_gen)
        if axil_r_gen is not None:
            self.axil.read_if.r_channel.set_pause_generator(axil_r_gen)

    def clear_backpressure(self) -> None:
        self.ram.read_if.ar_channel.clear_pause_generator()
        self.ram.read_if.r_channel.clear_pause_generator()
        self.ram.write_if.aw_channel.clear_pause_generator()
        self.ram.write_if.w_channel.clear_pause_generator()
        self.ram.write_if.b_channel.clear_pause_generator()
        self.axil.write_if.aw_channel.clear_pause_generator()
        self.axil.write_if.w_channel.clear_pause_generator()
        self.axil.write_if.b_channel.clear_pause_generator()
        self.axil.read_if.ar_channel.clear_pause_generator()
        self.axil.read_if.r_channel.clear_pause_generator()

    async def run_gemm(
        self,
        A: np.ndarray,
        W: np.ndarray,
        bias: np.ndarray,
        *,
        rq_mult: int = 1,
        rq_shift: int = 0,
        rq_zp: int = 0,
        relu_en: bool = False,
        pingpong_en: bool = True,
        cg_disable: bool = False,
        a_addr: int = 0x0001_0000,
        w_addr: int = 0x0004_0000,
        bias_addr: int = 0x0006_0000,
        c_addr: int = 0x0008_0000,
        a_stride: Optional[int] = None,
        w_stride: Optional[int] = None,
        c_stride: Optional[int] = None,
        poison_pad: bool = True,
        guard_byte: int = 0xA5,
        check_golden: bool = True,
        check_guards: bool = True,
        use_irq: bool = False,
        rng: Optional[np.random.Generator] = None,
        timeout_cycles: int = 200000,
    ) -> Tuple[np.ndarray, Dict[str, int], Dict[str, Any]]:
        """Execute a complete GEMM job end-to-end on tpu_top and verify bit-exactness."""
        A_arr = np.asarray(A, dtype=np.int8)
        W_arr = np.asarray(W, dtype=np.int8)
        b_arr = np.asarray(bias, dtype=np.int32)
        M, K = A_arr.shape
        K2, N = W_arr.shape
        assert K == K2 and b_arr.shape == (N,)

        a_str = align_up(K, 8) if a_stride is None else a_stride
        w_str = align_up(N, 8) if w_stride is None else w_stride
        c_str = align_up(N, 8) if c_stride is None else c_stride

        write_matrix_int8(self.ram, a_addr, a_str, A_arr, poison_pad=poison_pad, rng=rng)
        write_matrix_int8(self.ram, w_addr, w_str, W_arr, poison_pad=poison_pad, rng=rng)
        write_bias_int32(self.ram, bias_addr, b_arr, poison_pad=poison_pad)
        fill_guard_region(self.ram, c_addr, c_str, M, guard_byte=guard_byte)

        if use_irq:
            await self.csr.clear_irq(IRQ_DONE_BIT | IRQ_ERR_BIT)
            await self.csr.write32(0x014, IRQ_DONE_BIT)

        await self.csr.program_job(
            dim_m=M,
            dim_n=N,
            dim_k=K,
            a_addr=a_addr,
            a_stride=a_str,
            w_addr=w_addr,
            w_stride=w_str,
            bias_addr=bias_addr,
            c_addr=c_addr,
            c_stride=c_str,
            rq_mult=rq_mult,
            rq_shift=rq_shift,
            rq_zp=rq_zp,
            relu_en=relu_en,
            pingpong_en=pingpong_en,
            cg_disable=cg_disable,
        )
        await self.csr.start()

        status = await self.csr.wait_done(
            self.dut.aclk,
            irq_sig=self.dut.irq,
            use_irq=use_irq,
            timeout_cycles=timeout_cycles,
        )
        perf = await self.csr.read_perf()

        if use_irq:
            await self.csr.clear_irq(IRQ_DONE_BIT)

        C_hw = read_matrix_c_and_check_guards(
            self.ram,
            c_addr,
            c_str,
            M,
            N,
            guard_byte=guard_byte,
            check_guards=check_guards,
        )

        if check_golden:
            C_ref = gemm_requant(A_arr, W_arr, b_arr, rq_mult, rq_shift, rq_zp, relu_en)
            assert np.array_equal(C_hw, C_ref), (
                f"GEMM output mismatch for shape ({M},{N},{K}):\n"
                f"First diff idx: {np.argwhere(C_hw != C_ref)[:5]}\n"
                f"HW:\n{C_hw[:4, :8]}\nREF:\n{C_ref[:4, :8]}"
            )

        return C_hw, status, perf
