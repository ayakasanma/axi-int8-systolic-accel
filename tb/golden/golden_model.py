"""Bit-exact NumPy golden model for the 8x8 INT8 systolic array accelerator.

Implements the normative compute semantics of explorer_survey_2 §4.2 (PROJECT.md D4),
deterministic IN/OUT 64-bit stream packing/unpacking for tpu_core, and im2col
helpers for Tiny-CNN conv2d lowering.
"""

from __future__ import annotations

from typing import List, Optional, Tuple
import numpy as np


def ceil_div(a: int, b: int) -> int:
    return (a + b - 1) // b


def validate_shape(
    m: int, n: int, k: int, acc_rows: int = 16, buf_depth: int = 512
) -> bool:
    """Check whether (M, N, K) fits on-chip buffer capacities (survey_2 §4.8)."""
    if m < 1 or n < 1 or k < 1:
        return False
    if m > 65535 or n > 65535 or k > 65535:
        return False
    kt = ceil_div(k, 8)
    nt = ceil_div(n, 8)
    bias_words = ceil_div(n, 2)
    if acc_rows * kt > buf_depth:
        return False
    if acc_rows * nt > (buf_depth // 2):
        return False
    if kt * 8 * nt + bias_words > buf_depth:
        return False
    return True


def gemm_requant(
    A: np.ndarray,
    W: np.ndarray,
    bias: np.ndarray,
    rq_mult: int,
    rq_shift: int,
    rq_zp: int,
    relu_en: bool,
) -> np.ndarray:
    """Normative bit-exact INT8 GEMM + int32 bias + single-rounding requant + ReLU.

    Args:
        A:        (M, K) int8 activations
        W:        (K, N) int8 weights (K x N row-major, i.e., W = W_torch.T)
        bias:     (N,)   int32 per-output-channel bias
        rq_mult:  31-bit unsigned multiplier [0, 2^31 - 1]
        rq_shift: 6-bit right shift [0, 63]
        rq_zp:    signed int8 zero-point [-128, 127]
        relu_en:  if True, clamp floor is max(rq_zp, -128) == rq_zp; else -128

    Returns:
        C: (M, N) int8 output matrix
    """
    A_arr = np.asarray(A, dtype=np.int8)
    W_arr = np.asarray(W, dtype=np.int8)
    b_arr = np.asarray(bias, dtype=np.int32)

    if A_arr.ndim != 2 or W_arr.ndim != 2 or b_arr.ndim != 1:
        raise ValueError("Expected A(M,K), W(K,N), bias(N)")
    M, K = A_arr.shape
    K2, N = W_arr.shape
    if K != K2 or b_arr.shape[0] != N:
        raise ValueError(f"Shape mismatch: A={A_arr.shape}, W={W_arr.shape}, bias={b_arr.shape}")

    mult_u31 = int(rq_mult)
    sh = int(rq_shift)
    zp_i8 = int(np.int8(rq_zp))
    if not (0 <= mult_u31 < (1 << 31)):
        raise ValueError(f"rq_mult out of 31-bit unsigned range: {mult_u31}")
    if not (0 <= sh <= 63):
        raise ValueError(f"rq_shift out of 6-bit range: {sh}")

    # 1) Exact int64 matmul + bias, then exact two's-complement int32 wrap
    acc_wide = A_arr.astype(np.int64) @ W_arr.astype(np.int64) + b_arr.astype(np.int64)[None, :]
    acc_i32 = (((acc_wide + (1 << 31)) & 0xFFFFFFFF) - (1 << 31)).astype(np.int64)

    # 2) Exact signed 32b x unsigned 31b -> signed 64b product (|prod| < 2^62)
    prod = acc_i32 * np.int64(mult_u31)

    # 3) Single-rounding arithmetic right shift (round-half-up toward +inf)
    if sh == 0:
        r = prod
    else:
        rnd = np.int64(1) << np.int64(sh - 1)
        r = (prod + rnd) >> np.int64(sh)

    # 4) Zero-point offset + ReLU / INT8 saturation clamp
    zp64 = np.int64(zp_i8)
    y = r + zp64
    lo = zp64 if relu_en else np.int64(-128)
    hi = np.int64(127)
    return np.clip(y, lo, hi).astype(np.int8)


def pack_cfg(
    dim_m: int,
    dim_n: int,
    dim_k: int,
    rq_mult: int,
    rq_shift: int,
    rq_zp: int,
    relu_en: bool,
    pingpong_en: bool = True,
    cg_disable: bool = False,
) -> int:
    """Pack tpu_core cfg_data[95:0] according to the normative bit map."""
    zp_u8 = int(rq_zp) & 0xFF
    word = (
        ((int(dim_m) & 0xFFFF) << 0)
        | ((int(dim_n) & 0xFFFF) << 16)
        | ((int(dim_k) & 0xFFFF) << 32)
        | ((int(rq_mult) & 0x7FFFFFFF) << 48)
        | ((int(rq_shift) & 0x3F) << 79)
        | (zp_u8 << 85)
        | ((1 if relu_en else 0) << 93)
        | ((1 if pingpong_en else 0) << 94)
        | ((1 if cg_disable else 0) << 95)
    )
    return word


def unpack_done(done_word: int) -> dict:
    """Unpack tpu_core done_data[95:0] into perf_cycles, perf_active, perf_stall."""
    w = int(done_word)
    return {
        "perf_cycles": (w >> 0) & 0xFFFFFFFF,
        "perf_active": (w >> 32) & 0xFFFFFFFF,
        "perf_stall": (w >> 64) & 0xFFFFFFFF,
    }


def _pack_u8_lane_word(vals: List[int]) -> int:
    word = 0
    for idx, v in enumerate(vals):
        word |= (int(v) & 0xFF) << (8 * idx)
    return word


def pack_in_stream(
    A: np.ndarray,
    W: np.ndarray,
    bias: np.ndarray,
    acc_rows: int = 16,
    poison_pad: bool = False,
    rng: Optional[np.random.Generator] = None,
) -> List[int]:
    """Pack (W, bias, A) into the exact 64-bit FWFT IN FIFO word order.

    Order:
      1) Weights: k = 0..K-1, nt = 0..NT-1 (8 bytes per word, byte c = W[k, nt*8+c])
      2) Bias:    j = 0..ceil(N/2)-1 ({bias[2j+1], bias[2j]})
      3) Activations: for mb = 0..MB-1, rows = min(acc_rows, M - mb*acc_rows):
           for r = 0..rows-1, kt = 0..KT-1 (byte b = A[mb*acc_rows+r, kt*8+b])

    When poison_pad=True, out-of-bounds tail bytes/elements are filled with non-zero
    bytes to verify RTL zero-masking.
    """
    A_arr = np.asarray(A, dtype=np.int8)
    W_arr = np.asarray(W, dtype=np.int8)
    b_arr = np.asarray(bias, dtype=np.int32)
    M, K = A_arr.shape
    _, N = W_arr.shape

    kt_tot = ceil_div(K, 8)
    nt_tot = ceil_div(N, 8)
    bias_words = ceil_div(N, 2)

    def _pad_byte() -> int:
        if not poison_pad:
            return 0
        if rng is not None:
            return int(rng.integers(1, 255))
        return 0xA5

    def _pad_i32() -> int:
        if not poison_pad:
            return 0
        if rng is not None:
            return int(rng.integers(1, 0x7FFFFFFF))
        return 0x5A5A5A5A

    words: List[int] = []

    # 1. Weights
    for k in range(K):
        for nt in range(nt_tot):
            lanes = []
            for c in range(8):
                n = nt * 8 + c
                if n < N:
                    lanes.append(int(W_arr[k, n]) & 0xFF)
                else:
                    lanes.append(_pad_byte())
            words.append(_pack_u8_lane_word(lanes))

    # 2. Bias
    for j in range(bias_words):
        b0 = int(b_arr[2 * j]) & 0xFFFFFFFF
        if 2 * j + 1 < N:
            b1 = int(b_arr[2 * j + 1]) & 0xFFFFFFFF
        else:
            b1 = _pad_i32() & 0xFFFFFFFF
        words.append(b0 | (b1 << 32))

    # 3. Activations by M-block
    for m0 in range(0, M, acc_rows):
        rows = min(acc_rows, M - m0)
        for r in range(rows):
            for kt in range(kt_tot):
                lanes = []
                for b in range(8):
                    k = kt * 8 + b
                    if k < K:
                        lanes.append(int(A_arr[m0 + r, k]) & 0xFF)
                    else:
                        lanes.append(_pad_byte())
                words.append(_pack_u8_lane_word(lanes))

    return words


def pack_expected_out_stream(C: np.ndarray, acc_rows: int = 16) -> List[int]:
    """Pack expected C(M, N) int8 matrix into the exact 64-bit OUT FIFO word order.

    All padded lanes (nt*8 + c >= N) are strictly 0x00.
    """
    C_arr = np.asarray(C, dtype=np.int8)
    M, N = C_arr.shape
    nt_tot = ceil_div(N, 8)
    words: List[int] = []

    for m0 in range(0, M, acc_rows):
        rows = min(acc_rows, M - m0)
        for r in range(rows):
            for nt in range(nt_tot):
                lanes = []
                for c in range(8):
                    n = nt * 8 + c
                    if n < N:
                        lanes.append(int(C_arr[m0 + r, n]) & 0xFF)
                    else:
                        lanes.append(0)
                words.append(_pack_u8_lane_word(lanes))
    return words


def unpack_out_stream(
    words: List[int],
    dim_m: int,
    dim_n: int,
    acc_rows: int = 16,
    check_zero_pad: bool = True,
) -> np.ndarray:
    """Unpack 64-bit OUT FIFO words into C(M, N) int8, optionally checking zero-pad."""
    nt_tot = ceil_div(dim_n, 8)
    expected_len = dim_m * nt_tot
    if len(words) != expected_len:
        raise ValueError(f"Expected {expected_len} output words, got {len(words)}")

    C = np.zeros((dim_m, dim_n), dtype=np.int8)
    idx = 0
    for m0 in range(0, dim_m, acc_rows):
        rows = min(acc_rows, dim_m - m0)
        for r in range(rows):
            for nt in range(nt_tot):
                w = int(words[idx])
                idx += 1
                for c in range(8):
                    byte_val = (w >> (8 * c)) & 0xFF
                    n = nt * 8 + c
                    if n < dim_n:
                        C[m0 + r, n] = np.int8(byte_val - 256 if byte_val >= 128 else byte_val)
                    elif check_zero_pad and byte_val != 0:
                        raise AssertionError(
                            f"Non-zero padded byte at m={m0+r}, nt={nt}, lane={c} (n={n} >= N={dim_n}): 0x{byte_val:02x}"
                        )
    return C


def im2col_nchw(
    x: np.ndarray,
    kh: int,
    kw: int,
    stride: int = 1,
    pad: int = 0,
    pad_val: int = 0,
) -> Tuple[np.ndarray, int, int]:
    """Lower a single CHW (or N=1 NCHW) INT8 feature map to a 2D (M, K) matrix.

    Args:
        x:       (C_in, H, W) or (1, C_in, H, W) int8 array
        kh, kw:  kernel height and width
        stride:  symmetric convolution stride
        pad:     symmetric zero-point padding
        pad_val: int8 value for padding (typically input zero-point)

    Returns:
        (A_col, h_out, w_out) where A_col has shape (h_out * w_out, C_in * kh * kw) int8.
    """
    x_arr = np.asarray(x, dtype=np.int8)
    if x_arr.ndim == 4:
        if x_arr.shape[0] != 1:
            raise ValueError("im2col_nchw expects batch size 1 for 4D input")
        x_arr = x_arr[0]
    if x_arr.ndim != 3:
        raise ValueError(f"Expected 3D (C,H,W) or 4D (1,C,H,W), got {x_arr.shape}")

    c_in, h_in, w_in = x_arr.shape
    h_out = (h_in + 2 * pad - kh) // stride + 1
    w_out = (w_in + 2 * pad - kw) // stride + 1

    if pad > 0:
        x_pad = np.pad(
            x_arr,
            ((0, 0), (pad, pad), (pad, pad)),
            mode="constant",
            constant_values=np.int8(pad_val),
        )
    else:
        x_pad = x_arr

    cols = np.empty((h_out * w_out, c_in * kh * kw), dtype=np.int8)
    row = 0
    for oh in range(h_out):
        ih0 = oh * stride
        for ow in range(w_out):
            iw0 = ow * stride
            patch = x_pad[:, ih0 : ih0 + kh, iw0 : iw0 + kw]
            cols[row, :] = patch.reshape(-1)
            row += 1
    return cols, h_out, w_out


def conv2d_im2col_gemm(
    x: np.ndarray,
    weight_oihw: np.ndarray,
    bias: np.ndarray,
    rq_mult: int,
    rq_shift: int,
    rq_zp: int,
    relu_en: bool,
    stride: int = 1,
    pad: int = 0,
    pad_val: int = 0,
) -> np.ndarray:
    """Reference INT8 Conv2D lowered via im2col + gemm_requant -> (C_out, H_out, W_out)."""
    w_arr = np.asarray(weight_oihw, dtype=np.int8)
    c_out, c_in, kh, kw = w_arr.shape
    A_col, h_out, w_out = im2col_nchw(x, kh, kw, stride=stride, pad=pad, pad_val=pad_val)
    # W layout for accelerator is K x N row-major = (C_in*kh*kw, C_out)
    W_kn = w_arr.reshape(c_out, c_in * kh * kw).T.copy()
    C_mn = gemm_requant(A_col, W_kn, bias, rq_mult, rq_shift, rq_zp, relu_en)
    return C_mn.T.reshape(c_out, h_out, w_out)
