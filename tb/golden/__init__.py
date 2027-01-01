"""Bit-exact golden reference model and stream/im2col utilities for tpu_core / tpu_top."""

from .golden_model import (
    ceil_div,
    conv2d_im2col_gemm,
    gemm_requant,
    im2col_nchw,
    pack_cfg,
    pack_expected_out_stream,
    pack_in_stream,
    unpack_done,
    unpack_out_stream,
    validate_shape,
)

__all__ = [
    "ceil_div",
    "conv2d_im2col_gemm",
    "gemm_requant",
    "im2col_nchw",
    "pack_cfg",
    "pack_expected_out_stream",
    "pack_in_stream",
    "unpack_done",
    "unpack_out_stream",
    "validate_shape",
]
