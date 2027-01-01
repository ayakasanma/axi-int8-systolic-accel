"""Opaque-box E2E test harness helpers for `tpu_top`.

Builds on tests/e2e/oracle.py and tests/e2e/axi_bfm.py strictly through the
external pins of `tpu_top` (`aclk`, `core_clk`, `aresetn`, `irq`, `s_axil_*`, `m_axi_*`).
"""

from __future__ import annotations

from dataclasses import dataclass
import random
import struct
from typing import Dict, Optional, Tuple

import cocotb
from cocotb.triggers import RisingEdge, Timer
import numpy as np

from tests.e2e.axi_bfm import (
    Axi4BackpressureProfile,
    CFG_CG_DISABLE,
    CFG_PINGPONG_EN,
    CFG_RELU_EN,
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
    CSR_IRQ_EN,
    CSR_IRQ_STATUS,
    CSR_PERF_ACTIVE,
    CSR_PERF_BUS_CYCLES,
    CSR_PERF_CYCLES,
    CSR_PERF_STALL,
    CSR_RQ_MULT,
    CSR_RQ_SHIFT,
    CSR_RQ_ZP,
    CSR_STATUS,
    CSR_W_ADDR,
    CSR_W_STRIDE,
    IRQ_DONE,
    IRQ_ERR,
    OpaqueAxi4Monitor,
    OpaqueAxi4SlaveMem,
    OpaqueAxiLiteMaster,
    STATUS_BUSY,
    STATUS_DONE,
    STATUS_ERR,
)
from tests.e2e.oracle import (
    ceil_div,
    expected_dma_beats,
    gemm_oracle,
    roundup8,
)


@dataclass
class JobResult:
    """Observed CSR status, performance counters, and DMA beat counts after a job."""
    status: int
    irq_status: int
    perf_cycles: int
    perf_active: int
    perf_stall: int
    perf_bus_cycles: int
    dma_rd_beats: int
    dma_wr_beats: int
    err_addr: int

    @property
    def busy(self) -> int:
        return (self.status >> 0) & 1

    @property
    def done(self) -> int:
        return (self.status >> 1) & 1

    @property
    def err(self) -> int:
        return (self.status >> 2) & 1

    @property
    def err_code(self) -> int:
        return (self.status >> 4) & 0xF

    @property
    def err_resp(self) -> int:
        return (self.status >> 8) & 0x3

    @property
    def core_busy(self) -> int:
        return (self.status >> 16) & 1

    @property
    def mac_util(self) -> float:
        return (self.perf_active / self.perf_cycles) if self.perf_cycles > 0 else 0.0


async def _clock_driver(sig, period_ps: int, phase_ps: int = 0) -> None:
    """Deterministic picosecond clock generator supporting odd periods & phase offsets."""
    half_hi = period_ps // 2
    half_lo = period_ps - half_hi
    sig.value = 0
    if phase_ps > 0:
        await Timer(phase_ps, unit="ps")
    while True:
        sig.value = 1
        await Timer(half_hi, unit="ps")
        sig.value = 0
        await Timer(half_lo, unit="ps")


class TpuOpaqueEnv:
    """Complete opaque-box simulation environment wrapping `tpu_top`."""

    def __init__(
        self,
        dut,
        *,
        aclk_period_ps: int = 10_000,
        core_clk_period_ps: int = 3_003,
        core_phase_ps: int = 771,
        slave_profile: Optional[Axi4BackpressureProfile] = None,
        max_burst: int = 16,
    ) -> None:
        self.dut = dut
        self.aclk_period_ps = aclk_period_ps
        self.core_clk_period_ps = core_clk_period_ps
        self.core_phase_ps = core_phase_ps

        self.axil = OpaqueAxiLiteMaster(dut)
        self.mem = OpaqueAxi4SlaveMem(dut, profile=slave_profile)
        self.mon = OpaqueAxi4Monitor(dut, max_burst=max_burst)

        self._aclk_task = None
        self._core_clk_task = None

    async def start(self, reset_cycles: int = 8) -> None:
        """Initialize pins in reset, start dual clocks, release reset cleanly."""
        self.dut.aresetn.value = 0
        self.axil.drive_idle()
        self.mem.drive_idle()

        self._aclk_task = cocotb.start_soon(_clock_driver(self.dut.aclk, self.aclk_period_ps, 0))
        self._core_clk_task = cocotb.start_soon(
            _clock_driver(self.dut.core_clk, self.core_clk_period_ps, self.core_phase_ps)
        )

        self.mem.start()
        self.mon.start()

        slow_period_ps = max(self.aclk_period_ps, self.core_clk_period_ps)
        await Timer(slow_period_ps * reset_cycles, unit="ps")
        await RisingEdge(self.dut.aclk)
        self.dut.aresetn.value = 1
        # Wait enough slow cycles for both 2-FF reset synchronizers to release
        await Timer(slow_period_ps * 6, unit="ps")
        await RisingEdge(self.dut.aclk)

    async def async_reset_recover(
        self,
        *,
        assert_delay_ps: int = 1370,
        hold_slow_cycles: int = 6,
        deassert_skew_ps: int = 913,
    ) -> None:
        """Assert `aresetn` asynchronously off-edge, hold across both domains, and recover."""
        if assert_delay_ps > 0:
            await Timer(assert_delay_ps, unit="ps")
        self.dut.aresetn.value = 0
        self.axil.drive_idle()
        self.mem.on_async_reset()

        slow_period_ps = max(self.aclk_period_ps, self.core_clk_period_ps)
        await Timer(slow_period_ps * hold_slow_cycles + deassert_skew_ps, unit="ps")
        self.dut.aresetn.value = 1

        # Allow both rst_sync_bus and rst_sync_core to deassert cleanly
        await Timer(slow_period_ps * 6, unit="ps")
        await RisingEdge(self.dut.aclk)

    def stop(self) -> None:
        self.mem.stop()
        self.mon.stop()
        if self._aclk_task is not None:
            self._aclk_task.cancel()
        if self._core_clk_task is not None:
            self._core_clk_task.cancel()


def pack_and_load_tensors(
    mem: OpaqueAxi4SlaveMem,
    *,
    A: np.ndarray,
    W: np.ndarray,
    bias: np.ndarray,
    a_addr: int,
    a_stride: int,
    w_addr: int,
    w_stride: int,
    bias_addr: int,
    c_addr: int,
    c_stride: int,
    poison_seed: int = 0x5A5A_1234,
    guard_bytes: int = 32,
) -> Dict[int, int]:
    """Pack A, W, bias into DRAM with strided layouts and poison all padding & C sentinels.

    Returns:
      sentinel_map : Dict[byte_addr -> expected_unchanged_byte_val] covering:
        - Every unstrobed tail byte in C rows (n in [N, roundup8(N)))
        - Every extra stride gap byte in C rows (n in [roundup8(N), c_stride))
        - Pre-guard and post-guard bytes around C (excluding any address that
          overlaps A/W/bias if caller packed buffers tightly)
    """
    A_i8 = np.asarray(A, dtype=np.int8)
    W_i8 = np.asarray(W, dtype=np.int8)
    b_i32 = np.asarray(bias, dtype=np.int32)
    M, K = A_i8.shape
    Kw, N = W_i8.shape
    assert K == Kw and b_i32.shape == (N,)

    rng = random.Random(poison_seed)

    def _poison_byte() -> int:
        # Always non-zero so accidental zeroing or overwrite is immediately detected
        return rng.randint(1, 255)

    # Track bytes occupied by A, W, bias so guard sentinels never collide with inputs
    input_addrs = set()

    # 1. Load A (M rows, a_stride bytes each) + poison k >= K padding bytes
    a_pad_bytes = max(a_stride, roundup8(K))
    for m in range(M):
        row_base = (a_addr + m * a_stride) & 0xFFFF_FFFF
        for k in range(a_pad_bytes):
            addr = (row_base + k) & 0xFFFF_FFFF
            if k < K:
                mem.write_byte(addr, int(A_i8[m, k]) & 0xFF)
            else:
                # Non-zero poison in A padding — core MUST zero-mask k >= K!
                mem.write_byte(addr, _poison_byte())
            input_addrs.add(addr)

    # 2. Load W (K rows, w_stride bytes each) + poison n >= N padding bytes
    w_pad_bytes = max(w_stride, roundup8(N))
    for k in range(K):
        row_base = (w_addr + k * w_stride) & 0xFFFF_FFFF
        for n in range(w_pad_bytes):
            addr = (row_base + n) & 0xFFFF_FFFF
            if n < N:
                mem.write_byte(addr, int(W_i8[k, n]) & 0xFF)
            else:
                # Non-zero poison in W padding — core MUST zero-mask n >= N!
                mem.write_byte(addr, _poison_byte())
            input_addrs.add(addr)

    # 3. Load bias (ceil(N/2) 64-bit words = ceil(N/2)*8 bytes) + poison odd upper int32 if N odd
    bias_words = ceil_div(N, 2)
    for j in range(bias_words):
        lo_i32 = int(b_i32[2 * j])
        hi_i32 = int(b_i32[2 * j + 1]) if (2 * j + 1 < N) else -0x55AA_33CC  # poison unused odd bias
        raw = struct.pack("<ii", lo_i32, hi_i32)
        word_addr = (bias_addr + j * 8) & 0xFFFF_FFFF
        mem.write_bytes(word_addr, raw)
        for b in range(8):
            input_addrs.add((word_addr + b) & 0xFFFF_FFFF)

    # 4. Pre-fill C buffer with poison and build exact sentinel map
    sentinel_map: Dict[int, int] = {}
    c_total_bytes = M * c_stride
    c_written_addrs = set()

    for m in range(M):
        row_base = (c_addr + m * c_stride) & 0xFFFF_FFFF
        for col in range(c_stride):
            addr = (row_base + col) & 0xFFFF_FFFF
            pval = _poison_byte()
            mem.write_byte(addr, pval)
            if col < N:
                c_written_addrs.add(addr)
            else:
                # Unstrobed tail bytes (N <= col < roundup8(N)) AND stride gap bytes
                sentinel_map[addr] = pval

    # Guard bands immediately before and after C buffer
    for offset in range(-guard_bytes, 0):
        addr = (c_addr + offset) & 0xFFFF_FFFF
        if addr not in input_addrs and addr not in c_written_addrs:
            pval = _poison_byte()
            mem.write_byte(addr, pval)
            sentinel_map[addr] = pval

    for offset in range(c_total_bytes, c_total_bytes + guard_bytes):
        addr = (c_addr + offset) & 0xFFFF_FFFF
        if addr not in input_addrs and addr not in c_written_addrs:
            pval = _poison_byte()
            mem.write_byte(addr, pval)
            sentinel_map[addr] = pval

    return sentinel_map


def verify_c_and_sentinels(
    mem: OpaqueAxi4SlaveMem,
    *,
    expected_C: np.ndarray,
    c_addr: int,
    c_stride: int,
    sentinel_map: Dict[int, int],
    label: str = "",
) -> np.ndarray:
    """Read back C[M][N], verify bit-exact match vs oracle, and verify zero sentinel corruption."""
    exp = np.asarray(expected_C, dtype=np.int8)
    M, N = exp.shape
    got = np.empty((M, N), dtype=np.int8)

    mismatches = []
    for m in range(M):
        row_base = (c_addr + m * c_stride) & 0xFFFF_FFFF
        raw = mem.read_bytes(row_base, N)
        row_i8 = np.frombuffer(raw, dtype=np.int8)
        got[m, :] = row_i8
        if not np.array_equal(row_i8, exp[m, :]):
            for n in range(N):
                if int(row_i8[n]) != int(exp[m, n]):
                    mismatches.append((m, n, int(exp[m, n]), int(row_i8[n])))
                    if len(mismatches) >= 10:
                        break
        if len(mismatches) >= 10:
            break

    assert not mismatches, (
        f"[{label}] C matrix bit-exact mismatch ({M}x{N}) — first diffs (m,n,exp,got): {mismatches}"
    )

    corrupted = []
    for addr, exp_byte in sentinel_map.items():
        got_byte = mem.read_byte(addr)
        if got_byte != exp_byte:
            corrupted.append((hex(addr), hex(exp_byte), hex(got_byte)))
            if len(corrupted) >= 10:
                break

    assert not corrupted, (
        f"[{label}] Unstrobed / guard sentinel bytes in DRAM were corrupted! "
        f"First diffs (addr, exp, got): {corrupted}"
    )
    return got


async def program_job_csrs(
    axil: OpaqueAxiLiteMaster,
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
    rq_mult: int,
    rq_shift: int,
    rq_zp: int,
    relu_en: bool = False,
    pingpong_en: bool = True,
    cg_disable: bool = False,
    irq_en: int = IRQ_DONE | IRQ_ERR,
) -> None:
    """Program all job configuration CSRs via AXI4-Lite."""
    cfg_val = (
        (CFG_RELU_EN if relu_en else 0)
        | (CFG_PINGPONG_EN if pingpong_en else 0)
        | (CFG_CG_DISABLE if cg_disable else 0)
    )
    await axil.write(CSR_IRQ_STATUS, IRQ_DONE | IRQ_ERR)  # clear any stale flags
    await axil.write(CSR_IRQ_EN, irq_en)
    await axil.write(CSR_CFG, cfg_val)
    await axil.write(CSR_DIM_M, M & 0xFFFF)
    await axil.write(CSR_DIM_N, N & 0xFFFF)
    await axil.write(CSR_DIM_K, K & 0xFFFF)
    await axil.write(CSR_A_ADDR, a_addr)
    await axil.write(CSR_A_STRIDE, a_stride)
    await axil.write(CSR_W_ADDR, w_addr)
    await axil.write(CSR_W_STRIDE, w_stride)
    await axil.write(CSR_BIAS_ADDR, bias_addr)
    await axil.write(CSR_C_ADDR, c_addr)
    await axil.write(CSR_C_STRIDE, c_stride)
    await axil.write(CSR_RQ_MULT, rq_mult & 0x7FFF_FFFF)
    await axil.write(CSR_RQ_SHIFT, rq_shift & 0x3F)
    await axil.write(CSR_RQ_ZP, rq_zp & 0xFF)


async def wait_job_done(
    env: TpuOpaqueEnv,
    *,
    timeout_aclk: int = 200_000,
    use_irq_wait: bool = False,
) -> JobResult:
    """Wait for job completion (STATUS.BUSY==0 and STATUS.DONE==1) and read all telemetry CSRs."""
    if use_irq_wait:
        for _ in range(timeout_aclk):
            await RisingEdge(env.dut.aclk)
            if int(env.dut.irq.value) == 1:
                break
        else:
            status_now = await env.axil.read(CSR_STATUS)
            raise TimeoutError(
                f"Timed out waiting for irq==1 after {timeout_aclk} aclk cycles "
                f"(STATUS=0x{status_now:08X}, r_beats={env.mon.r_beats}, w_beats={env.mon.w_beats})"
            )

    for _ in range(timeout_aclk):
        status = await env.axil.read(CSR_STATUS)
        if (status & STATUS_BUSY) == 0 and ((status & STATUS_DONE) != 0 or (status & STATUS_ERR) != 0):
            break
    else:
        raise TimeoutError(
            f"Timed out waiting for job DONE after {timeout_aclk} polls "
            f"(r_beats={env.mon.r_beats}, w_beats={env.mon.w_beats})"
        )

    irq_status = await env.axil.read(CSR_IRQ_STATUS)
    perf_cycles = await env.axil.read(CSR_PERF_CYCLES)
    perf_active = await env.axil.read(CSR_PERF_ACTIVE)
    perf_stall = await env.axil.read(CSR_PERF_STALL)
    perf_bus = await env.axil.read(CSR_PERF_BUS_CYCLES)
    rd_beats = await env.axil.read(CSR_DMA_RD_BEATS)
    wr_beats = await env.axil.read(CSR_DMA_WR_BEATS)
    err_addr = await env.axil.read(CSR_ERR_ADDR)

    return JobResult(
        status=status,
        irq_status=irq_status,
        perf_cycles=perf_cycles,
        perf_active=perf_active,
        perf_stall=perf_stall,
        perf_bus_cycles=perf_bus,
        dma_rd_beats=rd_beats,
        dma_wr_beats=wr_beats,
        err_addr=err_addr,
    )


async def run_gemm_job_and_verify(
    env: TpuOpaqueEnv,
    *,
    A: np.ndarray,
    W: np.ndarray,
    bias: np.ndarray,
    a_addr: int = 0x0001_0000,
    w_addr: int = 0x0004_0000,
    bias_addr: int = 0x0008_0000,
    c_addr: int = 0x000C_0000,
    a_stride: Optional[int] = None,
    w_stride: Optional[int] = None,
    c_stride: Optional[int] = None,
    rq_mult: int = 1,
    rq_shift: int = 0,
    rq_zp: int = 0,
    relu_en: bool = False,
    pingpong_en: bool = True,
    cg_disable: bool = False,
    poison_seed: int = 0x1357_9BDF,
    label: str = "gemm",
    use_irq_wait: bool = True,
    timeout_aclk: int = 200_000,
) -> Tuple[JobResult, np.ndarray]:
    """End-to-end load, run, beat-count audit, protocol audit, and bit-exact oracle verify."""
    M, K = A.shape
    Kw, N = W.shape
    assert K == Kw
    a_str = a_stride if a_stride is not None else roundup8(K)
    w_str = w_stride if w_stride is not None else roundup8(N)
    c_str = c_stride if c_stride is not None else roundup8(N)

    expected_C = gemm_oracle(A, W, bias, rq_mult, rq_shift, rq_zp, relu_en)
    exp_rd, exp_wr = expected_dma_beats(M, N, K)

    sentinels = pack_and_load_tensors(
        env.mem,
        A=A,
        W=W,
        bias=bias,
        a_addr=a_addr,
        a_stride=a_str,
        w_addr=w_addr,
        w_stride=w_str,
        bias_addr=bias_addr,
        c_addr=c_addr,
        c_stride=c_str,
        poison_seed=poison_seed,
    )

    env.mon.reset_stats()
    env.mem.reset_counters()

    await program_job_csrs(
        env.axil,
        M=M,
        N=N,
        K=K,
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
        irq_en=(IRQ_DONE | IRQ_ERR),
    )

    await env.axil.write(CSR_CTRL, 1)
    res = await wait_job_done(env, timeout_aclk=timeout_aclk, use_irq_wait=use_irq_wait)

    # Verify clean completion
    assert res.busy == 0, f"[{label}] STATUS.BUSY still 1 after DONE"
    assert res.done == 1, f"[{label}] STATUS.DONE not 1 (STATUS=0x{res.status:08X})"
    assert res.err == 0, f"[{label}] Unexpected STATUS.ERR=1 (code={res.err_code}, resp={res.err_resp}, addr=0x{res.err_addr:08X})"
    assert res.err_code == 0, f"[{label}] Unexpected ERR_CODE={res.err_code}"
    assert (res.irq_status & IRQ_DONE) == IRQ_DONE, f"[{label}] IRQ_STATUS.DONE not set"
    assert (res.irq_status & IRQ_ERR) == 0, f"[{label}] Unexpected IRQ_STATUS.ERR set"

    # Verify exact DMA beat counts across oracle, CSR readback, and pin monitor
    assert res.dma_rd_beats == exp_rd, f"[{label}] CSR DMA_RD_BEATS={res.dma_rd_beats} != expected {exp_rd}"
    assert res.dma_wr_beats == exp_wr, f"[{label}] CSR DMA_WR_BEATS={res.dma_wr_beats} != expected {exp_wr}"
    assert env.mon.r_beats == exp_rd, f"[{label}] Monitor R beats={env.mon.r_beats} != expected {exp_rd}"
    assert env.mon.w_beats == exp_wr, f"[{label}] Monitor W beats={env.mon.w_beats} != expected {exp_wr}"
    assert env.mon.aw_bursts == env.mon.b_resps, f"[{label}] AW bursts ({env.mon.aw_bursts}) != B resps ({env.mon.b_resps})"

    # Clear DONE IRQ via W1C and verify irq drops
    await env.axil.write(CSR_IRQ_STATUS, IRQ_DONE)
    await RisingEdge(env.dut.aclk)
    assert int(env.dut.irq.value) == 0, f"[{label}] irq failed to drop after W1C clear"

    env.mon.assert_clean()

    got_C = verify_c_and_sentinels(
        env.mem,
        expected_C=expected_C,
        c_addr=c_addr,
        c_stride=c_str,
        sentinel_map=sentinels,
        label=label,
    )
    return res, got_C
