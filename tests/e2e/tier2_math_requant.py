"""Tier 2 — Mathematical & Requantization Exhaustive Boundary Audit (tpu_top).

Verifies bit-exact equivalence against the independent pure-integer oracle
(`tests/e2e/oracle.py`) across:
  1. Exhaustive shape boundaries: 1x1x1, 1x128x8, 17x1x1, 1x1x256, 33x17x19,
     32x8x256 (full Act SRAM), 16x128x24 (full Out half), with poison bytes
     and strict sentinel checks on every unstrobed DRAM byte.
  2. Complete N%8 in {0..7} (single-tile & multi-tile) and K%8 in {0..7} sweeps,
     verifying exact tail WSTRB masks and zero-masking of poisoned padding bytes.
  3. Extreme int8 x int8 products (-128*-128, -128*127, 127*127) at K=8 & K=256,
     plus int32 accumulator wrap-around with +2^31-1 and -2^31 bias extremes.
  4. Requantization & ReLU exhaustive corner audit: sh in {0, 1, 2, 31, 62, 63},
     mult in {0, 1, 2^30, 2^31-1}, exact half-way ties (+0.5->+1, -0.5->0,
     -1.5->-1, -2.5->-2, +2.5->+3), saturation, and ReLU floors at zp=-128, 0, +127.
"""

from __future__ import annotations

import numpy as np
import cocotb

from tests.e2e.harness import TpuOpaqueEnv, run_gemm_job_and_verify
from tests.e2e.oracle import ceil_div, expected_tail_wstrb, roundup8


@cocotb.test()
async def test_t2_exhaustive_edge_shapes_and_sentinels(dut) -> None:
    """Exhaustive boundary shapes with non-minimal strides, poisoned pads, and strict sentinel checks."""
    env = TpuOpaqueEnv(dut)
    await env.start()
    try:
        rng = np.random.default_rng(0x2027_0201)
        # (M, N, K, extra_a_stride, extra_w_stride, extra_c_stride, rq_mult, rq_shift, rq_zp, relu)
        shape_cases = [
            (1, 1, 1, 0, 0, 0, 1, 0, 0, False),
            (1, 1, 1, 16, 16, 16, 0x0400_0000, 26, -5, True),
            (1, 128, 8, 8, 16, 24, 0x0123_4567, 29, 4, False),
            (17, 1, 1, 8, 8, 16, 1, 0, -10, True),
            (1, 1, 256, 16, 8, 8, 0x0080_0000, 28, 0, False),
            (33, 17, 19, 8, 16, 8, 0x0055_AA33, 27, -12, True),
            (32, 8, 256, 0, 8, 16, 0x0033_1177, 29, 7, False),
            (16, 128, 24, 8, 8, 8, 0x0099_5511, 28, -3, True),
        ]

        for idx, (M, N, K, da, dw, dc, mult, shift, zp, relu) in enumerate(shape_cases):
            A = rng.integers(-128, 128, size=(M, K), dtype=np.int8)
            W = rng.integers(-128, 128, size=(K, N), dtype=np.int8)
            bias = rng.integers(-50_000, 50_001, size=(N,), dtype=np.int32)

            a_stride = roundup8(K) + da
            w_stride = roundup8(N) + dw
            c_stride = roundup8(N) + dc

            await run_gemm_job_and_verify(
                env,
                A=A,
                W=W,
                bias=bias,
                a_addr=0x0001_0000,
                w_addr=0x0008_0000,
                bias_addr=0x0010_0000,
                c_addr=0x0014_0000,
                a_stride=a_stride,
                w_stride=w_stride,
                c_stride=c_stride,
                rq_mult=mult,
                rq_shift=shift,
                rq_zp=zp,
                relu_en=relu,
                poison_seed=0x2200 + idx,
                label=f"shape_{M}x{N}x{K}",
            )
    finally:
        env.stop()


@cocotb.test()
async def test_t2_all_n_mod_8_and_k_mod_8_remainders(dut) -> None:
    """Sweep ALL N%8 in {0..7} (single & multi-tile) and ALL K%8 in {0..7} with poisoned pads & WSTRB check."""
    env = TpuOpaqueEnv(dut)
    await env.start()
    try:
        rng = np.random.default_rng(0x2027_0202)

        # 1. Sweep N = 1..16 (covers all N%8 in {0..7} for BOTH NT=1 and NT=2!)
        for N in range(1, 17):
            M, K = 9, 11
            A = rng.integers(-128, 128, size=(M, K), dtype=np.int8)
            W = rng.integers(-128, 128, size=(K, N), dtype=np.int8)
            bias = rng.integers(-2000, 2001, size=(N,), dtype=np.int32)
            await run_gemm_job_and_verify(
                env,
                A=A,
                W=W,
                bias=bias,
                a_stride=roundup8(K) + 8,
                w_stride=roundup8(N) + 8,
                c_stride=roundup8(N) + 8,
                rq_mult=0x0200_0000,
                rq_shift=28,
                rq_zp=-4,
                relu_en=(N % 2 == 1),
                poison_seed=0x3000 + N,
                label=f"N_sweep_N{N}_rem{N%8}",
            )
            # Verify exact per-row WSTRB pattern on the AXI4 W channel pins
            nt = ceil_div(N, 8)
            exp_tail = expected_tail_wstrb(N)
            assert len(env.mon.wstrb_log) == M * nt
            for m in range(M):
                for t in range(nt):
                    got_strb = env.mon.wstrb_log[m * nt + t]
                    exp_strb = exp_tail if (t == nt - 1) else 0xFF
                    assert got_strb == exp_strb, (
                        f"N={N} row={m} tile={t}: WSTRB=0x{got_strb:02X} != exp 0x{exp_strb:02X}"
                    )

        # 2. Sweep K = 8..15 (covers all K%8 in {0..7} with multi-KT & poisoned k >= K bytes!)
        for K in range(8, 16):
            M, N = 7, 13
            A = rng.integers(-128, 128, size=(M, K), dtype=np.int8)
            W = rng.integers(-128, 128, size=(K, N), dtype=np.int8)
            bias = rng.integers(-3000, 3001, size=(N,), dtype=np.int32)
            await run_gemm_job_and_verify(
                env,
                A=A,
                W=W,
                bias=bias,
                a_stride=roundup8(K) + 16,
                w_stride=roundup8(N) + 8,
                c_stride=roundup8(N) + 8,
                rq_mult=0x0180_0001,
                rq_shift=27,
                rq_zp=5,
                relu_en=(K % 2 == 0),
                poison_seed=0x4000 + K,
                label=f"K_sweep_K{K}_rem{K%8}",
            )
    finally:
        env.stop()


@cocotb.test()
async def test_t2_extreme_int8_mac_and_int32_wraparound(dut) -> None:
    """Test extreme int8*int8 products (-128*-128, -128*127, 127*127) and int32 accumulator wrap-around."""
    env = TpuOpaqueEnv(dut)
    await env.start()
    try:
        # 1. Extreme int8*int8 products across K=256 (max K = 32 tiles, max sum = +4,194,304)
        M, N, K = 4, 8, 256
        A = np.zeros((M, K), dtype=np.int8)
        W = np.zeros((K, N), dtype=np.int8)
        A[0, :] = -128
        A[1, :] = 127
        A[2, 0::2] = -128
        A[2, 1::2] = 127
        A[3, :] = 0

        W[:, 0] = -128  # (-128)*(-128)*256 = +4,194,304
        W[:, 1] = 127   # (-128)*(+127)*256 = -4,161,536
        W[:, 2] = -128
        W[0::2, 2] = 127
        W[:, 3] = 1
        W[:, 4] = -1
        W[:, 5] = 0
        W[:, 6] = 127
        W[:, 7] = -128
        bias = np.array([0, 0, 12345, -12345, 0x7FFF_FFFF, -0x8000_0000, 100, -100], dtype=np.int32)

        for sh in (0, 16, 25, 31):
            await run_gemm_job_and_verify(
                env,
                A=A,
                W=W,
                bias=bias,
                rq_mult=0x4000_0001 if sh >= 25 else 1,
                rq_shift=sh,
                rq_zp=0,
                relu_en=False,
                poison_seed=0x5100 + sh,
                label=f"extreme_k256_sh{sh}",
            )

        # 2. Explicit INT32 accumulator two's-complement wrap-around via extreme biases
        # Rows produce exact dot products: +1, -1, +16384, -16256, +16129, 0, +131072, -130048
        A_w = np.array(
            [
                [1, 0, 0, 0, 0, 0, 0, 0],
                [-1, 0, 0, 0, 0, 0, 0, 0],
                [-128, 0, 0, 0, 0, 0, 0, 0],
                [-128, 0, 0, 0, 0, 0, 0, 0],
                [127, 0, 0, 0, 0, 0, 0, 0],
                [0, 0, 0, 0, 0, 0, 0, 0],
                [-128, -128, -128, -128, -128, -128, -128, -128],
                [-128, -128, -128, -128, -128, -128, -128, -128],
            ],
            dtype=np.int8,
        )
        W_w = np.zeros((8, 8), dtype=np.int8)
        W_w[0, 0] = 1
        W_w[0, 1] = 1
        W_w[:, 2] = -128  # produces +16384 on row2, +131072 on row6
        W_w[:, 3] = 127   # produces -16256 on row3, -130048 on row7
        W_w[0, 4] = 127
        W_w[0, 5] = -128
        W_w[:, 6] = 1
        W_w[:, 7] = -1

        # Biases deliberately right at INT32_MAX (+2^31-1) and INT32_MIN (-2^31)
        bias_w = np.array(
            [
                0x7FFF_FFFF,    # +2^31 - 1 + 1 => wraps to -2^31!
                -0x8000_0000,   # -2^31 - 1 => wraps to +2^31 - 1!
                0x7FFF_FFFF,    # +2^31 - 1 + 16384 => wraps to -2^31 + 16383!
                -0x8000_0000,   # -2^31 - 16256 => wraps to +2^31 - 16256!
                0x7FFF_FFFE,    # +2^31 - 2
                -0x7FFF_FFFF,   # -2^31 + 1
                0x7FFF_FFFF,
                -0x8000_0000,
            ],
            dtype=np.int32,
        )

        for mult, sh in [(1, 0), (1, 25), (0x7FFF_FFFF, 56), (0x7FFF_FFFF, 62), (0x7FFF_FFFF, 63)]:
            await run_gemm_job_and_verify(
                env,
                A=A_w,
                W=W_w,
                bias=bias_w,
                rq_mult=mult,
                rq_shift=sh,
                rq_zp=0,
                relu_en=False,
                poison_seed=0x5200 + sh,
                label=f"int32_wrap_m{mult:#x}_sh{sh}",
            )
    finally:
        env.stop()


@cocotb.test()
async def test_t2_requant_rounding_ties_shifts_mults_relu(dut) -> None:
    """Exhaustive PPU audit: half-way ties (+/-0.5, -1.5, -2.5), sh=0/1/31/62/63, mult=0/1/2^31-1, ReLU floors."""
    env = TpuOpaqueEnv(dut)
    await env.start()
    try:
        # Use A = 1x1 [[0]], W = 1x16 [[0..0]] so acc[0][n] == bias[n] EXACTLY for every lane!
        # That gives surgical, arbitrary 32-bit int32 control over every accumulator entering PPU!
        A_zero = np.zeros((1, 1), dtype=np.int8)

        # 1. Exact half-way ties for sh=1, mult=1:
        #    acc in [-7..+8] => exact -3.5, -3.0, -2.5, -2.0, -1.5, -1.0, -0.5, 0, +0.5, +1.0, +1.5, +2.0, +2.5, ...
        tie_biases = np.array(
            [-7, -6, -5, -4, -3, -2, -1, 0, 1, 2, 3, 4, 5, 6, 7, 8],
            dtype=np.int32,
        )
        W_16 = np.zeros((1, 16), dtype=np.int8)
        _, got_sh1 = await run_gemm_job_and_verify(
            env,
            A=A_zero, W=W_16, bias=tie_biases,
            rq_mult=1, rq_shift=1, rq_zp=0, relu_en=False,
            label="ties_sh1_mult1",
        )
        # Explicit hand-verified spec assertions on the critical half-way ties!
        # index 2: -5/2 = -2.5 -> -2; index 4: -3/2 = -1.5 -> -1; index 6: -1/2 = -0.5 -> 0
        # index 8: +1/2 = +0.5 -> +1; index 10: +3/2 = +1.5 -> +2; index 12: +5/2 = +2.5 -> +3
        assert int(got_sh1[0, 2]) == -2, f"-2.5 rounded to {got_sh1[0, 2]} != -2"
        assert int(got_sh1[0, 4]) == -1, f"-1.5 rounded to {got_sh1[0, 4]} != -1"
        assert int(got_sh1[0, 6]) == 0, f"-0.5 rounded to {got_sh1[0, 6]} != 0"
        assert int(got_sh1[0, 8]) == 1, f"+0.5 rounded to {got_sh1[0, 8]} != +1"
        assert int(got_sh1[0, 10]) == 2, f"+1.5 rounded to {got_sh1[0, 10]} != +2"
        assert int(got_sh1[0, 12]) == 3, f"+2.5 rounded to {got_sh1[0, 12]} != +3"

        # 2. Exact half-way ties at sh=31 with mult=2^30 (0x4000_0000):
        #    acc * 2^30 / 2^31 == acc / 2.0 (tests 64-bit rounding adder carry propagation at bit 30!)
        _, got_sh31 = await run_gemm_job_and_verify(
            env,
            A=A_zero, W=W_16, bias=tie_biases,
            rq_mult=0x4000_0000, rq_shift=31, rq_zp=0, relu_en=False,
            label="ties_sh31_mult2p30",
        )
        assert np.array_equal(got_sh31, got_sh1), "sh=31 mult=2^30 ties diverged from sh=1 mult=1!"

        # 3. One ULP below and above exact half-way at sh=31 (mult = 2^30 - 1 and 2^30 + 1)
        for mult_name, mult_val in [("ulp_below", 0x3FFF_FFFF), ("ulp_above", 0x4000_0001)]:
            await run_gemm_job_and_verify(
                env,
                A=A_zero, W=W_16, bias=tie_biases,
                rq_mult=mult_val, rq_shift=31, rq_zp=0, relu_en=False,
                label=f"ties_sh31_{mult_name}",
            )

        # 4. Extreme signed 32-bit accs across sh in {0, 1, 31, 62, 63} and mult in {0, 1, 2^31-1}
        extreme_biases = np.array(
            [
                -0x8000_0000,  # -2^31 (E11)
                -0x7FFF_FFFF,  # -2^31 + 1
                -0x4000_0000,  # -2^30
                -1000,
                -129,
                -128,
                -1,
                0,
                1,
                127,
                128,
                1000,
                0x4000_0000,   # +2^30
                0x7FFF_FFFE,   # +2^31 - 2
                0x7FFF_FFFF,   # +2^31 - 1
                -0x0001_0000,
            ],
            dtype=np.int32,
        )
        for mult in (0, 1, 0x7FFF_FFFF):
            for sh in (0, 1, 31, 62, 63):
                await run_gemm_job_and_verify(
                    env,
                    A=A_zero, W=W_16, bias=extreme_biases,
                    rq_mult=mult, rq_shift=sh, rq_zp=0, relu_en=False,
                    label=f"corner_m{mult:#x}_sh{sh}",
                )

        # 5. mult=0 with varied zp and ReLU on/off (E12)
        for zp in (-128, -42, 0, 42, 127):
            for relu in (False, True):
                _, got = await run_gemm_job_and_verify(
                    env,
                    A=A_zero, W=W_16, bias=extreme_biases,
                    rq_mult=0, rq_shift=17, rq_zp=zp, relu_en=relu,
                    label=f"mult0_zp{zp}_relu{int(relu)}",
                )
                assert np.all(got == np.int8(zp)), f"mult=0 expected all {zp}, got {got.tolist()}"

        # 6. Exhaustive ReLU floor & saturation audit across zp = -128, -50, 0, +10, +126, +127
        sweep_biases = np.array(
            [-300, -129, -128, -127, -51, -50, -49, -1, 0, 1, 9, 10, 11, 126, 127, 300],
            dtype=np.int32,
        )
        for zp in (-128, -50, 0, 10, 126, 127):
            for relu in (False, True):
                _, got = await run_gemm_job_and_verify(
                    env,
                    A=A_zero, W=W_16, bias=sweep_biases,
                    rq_mult=1, rq_shift=0, rq_zp=zp, relu_en=relu,
                    label=f"relu_floor_zp{zp}_relu{int(relu)}",
                )
                if relu:
                    assert int(got.min()) >= zp, f"ReLU violated floor zp={zp}: min={int(got.min())}"
    finally:
        env.stop()
