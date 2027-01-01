"""End-to-end quantized INT8 Tiny-CNN model and independent integer/PyTorch cross-checks (F35/F36).

Architecture (all GEMM layers fit within ACC_ROWS=16, BUF_DEPTH=512 SRAM limits):
  Input image  : (C=4, H=10, W=10) int8
  Layer 1 Conv : 3x3, stride=1, pad=1, C_in=4 -> C_out=8, ReLU(zp)
                 im2col GEMM shape: M=100, K=36, N=8  (7 M-blocks, exercises ping-pong)
  Pool 1       : 2x2 MaxPool stride=2 -> (8, 5, 5)
  Layer 2 Conv : 3x3, stride=1, pad=1, C_in=8 -> C_out=12, ReLU(zp)
                 im2col GEMM shape: M=25, K=72, N=12 (partial N tail WSTRB=0x0F + col ICG)
  Pool 2       : 2x2 MaxPool stride=2 -> (12, 2, 2) -> flatten (1, 48)
  Layer 3 FC   : Linear 48 -> 10 logits (no ReLU)
                 GEMM shape: M=1, K=48, N=10 (partial N tail WSTRB=0x03)

Provides:
  - Deterministic quantized Tiny-CNN weights/biases/requant params with healthy dynamic range
  - NumPy golden forward pass (`tiny_cnn_forward_numpy`)
  - Independent pure-Python arbitrary-precision integer cross-check (`tiny_cnn_forward_pure_int`)
  - Optional PyTorch integer cross-check (`tiny_cnn_forward_torch`) when `torch` is installed
  - Hardware execution driver (`run_tiny_cnn_on_tpu`) chaining real AXI4-Lite + AXI4 DRAM jobs
"""

from __future__ import annotations

from dataclasses import dataclass
from typing import Any, Dict, List, Optional, Tuple
import numpy as np

from tb.golden.golden_model import conv2d_im2col_gemm, gemm_requant, im2col_nchw


@dataclass
class QuantLayerParams:
    name: str
    weight: np.ndarray   # Conv: (C_out, C_in, kh, kw) int8; FC: (K, N) int8
    bias: np.ndarray     # (C_out,) or (N,) int32
    rq_mult: int
    rq_shift: int
    rq_zp: int
    relu_en: bool
    stride: int = 1
    pad: int = 0
    pad_val: int = 0


@dataclass
class TinyCnnModel:
    conv1: QuantLayerParams
    conv2: QuantLayerParams
    fc: QuantLayerParams


def maxpool2d_2x2_int8(x: np.ndarray) -> np.ndarray:
    """2x2 stride-2 MaxPool over CHW int8 tensor (floor division on odd spatial dims)."""
    c, h, w = x.shape
    ho, wo = h // 2, w // 2
    cropped = x[:, : ho * 2, : wo * 2]
    return cropped.reshape(c, ho, 2, wo, 2).max(axis=(2, 4)).astype(np.int8)


def build_tiny_cnn_model(seed: int = 2026) -> TinyCnnModel:
    """Build deterministic quantized INT8 Tiny-CNN parameters with rich non-saturated activations."""
    rng = np.random.default_rng(seed)

    w1 = rng.integers(-40, 41, size=(8, 4, 3, 3), dtype=np.int8)
    b1 = rng.integers(-800, 801, size=(8,), dtype=np.int32)
    conv1 = QuantLayerParams(
        name="conv1_3x3_relu",
        weight=w1,
        bias=b1,
        rq_mult=16384,   # ~1/2^10 effective scale after shift=24 -> healthy int8 spread
        rq_shift=22,
        rq_zp=-16,
        relu_en=True,
        stride=1,
        pad=1,
        pad_val=0,
    )

    w2 = rng.integers(-35, 36, size=(12, 8, 3, 3), dtype=np.int8)
    b2 = rng.integers(-1200, 1201, size=(12,), dtype=np.int32)
    conv2 = QuantLayerParams(
        name="conv2_3x3_relu",
        weight=w2,
        bias=b2,
        rq_mult=12288,
        rq_shift=23,
        rq_zp=-8,
        relu_en=True,
        stride=1,
        pad=1,
        pad_val=-16,
    )

    w_fc = rng.integers(-45, 46, size=(48, 10), dtype=np.int8)
    b_fc = rng.integers(-1000, 1001, size=(10,), dtype=np.int32)
    fc = QuantLayerParams(
        name="fc_48x10_logits",
        weight=w_fc,
        bias=b_fc,
        rq_mult=18000,
        rq_shift=23,
        rq_zp=0,
        relu_en=False,
    )
    return TinyCnnModel(conv1=conv1, conv2=conv2, fc=fc)


def _pure_int_requant_scalar(
    acc_int: int, rq_mult: int, rq_shift: int, rq_zp: int, relu_en: bool
) -> int:
    """Independent pure-Python integer implementation of survey_2 §4.2 requantization."""
    # Exact two's-complement 32-bit wrap
    acc32 = ((acc_int + (1 << 31)) & 0xFFFF_FFFF) - (1 << 31)
    prod = acc32 * int(rq_mult)
    if rq_shift == 0:
        r = prod
    else:
        r = (prod + (1 << (rq_shift - 1))) >> rq_shift
    y = r + int(rq_zp)
    lo = max(int(rq_zp), -128) if relu_en else -128
    hi = 127
    if y < lo:
        return lo
    if y > hi:
        return hi
    return y


def _pure_int_conv2d(x: np.ndarray, layer: QuantLayerParams) -> np.ndarray:
    """Direct 6-loop pure-Python integer Conv2D (no im2col, no NumPy matmul) for independent F35 check."""
    c_in, h_in, w_in = x.shape
    c_out, c_in2, kh, kw = layer.weight.shape
    assert c_in == c_in2
    h_out = (h_in + 2 * layer.pad - kh) // layer.stride + 1
    w_out = (w_in + 2 * layer.pad - kw) // layer.stride + 1
    out = np.zeros((c_out, h_out, w_out), dtype=np.int8)

    for oc in range(c_out):
        b_val = int(layer.bias[oc])
        for oh in range(h_out):
            for ow in range(w_out):
                acc = b_val
                for ic in range(c_in):
                    for r in range(kh):
                        ih = oh * layer.stride + r - layer.pad
                        for s in range(kw):
                            iw = ow * layer.stride + s - layer.pad
                            if 0 <= ih < h_in and 0 <= iw < w_in:
                                a_val = int(x[ic, ih, iw])
                            else:
                                a_val = int(layer.pad_val)
                            w_val = int(layer.weight[oc, ic, r, s])
                            acc += a_val * w_val
                out[oc, oh, ow] = _pure_int_requant_scalar(
                    acc, layer.rq_mult, layer.rq_shift, layer.rq_zp, layer.relu_en
                )
    return out


def _pure_int_linear(x_2d: np.ndarray, layer: QuantLayerParams) -> np.ndarray:
    """Direct pure-Python integer Linear layer for independent F35 cross-check."""
    m_dim, k_dim = x_2d.shape
    k2, n_dim = layer.weight.shape
    assert k_dim == k2
    out = np.zeros((m_dim, n_dim), dtype=np.int8)
    for m in range(m_dim):
        for n in range(n_dim):
            acc = int(layer.bias[n])
            for k in range(k_dim):
                acc += int(x_2d[m, k]) * int(layer.weight[k, n])
            out[m, n] = _pure_int_requant_scalar(
                acc, layer.rq_mult, layer.rq_shift, layer.rq_zp, layer.relu_en
            )
    return out


def tiny_cnn_forward_numpy(x_img: np.ndarray, model: TinyCnnModel) -> Dict[str, np.ndarray]:
    """Reference NumPy im2col + gemm_requant Tiny-CNN forward pass."""
    c1 = conv2d_im2col_gemm(
        x_img,
        model.conv1.weight,
        model.conv1.bias,
        model.conv1.rq_mult,
        model.conv1.rq_shift,
        model.conv1.rq_zp,
        model.conv1.relu_en,
        stride=model.conv1.stride,
        pad=model.conv1.pad,
        pad_val=model.conv1.pad_val,
    )
    p1 = maxpool2d_2x2_int8(c1)
    c2 = conv2d_im2col_gemm(
        p1,
        model.conv2.weight,
        model.conv2.bias,
        model.conv2.rq_mult,
        model.conv2.rq_shift,
        model.conv2.rq_zp,
        model.conv2.relu_en,
        stride=model.conv2.stride,
        pad=model.conv2.pad,
        pad_val=model.conv2.pad_val,
    )
    p2 = maxpool2d_2x2_int8(c2)
    flat = p2.reshape(1, -1)
    logits = gemm_requant(
        flat,
        model.fc.weight,
        model.fc.bias,
        model.fc.rq_mult,
        model.fc.rq_shift,
        model.fc.rq_zp,
        model.fc.relu_en,
    )
    return {"conv1": c1, "pool1": p1, "conv2": c2, "pool2": p2, "logits": logits}


def tiny_cnn_forward_pure_int(x_img: np.ndarray, model: TinyCnnModel) -> Dict[str, np.ndarray]:
    """Independent pure-Python integer Tiny-CNN cross-check (mandatory F35 path)."""
    c1 = _pure_int_conv2d(x_img, model.conv1)
    p1 = maxpool2d_2x2_int8(c1)
    c2 = _pure_int_conv2d(p1, model.conv2)
    p2 = maxpool2d_2x2_int8(c2)
    flat = p2.reshape(1, -1)
    logits = _pure_int_linear(flat, model.fc)
    return {"conv1": c1, "pool1": p1, "conv2": c2, "pool2": p2, "logits": logits}


def tiny_cnn_forward_torch(
    x_img: np.ndarray, model: TinyCnnModel
) -> Optional[Dict[str, np.ndarray]]:
    """Optional PyTorch integer cross-check (returns None if torch is not installed)."""
    try:
        import torch
        import torch.nn.functional as F
    except ImportError:
        return None

    def _torch_requant(acc_t: "torch.Tensor", layer: QuantLayerParams) -> "torch.Tensor":
        acc64 = acc_t.to(torch.int64)
        acc32 = (((acc64 + (1 << 31)) & 0xFFFF_FFFF) - (1 << 31))
        prod = acc32 * int(layer.rq_mult)
        if layer.rq_shift == 0:
            r = prod
        else:
            r = (prod + (1 << (layer.rq_shift - 1))) >> int(layer.rq_shift)
        y = r + int(layer.rq_zp)
        lo = max(int(layer.rq_zp), -128) if layer.relu_en else -128
        return torch.clamp(y, lo, 127).to(torch.int8)

    def _torch_conv2d(x_np: np.ndarray, layer: QuantLayerParams) -> np.ndarray:
        xt = torch.from_numpy(x_np.astype(np.int64)).unsqueeze(0)
        if layer.pad > 0:
            xt = F.pad(xt, (layer.pad, layer.pad, layer.pad, layer.pad), value=int(layer.pad_val))
        wt = torch.from_numpy(layer.weight.astype(np.int64))
        bt = torch.from_numpy(layer.bias.astype(np.int64))
        acc = F.conv2d(xt, wt, bias=bt, stride=layer.stride, padding=0)
        return _torch_requant(acc, layer).squeeze(0).numpy()

    c1 = _torch_conv2d(x_img, model.conv1)
    p1 = maxpool2d_2x2_int8(c1)
    c2 = _torch_conv2d(p1, model.conv2)
    p2 = maxpool2d_2x2_int8(c2)
    flat_t = torch.from_numpy(p2.reshape(1, -1).astype(np.int64))
    w_fc_t = torch.from_numpy(model.fc.weight.T.copy().astype(np.int64))
    b_fc_t = torch.from_numpy(model.fc.bias.astype(np.int64))
    logits = _torch_requant(F.linear(flat_t, w_fc_t, b_fc_t), model.fc).numpy()
    return {"conv1": c1, "pool1": p1, "conv2": c2, "pool2": p2, "logits": logits}


async def run_tiny_cnn_on_tpu(
    env,
    x_img: np.ndarray,
    model: TinyCnnModel,
    *,
    pingpong_en: bool = True,
    cg_disable: bool = False,
) -> Tuple[Dict[str, np.ndarray], List[Dict[str, Any]]]:
    """Execute the full 3-layer INT8 Tiny-CNN on tpu_top over AXI4-Lite + AXI4 DRAM."""
    layer_stats: List[Dict[str, Any]] = []

    # Layer 1: Conv1 via im2col GEMM (100 x 36) x (36 x 8)
    c_out1, c_in1, kh1, kw1 = model.conv1.weight.shape
    a1, h1, w1 = im2col_nchw(
        x_img, kh1, kw1, stride=model.conv1.stride, pad=model.conv1.pad, pad_val=model.conv1.pad_val
    )
    w1_kn = model.conv1.weight.reshape(c_out1, c_in1 * kh1 * kw1).T.copy()
    c1_mn, st1, perf1 = await env.run_gemm(
        a1,
        w1_kn,
        model.conv1.bias,
        rq_mult=model.conv1.rq_mult,
        rq_shift=model.conv1.rq_shift,
        rq_zp=model.conv1.rq_zp,
        relu_en=model.conv1.relu_en,
        pingpong_en=pingpong_en,
        cg_disable=cg_disable,
        a_addr=0x0001_0000,
        w_addr=0x0002_0000,
        bias_addr=0x0002_4000,
        c_addr=0x0003_0000,
        use_irq=True,
    )
    assert st1["err"] == 0 and st1["done"] == 1
    c1_chw = c1_mn.T.reshape(c_out1, h1, w1)
    layer_stats.append({"layer": model.conv1.name, "shape": (a1.shape[0], c_out1, a1.shape[1]), **perf1})

    # Host-side 2x2 MaxPool 1
    p1_chw = maxpool2d_2x2_int8(c1_chw)

    # Layer 2: Conv2 via im2col GEMM (25 x 72) x (72 x 12)
    c_out2, c_in2, kh2, kw2 = model.conv2.weight.shape
    a2, h2, w2 = im2col_nchw(
        p1_chw, kh2, kw2, stride=model.conv2.stride, pad=model.conv2.pad, pad_val=model.conv2.pad_val
    )
    w2_kn = model.conv2.weight.reshape(c_out2, c_in2 * kh2 * kw2).T.copy()
    c2_mn, st2, perf2 = await env.run_gemm(
        a2,
        w2_kn,
        model.conv2.bias,
        rq_mult=model.conv2.rq_mult,
        rq_shift=model.conv2.rq_shift,
        rq_zp=model.conv2.rq_zp,
        relu_en=model.conv2.relu_en,
        pingpong_en=pingpong_en,
        cg_disable=cg_disable,
        a_addr=0x0004_0000,
        w_addr=0x0005_0000,
        bias_addr=0x0005_4000,
        c_addr=0x0006_0000,
        use_irq=True,
    )
    assert st2["err"] == 0 and st2["done"] == 1
    c2_chw = c2_mn.T.reshape(c_out2, h2, w2)
    layer_stats.append({"layer": model.conv2.name, "shape": (a2.shape[0], c_out2, a2.shape[1]), **perf2})

    # Host-side 2x2 MaxPool 2 + Flatten
    p2_chw = maxpool2d_2x2_int8(c2_chw)
    flat = p2_chw.reshape(1, -1)

    # Layer 3: FC linear layer (1 x 48) x (48 x 10)
    logits, st3, perf3 = await env.run_gemm(
        flat,
        model.fc.weight,
        model.fc.bias,
        rq_mult=model.fc.rq_mult,
        rq_shift=model.fc.rq_shift,
        rq_zp=model.fc.rq_zp,
        relu_en=model.fc.relu_en,
        pingpong_en=pingpong_en,
        cg_disable=cg_disable,
        a_addr=0x0007_0000,
        w_addr=0x0007_2000,
        bias_addr=0x0007_4000,
        c_addr=0x0007_8000,
        use_irq=True,
    )
    assert st3["err"] == 0 and st3["done"] == 1
    layer_stats.append(
        {"layer": model.fc.name, "shape": (flat.shape[0], model.fc.weight.shape[1], flat.shape[1]), **perf3}
    )

    outputs = {"conv1": c1_chw, "pool1": p1_chw, "conv2": c2_chw, "pool2": p2_chw, "logits": logits}
    return outputs, layer_stats
