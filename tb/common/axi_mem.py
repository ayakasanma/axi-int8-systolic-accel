"""AXI4 DRAM slave model (with burst tracing, latency & error injection) and DRAM tensor helpers."""

from __future__ import annotations

import random
from typing import Dict, List, Optional, Tuple
import numpy as np
from cocotb.triggers import RisingEdge
from cocotbext.axi import AxiBurstType, AxiResp
from cocotbext.axi.axi_ram import AxiRamRead, AxiRamWrite
from cocotbext.axi.memory import Memory


def align_up(val: int, align: int = 8) -> int:
    return ((val + align - 1) // align) * align


def random_pause_gen(seed: int, stall_prob: float, max_run: int = 12):
    """Yield 1 (stall) / 0 (ready) generator for cocotbext-axi pause hooks."""
    rng = random.Random(seed)
    while True:
        if rng.random() < stall_prob:
            for _ in range(rng.randint(1, max_run)):
                yield 1
        yield 0


def periodic_pause_gen(period: int, stall_cycles: int):
    """Deterministic periodic pause generator (useful for controlled A/B DRAM throttling)."""
    assert period > stall_cycles >= 0
    active_cycles = period - stall_cycles
    while True:
        for _ in range(active_cycles):
            yield 0
        for _ in range(stall_cycles):
            yield 1


class TracingAxiRamWrite(AxiRamWrite):
    """AXI4 write channel RAM with burst/WSTRB tracing, 4KB assertion, latency & error injection."""

    def __init__(self, *args, write_latency_cycles: int = 0, **kwargs):
        self.burst_log: List[Tuple[int, int, List[int]]] = []
        self.error_addrs: Dict[int, AxiResp] = {}
        self.write_latency_cycles = write_latency_cycles
        super().__init__(*args, **kwargs)

    async def _process_write(self):
        while True:
            aw = await self.aw_channel.recv()

            awid = int(getattr(aw, "awid", 0))
            addr = int(aw.awaddr)
            length = int(getattr(aw, "awlen", 0))
            size = int(getattr(aw, "awsize", self.max_burst_size))
            burst = AxiBurstType(int(getattr(aw, "awburst", AxiBurstType.INCR)))

            num_bytes = 2**size
            assert 0 < num_bytes <= self.byte_lanes
            aligned_addr = (addr // num_bytes) * num_bytes
            beats = length + 1
            transfer_size = num_bytes * beats

            if burst == AxiBurstType.INCR:
                assert 0x1000 - (aligned_addr & 0xFFF) >= transfer_size, (
                    f"AW 4KB boundary crossing: addr=0x{aligned_addr:08x}, bytes={transfer_size}"
                )

            cur_addr = aligned_addr
            wstrbs: List[int] = []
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
                wstrbs.append(strb)

                for i in range(self.byte_lanes):
                    if strb & (1 << i):
                        await self._write(cur_word_addr + i, data[i : i + 1])

                cur_addr += num_bytes

            self.burst_log.append((addr, beats, wstrbs))

            for _ in range(self.write_latency_cycles):
                await RisingEdge(self.clock)

            await self.b_channel.send(b)


class TracingAxiRamRead(AxiRamRead):
    """AXI4 read channel RAM with burst tracing, 4KB assertion, DRAM latency & error injection."""

    def __init__(self, *args, read_latency_cycles: int = 0, **kwargs):
        self.burst_log: List[Tuple[int, int]] = []
        self.error_addrs: Dict[int, AxiResp] = {}
        self.read_latency_cycles = read_latency_cycles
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
                    f"AR 4KB boundary crossing: addr=0x{aligned_addr:08x}, bytes={transfer_size}"
                )

            for _ in range(self.read_latency_cycles):
                await RisingEdge(self.clock)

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
    """Combined AXI4 slave memory supporting burst logging, latency & error injection."""

    def __init__(
        self,
        bus,
        clock,
        reset=None,
        reset_active_level: bool = True,
        size: int = 2**20,
        read_latency_cycles: int = 0,
        write_latency_cycles: int = 0,
    ):
        super().__init__(size=size)
        self.write_if = TracingAxiRamWrite(
            bus.write,
            clock,
            reset,
            reset_active_level,
            mem=self.mem,
            write_latency_cycles=write_latency_cycles,
        )
        self.read_if = TracingAxiRamRead(
            bus.read,
            clock,
            reset,
            reset_active_level,
            mem=self.mem,
            read_latency_cycles=read_latency_cycles,
        )

    def clear_logs(self) -> None:
        self.write_if.burst_log.clear()
        self.read_if.burst_log.clear()

    def clear_errors(self) -> None:
        self.write_if.error_addrs.clear()
        self.read_if.error_addrs.clear()

    def set_latency(self, read_cycles: int = 0, write_cycles: int = 0) -> None:
        self.read_if.read_latency_cycles = read_cycles
        self.write_if.write_latency_cycles = write_cycles


# -----------------------------------------------------------------------------
# DRAM Tensor Packing / Unpacking Helpers (survey_2 §4.3)
# -----------------------------------------------------------------------------
def write_matrix_int8(
    ram: TracingAxiRam,
    base_addr: int,
    stride: int,
    mat: np.ndarray,
    poison_pad: bool = True,
    rng: Optional[np.random.Generator] = None,
) -> None:
    """Write a 2D int8 matrix into DRAM row-major with given 8-byte-aligned stride.

    Optionally fills tail/padding bytes [cols, stride) with non-zero bytes to
    verify RTL zero-masking of out-of-bounds elements.
    """
    arr = np.asarray(mat, dtype=np.int8)
    assert arr.ndim == 2
    rows, cols = arr.shape
    assert base_addr % 8 == 0 and stride % 8 == 0 and stride >= align_up(cols, 8)
    for r in range(rows):
        row_bytes = bytearray(arr[r, :].view(np.uint8).tobytes())
        pad_len = stride - cols
        if pad_len > 0:
            if poison_pad:
                if rng is not None:
                    pad_bytes = rng.integers(1, 255, size=pad_len, dtype=np.uint8).tobytes()
                else:
                    pad_bytes = bytes([0xA5] * pad_len)
            else:
                pad_bytes = bytes(pad_len)
            row_bytes.extend(pad_bytes)
        ram.write(base_addr + r * stride, bytes(row_bytes))


def write_bias_int32(
    ram: TracingAxiRam,
    base_addr: int,
    bias: np.ndarray,
    poison_pad: bool = True,
) -> None:
    """Write 1D int32 bias vector little-endian into DRAM at 8-byte-aligned base_addr."""
    b_arr = np.asarray(bias, dtype=np.int32)
    assert b_arr.ndim == 1 and base_addr % 8 == 0
    raw = bytearray(b_arr.astype("<i4").tobytes())
    if len(b_arr) % 2 == 1:
        raw.extend(b"\x5A\x5A\x5A\x5A" if poison_pad else b"\x00\x00\x00\x00")
    ram.write(base_addr, bytes(raw))


def fill_guard_region(
    ram: TracingAxiRam,
    base_addr: int,
    stride: int,
    rows: int,
    guard_byte: int = 0xA5,
    extra_margin_bytes: int = 16,
) -> None:
    """Pre-fill output matrix buffer plus leading/trailing guard margins."""
    total_bytes = rows * stride
    start = max(0, base_addr - extra_margin_bytes)
    length = (base_addr - start) + total_bytes + extra_margin_bytes
    ram.write(start, bytes([guard_byte] * length))


def read_matrix_c_and_check_guards(
    ram: TracingAxiRam,
    base_addr: int,
    stride: int,
    dim_m: int,
    dim_n: int,
    guard_byte: int = 0xA5,
    check_guards: bool = True,
    extra_margin_bytes: int = 16,
) -> np.ndarray:
    """Read int8 C(M, N) from DRAM and strictly verify WSTRB guard bytes untouched."""
    C = np.empty((dim_m, dim_n), dtype=np.int8)
    for m in range(dim_m):
        row_raw = ram.read(base_addr + m * stride, stride)
        C[m, :] = np.frombuffer(row_raw[:dim_n], dtype=np.int8)
        if check_guards:
            for idx in range(dim_n, stride):
                assert row_raw[idx] == guard_byte, (
                    f"WSTRB guard byte corrupted at row={m}, col={idx} "
                    f"(addr=0x{base_addr + m * stride + idx:08x}): "
                    f"expected 0x{guard_byte:02x}, got 0x{row_raw[idx]:02x}"
                )
    if check_guards and extra_margin_bytes > 0:
        if base_addr >= extra_margin_bytes:
            pre = ram.read(base_addr - extra_margin_bytes, extra_margin_bytes)
            assert all(b == guard_byte for b in pre), (
                f"Pre-buffer guard corrupted before C_ADDR=0x{base_addr:08x}"
            )
        post = ram.read(base_addr + dim_m * stride, extra_margin_bytes)
        assert all(b == guard_byte for b in post), (
            f"Post-buffer guard corrupted after C end=0x{base_addr + dim_m * stride:08x}"
        )
    return C
