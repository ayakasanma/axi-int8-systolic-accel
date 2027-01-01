"""Unit tests for rst_sync (async-assert, 2-FF sync-deassert reset synchronizer)."""

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import ReadOnly, RisingEdge, Timer


@cocotb.test()
async def test_async_assert_mid_cycle(dut):
    """Verify arst_n=0 asserts rst_n=0 asynchronously mid-cycle before posedge clk."""
    cocotb.start_soon(Clock(dut.clk, 10_000, unit="ps").start())

    # Initial reset and clean release
    dut.arst_n.value = 0
    await Timer(2_000, unit="ps")
    assert int(dut.rst_n.value) == 0, "rst_n must be 0 during reset"

    dut.arst_n.value = 1
    await RisingEdge(dut.clk)
    await RisingEdge(dut.clk)
    await ReadOnly()
    assert int(dut.rst_n.value) == 1, "rst_n must be 1 after 2 rising clock edges"

    # Drop arst_n strictly mid-cycle (3 ns after posedge clk, 7 ns before next posedge)
    await RisingEdge(dut.clk)
    await Timer(3_000, unit="ps")
    dut.arst_n.value = 0
    await Timer(10, unit="ps")
    assert int(dut.rst_n.value) == 0, "rst_n must assert low asynchronously mid-cycle"

    # Stay low across clock edges while arst_n=0
    for _ in range(3):
        await RisingEdge(dut.clk)
        await ReadOnly()
        assert int(dut.rst_n.value) == 0


@cocotb.test()
async def test_2cycle_sync_deassert_phases(dut):
    """Verify 2-FF synchronous deassertion across multiple arst_n release phases."""
    cocotb.start_soon(Clock(dut.clk, 10_000, unit="ps").start())

    for phase_ps in (500, 1500, 3333, 5000, 6789, 8500, 9500):
        await Timer(10, unit="ps")
        dut.arst_n.value = 0
        await RisingEdge(dut.clk)
        await Timer(phase_ps, unit="ps")
        assert int(dut.rst_n.value) == 0

        # Release arst_n asynchronously at phase_ps after posedge clk
        dut.arst_n.value = 1
        await Timer(10, unit="ps")
        assert int(dut.rst_n.value) == 0, (
            f"rst_n deasserted asynchronously at phase={phase_ps}ps"
        )

        # 1st posedge clk after release: rst_meta_q <= 1, rst_sync_q <= 0
        await RisingEdge(dut.clk)
        await ReadOnly()
        assert int(dut.rst_n.value) == 0, (
            f"rst_n deasserted after only 1 clk edge at phase={phase_ps}ps"
        )

        # 2nd posedge clk after release: rst_sync_q <= 1
        await RisingEdge(dut.clk)
        await ReadOnly()
        assert int(dut.rst_n.value) == 1, (
            f"rst_n failed to deassert after 2 clk edges at phase={phase_ps}ps"
        )


@cocotb.test()
async def test_reassert_before_deassert_completes(dut):
    """Re-asserting arst_n after 1 clock edge must prevent rst_n from glitching high."""
    cocotb.start_soon(Clock(dut.clk, 10_000, unit="ps").start())

    dut.arst_n.value = 0
    await RisingEdge(dut.clk)
    await Timer(2_000, unit="ps")

    # Release for only 1 rising edge, then re-assert mid-cycle
    dut.arst_n.value = 1
    await RisingEdge(dut.clk)
    await ReadOnly()
    assert int(dut.rst_n.value) == 0

    await Timer(2_000, unit="ps")
    dut.arst_n.value = 0
    await Timer(10, unit="ps")
    assert int(dut.rst_n.value) == 0

    await RisingEdge(dut.clk)
    await ReadOnly()
    assert int(dut.rst_n.value) == 0

    # Now release cleanly and verify 2 fresh edges are required
    await Timer(2_000, unit="ps")
    dut.arst_n.value = 1
    await RisingEdge(dut.clk)
    await ReadOnly()
    assert int(dut.rst_n.value) == 0
    await RisingEdge(dut.clk)
    await ReadOnly()
    assert int(dut.rst_n.value) == 1
