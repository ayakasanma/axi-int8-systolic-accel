"""Independent opaque-box AXI4-Lite master, AXI4 slave DRAM, and protocol monitor.

Strictly interacts ONLY with the external top-level pins of `tpu_top`:
  aclk, core_clk, aresetn, irq, s_axil_*, m_axi_*

Zero imports from tb/common/ or tb/golden/. Zero hierarchical pokes into DUT internals.
"""

from __future__ import annotations

from collections import deque
from dataclasses import dataclass, field
import random
from typing import Callable, Deque, Dict, List, Optional, Tuple

import cocotb
from cocotb.triggers import FallingEdge, RisingEdge


# =============================================================================
# Independent CSR Register Map Constants (from docs/spec.md Section 4)
# =============================================================================
CSR_ID = 0x000
CSR_HWCFG = 0x004
CSR_CTRL = 0x008
CSR_CFG = 0x00C
CSR_STATUS = 0x010
CSR_IRQ_EN = 0x014
CSR_IRQ_STATUS = 0x018
CSR_DIM_M = 0x020
CSR_DIM_N = 0x024
CSR_DIM_K = 0x028
CSR_A_ADDR = 0x030
CSR_A_STRIDE = 0x034
CSR_W_ADDR = 0x038
CSR_W_STRIDE = 0x03C
CSR_BIAS_ADDR = 0x040
CSR_C_ADDR = 0x044
CSR_C_STRIDE = 0x048
CSR_RQ_MULT = 0x050
CSR_RQ_SHIFT = 0x054
CSR_RQ_ZP = 0x058
CSR_PERF_CYCLES = 0x060
CSR_PERF_ACTIVE = 0x064
CSR_PERF_STALL = 0x068
CSR_PERF_BUS_CYCLES = 0x06C
CSR_ERR_ADDR = 0x070
CSR_DMA_RD_BEATS = 0x074
CSR_DMA_WR_BEATS = 0x078
CSR_SCRATCH = 0x07C

EXP_ID = 0x5450_0100
EXP_HWCFG = 0x5999_1008

# AXI RESP encodings
RESP_OKAY = 0b00
RESP_EXOKAY = 0b01
RESP_SLVERR = 0b10
RESP_DECERR = 0b11

# STATUS error codes
ERR_NONE = 0
ERR_CFG = 1
ERR_RD_RESP = 2
ERR_WR_RESP = 3

# CFG bits
CFG_RELU_EN = 1 << 0
CFG_PINGPONG_EN = 1 << 1
CFG_CG_DISABLE = 1 << 2

# STATUS bits
STATUS_BUSY = 1 << 0
STATUS_DONE = 1 << 1
STATUS_ERR = 1 << 2
STATUS_CORE_BUSY = 1 << 16

# IRQ bits
IRQ_DONE = 1 << 0
IRQ_ERR = 1 << 1


def _is_resolvable(sig) -> bool:
    return bool(sig.value.is_resolvable)


def _read_int(sig, name: str = "") -> int:
    val = sig.value
    if not val.is_resolvable:
        raise AssertionError(f"Unresolvable 4-state X/Z value on pin {name or sig._name}: {val}")
    return int(val)


def _read_bit_safe(sig) -> int:
    val = sig.value
    return int(val) if val.is_resolvable else 0


# =============================================================================
# Independent Opaque-Box AXI4-Lite Master Driver
# =============================================================================
class OpaqueAxiLiteMaster:
    """Cycle-accurate AXI4-Lite master driving ONLY `s_axil_*` external pins.

    Supports:
      - Simultaneous AW+W, AW-before-W (arbitrary cycle gap), W-before-AW (arbitrary gap)
      - Arbitrary byte-granularity WSTRB (0x0..0xF)
      - Deterministic or randomized BREADY / RREADY backpressure stalls
      - Clean idle/reset recovery
    """

    def __init__(self, dut) -> None:
        self.dut = dut
        self._rng: Optional[random.Random] = None
        self._bready_stall_prob: float = 0.0
        self._rready_stall_prob: float = 0.0
        self._max_ready_stall: int = 0
        self.drive_idle()

    def drive_idle(self) -> None:
        d = self.dut
        d.s_axil_awaddr.value = 0
        d.s_axil_awprot.value = 0
        d.s_axil_awvalid.value = 0
        d.s_axil_wdata.value = 0
        d.s_axil_wstrb.value = 0
        d.s_axil_wvalid.value = 0
        d.s_axil_bready.value = 0
        d.s_axil_araddr.value = 0
        d.s_axil_arprot.value = 0
        d.s_axil_arvalid.value = 0
        d.s_axil_rready.value = 0

    def set_random_backpressure(
        self,
        seed: Optional[int] = None,
        bready_stall_prob: float = 0.0,
        rready_stall_prob: float = 0.0,
        max_stall: int = 4,
    ) -> None:
        self._rng = random.Random(seed) if seed is not None else None
        self._bready_stall_prob = bready_stall_prob
        self._rready_stall_prob = rready_stall_prob
        self._max_ready_stall = max_stall

    def _pick_delay(self, explicit: Optional[int], prob: float) -> int:
        if explicit is not None:
            return explicit
        if self._rng is not None and prob > 0.0 and self._rng.random() < prob:
            return self._rng.randint(1, max(1, self._max_ready_stall))
        return 0

    async def write_raw(
        self,
        addr: int,
        data: int,
        wstrb: int = 0xF,
        *,
        mode: str = "simultaneous",
        skew_cycles: int = 0,
        bready_delay: Optional[int] = None,
        prot: int = 0,
        timeout_cycles: int = 500,
    ) -> int:
        """Issue one AXI4-Lite write and return BRESP (0=OKAY, 2=SLVERR).

        mode:
          - "simultaneous": assert AWVALID and WVALID on the same cycle
          - "aw_first"    : assert AWVALID first, wait for AW handshake + skew_cycles, then WVALID
          - "w_first"     : assert WVALID first, wait for W handshake + skew_cycles, then AWVALID
        """
        d = self.dut
        addr12 = addr & 0xFFF
        data32 = data & 0xFFFF_FFFF
        strb4 = wstrb & 0xF
        b_delay = self._pick_delay(bready_delay, self._bready_stall_prob)

        async def _send_aw() -> None:
            d.s_axil_awaddr.value = addr12
            d.s_axil_awprot.value = prot & 0x7
            d.s_axil_awvalid.value = 1
            for _ in range(timeout_cycles):
                await RisingEdge(d.aclk)
                if _read_int(d.s_axil_awready, "s_axil_awready") == 1:
                    d.s_axil_awvalid.value = 0
                    return
            raise TimeoutError(f"AXI-Lite AW handshake timeout @ 0x{addr12:03X}")

        async def _send_w() -> None:
            d.s_axil_wdata.value = data32
            d.s_axil_wstrb.value = strb4
            d.s_axil_wvalid.value = 1
            for _ in range(timeout_cycles):
                await RisingEdge(d.aclk)
                if _read_int(d.s_axil_wready, "s_axil_wready") == 1:
                    d.s_axil_wvalid.value = 0
                    return
            raise TimeoutError(f"AXI-Lite W handshake timeout @ 0x{addr12:03X}")

        if mode == "simultaneous":
            d.s_axil_awaddr.value = addr12
            d.s_axil_awprot.value = prot & 0x7
            d.s_axil_awvalid.value = 1
            d.s_axil_wdata.value = data32
            d.s_axil_wstrb.value = strb4
            d.s_axil_wvalid.value = 1
            aw_done = False
            w_done = False
            for _ in range(timeout_cycles):
                await RisingEdge(d.aclk)
                if not aw_done and _read_int(d.s_axil_awready, "s_axil_awready") == 1:
                    aw_done = True
                    d.s_axil_awvalid.value = 0
                if not w_done and _read_int(d.s_axil_wready, "s_axil_wready") == 1:
                    w_done = True
                    d.s_axil_wvalid.value = 0
                if aw_done and w_done:
                    break
            else:
                raise TimeoutError(f"AXI-Lite simultaneous AW+W timeout @ 0x{addr12:03X}")
        elif mode == "aw_first":
            await _send_aw()
            for _ in range(skew_cycles):
                await RisingEdge(d.aclk)
            await _send_w()
        elif mode == "w_first":
            await _send_w()
            for _ in range(skew_cycles):
                await RisingEdge(d.aclk)
            await _send_aw()
        else:
            raise ValueError(f"Unknown AXI-Lite write mode: {mode}")

        # Receive B response with optional BREADY backpressure
        if b_delay == 0:
            d.s_axil_bready.value = 1
            for _ in range(timeout_cycles):
                await RisingEdge(d.aclk)
                if _read_int(d.s_axil_bvalid, "s_axil_bvalid") == 1:
                    bresp = _read_int(d.s_axil_bresp, "s_axil_bresp")
                    d.s_axil_bready.value = 0
                    return bresp
            raise TimeoutError(f"AXI-Lite BVALID timeout @ 0x{addr12:03X}")

        # Hold BREADY=0 until BVALID is seen, then stall b_delay cycles while verifying stability
        d.s_axil_bready.value = 0
        seen_bresp: Optional[int] = None
        for _ in range(timeout_cycles):
            await RisingEdge(d.aclk)
            if _read_int(d.s_axil_bvalid, "s_axil_bvalid") == 1:
                seen_bresp = _read_int(d.s_axil_bresp, "s_axil_bresp")
                break
        else:
            raise TimeoutError(f"AXI-Lite BVALID wait timeout @ 0x{addr12:03X}")

        for _ in range(b_delay - 1):
            await RisingEdge(d.aclk)
            assert _read_int(d.s_axil_bvalid, "s_axil_bvalid") == 1, "s_axil_bvalid dropped before BREADY!"
            assert _read_int(d.s_axil_bresp, "s_axil_bresp") == seen_bresp, "s_axil_bresp changed while stalled!"

        d.s_axil_bready.value = 1
        await RisingEdge(d.aclk)
        assert _read_int(d.s_axil_bvalid, "s_axil_bvalid") == 1, "s_axil_bvalid dropped on BREADY accept!"
        bresp = _read_int(d.s_axil_bresp, "s_axil_bresp")
        assert bresp == seen_bresp, "s_axil_bresp changed on BREADY accept!"
        d.s_axil_bready.value = 0
        return bresp

    async def write(
        self,
        addr: int,
        data: int,
        wstrb: int = 0xF,
        *,
        mode: str = "simultaneous",
        skew_cycles: int = 0,
        bready_delay: Optional[int] = None,
        expect_resp: int = RESP_OKAY,
    ) -> None:
        bresp = await self.write_raw(
            addr,
            data,
            wstrb=wstrb,
            mode=mode,
            skew_cycles=skew_cycles,
            bready_delay=bready_delay,
        )
        assert bresp == expect_resp, (
            f"AXI-Lite write @ 0x{addr:03X} expected BRESP={expect_resp}, got {bresp}"
        )

    async def read_raw(
        self,
        addr: int,
        *,
        rready_delay: Optional[int] = None,
        prot: int = 0,
        timeout_cycles: int = 500,
    ) -> Tuple[int, int]:
        """Issue one AXI4-Lite read and return (rdata, rresp)."""
        d = self.dut
        addr12 = addr & 0xFFF
        r_delay = self._pick_delay(rready_delay, self._rready_stall_prob)

        d.s_axil_araddr.value = addr12
        d.s_axil_arprot.value = prot & 0x7
        d.s_axil_arvalid.value = 1
        for _ in range(timeout_cycles):
            await RisingEdge(d.aclk)
            if _read_int(d.s_axil_arready, "s_axil_arready") == 1:
                d.s_axil_arvalid.value = 0
                break
        else:
            raise TimeoutError(f"AXI-Lite AR timeout @ 0x{addr12:03X}")

        if r_delay == 0:
            d.s_axil_rready.value = 1
            for _ in range(timeout_cycles):
                await RisingEdge(d.aclk)
                if _read_int(d.s_axil_rvalid, "s_axil_rvalid") == 1:
                    rdata = _read_int(d.s_axil_rdata, "s_axil_rdata")
                    rresp = _read_int(d.s_axil_rresp, "s_axil_rresp")
                    d.s_axil_rready.value = 0
                    return rdata, rresp
            raise TimeoutError(f"AXI-Lite RVALID timeout @ 0x{addr12:03X}")

        d.s_axil_rready.value = 0
        seen_rdata: Optional[int] = None
        seen_rresp: Optional[int] = None
        for _ in range(timeout_cycles):
            await RisingEdge(d.aclk)
            if _read_int(d.s_axil_rvalid, "s_axil_rvalid") == 1:
                seen_rdata = _read_int(d.s_axil_rdata, "s_axil_rdata")
                seen_rresp = _read_int(d.s_axil_rresp, "s_axil_rresp")
                break
        else:
            raise TimeoutError(f"AXI-Lite RVALID wait timeout @ 0x{addr12:03X}")

        for _ in range(r_delay - 1):
            await RisingEdge(d.aclk)
            assert _read_int(d.s_axil_rvalid, "s_axil_rvalid") == 1, "s_axil_rvalid dropped before RREADY!"
            assert _read_int(d.s_axil_rdata, "s_axil_rdata") == seen_rdata, "s_axil_rdata changed while stalled!"
            assert _read_int(d.s_axil_rresp, "s_axil_rresp") == seen_rresp, "s_axil_rresp changed while stalled!"

        d.s_axil_rready.value = 1
        await RisingEdge(d.aclk)
        assert _read_int(d.s_axil_rvalid, "s_axil_rvalid") == 1, "s_axil_rvalid dropped on RREADY accept!"
        rdata = _read_int(d.s_axil_rdata, "s_axil_rdata")
        rresp = _read_int(d.s_axil_rresp, "s_axil_rresp")
        assert rdata == seen_rdata and rresp == seen_rresp, "s_axil R payload changed on accept!"
        d.s_axil_rready.value = 0
        return rdata, rresp

    async def read(
        self,
        addr: int,
        *,
        rready_delay: Optional[int] = None,
        expect_resp: int = RESP_OKAY,
    ) -> int:
        rdata, rresp = await self.read_raw(addr, rready_delay=rready_delay)
        assert rresp == expect_resp, (
            f"AXI-Lite read @ 0x{addr:03X} expected RRESP={expect_resp}, got {rresp}"
        )
        return rdata


# =============================================================================
# Independent Opaque-Box AXI4 Master Pin Monitor
# =============================================================================
class OpaqueAxi4Monitor:
    """Passive pin-level AXI4 protocol & accounting monitor on `m_axi_*`.

    Verifies every AR/R/AW/W/B cycle strictly from external top-level pins:
      - Zero 4KB page boundary crossings
      - 8-byte address alignment
      - Exact AxLEN < MAX_BURST, AxSIZE=3, AxBURST=INCR, AxID=0, AxLOCK=0,
        AxCACHE=0b0011, AxPROT=0, AxQOS=0
      - VALID & payload stability under backpressure on AR, AW, W
      - Non-zero WSTRB and 4-state X-free strobed WDATA
      - Exact WLAST placement matching AWLEN+1 (supports W-before-AW & AW-before-W)
      - Exact RLAST placement matching ARLEN+1
      - Exact DMA_RD_BEATS and DMA_WR_BEATS accounting
    """

    def __init__(self, dut, max_burst: int = 16) -> None:
        self.dut = dut
        self.max_burst = max_burst
        self.errors: List[str] = []
        self._running = False
        self._task = None
        self.reset_stats()
        self._reset_protocol_state()

    def _reset_protocol_state(self) -> None:
        self._ar_prev: Optional[Tuple[int, ...]] = None
        self._aw_prev: Optional[Tuple[int, ...]] = None
        self._w_prev: Optional[Tuple[int, ...]] = None
        self._exp_r_lens: Deque[int] = deque()
        self._r_beat_idx: int = 0
        self._aw_lens_q: Deque[int] = deque()
        self._w_lens_q: Deque[int] = deque()
        self._w_cur_len: int = 0

    def reset_stats(self) -> None:
        self.ar_log: List[Tuple[int, int]] = []  # (addr, beat_count)
        self.aw_log: List[Tuple[int, int]] = []  # (addr, beat_count)
        self.wstrb_log: List[int] = []
        self.ar_bursts: int = 0
        self.r_beats: int = 0
        self.aw_bursts: int = 0
        self.w_beats: int = 0
        self.b_resps: int = 0
        self.ar_4kb_exact_count: int = 0
        self.aw_4kb_exact_count: int = 0
        self.w_before_aw_beats: int = 0
        self.w_before_aw_completions: int = 0
        self.any_arvalid_pulse: bool = False
        self.any_awvalid_pulse: bool = False

    def start(self) -> None:
        if not self._running:
            self._running = True
            self._task = cocotb.start_soon(self._run())

    def stop(self) -> None:
        self._running = False
        if self._task is not None:
            self._task.cancel()
            self._task = None

    def assert_clean(self) -> None:
        assert not self.errors, "OpaqueAxi4Monitor detected protocol violations:\n  " + "\n  ".join(self.errors)

    def _err(self, msg: str) -> None:
        self.errors.append(msg)

    async def _run(self) -> None:
        d = self.dut
        rst_release_cnt = 0
        while self._running:
            await RisingEdge(d.aclk)
            if _read_bit_safe(d.aresetn) == 0:
                rst_release_cnt = 0
                self._reset_protocol_state()
                continue
            if rst_release_cnt < 2:
                rst_release_cnt += 1
                self._reset_protocol_state()
                continue

            # Check control signals resolvability (catches 4-state X-propagation!)
            for sig_name in (
                "m_axi_arvalid",
                "m_axi_awvalid",
                "m_axi_wvalid",
                "m_axi_rready",
                "m_axi_bready",
                "irq",
            ):
                sig = getattr(d, sig_name)
                if not _is_resolvable(sig):
                    self._err(f"Unresolvable X/Z on {sig_name}={sig.value}")
                    continue

            arvalid = _read_bit_safe(d.m_axi_arvalid)
            arready = _read_bit_safe(d.m_axi_arready)
            awvalid = _read_bit_safe(d.m_axi_awvalid)
            awready = _read_bit_safe(d.m_axi_awready)
            wvalid = _read_bit_safe(d.m_axi_wvalid)
            wready = _read_bit_safe(d.m_axi_wready)
            rvalid = _read_bit_safe(d.m_axi_rvalid)
            rready = _read_bit_safe(d.m_axi_rready)
            bvalid = _read_bit_safe(d.m_axi_bvalid)
            bready = _read_bit_safe(d.m_axi_bready)

            # ---- AR channel ----
            if arvalid:
                self.any_arvalid_pulse = True
                try:
                    ar_tup = (
                        _read_int(d.m_axi_arid, "m_axi_arid"),
                        _read_int(d.m_axi_araddr, "m_axi_araddr"),
                        _read_int(d.m_axi_arlen, "m_axi_arlen"),
                        _read_int(d.m_axi_arsize, "m_axi_arsize"),
                        _read_int(d.m_axi_arburst, "m_axi_arburst"),
                        _read_int(d.m_axi_arlock, "m_axi_arlock"),
                        _read_int(d.m_axi_arcache, "m_axi_arcache"),
                        _read_int(d.m_axi_arprot, "m_axi_arprot"),
                        _read_int(d.m_axi_arqos, "m_axi_arqos"),
                    )
                except AssertionError as exc:
                    self._err(str(exc))
                    ar_tup = None

                if ar_tup is not None:
                    arid, araddr, arlen, arsize, arburst, arlock, arcache, arprot, arqos = ar_tup
                    beats = arlen + 1
                    end_off = (araddr & 0xFFF) + beats * 8
                    if end_off > 4096:
                        self._err(f"AR 4KB boundary crossing: addr=0x{araddr:08X} beats={beats} end_off={end_off}")
                    if (araddr & 0x7) != 0:
                        self._err(f"AR unaligned address: 0x{araddr:08X}")
                    if arlen >= self.max_burst:
                        self._err(f"ARLEN={arlen} >= MAX_BURST={self.max_burst}")
                    if arsize != 3 or arburst != 1 or arid != 0 or arlock != 0 or arcache != 0b0011 or arprot != 0 or arqos != 0:
                        self._err(
                            f"AR fixed-field violation: id={arid} size={arsize} burst={arburst} "
                            f"lock={arlock} cache={arcache:#x} prot={arprot} qos={arqos}"
                        )
                    if self._ar_prev is not None and ar_tup != self._ar_prev:
                        self._err(f"AR payload mutated while stalled: prev={self._ar_prev} cur={ar_tup}")

                    if arready:
                        self.ar_bursts += 1
                        self.ar_log.append((araddr, beats))
                        self._exp_r_lens.append(beats)
                        if end_off == 4096:
                            self.ar_4kb_exact_count += 1
                        self._ar_prev = None
                    else:
                        self._ar_prev = ar_tup
            else:
                if self._ar_prev is not None:
                    self._err("m_axi_arvalid deasserted before m_axi_arready!")
                    self._ar_prev = None

            # ---- R channel ----
            if rvalid and rready:
                self.r_beats += 1
                rlast = _read_bit_safe(d.m_axi_rlast)
                if not self._exp_r_lens:
                    self._err("R handshake observed with no pending AR burst!")
                else:
                    exp_len = self._exp_r_lens[0]
                    exp_last = 1 if (self._r_beat_idx == exp_len - 1) else 0
                    if rlast != exp_last:
                        self._err(f"RLAST mismatch: beat={self._r_beat_idx} exp_len={exp_len} rlast={rlast}")
                    if rlast:
                        self._exp_r_lens.popleft()
                        self._r_beat_idx = 0
                    else:
                        self._r_beat_idx += 1

            # ---- AW channel ----
            if awvalid:
                self.any_awvalid_pulse = True
                try:
                    aw_tup = (
                        _read_int(d.m_axi_awid, "m_axi_awid"),
                        _read_int(d.m_axi_awaddr, "m_axi_awaddr"),
                        _read_int(d.m_axi_awlen, "m_axi_awlen"),
                        _read_int(d.m_axi_awsize, "m_axi_awsize"),
                        _read_int(d.m_axi_awburst, "m_axi_awburst"),
                        _read_int(d.m_axi_awlock, "m_axi_awlock"),
                        _read_int(d.m_axi_awcache, "m_axi_awcache"),
                        _read_int(d.m_axi_awprot, "m_axi_awprot"),
                        _read_int(d.m_axi_awqos, "m_axi_awqos"),
                    )
                except AssertionError as exc:
                    self._err(str(exc))
                    aw_tup = None

                if aw_tup is not None:
                    awid, awaddr, awlen, awsize, awburst, awlock, awcache, awprot, awqos = aw_tup
                    beats = awlen + 1
                    end_off = (awaddr & 0xFFF) + beats * 8
                    if end_off > 4096:
                        self._err(f"AW 4KB boundary crossing: addr=0x{awaddr:08X} beats={beats} end_off={end_off}")
                    if (awaddr & 0x7) != 0:
                        self._err(f"AW unaligned address: 0x{awaddr:08X}")
                    if awlen >= self.max_burst:
                        self._err(f"AWLEN={awlen} >= MAX_BURST={self.max_burst}")
                    if awsize != 3 or awburst != 1 or awid != 0 or awlock != 0 or awcache != 0b0011 or awprot != 0 or awqos != 0:
                        self._err(
                            f"AW fixed-field violation: id={awid} size={awsize} burst={awburst} "
                            f"lock={awlock} cache={awcache:#x} prot={awprot} qos={awqos}"
                        )
                    if self._aw_prev is not None and aw_tup != self._aw_prev:
                        self._err(f"AW payload mutated while stalled: prev={self._aw_prev} cur={aw_tup}")

                    if awready:
                        self.aw_bursts += 1
                        self.aw_log.append((awaddr, beats))
                        self._aw_lens_q.append(beats)
                        if end_off == 4096:
                            self.aw_4kb_exact_count += 1
                        self._aw_prev = None
                    else:
                        self._aw_prev = aw_tup
            else:
                if self._aw_prev is not None:
                    self._err("m_axi_awvalid deasserted before m_axi_awready!")
                    self._aw_prev = None

            # ---- W channel ----
            if wvalid:
                try:
                    wstrb = _read_int(d.m_axi_wstrb, "m_axi_wstrb")
                    wlast = _read_int(d.m_axi_wlast, "m_axi_wlast")
                    # Check 4-state resolvability of every strobed byte (and full 64b word)
                    wdata = _read_int(d.m_axi_wdata, "m_axi_wdata")
                    w_tup = (wdata, wstrb, wlast)
                except AssertionError as exc:
                    self._err(str(exc))
                    w_tup = None

                if w_tup is not None:
                    wdata, wstrb, wlast = w_tup
                    if wstrb == 0:
                        self._err("m_axi_wstrb is 0 on a valid W beat!")
                    if self._w_prev is not None and w_tup != self._w_prev:
                        self._err(f"W payload mutated while stalled: prev={self._w_prev} cur={w_tup}")

                    if wready:
                        if awvalid and not awready:
                            self.w_before_aw_beats += 1
                        self.w_beats += 1
                        self.wstrb_log.append(wstrb)
                        self._w_cur_len += 1
                        if wlast:
                            if not self._aw_lens_q:
                                self.w_before_aw_completions += 1
                            self._w_lens_q.append(self._w_cur_len)
                            self._w_cur_len = 0
                        self._w_prev = None
                    else:
                        self._w_prev = w_tup
            else:
                if self._w_prev is not None:
                    self._err("m_axi_wvalid deasserted before m_axi_wready!")
                    self._w_prev = None

            # Check AWLEN == WLAST beat count whenever both have completed
            while self._aw_lens_q and self._w_lens_q:
                aw_beats = self._aw_lens_q.popleft()
                w_beats_burst = self._w_lens_q.popleft()
                if aw_beats != w_beats_burst:
                    self._err(f"WLAST beat count ({w_beats_burst}) != AWLEN+1 ({aw_beats})")

            # ---- B channel ----
            if bvalid and bready:
                self.b_resps += 1


# =============================================================================
# Independent Opaque-Box AXI4 Slave Memory with Backpressure & Fault Injection
# =============================================================================
@dataclass
class Axi4BackpressureProfile:
    """Configurable per-channel AXI4 slave timing and backpressure profile."""
    # AR channel
    ar_stall_cycles: int = 0       # fixed stall cycles after arvalid rises (0 = always ready)
    ar_stall_prob: float = 0.0     # random stall probability if > 0
    # R channel
    r_first_latency: int = 1       # cycles after AR accept before first R beat (>= 1)
    r_inter_beat_gap: int = 0      # fixed idle cycles between R beats (e.g. 7 => 1 beat/8 cycles)
    r_gap_prob: float = 0.0        # random R gap probability
    r_max_gap: int = 3
    # AW channel
    aw_stall_cycles: int = 0
    aw_stall_prob: float = 0.0
    defer_aw_until_wlast: bool = False  # Adversarial: hold AWREADY=0 until AFTER WLAST handshakes!
    aw_post_wlast_delay: int = 0        # Extra cycles after WLAST before asserting AWREADY
    # W channel
    w_stall_cycles: int = 0
    w_stall_prob: float = 0.0
    # B channel
    b_latency: int = 1             # cycles after BOTH AW and WLAST complete (>= 1)
    b_max_extra_latency: int = 0   # random extra B latency in [0..b_max_extra_latency]
    seed: int = 12345


@dataclass
class _ArTxn:
    burst_idx: int
    addr: int
    axlen: int
    arid: int
    latency: int


@dataclass
class _BRespTxn:
    bid: int
    bresp: int
    delay: int


@dataclass
class _RErrorRule:
    resp: int
    match_addr: Optional[int] = None
    match_burst_idx: Optional[int] = None
    match_beat_idx: Optional[int] = None  # None => all beats of matching burst
    triggered: bool = False


@dataclass
class _BErrorRule:
    resp: int
    match_addr: Optional[int] = None
    match_burst_idx: Optional[int] = None
    triggered: bool = False


class OpaqueAxi4SlaveMem:
    """Sparse byte-addressable AXI4 64-bit slave DRAM BFM with fault injection.

    Features:
      - Exact sparse byte memory supporting any 32-bit address (e.g. 0x0FF8..0xFFFF_FFF8)
      - Full WSTRB byte-masking on writes (unstrobed bytes untouched)
      - Independent AW and W acceptance (supports AW-before-W, simultaneous, AND
        adversarial W-before-AW completion via `defer_aw_until_wlast=True`)
      - Deterministic and randomized per-channel stalls on all 5 AXI4 channels
      - Targeted RRESP and BRESP error injection (SLVERR / DECERR)
      - Immediate async `aresetn` abort & clean recovery
    """

    def __init__(self, dut, profile: Optional[Axi4BackpressureProfile] = None) -> None:
        self.dut = dut
        self._mem: Dict[int, int] = {}
        self._profile = profile or Axi4BackpressureProfile()
        self._rng = random.Random(self._profile.seed)

        self._r_err_rules: List[_RErrorRule] = []
        self._b_err_rules: List[_BErrorRule] = []

        self._running = False
        self._clk_task = None
        self._rst_task = None

        self.ar_burst_counter: int = 0
        self.aw_burst_counter: int = 0
        self.r_beat_counter: int = 0
        self.w_beat_counter: int = 0
        self.b_resp_counter: int = 0

        self._clear_queues()
        self.drive_idle()

    def _clear_queues(self) -> None:
        self._ar_q: Deque[_ArTxn] = deque()
        self._r_cur: Optional[_ArTxn] = None
        self._r_beat_idx: int = 0
        self._r_gap_rem: int = 0
        self._r_active: Optional[Tuple[int, int, int, int]] = None  # (data, rresp, rlast, rid)

        self._aw_done_q: Deque[Tuple[int, int, int, int]] = deque()  # (burst_idx, addr, axlen, awid)
        self._w_cur_beats: List[Tuple[int, int]] = []                # [(data64, wstrb)]
        self._w_done_q: Deque[List[Tuple[int, int]]] = deque()
        self._b_pending_q: Deque[_BRespTxn] = deque()
        self._b_active: Optional[Tuple[int, int]] = None             # (bid, bresp)

        self._arready_q: int = 0
        self._awready_q: int = 0
        self._wready_q: int = 0
        self._ar_stall_rem: int = 0
        self._aw_stall_rem: int = 0
        self._w_stall_rem: int = 0
        self._aw_post_wlast_rem: int = 0

    def drive_idle(self) -> None:
        d = self.dut
        d.m_axi_arready.value = 0
        d.m_axi_rid.value = 0
        d.m_axi_rdata.value = 0
        d.m_axi_rresp.value = 0
        d.m_axi_rlast.value = 0
        d.m_axi_rvalid.value = 0
        d.m_axi_awready.value = 0
        d.m_axi_wready.value = 0
        d.m_axi_bid.value = 0
        d.m_axi_bresp.value = 0
        d.m_axi_bvalid.value = 0
        self._arready_q = 0
        self._awready_q = 0
        self._wready_q = 0

    def set_profile(self, profile: Axi4BackpressureProfile) -> None:
        self._profile = profile
        self._rng = random.Random(profile.seed)
        self._ar_stall_rem = 0
        self._aw_stall_rem = 0
        self._w_stall_rem = 0
        self._aw_post_wlast_rem = 0

    def reset_counters(self) -> None:
        self.ar_burst_counter = 0
        self.aw_burst_counter = 0
        self.r_beat_counter = 0
        self.w_beat_counter = 0
        self.b_resp_counter = 0

    def clear_error_injections(self) -> None:
        self._r_err_rules.clear()
        self._b_err_rules.clear()

    def inject_r_error(
        self,
        *,
        resp: int = RESP_SLVERR,
        match_addr: Optional[int] = None,
        match_burst_idx: Optional[int] = None,
        match_beat_idx: Optional[int] = None,
    ) -> None:
        self._r_err_rules.append(
            _RErrorRule(
                resp=resp,
                match_addr=match_addr,
                match_burst_idx=match_burst_idx,
                match_beat_idx=match_beat_idx,
            )
        )

    def inject_b_error(
        self,
        *,
        resp: int = RESP_DECERR,
        match_addr: Optional[int] = None,
        match_burst_idx: Optional[int] = None,
    ) -> None:
        self._b_err_rules.append(
            _BErrorRule(
                resp=resp,
                match_addr=match_addr,
                match_burst_idx=match_burst_idx,
            )
        )

    # --- Sparse byte memory API ---
    def clear_memory(self) -> None:
        self._mem.clear()

    def write_bytes(self, addr: int, data: bytes | bytearray) -> None:
        base = addr & 0xFFFF_FFFF
        for i, b in enumerate(data):
            self._mem[(base + i) & 0xFFFF_FFFF] = b & 0xFF

    def read_bytes(self, addr: int, length: int, default: int = 0) -> bytes:
        base = addr & 0xFFFF_FFFF
        return bytes(self._mem.get((base + i) & 0xFFFF_FFFF, default) for i in range(length))

    def read_byte(self, addr: int, default: int = 0) -> int:
        return self._mem.get(addr & 0xFFFF_FFFF, default)

    def write_byte(self, addr: int, val: int) -> None:
        self._mem[addr & 0xFFFF_FFFF] = val & 0xFF

    def _read_u64(self, addr: int) -> int:
        val = 0
        for b in range(8):
            val |= (self._mem.get((addr + b) & 0xFFFF_FFFF, 0) & 0xFF) << (8 * b)
        return val

    def _write_u64(self, addr: int, data64: int, wstrb: int) -> None:
        for b in range(8):
            if (wstrb >> b) & 1:
                self._mem[(addr + b) & 0xFFFF_FFFF] = (data64 >> (8 * b)) & 0xFF

    def _eval_rresp(self, txn: _ArTxn, beat_idx: int) -> int:
        for rule in self._r_err_rules:
            addr_ok = (rule.match_addr is None) or (rule.match_addr == txn.addr)
            idx_ok = (rule.match_burst_idx is None) or (rule.match_burst_idx == txn.burst_idx)
            beat_ok = (rule.match_beat_idx is None) or (rule.match_beat_idx == beat_idx)
            if addr_ok and idx_ok and beat_ok:
                rule.triggered = True
                return rule.resp
        return RESP_OKAY

    def _eval_bresp(self, burst_idx: int, addr: int) -> int:
        for rule in self._b_err_rules:
            addr_ok = (rule.match_addr is None) or (rule.match_addr == addr)
            idx_ok = (rule.match_burst_idx is None) or (rule.match_burst_idx == burst_idx)
            if addr_ok and idx_ok:
                rule.triggered = True
                return rule.resp
        return RESP_OKAY

    def on_async_reset(self) -> None:
        """Immediately abort all in-flight slave activity when aresetn drops low."""
        self._clear_queues()
        self.drive_idle()

    def start(self) -> None:
        if not self._running:
            self._running = True
            self._clk_task = cocotb.start_soon(self._clk_loop())
            self._rst_task = cocotb.start_soon(self._rst_watch())

    def stop(self) -> None:
        self._running = False
        if self._clk_task is not None:
            self._clk_task.cancel()
            self._clk_task = None
        if self._rst_task is not None:
            self._rst_task.cancel()
            self._rst_task = None

    async def _rst_watch(self) -> None:
        d = self.dut
        while self._running:
            await FallingEdge(d.aresetn)
            self.on_async_reset()

    def _compute_next_r_gap(self) -> int:
        p = self._profile
        if p.r_inter_beat_gap > 0:
            return p.r_inter_beat_gap
        if p.r_gap_prob > 0.0 and self._rng.random() < p.r_gap_prob:
            return self._rng.randint(1, max(1, p.r_max_gap))
        return 0

    async def _clk_loop(self) -> None:
        d = self.dut
        rst_release_cnt = 0

        while self._running:
            await RisingEdge(d.aclk)
            if _read_bit_safe(d.aresetn) == 0:
                rst_release_cnt = 0
                self._clear_queues()
                self.drive_idle()
                continue
            if rst_release_cnt < 2:
                rst_release_cnt += 1
                self._clear_queues()
                self.drive_idle()
                continue

            p = self._profile

            # =================================================================
            # 1. Sample all current-edge inputs from DUT BEFORE driving outputs
            # =================================================================
            arvalid = _read_bit_safe(d.m_axi_arvalid)
            rready = _read_bit_safe(d.m_axi_rready)
            awvalid = _read_bit_safe(d.m_axi_awvalid)
            wvalid = _read_bit_safe(d.m_axi_wvalid)
            bready = _read_bit_safe(d.m_axi_bready)

            # ---- AR handshake ----
            ar_accepted = False
            if arvalid and self._arready_q:
                ar_accepted = True
                araddr = _read_int(d.m_axi_araddr, "m_axi_araddr")
                arlen = _read_int(d.m_axi_arlen, "m_axi_arlen")
                arid = _read_int(d.m_axi_arid, "m_axi_arid")
                lat = max(0, p.r_first_latency - 1)
                self._ar_q.append(_ArTxn(self.ar_burst_counter, araddr, arlen, arid, lat))
                self.ar_burst_counter += 1
                self._ar_stall_rem = 0

            # ---- R handshake ----
            if self._r_active is not None:
                if rready:
                    self.r_beat_counter += 1
                    assert self._r_cur is not None
                    if self._r_beat_idx == self._r_cur.axlen:
                        self._r_cur = None
                        self._r_beat_idx = 0
                    else:
                        self._r_beat_idx += 1
                        self._r_gap_rem = self._compute_next_r_gap()
                    self._r_active = None

            # ---- AW handshake ----
            aw_accepted = False
            if awvalid and self._awready_q:
                aw_accepted = True
                awaddr = _read_int(d.m_axi_awaddr, "m_axi_awaddr")
                awlen = _read_int(d.m_axi_awlen, "m_axi_awlen")
                awid = _read_int(d.m_axi_awid, "m_axi_awid")
                self._aw_done_q.append((self.aw_burst_counter, awaddr, awlen, awid))
                self.aw_burst_counter += 1
                self._aw_stall_rem = 0
                self._aw_post_wlast_rem = 0

            # ---- W handshake ----
            w_accepted = False
            if wvalid and self._wready_q:
                w_accepted = True
                wdata = _read_int(d.m_axi_wdata, "m_axi_wdata")
                wstrb = _read_int(d.m_axi_wstrb, "m_axi_wstrb")
                wlast = _read_int(d.m_axi_wlast, "m_axi_wlast")
                self._w_cur_beats.append((wdata, wstrb))
                self.w_beat_counter += 1
                self._w_stall_rem = 0
                if wlast:
                    self._w_done_q.append(self._w_cur_beats)
                    self._w_cur_beats = []
                    if p.defer_aw_until_wlast:
                        self._aw_post_wlast_rem = p.aw_post_wlast_delay

            # ---- Pair completed AW + WLAST -> commit to DRAM & enqueue B ----
            while self._aw_done_q and self._w_done_q:
                b_idx, awaddr, awlen, awid = self._aw_done_q.popleft()
                beats = self._w_done_q.popleft()
                if len(beats) != awlen + 1:
                    raise AssertionError(
                        f"SlaveMem: W burst beats ({len(beats)}) != AWLEN+1 ({awlen + 1}) @ 0x{awaddr:08X}"
                    )
                for i, (wdata, wstrb) in enumerate(beats):
                    self._write_u64(awaddr + i * 8, wdata, wstrb)
                bresp = self._eval_bresp(b_idx, awaddr)
                extra = self._rng.randint(0, p.b_max_extra_latency) if p.b_max_extra_latency > 0 else 0
                b_delay = max(0, p.b_latency - 1) + extra
                self._b_pending_q.append(_BRespTxn(awid, bresp, b_delay))

            # ---- B handshake ----
            if self._b_active is not None:
                if bready:
                    self.b_resp_counter += 1
                    self._b_active = None

            # =================================================================
            # 2. Compute & drive next-cycle slave outputs
            # =================================================================

            # ---- Next ARREADY ----
            if len(self._ar_q) >= 4:
                next_arready = 0
            elif p.ar_stall_cycles > 0:
                if arvalid and not ar_accepted:
                    if self._ar_stall_rem == 0:
                        self._ar_stall_rem = p.ar_stall_cycles
                    self._ar_stall_rem -= 1
                    next_arready = 1 if self._ar_stall_rem == 0 else 0
                else:
                    self._ar_stall_rem = 0
                    next_arready = 0
            elif p.ar_stall_prob > 0.0:
                next_arready = 0 if (self._rng.random() < p.ar_stall_prob) else 1
            else:
                next_arready = 1

            # ---- Next R beat ----
            if self._r_active is None:
                if self._r_cur is None and self._ar_q:
                    if self._ar_q[0].latency > 0:
                        self._ar_q[0].latency -= 1
                    else:
                        self._r_cur = self._ar_q.popleft()
                        self._r_beat_idx = 0
                        self._r_gap_rem = 0

                if self._r_cur is not None:
                    if self._r_gap_rem > 0:
                        self._r_gap_rem -= 1
                    else:
                        beat_addr = (self._r_cur.addr + self._r_beat_idx * 8) & 0xFFFF_FFFF
                        rdata = self._read_u64(beat_addr)
                        rresp = self._eval_rresp(self._r_cur, self._r_beat_idx)
                        rlast = 1 if (self._r_beat_idx == self._r_cur.axlen) else 0
                        self._r_active = (rdata, rresp, rlast, self._r_cur.arid)

            # ---- Next AWREADY ----
            if p.defer_aw_until_wlast:
                # Hold AWREADY=0 until AFTER WLAST has already handshaked!
                if self._w_done_q and not aw_accepted:
                    if self._aw_post_wlast_rem > 0:
                        self._aw_post_wlast_rem -= 1
                        next_awready = 0
                    else:
                        next_awready = 1
                else:
                    next_awready = 0
            elif len(self._aw_done_q) >= 4:
                next_awready = 0
            elif p.aw_stall_cycles > 0:
                if awvalid and not aw_accepted:
                    if self._aw_stall_rem == 0:
                        self._aw_stall_rem = p.aw_stall_cycles
                    self._aw_stall_rem -= 1
                    next_awready = 1 if self._aw_stall_rem == 0 else 0
                else:
                    self._aw_stall_rem = 0
                    next_awready = 0
            elif p.aw_stall_prob > 0.0:
                next_awready = 0 if (self._rng.random() < p.aw_stall_prob) else 1
            else:
                next_awready = 1

            # ---- Next WREADY ----
            if len(self._w_done_q) >= 4:
                next_wready = 0
            elif p.w_stall_cycles > 0:
                if wvalid and not w_accepted:
                    if self._w_stall_rem == 0:
                        self._w_stall_rem = p.w_stall_cycles
                    self._w_stall_rem -= 1
                    next_wready = 1 if self._w_stall_rem == 0 else 0
                else:
                    self._w_stall_rem = 0
                    next_wready = 0
            elif p.w_stall_prob > 0.0:
                next_wready = 0 if (self._rng.random() < p.w_stall_prob) else 1
            else:
                next_wready = 1

            # ---- Next B beat ----
            if self._b_active is None and self._b_pending_q:
                if self._b_pending_q[0].delay > 0:
                    self._b_pending_q[0].delay -= 1
                else:
                    bt = self._b_pending_q.popleft()
                    self._b_active = (bt.bid, bt.bresp)

            # ---- Drive all slave pins ----
            self._arready_q = next_arready
            self._awready_q = next_awready
            self._wready_q = next_wready
            d.m_axi_arready.value = next_arready
            d.m_axi_awready.value = next_awready
            d.m_axi_wready.value = next_wready

            if self._r_active is not None:
                rdata, rresp, rlast, rid = self._r_active
                d.m_axi_rvalid.value = 1
                d.m_axi_rdata.value = rdata
                d.m_axi_rresp.value = rresp
                d.m_axi_rlast.value = rlast
                d.m_axi_rid.value = rid
            else:
                d.m_axi_rvalid.value = 0

            if self._b_active is not None:
                bid, bresp = self._b_active
                d.m_axi_bvalid.value = 1
                d.m_axi_bid.value = bid
                d.m_axi_bresp.value = bresp
            else:
                d.m_axi_bvalid.value = 0
