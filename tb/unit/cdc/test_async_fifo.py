"""Dual-clock unit & stress tests for async_fifo (Cummings Style #1, FWFT)."""

from collections import deque
import random
import cocotb
from cocotb.clock import Clock
from cocotb.triggers import ReadOnly, RisingEdge, Timer


async def start_fifo_clocks(dut, w_period_ps: int, r_period_ps: int, phase_ps: int = 0):
    """Start asynchronous wclk and rclk with optional phase offset."""
    cocotb.start_soon(Clock(dut.wclk, w_period_ps, unit="ps").start())
    if phase_ps > 0:
        await Timer(phase_ps, unit="ps")
    cocotb.start_soon(Clock(dut.rclk, r_period_ps, unit="ps").start())


async def reset_fifo(dut, hold_ps: int = 25_000, wrst_first: bool = True):
    """Assert wrst_n/rrst_n simultaneously and deassert with 2-FF domain stagger."""
    dut.wvalid.value = 0
    dut.wdata.value = 0
    dut.rready.value = 0
    dut.wrst_n.value = 0
    dut.rrst_n.value = 0
    await Timer(hold_ps, unit="ps")

    async def rel_w():
        await RisingEdge(dut.wclk)
        await RisingEdge(dut.wclk)
        dut.wrst_n.value = 1

    async def rel_r():
        await RisingEdge(dut.rclk)
        await RisingEdge(dut.rclk)
        dut.rrst_n.value = 1

    if wrst_first:
        tw = cocotb.start_soon(rel_w())
        tr = cocotb.start_soon(rel_r())
    else:
        tr = cocotb.start_soon(rel_r())
        tw = cocotb.start_soon(rel_w())
    await tw
    await tr
    await RisingEdge(dut.wclk)
    await RisingEdge(dut.rclk)


def check_w_invariants(dut, depth: int):
    """Check write-domain wfree/wready invariants."""
    wready = int(dut.wready.value)
    wfree = int(dut.wfree.value)
    assert 0 <= wfree <= depth, f"wfree out of range: {wfree} (DEPTH={depth})"
    assert wready == (1 if wfree > 0 else 0), (
        f"wready ({wready}) != (wfree > 0) (wfree={wfree})"
    )


def check_r_invariants(dut, depth: int):
    """Check read-domain ravail/rvalid invariants."""
    rvalid = int(dut.rvalid.value)
    ravail = int(dut.ravail.value)
    assert 0 <= ravail <= depth, f"ravail out of range: {ravail} (DEPTH={depth})"
    assert rvalid == (1 if ravail > 0 else 0), (
        f"rvalid ({rvalid}) != (ravail > 0) (ravail={ravail})"
    )


@cocotb.test()
async def test_reset_fwft_full_empty_boundaries(dut):
    """Verify reset state, FWFT semantics, full/empty saturation, and wraparound."""
    depth = int(dut.DEPTH.value)
    width = len(dut.wdata)
    mask = (1 << width) - 1

    await start_fifo_clocks(dut, w_period_ps=10_000, r_period_ps=3_003, phase_ps=419)
    await reset_fifo(dut)

    # Check clean empty state after reset
    await ReadOnly()
    assert int(dut.wready.value) == 1
    assert int(dut.wfree.value) == depth
    assert int(dut.rvalid.value) == 0
    assert int(dut.ravail.value) == 0

    # FWFT single-word check: rdata valid BEFORE rready is asserted
    test_word = 0x0123_4567_89AB_CDEF & mask
    await Timer(10, unit="ps")
    dut.wvalid.value = 1
    dut.wdata.value = test_word
    await RisingEdge(dut.wclk)
    await Timer(10, unit="ps")
    dut.wvalid.value = 0

    # Wait for rvalid with rready=0
    for _ in range(20):
        await RisingEdge(dut.rclk)
        await ReadOnly()
        check_r_invariants(dut, depth)
        if int(dut.rvalid.value) == 1:
            break
    assert int(dut.rvalid.value) == 1, "rvalid never asserted after single push"
    assert int(dut.ravail.value) == 1
    assert int(dut.rdata.value) == test_word, "FWFT rdata mismatch before rready"

    # Hold rready=0 for 5 cycles: rvalid and rdata must remain stable
    for _ in range(5):
        await RisingEdge(dut.rclk)
        await ReadOnly()
        assert int(dut.rvalid.value) == 1
        assert int(dut.rdata.value) == test_word

    # Pop the single word (FWFT word already sampled above; edge advances rptr)
    await Timer(10, unit="ps")
    dut.rready.value = 1
    await RisingEdge(dut.rclk)
    await ReadOnly()
    assert int(dut.rvalid.value) == 0
    assert int(dut.ravail.value) == 0
    await Timer(10, unit="ps")
    dut.rready.value = 0

    # Wait for write side to see full DEPTH free again
    for _ in range(10):
        await RisingEdge(dut.wclk)
    await ReadOnly()
    assert int(dut.wfree.value) == depth

    # Fill to exact DEPTH while rready=0, then attempt extra writes while full
    words = [((0xA500_0000_0000_0000 | i) & mask) for i in range(depth)]
    for idx, w in enumerate(words):
        if idx > 0:
            await ReadOnly()
        check_w_invariants(dut, depth)
        assert int(dut.wready.value) == 1, f"Unexpected full at idx={idx}"
        await Timer(10, unit="ps")
        dut.wvalid.value = 1
        dut.wdata.value = w
        await RisingEdge(dut.wclk)

    await ReadOnly()
    assert int(dut.wready.value) == 0, "FIFO should be full after DEPTH pushes"
    assert int(dut.wfree.value) == 0

    # Push 8 extra bogus words while full — must be ignored without corruption
    for bogus in range(8):
        await Timer(10, unit="ps")
        dut.wvalid.value = 1
        dut.wdata.value = (0xBAD0_0000_0000_0000 | bogus) & mask
        await RisingEdge(dut.wclk)
        await ReadOnly()
        assert int(dut.wready.value) == 0
        assert int(dut.wfree.value) == 0

    await Timer(10, unit="ps")
    dut.wvalid.value = 0

    # Wait for wptr sync to settle in read domain and verify ravail == DEPTH
    for _ in range(15):
        await RisingEdge(dut.rclk)
    await ReadOnly()
    assert int(dut.ravail.value) == depth, f"Expected ravail={depth}, got {int(dut.ravail.value)}"

    # Drain all DEPTH words (sample FWFT rdata BEFORE each pop edge)
    popped = []
    for idx in range(depth):
        if idx > 0:
            await ReadOnly()
        assert int(dut.rvalid.value) == 1
        popped.append(int(dut.rdata.value))
        await Timer(10, unit="ps")
        dut.rready.value = 1
        await RisingEdge(dut.rclk)

    await ReadOnly()
    assert popped == words, "Full->empty drain data mismatch"
    assert int(dut.rvalid.value) == 0
    assert int(dut.ravail.value) == 0

    # Attempt reads while empty — must not underflow
    await Timer(10, unit="ps")
    dut.rready.value = 1
    for _ in range(8):
        await RisingEdge(dut.rclk)
        await ReadOnly()
        assert int(dut.rvalid.value) == 0
        assert int(dut.ravail.value) == 0
    await Timer(10, unit="ps")
    dut.rready.value = 0


async def run_fifo_stress(
    dut,
    w_period_ps: int,
    r_period_ps: int,
    phase_ps: int,
    num_words: int,
    seed: int,
    w_prob_phases=(1.0, 0.7, 0.4),
    r_prob_phases=(0.4, 0.7, 1.0),
):
    """Run dual-clock FIFO stress stream with wraparound > 10x DEPTH."""
    depth = int(dut.DEPTH.value)
    width = len(dut.wdata)
    mask = (1 << width) - 1
    rng_w = random.Random(seed)
    rng_r = random.Random(seed ^ 0x5A5A)

    await start_fifo_clocks(dut, w_period_ps, r_period_ps, phase_ps)
    await reset_fifo(dut)

    tx_words = [rng_w.getrandbits(width) & mask for _ in range(num_words)]
    ref_q = deque()
    rx_words = []
    saw_full = False
    saw_empty = False

    async def writer():
        nonlocal saw_full
        sent = 0
        await RisingEdge(dut.wclk)
        while sent < num_words:
            # Sample registered pre-edge wready/wfree settled from previous wclk
            await ReadOnly()
            check_w_invariants(dut, depth)
            wready = int(dut.wready.value)
            if wready == 0:
                saw_full = True

            await Timer(1, unit="ps")
            phase = min(2, (sent * 3) // num_words)
            want_push = rng_w.random() < w_prob_phases[phase]
            dut.wvalid.value = 1 if want_push else 0
            dut.wdata.value = tx_words[sent] if want_push else (rng_w.getrandbits(width) & mask)

            await RisingEdge(dut.wclk)
            if want_push and wready == 1:
                ref_q.append(tx_words[sent])
                sent += 1

        await Timer(1, unit="ps")
        dut.wvalid.value = 0

    async def reader():
        nonlocal saw_empty
        idle_cycles = 0
        await RisingEdge(dut.rclk)
        while len(rx_words) < num_words:
            # Sample registered pre-edge rvalid/ravail and FWFT rdata BEFORE pop edge
            await ReadOnly()
            check_r_invariants(dut, depth)
            rvalid = int(dut.rvalid.value)
            if rvalid == 0:
                saw_empty = True
            else:
                assert len(ref_q) > 0, "rvalid asserted while reference queue is empty!"
                assert int(dut.rdata.value) == ref_q[0], (
                    f"FWFT rdata mismatch at word {len(rx_words)}: "
                    f"got 0x{int(dut.rdata.value):x}, exp 0x{ref_q[0]:x}"
                )

            await Timer(1, unit="ps")
            phase = min(2, (len(rx_words) * 3) // num_words)
            want_pop = rng_r.random() < r_prob_phases[phase]
            dut.rready.value = 1 if want_pop else 0

            await RisingEdge(dut.rclk)
            if want_pop and rvalid == 1:
                rx_words.append(ref_q.popleft())
                idle_cycles = 0
            else:
                idle_cycles += 1
                assert idle_cycles < 2000, (
                    f"Reader deadlock at {len(rx_words)}/{num_words}"
                )

        await Timer(1, unit="ps")
        dut.rready.value = 0

    wt = cocotb.start_soon(writer())
    rt = cocotb.start_soon(reader())
    await wt
    await rt

    # Settle and verify clean empty & full free space
    for _ in range(15):
        await RisingEdge(dut.wclk)
        await RisingEdge(dut.rclk)
    await ReadOnly()
    check_w_invariants(dut, depth)
    check_r_invariants(dut, depth)
    assert int(dut.rvalid.value) == 0
    assert int(dut.ravail.value) == 0
    assert int(dut.wready.value) == 1
    assert int(dut.wfree.value) == depth
    assert rx_words == tx_words, "FIFO stream data/ordering mismatch"
    assert len(ref_q) == 0
    cocotb.log.info(
        f"FIFO stress PASS: {num_words} words ({num_words / depth:.1f}x DEPTH), "
        f"saw_full={saw_full}, saw_empty={saw_empty}"
    )


@cocotb.test()
async def test_ratio_100w_333r_stress(dut):
    """Slow write (100 MHz) / fast read (333 MHz), >12x DEPTH wraparound."""
    await run_fifo_stress(
        dut, w_period_ps=10_000, r_period_ps=3_003, phase_ps=911,
        num_words=400, seed=1001,
        w_prob_phases=(1.0, 0.8, 0.6),
        r_prob_phases=(0.15, 0.5, 1.0),
    )


@cocotb.test()
async def test_ratio_333w_100r_e25(dut):
    """E25: Fast write (333 MHz) / slow read (100 MHz), heavy full pressure."""
    await run_fifo_stress(
        dut, w_period_ps=3_003, r_period_ps=10_000, phase_ps=1_777,
        num_words=400, seed=2002,
        w_prob_phases=(1.0, 0.9, 0.7),
        r_prob_phases=(0.3, 0.7, 1.0),
    )


@cocotb.test()
async def test_ratio_200w_150r_random_phase(dut):
    """200 MHz write / 150 MHz read with random phase offset and random stalls."""
    await run_fifo_stress(
        dut, w_period_ps=5_000, r_period_ps=6_667, phase_ps=2_351,
        num_words=400, seed=3003,
        w_prob_phases=(0.95, 0.65, 0.5),
        r_prob_phases=(0.35, 0.65, 0.95),
    )


@cocotb.test()
async def test_ratio_150w_200r_random_phase(dut):
    """150 MHz write / 200 MHz read with random phase offset and random stalls."""
    await run_fifo_stress(
        dut, w_period_ps=6_667, r_period_ps=5_000, phase_ps=1_123,
        num_words=400, seed=4004,
        w_prob_phases=(1.0, 0.7, 0.5),
        r_prob_phases=(0.25, 0.7, 1.0),
    )


@cocotb.test()
async def test_mid_stream_reset_e27(dut):
    """E27: Assert reset mid-stream with non-empty FIFO and non-zero pointers."""
    depth = int(dut.DEPTH.value)
    width = len(dut.wdata)
    mask = (1 << width) - 1
    rng = random.Random(5005)

    await start_fifo_clocks(dut, w_period_ps=3_003, r_period_ps=10_000, phase_ps=643)
    await reset_fifo(dut, wrst_first=True)

    # Stream 50 words to move pointers past wraparound, then leave 20 words inside
    dut.rready.value = 1
    for i in range(50):
        while True:
            await ReadOnly()
            wready = int(dut.wready.value)
            await Timer(1, unit="ps")
            dut.wvalid.value = 1
            dut.wdata.value = (0x1111_0000_0000_0000 | i) & mask
            await RisingEdge(dut.wclk)
            if wready == 1:
                break

    # Stop reading and fill until non-empty/full
    await Timer(1, unit="ps")
    dut.rready.value = 0
    for i in range(20):
        dut.wvalid.value = 1
        dut.wdata.value = (0x2222_0000_0000_0000 | i) & mask
        await RisingEdge(dut.wclk)
        await Timer(1, unit="ps")

    # Async mid-stream reset!
    dut.wvalid.value = 0
    dut.rready.value = 0
    dut.wrst_n.value = 0
    dut.rrst_n.value = 0
    await Timer(20_000, unit="ps")
    await ReadOnly()
    assert int(dut.wready.value) == 1
    assert int(dut.wfree.value) == depth
    assert int(dut.rvalid.value) == 0
    assert int(dut.ravail.value) == 0

    # Release reset (staggered) and stream 128 fresh words to verify full recovery
    await Timer(10, unit="ps")
    await reset_fifo(dut, hold_ps=10_000, wrst_first=False)
    await ReadOnly()
    assert int(dut.wready.value) == 1
    assert int(dut.wfree.value) == depth
    assert int(dut.rvalid.value) == 0
    assert int(dut.ravail.value) == 0

    fresh = [rng.getrandbits(width) & mask for _ in range(128)]
    got = []

    async def push_fresh():
        await RisingEdge(dut.wclk)
        for w in fresh:
            while True:
                await ReadOnly()
                check_w_invariants(dut, depth)
                wready = int(dut.wready.value)
                await Timer(1, unit="ps")
                dut.wvalid.value = 1
                dut.wdata.value = w
                await RisingEdge(dut.wclk)
                if wready == 1:
                    break
        await Timer(1, unit="ps")
        dut.wvalid.value = 0

    async def pop_fresh():
        await RisingEdge(dut.rclk)
        while len(got) < len(fresh):
            await ReadOnly()
            check_r_invariants(dut, depth)
            rvalid = int(dut.rvalid.value)
            word = int(dut.rdata.value)
            await Timer(1, unit="ps")
            dut.rready.value = 1
            await RisingEdge(dut.rclk)
            if rvalid == 1:
                got.append(word)
        await Timer(1, unit="ps")
        dut.rready.value = 0

    tp = cocotb.start_soon(push_fresh())
    tr = cocotb.start_soon(pop_fresh())
    await tp
    await tr

    assert got == fresh, "Post-mid-stream-reset data mismatch"
