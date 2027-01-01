"""Independent mathematical & layout reference oracle for tpu_top.

Derived strictly from docs/spec.md (Sections 4, 5, 6) with ZERO imports from
tb/golden/ or tb/common/. Uses pure-Python arbitrary-precision integer math
for exact bit-true verification of:
  - INT8 x INT8 -> INT32 wrapping accumulation + INT32 bias
  - Single-rounding fixed-point requantization (round-half-up toward +inf)
  - Quantized-domain ReLU (clamp floor = rq_zp) & INT8 saturation [-128, 127]
  - START CSR configuration validation rules (capacity, alignment, stride)
  - 4KB-safe AXI4 burst splitting & deterministic DMA beat counts
  - Independent direct 6-loop quantized Conv2D + MaxPool2D + FC CNN oracle
"""

from __future__ import annotations

from dataclasses import dataclass
from typing import Dict, List, Tuple
import numpy as np


# Hardware architectural defaults from docs/spec.md Section 2
DEFAULT_ARRAY_DIM = 8
DEFAULT_ACC_ROWS = 16
DEFAULT_BUF_DEPTH = 512
DEFAULT_FIFO_DEPTH = 32
DEFAULT_MAX_BURST = 16


def ceil_div(a: int, b: int) -> int:
    """Integer ceiling division for non-negative a and positive b."""
    return (a + b - 1) // b


def roundup8(n: int) -> int:
    """Round n up to the next multiple of 8."""
    return ceil_div(n, 8) * 8


def wrap_s32(val: int) -> int:
    """Wrap an arbitrary-precision Python int to signed 32-bit two's complement."""
    v = val & 0xFFFF_FFFF
    return v - 0x1_0000_0000 if (v & 0x8000_0000) else v


def wrap_s8(val: int) -> int:
    """Wrap an integer to signed 8-bit two's complement."""
    v = val & 0xFF
    return v - 0x100 if (v & 0x80) else v


def requant_scalar(
    acc_s32: int,
    rq_mult: int,
    rq_shift: int,
    rq_zp: int,
    relu_en: bool,
) -> int:
    """Exact scalar requantization directly from docs/spec.md Section 6.1.

    Spec equations:
      prod    = int64(acc) * int64(uint31(rq_mult))
      r       = (rq_shift == 0) ? prod : (prod + (1 << (rq_shift - 1))) >>> rq_shift
      y       = r + int64(int8(rq_zp))
      lo      = relu_en ? max(int64(int8(rq_zp)), -128) : -128
      C[m][n] = int8(clamp(y, lo, 127))

    Notes:
      - Python's `>>` on signed ints performs floor division by 2**rq_shift,
        which is bit-identical to Verilog signed arithmetic right shift `>>>`.
      - Adding (1 << (rq_shift - 1)) before floor division gives exact
        round-half-up toward +infinity (e.g. +0.5->+1, -0.5->0, -1.5->-1, -2.5->-2).
    """
    if not (0 <= rq_mult <= 0x7FFF_FFFF):
        raise ValueError(f"rq_mult out of uint31 range: {rq_mult}")
    if not (0 <= rq_shift <= 63):
        raise ValueError(f"rq_shift out of uint6 range: {rq_shift}")
    zp = wrap_s8(rq_zp)
    acc = wrap_s32(acc_s32)

    prod = acc * rq_mult
    # Sanity invariant from spec Section 6.1: |prod| < 2^62 and prod + 2^62 fits in s64
    assert -(1 << 62) <= prod < (1 << 62), f"Product exceeded s62 bound: {prod}"

    if rq_shift == 0:
        r = prod
    else:
        half = 1 << (rq_shift - 1)
        biased = prod + half
        assert -(1 << 63) <= biased <= (1 << 63) - 1, f"Biased product overflowed s64: {biased}"
        r = biased >> rq_shift

    y = r + zp
    lo = max(zp, -128) if relu_en else -128
    hi = 127
    if y < lo:
        return lo
    if y > hi:
        return hi
    return y


def gemm_oracle(
    A: np.ndarray,
    W: np.ndarray,
    bias: np.ndarray,
    rq_mult: int,
    rq_shift: int,
    rq_zp: int,
    relu_en: bool,
) -> np.ndarray:
    """Independent bit-exact INT8 GEMM + bias + requant + ReLU oracle.

    Inputs:
      A    : shape (M, K), int8
      W    : shape (K, N), int8 (K x N row-major, Decision D5)
      bias : shape (N,),   int32
    Returns:
      C    : shape (M, N), int8
    """
    A_i8 = np.asarray(A, dtype=np.int8)
    W_i8 = np.asarray(W, dtype=np.int8)
    b_i32 = np.asarray(bias, dtype=np.int32)

    if A_i8.ndim != 2 or W_i8.ndim != 2 or b_i32.ndim != 1:
        raise ValueError("Expected A(M,K), W(K,N), bias(N)")
    M, K = A_i8.shape
    Kw, N = W_i8.shape
    if K != Kw or b_i32.shape[0] != N:
        raise ValueError(f"Dimension mismatch: A={A_i8.shape}, W={W_i8.shape}, bias={b_i32.shape}")

    # Pure-Python integer path for small/medium tensors or cross-checked exact int64 path
    # First compute exact dot products in Python int (zero risk of numpy overflow quirks)
    A_list = A_i8.tolist()
    W_list = W_i8.tolist()
    b_list = b_i32.tolist()

    # Transpose W once in pure Python for fast inner-loop indexing
    WT_list = [[W_list[k][n] for k in range(K)] for n in range(N)]

    out = np.empty((M, N), dtype=np.int8)
    for m in range(M):
        a_row = A_list[m]
        for n in range(N):
            w_col = WT_list[n]
            acc = b_list[n]
            for k in range(K):
                acc += a_row[k] * w_col[k]
            out[m, n] = requant_scalar(acc, rq_mult, rq_shift, rq_zp, relu_en)
    return out


def expected_dma_beats(M: int, N: int, K: int) -> Tuple[int, int]:
    """Compute exact (DMA_RD_BEATS, DMA_WR_BEATS) from docs/spec.md Section 5.2.

    IN FIFO stream order:
      - K * NT weight words
      - ceil(N / 2) bias words
      - M * KT activation words
    OUT FIFO stream order:
      - M * NT output words
    """
    kt = ceil_div(K, 8)
    nt = ceil_div(N, 8)
    bias_words = ceil_div(N, 2)
    rd_beats = K * nt + bias_words + M * kt
    wr_beats = M * nt
    return rd_beats, wr_beats


def expected_burst_plan(
    base_addr: int,
    words: int,
    max_burst: int = DEFAULT_MAX_BURST,
    fifo_depth: int = DEFAULT_FIFO_DEPTH,
) -> List[Tuple[int, int]]:
    """Compute exact 4KB-safe burst sequence [(addr, beat_count), ...] per spec Section 5.2."""
    eff_max = min(max_burst, fifo_depth, 256)
    plan: List[Tuple[int, int]] = []
    addr = base_addr & 0xFFFF_FFFF
    rem = words
    while rem > 0:
        words_to_4kb = 512 - ((addr >> 3) & 0x1FF)
        blen = min(rem, eff_max, words_to_4kb)
        assert blen >= 1
        assert (addr & 0xFFF) + blen * 8 <= 4096
        plan.append((addr, blen))
        addr = (addr + blen * 8) & 0xFFFF_FFFF
        rem -= blen
    return plan


def validate_cfg_spec(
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
    acc_rows: int = DEFAULT_ACC_ROWS,
    buf_depth: int = DEFAULT_BUF_DEPTH,
) -> bool:
    """Independent START config validation check per docs/spec.md Section 4."""
    if dim_m < 1 or dim_n < 1 or dim_k < 1:
        return False
    kt = ceil_div(dim_k, 8)
    nt = ceil_div(dim_n, 8)
    bias_words = ceil_div(dim_n, 2)
    if acc_rows * kt > buf_depth:
        return False
    if acc_rows * nt > (buf_depth // 2):
        return False
    if (kt * 8 * nt) + bias_words > buf_depth:
        return False
    for v in (a_addr, a_stride, w_addr, w_stride, bias_addr, c_addr, c_stride):
        if (v & 0x7) != 0:
            return False
    if a_stride < kt * 8:
        return False
    if w_stride < nt * 8:
        return False
    if c_stride < nt * 8:
        return False
    return True


def expected_tail_wstrb(N: int) -> int:
    """Expected WSTRB on the final 64-bit word of each output row C."""
    rem = N % 8
    return ((1 << rem) - 1) if rem != 0 else 0xFF


# -----------------------------------------------------------------------------
# Independent Multi-Layer Quantized CNN/MLP Reference (Direct 6-Loop Conv2D)
# -----------------------------------------------------------------------------

@dataclass(frozen=True)
class ConvLayerSpec:
    """Quantized 2D convolution layer specification."""
    name: str
    weight: np.ndarray   # shape (C_out, C_in, KH, KW), int8
    bias: np.ndarray     # shape (C_out,), int32
    rq_mult: int
    rq_shift: int
    rq_zp: int
    relu_en: bool
    pad: int = 1
    stride: int = 1


@dataclass(frozen=True)
class FcLayerSpec:
    """Quantized fully-connected layer specification."""
    name: str
    weight: np.ndarray   # shape (In_features, Out_features), int8 (K x N)
    bias: np.ndarray     # shape (Out_features,), int32
    rq_mult: int
    rq_shift: int
    rq_zp: int
    relu_en: bool


def conv2d_direct_oracle(
    x: np.ndarray,
    layer: ConvLayerSpec,
) -> np.ndarray:
    """Direct 6-loop integer Conv2D reference (NO im2col, NO GEMM lowering).

    Inputs:
      x : shape (C_in, H, W), int8
    Returns:
      y : shape (C_out, H_out, W_out), int8
    """
    c_in, h_in, w_in = x.shape
    c_out, w_cin, kh, kw = layer.weight.shape
    assert c_in == w_cin
    pad = layer.pad
    stride = layer.stride
    h_out = (h_in + 2 * pad - kh) // stride + 1
    w_out = (w_in + 2 * pad - kw) // stride + 1

    x_list = x.astype(np.int8).tolist()
    w_list = layer.weight.astype(np.int8).tolist()
    b_list = layer.bias.astype(np.int32).tolist()

    out = np.empty((c_out, h_out, w_out), dtype=np.int8)
    for oc in range(c_out):
        for oh in range(h_out):
            for ow in range(w_out):
                acc = b_list[oc]
                for ic in range(c_in):
                    for ky in range(kh):
                        iy = oh * stride + ky - pad
                        if iy < 0 or iy >= h_in:
                            continue
                        for kx in range(kw):
                            ix = ow * stride + kx - pad
                            if ix < 0 or ix >= w_in:
                                continue
                            acc += x_list[ic][iy][ix] * w_list[oc][ic][ky][kx]
                out[oc, oh, ow] = requant_scalar(
                    acc, layer.rq_mult, layer.rq_shift, layer.rq_zp, layer.relu_en
                )
    return out


def maxpool2d_oracle(x: np.ndarray, kernel: int = 2, stride: int = 2) -> np.ndarray:
    """Exact INT8 2D max-pooling on (C, H, W)."""
    c, h, w = x.shape
    h_out = (h - kernel) // stride + 1
    w_out = (w - kernel) // stride + 1
    out = np.empty((c, h_out, w_out), dtype=np.int8)
    for ch in range(c):
        for oh in range(h_out):
            for ow in range(w_out):
                patch = x[ch, oh * stride : oh * stride + kernel, ow * stride : ow * stride + kernel]
                out[ch, oh, ow] = np.int8(int(patch.max()))
    return out


def im2col_chw(x: np.ndarray, kh: int, kw: int, pad: int = 1, stride: int = 1) -> np.ndarray:
    """Lower (C_in, H, W) tensor to (H_out * W_out, C_in * KH * KW) INT8 matrix A."""
    c_in, h_in, w_in = x.shape
    h_out = (h_in + 2 * pad - kh) // stride + 1
    w_out = (w_in + 2 * pad - kw) // stride + 1
    M = h_out * w_out
    K = c_in * kh * kw
    A = np.zeros((M, K), dtype=np.int8)
    row = 0
    for oh in range(h_out):
        for ow in range(w_out):
            col = 0
            for ic in range(c_in):
                for ky in range(kh):
                    iy = oh * stride + ky - pad
                    for kx in range(kw):
                        ix = ow * stride + kx - pad
                        if 0 <= iy < h_in and 0 <= ix < w_in:
                            A[row, col] = x[ic, iy, ix]
                        col += 1
            row += 1
    return A


def conv_weight_to_kn(weight: np.ndarray) -> np.ndarray:
    """Lower (C_out, C_in, KH, KW) weight tensor to (K, N) = (C_in*KH*KW, C_out) INT8 matrix W."""
    c_out, c_in, kh, kw = weight.shape
    return weight.reshape(c_out, c_in * kh * kw).T.copy().astype(np.int8)


def build_independent_cnn_model(
    seed: int = 0xE2E7_2027,
) -> Tuple[np.ndarray, ConvLayerSpec, ConvLayerSpec, FcLayerSpec]:
    """Build a deterministic 3-layer quantized CNN/MLP with awkward non-multiple-of-8 dims.

    Topology (deliberately exercises partial M-blocks, partial KT, and partial NT tails):
      Input : (3, 12, 12) int8
      Conv1 : 3x3, 3 -> 10, pad=1, stride=1, ReLU(zp=-20)   => GEMM (144, 10, 27)
      Pool1 : 2x2 MaxPool                                   => (10, 6, 6)
      Conv2 : 3x3, 10 -> 13, pad=1, stride=1, ReLU(zp=-12)  => GEMM (36, 13, 90)
      Pool2 : 2x2 MaxPool + Flatten                         => (1, 117)
      FC    : 117 -> 9, no ReLU(zp=+3)                      => GEMM (1, 9, 117)
    """
    rng = np.random.default_rng(seed)
    x = rng.integers(-64, 64, size=(3, 12, 12), dtype=np.int8)

    conv1 = ConvLayerSpec(
        name="conv1_3x3_3to10",
        weight=rng.integers(-40, 41, size=(10, 3, 3, 3), dtype=np.int8),
        bias=rng.integers(-4000, 4001, size=(10,), dtype=np.int32),
        rq_mult=0x004A_7B13,
        rq_shift=27,
        rq_zp=-20,
        relu_en=True,
        pad=1,
        stride=1,
    )
    conv2 = ConvLayerSpec(
        name="conv2_3x3_10to13",
        weight=rng.integers(-35, 36, size=(13, 10, 3, 3), dtype=np.int8),
        bias=rng.integers(-6000, 6001, size=(13,), dtype=np.int32),
        rq_mult=0x0031_9D55,
        rq_shift=28,
        rq_zp=-12,
        relu_en=True,
        pad=1,
        stride=1,
    )
    fc = FcLayerSpec(
        name="fc_117to9",
        weight=rng.integers(-32, 33, size=(117, 9), dtype=np.int8),
        bias=rng.integers(-5000, 5001, size=(9,), dtype=np.int32),
        rq_mult=0x002B_E401,
        rq_shift=28,
        rq_zp=3,
        relu_en=False,
    )
    return x, conv1, conv2, fc


def cnn_direct_oracle(
    x: np.ndarray,
    conv1: ConvLayerSpec,
    conv2: ConvLayerSpec,
    fc: FcLayerSpec,
) -> Dict[str, np.ndarray]:
    """Run full 3-layer CNN via direct 6-loop integer oracle (independent of im2col)."""
    y1 = conv2d_direct_oracle(x, conv1)
    p1 = maxpool2d_oracle(y1, kernel=2, stride=2)
    y2 = conv2d_direct_oracle(p1, conv2)
    p2 = maxpool2d_oracle(y2, kernel=2, stride=2)
    flat = p2.reshape(1, -1).astype(np.int8)
    logits = gemm_oracle(flat, fc.weight, fc.bias, fc.rq_mult, fc.rq_shift, fc.rq_zp, fc.relu_en)
    return {
        "conv1": y1,
        "pool1": p1,
        "conv2": y2,
        "pool2": p2,
        "logits": logits,
    }
