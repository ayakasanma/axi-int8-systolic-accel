"""Comprehensive cocotb + cocotbext-axi unit tests for tpu_bus_side (Milestone M3).

Covers:
  - CSR reset values, ID, HWCFG, SCRATCH, RO/WO semantics
  - Partial byte writes via WSTRB (E20)
  - Unmapped address SLVERR & RDATA=0 (E19)
  - AXI4-Lite AW-before-W, W-before-AW, simultaneous AW+W & backpressure (E21)
  - IRQ_EN, IRQ_STATUS W1C, hardware-set priority (E22)
  - Config START validation failures -> ERR_CODE=1, zero AXI/cfg traffic (E3, E4)
  - Minimal 1x1 and tiled/strided DMA jobs with all N%8 tail WSTRB masks (E1, E2)
  - 4KB page boundary splitting and MAX_BURST splitting (E5, E6)
  - Heavy random backpressure on all AXI4 + AXI4-Lite channels & FIFOs (E7)
  - RRESP=SLVERR (E8) and BRESP=DECERR (E9) continue-and-flag error handling
  - Back-to-back jobs, START ignored while BUSY (E23), config writes while BUSY
    using snapshot (D10), and mid-job reset recovery (E27)
"""

from collections import deque
import random
import struct
import cocotb
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge, Timer
from cocotbext.axi import (
    AxiBus,
    AxiLiteBus,
    AxiLiteMaster,
    AxiResp,
    AxiBurstType,
    AxiProt,
)
from cocotbext.axi.axi_ram import AxiRamWrite, AxiRamRead
from cocotbext.axi.memory import Memory


# -----------------------------------------------------------------------------
# CSR Register Offsets (survey_2 §4.8)
# -----------------------------------------------------------------------------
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


def ceil_div(a: int, b: int) -> int:
    return (a + b - 1) // b


def decode_cfg_data(val: int) -> dict:
    return {
        "dim_m":       (val >> 0) & 0xFFFF,
        "dim_n":       (val >> 16) & 0xFFFF,
        "dim_k":       (val >> 32) & 0xFFFF,
        "rq_mult":     (val >> 48) & 0x7FFF_FFFF,
        "rq_shift":    (val >> 79) & 0x3F,
        "rq_zp":       (val >> 85) & 0xFF,
        "relu_en":     (val >> 93) & 0x1,
        "pingpong_en": (val >> 94) & 0x1,
        "cg_disable":  (val >> 95) & 0x1,
    }


def encode_done_data(cycles: int, active: int, stall: int) -> int:
    return (
        ((stall & 0xFFFF_FFFF) << 64)
        | ((active & 0xFFFF_FFFF) << 32)
        | (cycles & 0xFFFF_FFFF)
    )


def random_pause_gen(seed: int, stall_prob: float, max_run: int = 12):
    rng = random.Random(seed)
    while True:
        if rng.random() < stall_prob:
            for _ in range(rng.randint(1, max_run)):
                yield 1
        yield 0


# -----------------------------------------------------------------------------
# Custom Error-Injecting & Burst-Tracing AXI4 RAM Slave (wraps cocotbext-axi)
# -----------------------------------------------------------------------------
class TracingAxiRamWrite(AxiRamWrite):
    def __init__(self, *args, **kwargs):
        self.burst_log = []
        self.error_addrs = {}  # addr -> AxiResp
        super().__init__(*args, **kwargs)

    async def _process_write(self):
        while True:
            aw = await self.aw_channel.recv()

            awid = int(getattr(aw, "awid", 0))
            addr = int(aw.awaddr)
            length = int(getattr(aw, "awlen", 0))
            size = int(getattr(aw, "awsize", self.max_burst_size))
            burst = AxiBurstType(int(getattr(aw, "awburst", AxiBurstType.INCR)))

            self.burst_log.append((addr, length + 1))

            num_bytes = 2**size
            assert 0 < num_bytes <= self.byte_lanes
            aligned_addr = (addr // num_bytes) * num_bytes
            beats = length + 1
            transfer_size = num_bytes * beats

            if burst == AxiBurstType.INCR:
                assert 0x1000 - (aligned_addr & 0xFFF) >= transfer_size, (
                    f"AW 4KB crossing: addr=0x{aligned_addr:08x}, bytes={transfer_size}"
                )

            cur_addr = aligned_addr
            b = self.b_channel._transaction_obj()
            b.bid = awid
            b.bresp = self.error_addrs.get(addr, AxiResp.OKAY)

            for n in range(beats):
                cur_word_addr = (cur_addr // self.byte_lanes) * self.byte_lanes
                w = await self.w_channel.recv()
                data = int(w.wdata).to_bytes(self.byte_lanes, "little")
                strb = int(getattr(w, "wstrb", self.strb_mask))
                last = int(w.wlast)

                assert last == (n == beats - 1), f"WLAST mismatch at beat {n}/{beats}"

                for i in range(self.byte_lanes):
                    if strb & (1 << i):
                        await self._write(cur_word_addr + i, data[i : i + 1])

                cur_addr += num_bytes

            await self.b_channel.send(b)


class TracingAxiRamRead(AxiRamRead):
    def __init__(self, *args, **kwargs):
        self.burst_log = []
        self.error_addrs = {}  # addr -> AxiResp
        super().__init__(*args, **kwargs)

    async def _process_read(self):
        while True:
            ar = await self.ar_channel.recv()

            arid = int(getattr(ar, "arid", 0))
            addr = int(ar.araddr)
            length = int(getattr(ar, "arlen", 0))
            size = int(getattr(ar, "arsize", self.max_burst_size))
            burst = AxiBurstType(int(getattr(ar, "arburst", AxiBurstType.INCR)))

            self.burst_log.append((addr, length + 1))

            num_bytes = 2**size
            assert 0 < num_bytes <= self.byte_lanes
            aligned_addr = (addr // num_bytes) * num_bytes
            beats = length + 1
            transfer_size = num_bytes * beats

            if burst == AxiBurstType.INCR:
                assert 0x1000 - (aligned_addr & 0xFFF) >= transfer_size, (
                    f"AR 4KB crossing: addr=0x{aligned_addr:08x}, bytes={transfer_size}"
                )

            cur_addr = aligned_addr
            inj_resp = self.error_addrs.get(addr, AxiResp.OKAY)

            for n in range(beats):
                cur_word_addr = (cur_addr // self.byte_lanes) * self.byte_lanes
                r = self.r_channel._transaction_obj()
                r.rid = arid
                r.rlast = int(n == beats - 1)
                r.rresp = inj_resp
                data = await self._read(cur_word_addr, self.byte_lanes)
                r.rdata = int.from_bytes(data, "little")
                await self.r_channel.send(r)
                cur_addr += num_bytes


class TracingAxiRam(Memory):
    def __init__(self, bus, clock, reset=None, reset_active_level=True, size=2**20):
        super().__init__(size=size)
        self.write_if = TracingAxiRamWrite(
            bus.write, clock, reset, reset_active_level, mem=self.mem
        )
        self.read_if = TracingAxiRamRead(
            bus.read, clock, reset, reset_active_level, mem=self.mem
        )

    def clear_logs(self):
        self.write_if.burst_log.clear()
        self.read_if.burst_log.clear()

    def clear_errors(self):
        self.write_if.error_addrs.clear()
        self.read_if.error_addrs.clear()


# -----------------------------------------------------------------------------
# Behavioral Async FIFO Models (with pessimistic CDC credit sync delay!)
# -----------------------------------------------------------------------------
class InFifoModel:
    """Models bus->core async_fifo write side (in_wdata/wvalid/wready/wfree)."""

    def __init__(self, dut, depth: int = 32, sync_delay: int = 2):
        self.dut = dut
        self.depth = depth
        self.sync_delay = sync_delay
        self.queue = deque()
        self.rptr = 0
        self.wptr = 0
        self._rptr_pipe = deque([0] * sync_delay, maxlen=max(1, sync_delay))
        self.dut.in_wready.value = 1
        self.dut.in_wfree.value = depth

    def reset(self):
        self.queue.clear()
        self.rptr = 0
        self.wptr = 0
        self._rptr_pipe = deque([0] * self.sync_delay, maxlen=max(1, self.sync_delay))
        self.dut.in_wready.value = 1
        self.dut.in_wfree.value = self.depth

    def pop_word(self):
        assert len(self.queue) > 0
        val = self.queue.popleft()
        self.rptr += 1
        return val

    def count(self) -> int:
        return len(self.queue)

    async def run(self):
        while True:
            await RisingEdge(self.dut.aclk)
            if int(self.dut.bus_rst_n.value) == 0:
                self.reset()
                continue

            wvalid = int(self.dut.in_wvalid.value)
            wready = int(self.dut.in_wready.value)

            # Credit gating guarantee: in_wready must always be 1 when DMA pushes
            assert not (wvalid and not wready), (
                "IN FIFO stalled during active DMA R beat (credit check bug!)"
            )

            if wvalid and wready:
                wdata = int(self.dut.in_wdata.value)
                self.queue.append(wdata)
                self.wptr += 1
                assert len(self.queue) <= self.depth, "IN FIFO overflow!"

            # Pessimistic rptr sync into write domain
            if self.sync_delay > 0:
                rptr_sync = self._rptr_pipe[0]
                self._rptr_pipe.append(self.rptr)
            else:
                rptr_sync = self.rptr

            used_pess = self.wptr - rptr_sync
            wfree = max(0, self.depth - used_pess)
            self.dut.in_wfree.value = wfree
            self.dut.in_wready.value = 1 if wfree > 0 else 0


class OutFifoModel:
    """Models core->bus FWFT async_fifo read side (out_rdata/rvalid/rready/ravail)."""

    def __init__(self, dut, depth: int = 32, sync_delay: int = 2):
        self.dut = dut
        self.depth = depth
        self.sync_delay = sync_delay
        self.queue = deque()
        self.wptr = 0
        self.rptr = 0
        self._wptr_pipe = deque([0] * sync_delay, maxlen=max(1, sync_delay))
        self.dut.out_rdata.value = 0
        self.dut.out_rvalid.value = 0
        self.dut.out_ravail.value = 0

    def reset(self):
        self.queue.clear()
        self.wptr = 0
        self.rptr = 0
        self._wptr_pipe = deque([0] * self.sync_delay, maxlen=max(1, self.sync_delay))
        self.dut.out_rdata.value = 0
        self.dut.out_rvalid.value = 0
        self.dut.out_ravail.value = 0

    def can_push(self) -> bool:
        return len(self.queue) < self.depth

    def push_word(self, word: int):
        assert len(self.queue) < self.depth
        self.queue.append(word & 0xFFFF_FFFF_FFFF_FFFF)
        self.wptr += 1

    async def run(self):
        while True:
            await RisingEdge(self.dut.aclk)
            if int(self.dut.bus_rst_n.value) == 0:
                self.reset()
                continue

            rvalid = int(self.dut.out_rvalid.value)
            rready = int(self.dut.out_rready.value)

            # Credit gating guarantee: out_rvalid must be 1 whenever DMA pops
            assert not (rready and not rvalid), (
                "OUT FIFO underflow during active DMA W beat (credit check bug!)"
            )

            if rvalid and rready:
                self.queue.popleft()
                self.rptr += 1

            # Pessimistic wptr sync into read domain
            if self.sync_delay > 0:
                wptr_sync = self._wptr_pipe[0]
                self._wptr_pipe.append(self.wptr)
            else:
                wptr_sync = self.wptr

            ravail = max(0, wptr_sync - self.rptr)
            self.dut.out_ravail.value = ravail
            if ravail > 0:
                self.dut.out_rvalid.value = 1
                self.dut.out_rdata.value = self.queue[0]
            else:
                self.dut.out_rvalid.value = 0
                self.dut.out_rdata.value = 0


# -----------------------------------------------------------------------------
# Testbench Fixture Harness
# -----------------------------------------------------------------------------
class BusSideEnv:
    def __init__(self, dut, ram_size: int = 2**18, fifo_sync_delay: int = 2):
        self.dut = dut
        self.axil = AxiLiteMaster(
            AxiLiteBus.from_prefix(dut, "s_axil"),
            dut.aclk,
            dut.bus_rst_n,
            reset_active_level=False,
        )
        self.ram = TracingAxiRam(
            AxiBus.from_prefix(dut, "m_axi"),
            dut.aclk,
            dut.bus_rst_n,
            reset_active_level=False,
            size=ram_size,
        )
        self.in_fifo = InFifoModel(dut, depth=32, sync_delay=fifo_sync_delay)
        self.out_fifo = OutFifoModel(dut, depth=32, sync_delay=fifo_sync_delay)
        self._tasks = []

    async def start(self):
        cocotb.start_soon(Clock(self.dut.aclk, 10, unit="ns").start())
        self.dut.cfg_ready.value = 1
        self.dut.done_valid.value = 0
        self.dut.done_data.value = 0
        self.dut.core_busy_sync.value = 0
        self._tasks.append(cocotb.start_soon(self.in_fifo.run()))
        self._tasks.append(cocotb.start_soon(self.out_fifo.run()))
        await self.reset()

    async def reset(self, cycles: int = 5):
        self.dut.bus_rst_n.value = 0
        self.dut.cfg_ready.value = 1
        self.dut.done_valid.value = 0
        self.dut.done_data.value = 0
        self.dut.core_busy_sync.value = 0
        self.in_fifo.reset()
        self.out_fifo.reset()
        for _ in range(cycles):
            await RisingEdge(self.dut.aclk)
        self.dut.bus_rst_n.value = 1
        await RisingEdge(self.dut.aclk)
        await RisingEdge(self.dut.aclk)

    async def csr_write(self, addr: int, val: int) -> AxiResp:
        resp = await self.axil.write(addr, (val & 0xFFFF_FFFF).to_bytes(4, "little"))
        return resp.resp

    async def csr_read(self, addr: int) -> int:
        resp = await self.axil.read(addr, 4)
        assert resp.resp == AxiResp.OKAY, f"CSR read 0x{addr:03x} returned {resp.resp}"
        return int.from_bytes(resp.data, "little")

    async def csr_read_raw(self, addr: int):
        resp = await self.axil.read(addr, 4)
        val = int.from_bytes(resp.data, "little")
        return val, resp.resp

    async def program_job(
        self,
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
        rq_mult: int = 1,
        rq_shift: int = 0,
        rq_zp: int = 0,
        cfg: int = 0x2,
    ):
        for off, val in [
            (REG_DIM_M, M),
            (REG_DIM_N, N),
            (REG_DIM_K, K),
            (REG_A_ADDR, a_addr),
            (REG_A_STRIDE, a_stride),
            (REG_W_ADDR, w_addr),
            (REG_W_STRIDE, w_stride),
            (REG_BIAS_ADDR, bias_addr),
            (REG_C_ADDR, c_addr),
            (REG_C_STRIDE, c_stride),
            (REG_RQ_MULT, rq_mult),
            (REG_RQ_SHIFT, rq_shift),
            (REG_RQ_ZP, rq_zp),
            (REG_CFG, cfg),
        ]:
            resp = await self.csr_write(off, val)
            assert resp == AxiResp.OKAY, f"CSR write 0x{off:03x} failed: {resp}"

    async def run_stub_core(
        self,
        exp_cfg: dict,
        w_bytes: bytes,
        bias_bytes: bytes,
        a_bytes: bytes,
        c_words: list,
        perf_tuple=(1234, 900, 120),
        cfg_delay: int = 0,
        drain_stall_prob: float = 0.0,
        push_stall_prob: float = 0.0,
        seed: int = 42,
    ):
        """Stub core: verifies cfg_data & IN FIFO stream order, drives OUT FIFO & done_valid."""
        rng = random.Random(seed)
        dut = self.dut

        # 1. Wait for cfg_valid (with optional cfg_ready backpressure)
        if cfg_delay > 0:
            dut.cfg_ready.value = 0
            while int(dut.cfg_valid.value) == 0:
                await RisingEdge(dut.aclk)
            captured_initial = int(dut.cfg_data.value)
            for _ in range(cfg_delay):
                await RisingEdge(dut.aclk)
                assert int(dut.cfg_valid.value) == 1, "cfg_valid dropped under backpressure!"
                assert int(dut.cfg_data.value) == captured_initial, "cfg_data unstable!"
            dut.cfg_ready.value = 1
            await RisingEdge(dut.aclk)
            got_cfg = decode_cfg_data(int(dut.cfg_data.value))
        else:
            dut.cfg_ready.value = 1
            while True:
                await RisingEdge(dut.aclk)
                if int(dut.cfg_valid.value) == 1:
                    got_cfg = decode_cfg_data(int(dut.cfg_data.value))
                    break

        for k, v in exp_cfg.items():
            assert got_cfg[k] == v, f"cfg_data.{k} mismatch: got {got_cfg[k]}, exp {v}"

        dut.core_busy_sync.value = 1

        M = exp_cfg["dim_m"]
        N = exp_cfg["dim_n"]
        K = exp_cfg["dim_k"]
        NT = ceil_div(N, 8)
        KT = ceil_div(K, 8)
        BIAS_W = ceil_div(N, 2)

        # 2. Drain IN FIFO in exact normative stream order: W -> Bias -> A
        in_words = []
        total_in = K * NT + BIAS_W + M * KT
        while len(in_words) < total_in:
            if self.in_fifo.count() > 0 and rng.random() >= drain_stall_prob:
                in_words.append(self.in_fifo.pop_word())
            await RisingEdge(dut.aclk)

        # Verify W bytes
        idx = 0
        for k in range(K):
            for nt in range(NT):
                word = in_words[idx]
                idx += 1
                for lane in range(8):
                    n = nt * 8 + lane
                    if n < N:
                        got_b = (word >> (8 * lane)) & 0xFF
                        exp_b = w_bytes[k * N + n]
                        assert got_b == exp_b, (
                            f"W mismatch at (k={k}, n={n}): got 0x{got_b:02x}, exp 0x{exp_b:02x}"
                        )

        # Verify Bias bytes
        for j in range(BIAS_W):
            word = in_words[idx]
            idx += 1
            for half in range(2):
                n = j * 2 + half
                if n < N:
                    got_b = (word >> (32 * half)) & 0xFFFF_FFFF
                    exp_b = struct.unpack_from("<I", bias_bytes, n * 4)[0]
                    assert got_b == exp_b, (
                        f"Bias mismatch at n={n}: got 0x{got_b:08x}, exp 0x{exp_b:08x}"
                    )

        # Verify A bytes
        for m in range(M):
            for kt in range(KT):
                word = in_words[idx]
                idx += 1
                for lane in range(8):
                    k = kt * 8 + lane
                    if k < K:
                        got_b = (word >> (8 * lane)) & 0xFF
                        exp_b = a_bytes[m * K + k]
                        assert got_b == exp_b, (
                            f"A mismatch at (m={m}, k={k}): got 0x{got_b:02x}, exp 0x{exp_b:02x}"
                        )

        # 3. Push C words into OUT FIFO
        assert len(c_words) == M * NT
        c_idx = 0
        while c_idx < len(c_words):
            if self.out_fifo.can_push() and rng.random() >= push_stall_prob:
                self.out_fifo.push_word(c_words[c_idx])
                c_idx += 1
            await RisingEdge(dut.aclk)

        # 4. Pulse done_valid for 1 cycle with perf counters
        dut.done_data.value = encode_done_data(*perf_tuple)
        dut.done_valid.value = 1
        await RisingEdge(dut.aclk)
        dut.done_valid.value = 0
        dut.core_busy_sync.value = 0


def populate_dram_matrices(
    ram: TracingAxiRam,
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
    seed: int = 1,
    sentinel: int = 0xA5,
):
    """Fill DRAM with deterministic A, W, Bias, and sentinel-filled C region."""
    rng = random.Random(seed)
    a_bytes = bytes(rng.randrange(256) for _ in range(M * K))
    w_bytes = bytes(rng.randrange(256) for _ in range(K * N))
    bias_bytes = bytes(rng.randrange(256) for _ in range(N * 4))
    c_bytes = bytes(rng.randrange(256) for _ in range(M * N))

    # Write A rows with stride padding
    for m in range(M):
        ram.write(a_addr + m * a_stride, bytes([0xEE] * a_stride))
        ram.write(a_addr + m * a_stride, a_bytes[m * K : (m + 1) * K])

    # Write W rows with stride padding
    for k in range(K):
        ram.write(w_addr + k * w_stride, bytes([0xDD] * w_stride))
        ram.write(w_addr + k * w_stride, w_bytes[k * N : (k + 1) * N])

    # Write Bias
    bias_pad = ceil_div(N, 2) * 8
    ram.write(bias_addr, bytes([0xCC] * bias_pad))
    ram.write(bias_addr, bias_bytes)

    # Sentinel-fill C region (including guard bytes before & after)
    guard = 16
    c_start = max(0, c_addr - guard)
    c_span = (c_addr - c_start) + M * c_stride + guard
    ram.write(c_start, bytes([sentinel] * c_span))

    # Pack C words (bytes n >= N set to 0)
    NT = ceil_div(N, 8)
    c_words = []
    for m in range(M):
        for nt in range(NT):
            word = 0
            for lane in range(8):
                n = nt * 8 + lane
                if n < N:
                    word |= c_bytes[m * N + n] << (8 * lane)
            c_words.append(word)

    return a_bytes, w_bytes, bias_bytes, c_bytes, c_words


def verify_dram_c(
    ram: TracingAxiRam,
    M: int,
    N: int,
    c_addr: int,
    c_stride: int,
    c_bytes: bytes,
    sentinel: int = 0xA5,
):
    """Verify every C byte and verify sentinel bytes in tails/strides are untouched."""
    guard = 16
    if c_addr >= guard:
        pre = ram.read(c_addr - guard, guard)
        assert pre == bytes([sentinel] * guard), "Bytes before C_ADDR corrupted!"

    for m in range(M):
        row = ram.read(c_addr + m * c_stride, c_stride)
        exp_row = c_bytes[m * N : (m + 1) * N]
        assert row[:N] == exp_row, f"C data mismatch in row {m}"
        if c_stride > N:
            tail = row[N:]
            assert tail == bytes([sentinel] * (c_stride - N)), (
                f"C tail/stride sentinel corrupted in row {m}: {tail.hex()}"
            )

    post = ram.read(c_addr + M * c_stride, guard)
    assert post == bytes([sentinel] * guard), "Bytes after C region corrupted!"


# =============================================================================
# TEST 1: CSR Reset Values, ID, HWCFG, SCRATCH, RO/WO Semantics
# =============================================================================
@cocotb.test()
async def test_csr_reset_id_hwcfg_scratch(dut):
    env = BusSideEnv(dut)
    await env.start()

    assert await env.csr_read(REG_ID) == ID_EXPECTED
    assert await env.csr_read(REG_HWCFG) == HWCFG_EXPECTED
    assert await env.csr_read(REG_CTRL) == 0
    assert await env.csr_read(REG_CFG) == 0x2  # PINGPONG_EN=1
    assert await env.csr_read(REG_STATUS) == 0
    assert await env.csr_read(REG_IRQ_EN) == 0
    assert await env.csr_read(REG_IRQ_STATUS) == 0
    assert await env.csr_read(REG_SCRATCH) == 0
    assert int(dut.irq.value) == 0

    # SCRATCH RW
    assert await env.csr_write(REG_SCRATCH, 0xCAFE_BABE) == AxiResp.OKAY
    assert await env.csr_read(REG_SCRATCH) == 0xCAFE_BABE

    # RO writes ignored with OKAY
    assert await env.csr_write(REG_ID, 0xDEAD_BEEF) == AxiResp.OKAY
    assert await env.csr_read(REG_ID) == ID_EXPECTED
    assert await env.csr_write(REG_HWCFG, 0x1234_5678) == AxiResp.OKAY
    assert await env.csr_read(REG_HWCFG) == HWCFG_EXPECTED
    assert await env.csr_write(REG_STATUS, 0xFFFF_FFFF) == AxiResp.OKAY
    assert await env.csr_read(REG_STATUS) == 0

    # Field masking: RQ_MULT bit 31 RAZ/WI, RQ_SHIFT 6b, RQ_ZP 8b, CFG 3b, DIM 16b
    assert await env.csr_write(REG_RQ_MULT, 0xFFFF_FFFF) == AxiResp.OKAY
    assert await env.csr_read(REG_RQ_MULT) == 0x7FFF_FFFF
    assert await env.csr_write(REG_RQ_SHIFT, 0xFF) == AxiResp.OKAY
    assert await env.csr_read(REG_RQ_SHIFT) == 0x3F
    assert await env.csr_write(REG_RQ_ZP, 0xFFFF_AB55) == AxiResp.OKAY
    assert await env.csr_read(REG_RQ_ZP) == 0x55
    assert await env.csr_write(REG_CFG, 0xFFFF_FFFF) == AxiResp.OKAY
    assert await env.csr_read(REG_CFG) == 0x7
    assert await env.csr_write(REG_DIM_M, 0xDEAD_1234) == AxiResp.OKAY
    assert await env.csr_read(REG_DIM_M) == 0x1234

    # STATUS.CORE_BUSY mirrors core_busy_sync
    dut.core_busy_sync.value = 1
    await RisingEdge(dut.aclk)
    assert (await env.csr_read(REG_STATUS) >> 16) & 1 == 1
    dut.core_busy_sync.value = 0
    await RisingEdge(dut.aclk)
    assert (await env.csr_read(REG_STATUS) >> 16) & 1 == 0


# =============================================================================
# TEST 2: Partial Byte Writes via WSTRB (E20)
# =============================================================================
@cocotb.test()
async def test_csr_wstrb_partial_writes(dut):
    env = BusSideEnv(dut)
    await env.start()

    # Initialize A_ADDR to 0x11223344
    assert await env.csr_write(REG_A_ADDR, 0x1122_3344) == AxiResp.OKAY
    assert await env.csr_read(REG_A_ADDR) == 0x1122_3344

    # Byte 0 only (E20: WSTRB=0b0001)
    resp = await env.axil.write(REG_A_ADDR + 0, bytes([0xAA]))
    assert resp.resp == AxiResp.OKAY
    assert await env.csr_read(REG_A_ADDR) == 0x1122_33AA

    # Byte 1 only (WSTRB=0b0010)
    resp = await env.axil.write(REG_A_ADDR + 1, bytes([0xBB]))
    assert resp.resp == AxiResp.OKAY
    assert await env.csr_read(REG_A_ADDR) == 0x1122_BBAA

    # Byte 2 only (WSTRB=0b0100)
    resp = await env.axil.write(REG_A_ADDR + 2, bytes([0xCC]))
    assert resp.resp == AxiResp.OKAY
    assert await env.csr_read(REG_A_ADDR) == 0x11CC_BBAA

    # Byte 3 only (WSTRB=0b1000)
    resp = await env.axil.write(REG_A_ADDR + 3, bytes([0xDD]))
    assert resp.resp == AxiResp.OKAY
    assert await env.csr_read(REG_A_ADDR) == 0xDDCC_BBAA

    # Halfword write to bytes 1..2 on SCRATCH
    assert await env.csr_write(REG_SCRATCH, 0x0102_0304) == AxiResp.OKAY
    resp = await env.axil.write(REG_SCRATCH + 1, bytes([0xF1, 0xF2]))
    assert resp.resp == AxiResp.OKAY
    assert await env.csr_read(REG_SCRATCH) == 0x01F2_F104

    # Partial byte write on RQ_MULT byte 3 (bit 31 still RAZ/WI)
    assert await env.csr_write(REG_RQ_MULT, 0x1234_5678) == AxiResp.OKAY
    resp = await env.axil.write(REG_RQ_MULT + 3, bytes([0xFF]))
    assert resp.resp == AxiResp.OKAY
    assert await env.csr_read(REG_RQ_MULT) == 0x7F34_5678

    # Writing CFG byte 1 (wstrb[0]==0) must not alter CFG[2:0]
    assert await env.csr_write(REG_CFG, 0x5) == AxiResp.OKAY
    resp = await env.axil.write(REG_CFG + 1, bytes([0x00]))
    assert resp.resp == AxiResp.OKAY
    assert await env.csr_read(REG_CFG) == 0x5


# =============================================================================
# TEST 3: Unmapped Addresses -> SLVERR & RDATA=0 (E19)
# =============================================================================
@cocotb.test()
async def test_csr_unmapped_slverr(dut):
    env = BusSideEnv(dut)
    await env.start()

    assert await env.csr_write(REG_SCRATCH, 0x5A5A_A5A5) == AxiResp.OKAY

    for bad_addr in [0x01C, 0x02C, 0x04C, 0x05C, 0x080, 0x100, 0x800, 0xFFC]:
        wresp = await env.csr_write(bad_addr, 0xDEAD_BEEF)
        assert wresp == AxiResp.SLVERR, f"Expected SLVERR write at 0x{bad_addr:03x}, got {wresp}"

        val, rresp = await env.csr_read_raw(bad_addr)
        assert rresp == AxiResp.SLVERR, f"Expected SLVERR read at 0x{bad_addr:03x}, got {rresp}"
        assert val == 0, f"Expected RDATA=0 at 0x{bad_addr:03x}, got 0x{val:08x}"

    # Verify mapped registers untouched
    assert await env.csr_read(REG_SCRATCH) == 0x5A5A_A5A5


# =============================================================================
# TEST 4: AXI4-Lite AW/W Arrival Orders & B/R Backpressure (E21)
# =============================================================================
@cocotb.test()
async def test_csr_aw_w_ordering(dut):
    """Manually drive s_axil signals to test W-before-AW, AW-before-W, simultaneous,
    and BREADY/RREADY backpressure with SVA active."""
    cocotb.start_soon(Clock(dut.aclk, 10, unit="ns").start())

    # Initialize all inputs cleanly
    dut.bus_rst_n.value = 0
    dut.s_axil_awaddr.value = 0
    dut.s_axil_awprot.value = 0
    dut.s_axil_awvalid.value = 0
    dut.s_axil_wdata.value = 0
    dut.s_axil_wstrb.value = 0
    dut.s_axil_wvalid.value = 0
    dut.s_axil_bready.value = 0
    dut.s_axil_araddr.value = 0
    dut.s_axil_arprot.value = 0
    dut.s_axil_arvalid.value = 0
    dut.s_axil_rready.value = 0
    dut.m_axi_awready.value = 0
    dut.m_axi_wready.value = 0
    dut.m_axi_bid.value = 0
    dut.m_axi_bresp.value = 0
    dut.m_axi_bvalid.value = 0
    dut.m_axi_arready.value = 0
    dut.m_axi_rid.value = 0
    dut.m_axi_rdata.value = 0
    dut.m_axi_rresp.value = 0
    dut.m_axi_rlast.value = 0
    dut.m_axi_rvalid.value = 0
    dut.cfg_ready.value = 1
    dut.done_valid.value = 0
    dut.done_data.value = 0
    dut.in_wready.value = 1
    dut.in_wfree.value = 32
    dut.out_rdata.value = 0
    dut.out_rvalid.value = 0
    dut.out_ravail.value = 0
    dut.core_busy_sync.value = 0

    for _ in range(4):
        await RisingEdge(dut.aclk)
    dut.bus_rst_n.value = 1
    await RisingEdge(dut.aclk)

    async def raw_read(addr: int, rready_delay: int = 3):
        dut.s_axil_araddr.value = addr
        dut.s_axil_arvalid.value = 1
        dut.s_axil_rready.value = 0
        while True:
            await RisingEdge(dut.aclk)
            if int(dut.s_axil_arready.value):
                break
        dut.s_axil_arvalid.value = 0
        # Wait for RVALID and stall RREADY
        while int(dut.s_axil_rvalid.value) == 0:
            await RisingEdge(dut.aclk)
        rdata0 = int(dut.s_axil_rdata.value)
        rresp0 = int(dut.s_axil_rresp.value)
        for _ in range(rready_delay):
            await RisingEdge(dut.aclk)
            assert int(dut.s_axil_rvalid.value) == 1
            assert int(dut.s_axil_rdata.value) == rdata0
            assert int(dut.s_axil_rresp.value) == rresp0
        dut.s_axil_rready.value = 1
        await RisingEdge(dut.aclk)
        dut.s_axil_rready.value = 0
        await RisingEdge(dut.aclk)
        return rdata0, rresp0

    # Case A: W strictly before AW (4-cycle gap), plus 3-cycle BREADY stall
    dut.s_axil_wdata.value = 0x1111_2222
    dut.s_axil_wstrb.value = 0xF
    dut.s_axil_wvalid.value = 1
    dut.s_axil_bready.value = 0
    while True:
        await RisingEdge(dut.aclk)
        if int(dut.s_axil_wready.value):
            break
    dut.s_axil_wvalid.value = 0
    for _ in range(4):
        await RisingEdge(dut.aclk)
        assert int(dut.s_axil_bvalid.value) == 0, "BVALID must wait for AW!"
    dut.s_axil_awaddr.value = REG_SCRATCH
    dut.s_axil_awvalid.value = 1
    while True:
        await RisingEdge(dut.aclk)
        if int(dut.s_axil_awready.value):
            break
    dut.s_axil_awvalid.value = 0
    while int(dut.s_axil_bvalid.value) == 0:
        await RisingEdge(dut.aclk)
    for _ in range(3):
        await RisingEdge(dut.aclk)
        assert int(dut.s_axil_bvalid.value) == 1
        assert int(dut.s_axil_bresp.value) == 0
    dut.s_axil_bready.value = 1
    await RisingEdge(dut.aclk)
    dut.s_axil_bready.value = 0
    await RisingEdge(dut.aclk)
    assert await raw_read(REG_SCRATCH) == (0x1111_2222, 0)

    # Case B: AW strictly before W (4-cycle gap)
    dut.s_axil_awaddr.value = REG_SCRATCH
    dut.s_axil_awvalid.value = 1
    dut.s_axil_bready.value = 0
    while True:
        await RisingEdge(dut.aclk)
        if int(dut.s_axil_awready.value):
            break
    dut.s_axil_awvalid.value = 0
    for _ in range(4):
        await RisingEdge(dut.aclk)
        assert int(dut.s_axil_bvalid.value) == 0, "BVALID must wait for W!"
    dut.s_axil_wdata.value = 0x3333_4444
    dut.s_axil_wstrb.value = 0xF
    dut.s_axil_wvalid.value = 1
    while True:
        await RisingEdge(dut.aclk)
        if int(dut.s_axil_wready.value):
            break
    dut.s_axil_wvalid.value = 0
    while int(dut.s_axil_bvalid.value) == 0:
        await RisingEdge(dut.aclk)
    assert int(dut.s_axil_bresp.value) == 0
    dut.s_axil_bready.value = 1
    await RisingEdge(dut.aclk)
    dut.s_axil_bready.value = 0
    await RisingEdge(dut.aclk)
    assert await raw_read(REG_SCRATCH) == (0x3333_4444, 0)

    # Case C: Simultaneous AW + W on unmapped address -> SLVERR
    dut.s_axil_awaddr.value = 0x800
    dut.s_axil_awvalid.value = 1
    dut.s_axil_wdata.value = 0x5555_6666
    dut.s_axil_wstrb.value = 0xF
    dut.s_axil_wvalid.value = 1
    dut.s_axil_bready.value = 1
    await RisingEdge(dut.aclk)
    assert int(dut.s_axil_awready.value) == 1
    assert int(dut.s_axil_wready.value) == 1
    dut.s_axil_awvalid.value = 0
    dut.s_axil_wvalid.value = 0
    await RisingEdge(dut.aclk)
    assert int(dut.s_axil_bvalid.value) == 1
    assert int(dut.s_axil_bresp.value) == 2  # SLVERR
    dut.s_axil_bready.value = 0
    await RisingEdge(dut.aclk)
    assert await raw_read(0x800) == (0, 2)


# =============================================================================
# TEST 5: IRQ Masking & RW1C Semantics (E22)
# =============================================================================
@cocotb.test()
async def test_csr_irq_and_w1c(dut):
    env = BusSideEnv(dut)
    await env.start()

    # Trigger CFG error with IRQ_EN=0
    assert await env.csr_write(REG_IRQ_EN, 0x0) == AxiResp.OKAY
    assert await env.csr_write(REG_CTRL, 0x1) == AxiResp.OKAY  # M=N=K=0 -> ERR_CFG
    assert (await env.csr_read(REG_IRQ_STATUS)) == 0x2
    assert int(dut.irq.value) == 0, "irq must stay 0 when ERR_IE=0"

    # Enable ERR_IE -> irq rises immediately
    assert await env.csr_write(REG_IRQ_EN, 0x2) == AxiResp.OKAY
    await RisingEdge(dut.aclk)
    assert int(dut.irq.value) == 1

    # W1C on byte 1 (wstrb[0]==0) must NOT clear IRQ_STATUS[1]
    resp = await env.axil.write(REG_IRQ_STATUS + 1, bytes([0xFF]))
    assert resp.resp == AxiResp.OKAY
    assert (await env.csr_read(REG_IRQ_STATUS)) == 0x2
    assert int(dut.irq.value) == 1

    # W1C bit 0 only must NOT clear bit 1
    assert await env.csr_write(REG_IRQ_STATUS, 0x1) == AxiResp.OKAY
    assert (await env.csr_read(REG_IRQ_STATUS)) == 0x2

    # W1C bit 1 clears IRQ_STATUS.ERR and deasserts irq
    assert await env.csr_write(REG_IRQ_STATUS, 0x2) == AxiResp.OKAY
    await RisingEdge(dut.aclk)
    assert (await env.csr_read(REG_IRQ_STATUS)) == 0x0
    assert int(dut.irq.value) == 0

    # Now test DONE IRQ (E22) with IRQ_EN=0 -> enable -> W1C
    assert await env.csr_write(REG_IRQ_EN, 0x0) == AxiResp.OKAY
    a_b, w_b, b_b, c_b, c_w = populate_dram_matrices(
        env.ram, 1, 1, 1, 0x1000, 8, 0x2000, 8, 0x3000, 0x4000, 8
    )
    await env.program_job(1, 1, 1, 0x1000, 8, 0x2000, 8, 0x3000, 0x4000, 8)
    core_task = cocotb.start_soon(
        env.run_stub_core(
            {"dim_m": 1, "dim_n": 1, "dim_k": 1}, w_b, b_b, a_b, c_w
        )
    )
    assert await env.csr_write(REG_CTRL, 0x1) == AxiResp.OKAY
    await core_task
    for _ in range(50):
        st = await env.csr_read(REG_STATUS)
        if (st & 0x1) == 0 and (st & 0x2) != 0:
            break
        await RisingEdge(dut.aclk)
    assert (await env.csr_read(REG_IRQ_STATUS)) == 0x1
    assert int(dut.irq.value) == 0

    # Enable DONE_IE -> irq rises
    assert await env.csr_write(REG_IRQ_EN, 0x1) == AxiResp.OKAY
    await RisingEdge(dut.aclk)
    assert int(dut.irq.value) == 1

    # Clear DONE_IRQ via W1C -> irq drops
    assert await env.csr_write(REG_IRQ_STATUS, 0x1) == AxiResp.OKAY
    await RisingEdge(dut.aclk)
    assert int(dut.irq.value) == 0
    assert (await env.csr_read(REG_IRQ_STATUS)) == 0x0


# =============================================================================
# TEST 6: Config Validation Failures (E3, E4) -> ERR_CODE=1, Zero AXI Traffic
# =============================================================================
@cocotb.test()
async def test_cfg_validation_errors(dut):
    env = BusSideEnv(dut)
    await env.start()

    # Baseline valid parameters
    base = dict(
        M=8, N=8, K=8,
        a_addr=0x1000, a_stride=8,
        w_addr=0x2000, w_stride=8,
        bias_addr=0x3000,
        c_addr=0x4000, c_stride=8,
    )

    bad_cases = [
        ("M=0",           {**base, "M": 0}),
        ("N=0",           {**base, "N": 0}),
        ("K=0",           {**base, "K": 0}),
        ("A_ADDR unaln",  {**base, "a_addr": 0x1004}),
        ("A_STRIDE unaln",{**base, "a_stride": 12}),
        ("W_ADDR unaln",  {**base, "w_addr": 0x2002}),
        ("W_STRIDE unaln",{**base, "w_stride": 10}),
        ("BIAS unaln",    {**base, "bias_addr": 0x3001}),
        ("C_ADDR unaln",  {**base, "c_addr": 0x4006}),
        ("C_STRIDE unaln",{**base, "c_stride": 14}),
        ("A_STRIDE<KT*8", {**base, "K": 9, "a_stride": 8}),
        ("W_STRIDE<NT*8", {**base, "N": 9, "w_stride": 8, "c_stride": 16}),
        ("C_STRIDE<NT*8", {**base, "N": 9, "w_stride": 16, "c_stride": 8}),
        ("Act overflow",  {**base, "K": 264, "a_stride": 264}),
        ("Out overflow",  {**base, "N": 136, "w_stride": 136, "c_stride": 136}),
        ("Wgt overflow",  {**base, "K": 256, "N": 128, "a_stride": 256, "w_stride": 128, "c_stride": 128}),
    ]

    for name, params in bad_cases:
        env.ram.clear_logs()
        await env.csr_write(REG_IRQ_STATUS, 0x3)
        await env.program_job(**params)
        await env.csr_write(REG_CTRL, 0x1)

        # Observe 10 cycles: zero cfg_valid, zero AXI master traffic
        for _ in range(10):
            await RisingEdge(dut.aclk)
            assert int(dut.cfg_valid.value) == 0, f"[{name}] unexpected cfg_valid!"
            assert int(dut.m_axi_arvalid.value) == 0, f"[{name}] unexpected AR!"
            assert int(dut.m_axi_awvalid.value) == 0, f"[{name}] unexpected AW!"

        st = await env.csr_read(REG_STATUS)
        irq_st = await env.csr_read(REG_IRQ_STATUS)
        assert (st & 0x1) == 0, f"[{name}] BUSY must stay 0"
        assert (st & 0x4) != 0, f"[{name}] STATUS.ERR must be 1"
        assert ((st >> 4) & 0xF) == ERR_CFG, f"[{name}] expected ERR_CODE=1, got {(st >> 4) & 0xF}"
        assert ((st >> 8) & 0x3) == 0, f"[{name}] expected ERR_RESP=0"
        assert (irq_st & 0x2) != 0, f"[{name}] IRQ_STATUS.ERR must be 1"
        assert len(env.ram.read_if.burst_log) == 0, f"[{name}] unexpected read bursts"
        assert len(env.ram.write_if.burst_log) == 0, f"[{name}] unexpected write bursts"


# =============================================================================
# TEST 7: Minimal 1x1 & Tiled/Strided Jobs Across ALL N%8 Tail WSTRB Masks (E1, E2)
# =============================================================================
@cocotb.test()
async def test_dma_minimal_and_wstrb_tails(dut):
    env = BusSideEnv(dut)
    await env.start()

    shapes = [
        # (M, N, K, a_extra, w_extra, c_extra)
        (1, 1, 1, 0, 0, 0),    # E1: 1x1, WSTRB=0x01
        (3, 2, 5, 8, 8, 8),    # N%8=2, WSTRB=0x03
        (2, 3, 8, 0, 16, 8),   # N%8=3, WSTRB=0x07
        (4, 4, 9, 8, 0, 16),   # N%8=4, WSTRB=0x0F
        (2, 5, 1, 0, 0, 8),    # N%8=5, WSTRB=0x1F
        (3, 6, 7, 16, 8, 0),   # N%8=6, WSTRB=0x3F
        (2, 7, 15, 8, 8, 8),   # N%8=7, WSTRB=0x7F
        (4, 8, 16, 0, 0, 0),   # N%8=0, WSTRB=0xFF
        (17, 9, 9, 8, 8, 16),  # E2: partial M-block, KT=2, NT=2, WSTRB=0x01
    ]

    for idx, (M, N, K, a_ex, w_ex, c_ex) in enumerate(shapes):
        KT = ceil_div(K, 8)
        NT = ceil_div(N, 8)
        BIAS_W = ceil_div(N, 2)
        a_stride = KT * 8 + a_ex
        w_stride = NT * 8 + w_ex
        c_stride = NT * 8 + c_ex
        a_addr = 0x01000
        w_addr = 0x04000
        bias_addr = 0x08000
        c_addr = 0x0C000

        a_b, w_b, b_b, c_b, c_w = populate_dram_matrices(
            env.ram, M, N, K, a_addr, a_stride, w_addr, w_stride, bias_addr, c_addr, c_stride,
            seed=100 + idx,
        )
        rq_mult = 0x1234_5678 + idx
        rq_shift = (idx * 7) % 64
        rq_zp = (idx * 19) & 0xFF
        cfg_val = idx & 0x7
        perf = (500 + idx, 300 + idx, 50 + idx)

        await env.program_job(
            M, N, K, a_addr, a_stride, w_addr, w_stride, bias_addr, c_addr, c_stride,
            rq_mult=rq_mult, rq_shift=rq_shift, rq_zp=rq_zp, cfg=cfg_val,
        )
        exp_cfg = {
            "dim_m": M, "dim_n": N, "dim_k": K,
            "rq_mult": rq_mult, "rq_shift": rq_shift, "rq_zp": rq_zp,
            "relu_en": cfg_val & 1,
            "pingpong_en": (cfg_val >> 1) & 1,
            "cg_disable": (cfg_val >> 2) & 1,
        }
        core_task = cocotb.start_soon(
            env.run_stub_core(exp_cfg, w_b, b_b, a_b, c_w, perf_tuple=perf, cfg_delay=(idx % 3))
        )
        assert await env.csr_write(REG_CTRL, 0x1) == AxiResp.OKAY
        await core_task

        # Wait for DONE
        for _ in range(2000):
            st = await env.csr_read(REG_STATUS)
            if (st & 0x1) == 0 and (st & 0x2) != 0:
                break
            await RisingEdge(dut.aclk)
        else:
            raise AssertionError(f"Timeout waiting for DONE on shape {(M, N, K)}")

        assert (st & 0x7) == 0x2, f"Unexpected STATUS=0x{st:08x} for {(M, N, K)}"
        assert await env.csr_read(REG_DMA_RD_BEATS) == K * NT + BIAS_W + M * KT
        assert await env.csr_read(REG_DMA_WR_BEATS) == M * NT
        assert await env.csr_read(REG_PERF_CYCLES) == perf[0]
        assert await env.csr_read(REG_PERF_ACTIVE) == perf[1]
        assert await env.csr_read(REG_PERF_STALL) == perf[2]
        assert await env.csr_read(REG_PERF_BUS_CYCLES) > 0

        verify_dram_c(env.ram, M, N, c_addr, c_stride, c_b)


# =============================================================================
# TEST 8: 4KB Boundary Splitting & MAX_BURST Splitting (E5, E6, E3 valid)
# =============================================================================
@cocotb.test()
async def test_dma_4kb_and_max_burst(dut):
    env = BusSideEnv(dut)
    await env.start()

    # Case 1 (E5): A_ADDR=0x0FF8, KT=4 (K=32), also W/BIAS/C cross 4KB boundaries!
    M, N, K = 2, 16, 32  # KT=4, NT=2, BIAS_W=8 -> Wgt: 4*8*2+8=72 <= 512
    a_addr = 0x00FF8     # row 0 crosses 0x1000: burst(0x0FF8, 1) + burst(0x1000, 3)
    w_addr = 0x04FF8     # crosses 0x5000
    bias_addr = 0x08FE8  # 8 words (64B) at 0x8FE8 -> burst(0x8FE8, 3) + burst(0x9000, 5)
    c_addr = 0x0CFF8     # row 0 crosses 0xD000: burst(0xCFF8, 1) + burst(0xD000, 1)

    a_b, w_b, b_b, c_b, c_w = populate_dram_matrices(
        env.ram, M, N, K, a_addr, 32, w_addr, 16, bias_addr, c_addr, 16, seed=555
    )
    env.ram.clear_logs()
    await env.program_job(M, N, K, a_addr, 32, w_addr, 16, bias_addr, c_addr, 16)
    core_task = cocotb.start_soon(
        env.run_stub_core({"dim_m": M, "dim_n": N, "dim_k": K}, w_b, b_b, a_b, c_w)
    )
    assert await env.csr_write(REG_CTRL, 0x1) == AxiResp.OKAY
    await core_task
    for _ in range(2000):
        st = await env.csr_read(REG_STATUS)
        if (st & 0x3) == 0x2:
            break
        await RisingEdge(dut.aclk)
    assert (st & 0x7) == 0x2
    verify_dram_c(env.ram, M, N, c_addr, 16, c_b)

    # Verify exact E5 4KB splits occurred in burst logs!
    rd_log = env.ram.read_if.burst_log
    wr_log = env.ram.write_if.burst_log
    assert (0x00FF8, 1) in rd_log and (0x01000, 3) in rd_log, f"E5 A split missing: {rd_log}"
    assert (0x08FE8, 3) in rd_log and (0x09000, 5) in rd_log, f"Bias 4KB split missing: {rd_log}"
    assert (0x0CFF8, 1) in wr_log and (0x0D000, 1) in wr_log, f"C 4KB split missing: {wr_log}"

    # Case 2 (E6 + E3 valid boundary): K=256 (KT=32), N=8 (NT=1), M=2 -> MAX_BURST=16 splits A rows!
    # Check Wgt capacity: 32*8*1 + 4 = 260 <= 512; Act: 16*32 = 512 <= 512; Out: 16*1 <= 256
    M, N, K = 2, 8, 256
    a_addr = 0x10000  # 4KB aligned -> each 32-word A row MUST split into 16 + 16
    w_addr = 0x14000
    bias_addr = 0x18000
    c_addr = 0x1C000
    a_b, w_b, b_b, c_b, c_w = populate_dram_matrices(
        env.ram, M, N, K, a_addr, 256, w_addr, 8, bias_addr, c_addr, 8, seed=666
    )
    env.ram.clear_logs()
    await env.program_job(M, N, K, a_addr, 256, w_addr, 8, bias_addr, c_addr, 8)
    core_task = cocotb.start_soon(
        env.run_stub_core({"dim_m": M, "dim_n": N, "dim_k": K}, w_b, b_b, a_b, c_w)
    )
    assert await env.csr_write(REG_CTRL, 0x1) == AxiResp.OKAY
    await core_task
    for _ in range(5000):
        st = await env.csr_read(REG_STATUS)
        if (st & 0x3) == 0x2:
            break
        await RisingEdge(dut.aclk)
    assert (st & 0x7) == 0x2
    verify_dram_c(env.ram, M, N, c_addr, 8, c_b)

    # Last 4 read bursts must be the two 32-word A rows split into [16, 16, 16, 16]
    a_bursts = env.ram.read_if.burst_log[-4:]
    assert a_bursts == [
        (0x10000, 16),
        (0x10080, 16),
        (0x10100, 16),
        (0x10180, 16),
    ], f"E6 MAX_BURST split mismatch: {a_bursts}"


# =============================================================================
# TEST 9: Heavy Random Backpressure on ALL AXI4 + AXI4-Lite Channels & FIFOs (E7)
# =============================================================================
@cocotb.test()
async def test_dma_heavy_backpressure(dut):
    env = BusSideEnv(dut, fifo_sync_delay=3)
    await env.start()

    # Apply random pauses on ALL 5 AXI4 channels and AXI4-Lite channels!
    # Also heavily stall AWREADY relative to WREADY to exercise W-before-AW!
    env.ram.read_if.ar_channel.set_pause_generator(random_pause_gen(11, 0.55, 10))
    env.ram.read_if.r_channel.set_pause_generator(random_pause_gen(22, 0.45, 8))
    env.ram.write_if.aw_channel.set_pause_generator(random_pause_gen(33, 0.75, 15))
    env.ram.write_if.w_channel.set_pause_generator(random_pause_gen(44, 0.35, 6))
    env.ram.write_if.b_channel.set_pause_generator(random_pause_gen(55, 0.50, 10))
    env.axil.write_if.b_channel.set_pause_generator(random_pause_gen(66, 0.50, 5))
    env.axil.read_if.r_channel.set_pause_generator(random_pause_gen(77, 0.50, 5))

    # Shape that triggers multi-burst rows, 4KB splits, tail WSTRB, and FIFO fullness!
    M, N, K = 6, 21, 19  # NT=3, KT=3, BIAS_W=11; Wgt=3*8*3+11=83 <= 512
    a_addr = 0x01FF8  # 4KB crossing
    w_addr = 0x05FF0  # 4KB crossing
    bias_addr = 0x09FE0  # 4KB crossing
    c_addr = 0x0DFF8  # 4KB crossing

    a_b, w_b, b_b, c_b, c_w = populate_dram_matrices(
        env.ram, M, N, K, a_addr, 32, w_addr, 32, bias_addr, c_addr, 32, seed=777
    )
    await env.program_job(M, N, K, a_addr, 32, w_addr, 32, bias_addr, c_addr, 32)
    core_task = cocotb.start_soon(
        env.run_stub_core(
            {"dim_m": M, "dim_n": N, "dim_k": K},
            w_b, b_b, a_b, c_w,
            cfg_delay=7,
            drain_stall_prob=0.65,
            push_stall_prob=0.65,
            seed=778,
        )
    )
    assert await env.csr_write(REG_CTRL, 0x1) == AxiResp.OKAY
    await core_task

    for _ in range(15000):
        st = await env.csr_read(REG_STATUS)
        if (st & 0x1) == 0 and (st & 0x2) != 0:
            break
        await RisingEdge(dut.aclk)
    else:
        raise AssertionError("Timeout under heavy backpressure!")

    assert (st & 0x7) == 0x2, f"Unexpected STATUS=0x{st:08x}"
    verify_dram_c(env.ram, M, N, c_addr, 32, c_b)


# =============================================================================
# TEST 10: AXI Error Injection — RRESP=SLVERR (E8) & BRESP=DECERR (E9)
# =============================================================================
@cocotb.test()
async def test_dma_axi_errors(dut):
    env = BusSideEnv(dut)
    await env.start()

    # Enable both DONE and ERR IRQs
    assert await env.csr_write(REG_IRQ_EN, 0x3) == AxiResp.OKAY

    # --- E8: RRESP=SLVERR on W row 1 (plus a 2nd error on A row 0 -> first must win!) ---
    M, N, K = 3, 9, 4  # NT=2, KT=1, BIAS_W=5
    a_addr, w_addr, bias_addr, c_addr = 0x1000, 0x2000, 0x3000, 0x4000
    a_b, w_b, b_b, c_b, c_w = populate_dram_matrices(
        env.ram, M, N, K, a_addr, 8, w_addr, 16, bias_addr, c_addr, 16, seed=808
    )
    first_bad_rd = w_addr + 16  # W row k=1
    second_bad_rd = a_addr      # A row m=0
    env.ram.read_if.error_addrs = {
        first_bad_rd: AxiResp.SLVERR,
        second_bad_rd: AxiResp.DECERR,
    }

    await env.program_job(M, N, K, a_addr, 8, w_addr, 16, bias_addr, c_addr, 16)
    core_task = cocotb.start_soon(
        env.run_stub_core({"dim_m": M, "dim_n": N, "dim_k": K}, w_b, b_b, a_b, c_w)
    )
    assert await env.csr_write(REG_CTRL, 0x1) == AxiResp.OKAY
    await core_task
    for _ in range(2000):
        st = await env.csr_read(REG_STATUS)
        if (st & 0x1) == 0 and (st & 0x2) != 0:
            break
        await RisingEdge(dut.aclk)

    assert (st & 0x1) == 0, "Job must finish (continue-and-flag)"
    assert (st & 0x2) != 0, "STATUS.DONE must be 1"
    assert (st & 0x4) != 0, "STATUS.ERR must be 1"
    assert ((st >> 4) & 0xF) == ERR_RD_RESP, f"Expected ERR_CODE=2, got {(st >> 4) & 0xF}"
    assert ((st >> 8) & 0x3) == int(AxiResp.SLVERR), f"Expected ERR_RESP=2"
    assert await env.csr_read(REG_ERR_ADDR) == first_bad_rd, "ERR_ADDR must hold FIRST bad burst"
    assert await env.csr_read(REG_IRQ_STATUS) == 0x3, "Both DONE and ERR IRQs must be set"
    assert int(dut.irq.value) == 1
    verify_dram_c(env.ram, M, N, c_addr, 16, c_b)

    # Clear errors and IRQ_STATUS
    env.ram.clear_errors()
    assert await env.csr_write(REG_IRQ_STATUS, 0x3) == AxiResp.OKAY

    # --- E9: BRESP=DECERR on C row 2 ---
    first_bad_wr = c_addr + 2 * 16
    env.ram.write_if.error_addrs = {first_bad_wr: AxiResp.DECERR}

    a_b, w_b, b_b, c_b, c_w = populate_dram_matrices(
        env.ram, M, N, K, a_addr, 8, w_addr, 16, bias_addr, c_addr, 16, seed=909
    )
    core_task = cocotb.start_soon(
        env.run_stub_core({"dim_m": M, "dim_n": N, "dim_k": K}, w_b, b_b, a_b, c_w)
    )
    assert await env.csr_write(REG_CTRL, 0x1) == AxiResp.OKAY
    await core_task
    for _ in range(2000):
        st = await env.csr_read(REG_STATUS)
        if (st & 0x1) == 0 and (st & 0x2) != 0:
            break
        await RisingEdge(dut.aclk)

    assert (st & 0x7) == 0x6, f"Expected DONE=1, ERR=1, BUSY=0; got 0x{st:08x}"
    assert ((st >> 4) & 0xF) == ERR_WR_RESP, f"Expected ERR_CODE=3, got {(st >> 4) & 0xF}"
    assert ((st >> 8) & 0x3) == int(AxiResp.DECERR), f"Expected ERR_RESP=3"
    assert await env.csr_read(REG_ERR_ADDR) == first_bad_wr
    assert await env.csr_read(REG_IRQ_STATUS) == 0x3


# =============================================================================
# TEST 11: Back-to-Back Jobs, START Ignored While BUSY (E23), Snapshot (D10),
#          and Mid-Job Reset Recovery (E27)
# =============================================================================
@cocotb.test()
async def test_back_to_back_busy_snapshot_and_reset(dut):
    env = BusSideEnv(dut)
    await env.start()

    # Slow down AR/R slightly so job 1 stays BUSY while we hammer CSRs
    env.ram.read_if.ar_channel.set_pause_generator(random_pause_gen(101, 0.5, 4))

    # --- Job 1 ---
    M1, N1, K1 = 4, 10, 6
    a1_b, w1_b, b1_b, c1_b, c1_w = populate_dram_matrices(
        env.ram, M1, N1, K1, 0x1000, 8, 0x2000, 16, 0x3000, 0x4000, 16, seed=11
    )
    await env.program_job(M1, N1, K1, 0x1000, 8, 0x2000, 16, 0x3000, 0x4000, 16,
                          rq_mult=111, rq_shift=1, rq_zp=11, cfg=0x2)
    core1 = cocotb.start_soon(
        env.run_stub_core(
            {"dim_m": M1, "dim_n": N1, "dim_k": K1, "rq_mult": 111, "rq_shift": 1, "rq_zp": 11},
            w1_b, b1_b, a1_b, c1_w, perf_tuple=(100, 80, 10), drain_stall_prob=0.3,
        )
    )
    assert await env.csr_write(REG_CTRL, 0x1) == AxiResp.OKAY

    # Confirm BUSY == 1
    st = await env.csr_read(REG_STATUS)
    assert (st & 0x1) == 1, "Expected BUSY=1 after valid START"

    # E23: START while BUSY must be ignored (even with invalid dims!)
    # D10: Overwrite ALL config regs for Job 2 while Job 1 is running!
    M2, N2, K2 = 3, 5, 11
    a2_b, w2_b, b2_b, c2_b, c2_w = populate_dram_matrices(
        env.ram, M2, N2, K2, 0x5000, 16, 0x6000, 8, 0x7000, 0x8000, 8, seed=22
    )
    await env.program_job(M2, N2, K2, 0x5000, 16, 0x6000, 8, 0x7000, 0x8000, 8,
                          rq_mult=222, rq_shift=2, rq_zp=22, cfg=0x7)
    # Issue spurious START while BUSY -> MUST BE IGNORED
    assert await env.csr_write(REG_CTRL, 0x1) == AxiResp.OKAY

    # Job 1 must finish completely unaffected using Job 1's snapshot!
    await core1
    for _ in range(3000):
        st = await env.csr_read(REG_STATUS)
        if (st & 0x1) == 0 and (st & 0x2) != 0:
            break
        await RisingEdge(dut.aclk)
    assert (st & 0x7) == 0x2
    assert await env.csr_read(REG_PERF_CYCLES) == 100
    verify_dram_c(env.ram, M1, N1, 0x4000, 16, c1_b)

    # --- Job 2 (back-to-back using the regs written during Job 1!) ---
    core2 = cocotb.start_soon(
        env.run_stub_core(
            {"dim_m": M2, "dim_n": N2, "dim_k": K2, "rq_mult": 222, "rq_shift": 2, "rq_zp": 22,
             "relu_en": 1, "pingpong_en": 1, "cg_disable": 1},
            w2_b, b2_b, a2_b, c2_w, perf_tuple=(250, 200, 25),
        )
    )
    assert await env.csr_write(REG_CTRL, 0x1) == AxiResp.OKAY
    await core2
    for _ in range(3000):
        st = await env.csr_read(REG_STATUS)
        if (st & 0x1) == 0 and (st & 0x2) != 0:
            break
        await RisingEdge(dut.aclk)
    assert (st & 0x7) == 0x2
    assert await env.csr_read(REG_PERF_CYCLES) == 250
    assert await env.csr_read(REG_PERF_ACTIVE) == 200
    assert await env.csr_read(REG_PERF_STALL) == 25
    verify_dram_c(env.ram, M2, N2, 0x8000, 8, c2_b)

    # --- E27: Mid-job reset recovery ---
    env.ram.read_if.ar_channel.clear_pause_generator()
    env.ram.read_if.ar_channel.pause = False
    assert await env.csr_write(REG_CTRL, 0x1) == AxiResp.OKAY
    # Wait until DMA is actively issuing reads
    for _ in range(20):
        await RisingEdge(dut.aclk)
        if int(dut.m_axi_arvalid.value) or int(dut.m_axi_rvalid.value):
            break
    # Assert active-low reset mid-job!
    await env.reset(cycles=6)

    # Verify clean reset state
    assert int(dut.m_axi_arvalid.value) == 0
    assert int(dut.m_axi_awvalid.value) == 0
    assert int(dut.m_axi_wvalid.value) == 0
    assert int(dut.cfg_valid.value) == 0
    assert int(dut.irq.value) == 0
    assert await env.csr_read(REG_STATUS) == 0
    assert await env.csr_read(REG_CFG) == 0x2
    assert await env.csr_read(REG_DIM_M) == 0

    # Launch fresh Job 3 after reset to prove full recovery!
    M3, N3, K3 = 2, 7, 3
    a3_b, w3_b, b3_b, c3_b, c3_w = populate_dram_matrices(
        env.ram, M3, N3, K3, 0xA000, 8, 0xB000, 8, 0xC000, 0xD000, 8, seed=33
    )
    await env.program_job(M3, N3, K3, 0xA000, 8, 0xB000, 8, 0xC000, 0xD000, 8)
    core3 = cocotb.start_soon(
        env.run_stub_core({"dim_m": M3, "dim_n": N3, "dim_k": K3}, w3_b, b3_b, a3_b, c3_w)
    )
    assert await env.csr_write(REG_CTRL, 0x1) == AxiResp.OKAY
    await core3
    for _ in range(2000):
        st = await env.csr_read(REG_STATUS)
        if (st & 0x3) == 0x2:
            break
        await RisingEdge(dut.aclk)
    assert (st & 0x7) == 0x2
    verify_dram_c(env.ram, M3, N3, 0xD000, 8, c3_b)


# =============================================================================
# TEST 12: Simultaneous Hardware IRQ Set vs Software W1C Clear Priority
# =============================================================================
@cocotb.test()
async def test_irq_hw_set_priority_over_w1c(dut):
    """Verify hw_set_done wins when software writes W1C=1 to IRQ_STATUS on the exact
    same clock cycle that job_complete fires."""
    env = BusSideEnv(dut)
    await env.start()

    assert await env.csr_write(REG_IRQ_EN, 0x1) == AxiResp.OKAY

    # Job 1: finish normally and intentionally leave IRQ_STATUS.DONE == 1
    a_b, w_b, b_b, c_b, c_w = populate_dram_matrices(
        env.ram, 1, 1, 1, 0x1000, 8, 0x2000, 8, 0x3000, 0x4000, 8, seed=1201
    )
    await env.program_job(1, 1, 1, 0x1000, 8, 0x2000, 8, 0x3000, 0x4000, 8)
    core1 = cocotb.start_soon(
        env.run_stub_core({"dim_m": 1, "dim_n": 1, "dim_k": 1}, w_b, b_b, a_b, c_w)
    )
    assert await env.csr_write(REG_CTRL, 0x1) == AxiResp.OKAY
    await core1
    for _ in range(200):
        if (await env.csr_read(REG_STATUS)) & 0x2:
            break
        await RisingEdge(dut.aclk)
    assert await env.csr_read(REG_IRQ_STATUS) == 0x1
    assert int(dut.irq.value) == 1

    # Job 2: let DMA complete both read and write, then align done_valid with W1C write
    assert await env.csr_write(REG_CTRL, 0x1) == AxiResp.OKAY
    # Drain 3 IN FIFO words (W, Bias, A)
    got = 0
    while got < 3:
        if env.in_fifo.count() > 0:
            env.in_fifo.pop_word()
            got += 1
        await RisingEdge(dut.aclk)
    # Push 1 OUT FIFO word (C) and wait for DMA write + B response to finish
    env.out_fifo.push_word(c_w[0])
    for _ in range(40):
        await RisingEdge(dut.aclk)
    # Job is now waiting SOLELY for done_valid! Align done_valid with the exact
    # clock edge where wr_commit writes W1C=1 to IRQ_STATUS.
    w1c_task = cocotb.start_soon(env.csr_write(REG_IRQ_STATUS, 0x1))
    # Wait until AxiLiteMaster places AWVALID & WVALID on the bus (combinational before next posedge)
    for _ in range(20):
        await Timer(1, unit="ns")
        if int(dut.s_axil_awvalid.value) and int(dut.s_axil_wvalid.value):
            dut.done_data.value = encode_done_data(10, 8, 1)
            dut.done_valid.value = 1
            await RisingEdge(dut.aclk)
            dut.done_valid.value = 0
            break
        await RisingEdge(dut.aclk)
    else:
        raise AssertionError("Failed to observe simultaneous AWVALID+WVALID for W1C")

    resp = await w1c_task
    assert resp == AxiResp.OKAY
    await RisingEdge(dut.aclk)

    # Hardware set MUST win over simultaneous software W1C!
    st = await env.csr_read(REG_STATUS)
    assert (st & 0x3) == 0x2, f"Expected DONE=1, BUSY=0; got STATUS=0x{st:08x}"
    assert await env.csr_read(REG_IRQ_STATUS) == 0x1, "hw_set_done lost to simultaneous W1C!"
    assert int(dut.irq.value) == 1

