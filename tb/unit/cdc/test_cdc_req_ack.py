"""Dual-clock unit tests for cdc_req_ack (2-phase toggle req/ack handshake)."""

import random
import cocotb
from cocotb.clock import Clock
from cocotb.triggers import ReadOnly, RisingEdge, Timer


async def start_clocks(dut, src_period_ps: int, dst_period_ps: int, phase_ps: int = 0):
    """Start asynchronous src_clk and dst_clk with optional phase offset."""
    cocotb.start_soon(Clock(dut.src_clk, src_period_ps, unit="ps").start())
    if phase_ps > 0:
        await Timer(phase_ps, unit="ps")
    cocotb.start_soon(Clock(dut.dst_clk, dst_period_ps, unit="ps").start())


async def apply_dual_reset(dut, hold_ps: int = 25_000):
    """Assert both domain resets together and release with 2-FF per-domain stagger."""
    dut.src_valid.value = 0
    dut.src_data.value = 0
    dut.src_rst_n.value = 0
    dut.dst_rst_n.value = 0
    await Timer(hold_ps, unit="ps")

    async def release_src():
        await RisingEdge(dut.src_clk)
        await RisingEdge(dut.src_clk)
        dut.src_rst_n.value = 1

    async def release_dst():
        await RisingEdge(dut.dst_clk)
        await RisingEdge(dut.dst_clk)
        dut.dst_rst_n.value = 1

    t1 = cocotb.start_soon(release_src())
    t2 = cocotb.start_soon(release_dst())
    await t1
    await t2
    await RisingEdge(dut.src_clk)
    await RisingEdge(dut.dst_clk)


async def run_req_ack_stream(
    dut,
    src_period_ps: int,
    dst_period_ps: int,
    phase_ps: int,
    num_xfers: int,
    seed: int,
    max_gap: int = 3,
):
    """Send num_xfers random 96-bit payloads and verify exact 1-cycle delivery."""
    rng = random.Random(seed)
    width = len(dut.src_data)
    mask = (1 << width) - 1

    await start_clocks(dut, src_period_ps, dst_period_ps, phase_ps)
    await apply_dual_reset(dut)

    expected = [rng.getrandbits(width) & mask for _ in range(num_xfers)]
    # Force corner patterns in early transfers
    if num_xfers >= 4:
        expected[0] = 0
        expected[1] = mask
        expected[2] = int("A5" * (width // 8), 16) & mask
        expected[3] = int("5A" * (width // 8), 16) & mask

    received = []
    stop_mon = False

    async def dst_monitor():
        prev_valid = 0
        while not stop_mon:
            await RisingEdge(dut.dst_clk)
            await ReadOnly()
            if int(dut.dst_rst_n.value) == 0:
                prev_valid = 0
                continue
            v = int(dut.dst_valid.value)
            assert not (prev_valid == 1 and v == 1), (
                "dst_valid asserted for >1 consecutive dst_clk cycle"
            )
            if v == 1:
                received.append(int(dut.dst_data.value))
            prev_valid = v

    mon_task = cocotb.start_soon(dst_monitor())

    for idx, val in enumerate(expected):
        # Optional idle gap before presenting next transfer
        gap = rng.randint(0, max_gap) if max_gap > 0 else 0
        for _ in range(gap):
            dut.src_valid.value = 0
            dut.src_data.value = rng.getrandbits(width) & mask
            await RisingEdge(dut.src_clk)

        # Wait until src_ready == 1, while changing src_data when idle/busy to
        # confirm data_q isn't corrupted while in flight
        while True:
            await RisingEdge(dut.src_clk)
            await ReadOnly()
            if int(dut.src_ready.value) == 1:
                break
            await Timer(10, unit="ps")
            dut.src_valid.value = 0
            dut.src_data.value = rng.getrandbits(width) & mask

        # Drive valid + payload for 1 src_clk cycle so handshake fires
        await Timer(10, unit="ps")
        dut.src_valid.value = 1
        dut.src_data.value = val
        await RisingEdge(dut.src_clk)
        await ReadOnly()
        assert int(dut.src_ready.value) == 0, (
            f"xfer {idx}: src_ready did not drop low after handshake accept"
        )
        # Immediately scramble src_data on next cycle to verify data_q isolation
        await Timer(10, unit="ps")
        dut.src_valid.value = 0
        dut.src_data.value = (~val) & mask

    # Wait for final transfer to complete and return src_ready == 1
    timeout = 0
    while len(received) < num_xfers or int(dut.src_ready.value) == 0:
        await RisingEdge(dut.src_clk)
        await ReadOnly()
        timeout += 1
        assert timeout < 500, (
            f"Timeout waiting for completion: received={len(received)}/{num_xfers}, "
            f"src_ready={int(dut.src_ready.value)}"
        )

    # Extra idle cycles to ensure no spurious duplicate pulses arrive
    for _ in range(10):
        await RisingEdge(dut.dst_clk)
    stop_mon = True
    await mon_task

    assert len(received) == num_xfers, (
        f"Transfer count mismatch: got {len(received)}, expected {num_xfers}"
    )
    assert received == expected, "Payload mismatch in cdc_req_ack stream"


@cocotb.test()
async def test_ratio_100_333_back_to_back(dut):
    """Slow src (100 MHz) to fast dst (333 MHz), back-to-back transfers."""
    await run_req_ack_stream(
        dut, src_period_ps=10_000, dst_period_ps=3_003, phase_ps=731,
        num_xfers=60, seed=101, max_gap=0,
    )


@cocotb.test()
async def test_ratio_333_100_back_to_back(dut):
    """Fast src (333 MHz) to slow dst (100 MHz), back-to-back transfers."""
    await run_req_ack_stream(
        dut, src_period_ps=3_003, dst_period_ps=10_000, phase_ps=1_417,
        num_xfers=60, seed=202, max_gap=0,
    )


@cocotb.test()
async def test_ratio_200_150_random_phase(dut):
    """200 MHz src to 150 MHz dst with non-zero phase offset and random gaps."""
    await run_req_ack_stream(
        dut, src_period_ps=5_000, dst_period_ps=6_667, phase_ps=2_137,
        num_xfers=60, seed=303, max_gap=4,
    )


@cocotb.test()
async def test_mid_flight_reset(dut):
    """Assert reset while a transfer is in flight, then verify clean recovery."""
    rng = random.Random(404)
    width = len(dut.src_data)
    mask = (1 << width) - 1

    await start_clocks(dut, src_period_ps=10_000, dst_period_ps=3_003, phase_ps=555)
    await apply_dual_reset(dut)

    # Complete 5 transfers before reset
    for _ in range(5):
        val = rng.getrandbits(width) & mask
        while True:
            await RisingEdge(dut.src_clk)
            await ReadOnly()
            if int(dut.src_ready.value) == 1:
                break
        await Timer(10, unit="ps")
        dut.src_valid.value = 1
        dut.src_data.value = val
        await RisingEdge(dut.src_clk)
        await Timer(10, unit="ps")
        dut.src_valid.value = 0

    # Wait until idle, then launch an in-flight transfer and reset immediately
    while True:
        await RisingEdge(dut.src_clk)
        await ReadOnly()
        if int(dut.src_ready.value) == 1:
            break
    await Timer(10, unit="ps")
    dut.src_valid.value = 1
    dut.src_data.value = 0xDEAD_BEEF_CAFE_BABE_1234_5678 & mask
    await RisingEdge(dut.src_clk)
    await ReadOnly()
    assert int(dut.src_ready.value) == 0, "Transfer must be in flight"

    # Async reset mid-flight
    await Timer(500, unit="ps")
    dut.src_valid.value = 0
    dut.src_rst_n.value = 0
    dut.dst_rst_n.value = 0
    await Timer(20_000, unit="ps")
    await ReadOnly()
    assert int(dut.dst_valid.value) == 0
    assert int(dut.src_ready.value) == 1

    # Release reset with domain stagger and verify 25 fresh transfers
    await Timer(10, unit="ps")
    await apply_dual_reset(dut, hold_ps=10_000)

    received = []
    stop_mon = False

    async def mon():
        while not stop_mon:
            await RisingEdge(dut.dst_clk)
            await ReadOnly()
            if int(dut.dst_rst_n.value) == 1 and int(dut.dst_valid.value) == 1:
                received.append(int(dut.dst_data.value))

    mon_task = cocotb.start_soon(mon())

    expected = [rng.getrandbits(width) & mask for _ in range(25)]
    for val in expected:
        while True:
            await RisingEdge(dut.src_clk)
            await ReadOnly()
            if int(dut.src_ready.value) == 1:
                break
        await Timer(10, unit="ps")
        dut.src_valid.value = 1
        dut.src_data.value = val
        await RisingEdge(dut.src_clk)
        await Timer(10, unit="ps")
        dut.src_valid.value = 0

    timeout = 0
    while len(received) < len(expected):
        await RisingEdge(dut.src_clk)
        timeout += 1
        assert timeout < 500, f"Post-reset timeout: {len(received)}/{len(expected)}"

    for _ in range(10):
        await RisingEdge(dut.dst_clk)
    stop_mon = True
    await mon_task

    assert received == expected, "Post-reset transfer mismatch"
