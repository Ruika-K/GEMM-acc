"""Bit-accurate model of the int8 datapath (docs/numerics.md).

Everything that produces an output of the accelerator is integer arithmetic
on numpy int64 (no float, no np.round): `requant` is the reference for the
RTL, bit for bit. The float parts (scales, calibration, quantising weights)
only produce parameters, and may round any way they like.

    r = s * (q - zp)                        real value, scale, zero point
    acc = sum_k A[i][k] B[k][j] + bias[j]   int32, the GEMM of the accelerator
    y   = (acc * M0 + 2^(S-1)) >> S         round half up, >> is the floor shift
    out = clip(y + zp_out, lo, hi)          int8; ReLU is lo = zp_out
"""

from dataclasses import dataclass

import numpy as np

M0_BITS = 16
S_MIN, S_MAX = 16, 47


def quantize_multiplier(m_real, bits=M0_BITS):
    """M_real -> (M0, S) with 2^(bits-1) <= M0 < 2^bits and M_real ~= M0 * 2^-S.

    Works element-wise on arrays (per-channel) as well as on scalars."""
    m = np.asarray(m_real, dtype=np.float64)
    assert np.all(m > 0), "M_real must be positive"
    e = np.floor(np.log2(m)).astype(np.int64)             # m in [2^e, 2^(e+1))
    s = bits - 1 - e
    m0 = np.round(np.ldexp(m, s)).astype(np.int64)
    over = m0 == (1 << bits)                              # rounded up to 2^bits
    m0 = np.where(over, m0 >> 1, m0)
    s = np.where(over, s - 1, s)
    if bits == M0_BITS:
        assert np.all((s >= S_MIN) & (s <= S_MAX)), f"S out of {S_MIN} .. {S_MAX}: {s}"
    return m0, s


def requant(acc, m0, s, zp, lo, hi):
    """The output stage of the accelerator, bit for bit.

    acc: int32 values (any shape); m0, s: scalars or arrays that broadcast
    against acc (per-channel: one per column); zp, lo, hi: int8 scalars."""
    acc = np.asarray(acc, dtype=np.int64)
    m0 = np.asarray(m0, dtype=np.int64)
    s = np.asarray(s, dtype=np.int64)
    assert np.all((acc >= -(1 << 31)) & (acc < (1 << 31))), "acc is not int32"
    assert np.all((m0 >= 0) & (m0 < (1 << M0_BITS))), "M0 is not 16-bit unsigned"
    assert np.all((s >= S_MIN) & (s <= S_MAX)), f"S out of {S_MIN} .. {S_MAX}"
    assert -128 <= lo <= hi <= 127 and -128 <= zp <= 127
    y = (acc * m0 + (np.int64(1) << (s - 1))) >> s        # |acc * m0| < 2^47: no overflow
    return np.clip(y + zp, lo, hi)


def quantize_weights(w, per_channel=False):
    """Symmetric int8 weights, -127 .. 127; w is K x N, one channel per column."""
    mx = np.abs(w).max(axis=0) if per_channel else np.full(w.shape[1], np.abs(w).max())
    scale = np.where(mx > 0, mx, 1.0) / 127
    return np.clip(np.round(w / scale), -127, 127).astype(np.int64), scale


@dataclass
class QParams:
    """Scale and zero point of an activation tensor: r = scale * (q - zp)."""
    scale: float
    zp: int

    @staticmethod
    def from_range(lo, hi, asym=True):
        lo, hi = min(float(lo), 0.0), max(float(hi), 0.0)
        if asym:
            scale = (hi - lo) / 255 or 1.0
            return QParams(scale, int(np.clip(np.round(-128 - lo / scale), -128, 127)))
        return QParams(max(-lo, hi) / 127 or 1.0, 0)

    def quantize(self, r):
        return np.clip(np.round(r / self.scale) + self.zp, -128, 127).astype(np.int64)

    def dequantize(self, q):
        return self.scale * (np.asarray(q, dtype=np.float64) - self.zp)


@dataclass
class QLayer:
    """One fully connected layer as the accelerator runs it:
    out = requant(x @ w + bias), with x, w int8 and bias int32."""
    w: np.ndarray          # K x N, int8 values
    bias: np.ndarray       # N, int32 values, zero point of the input folded in
    m0: np.ndarray         # N (all equal for per-tensor scaling)
    s: np.ndarray          # N
    out: QParams
    lo: int
    hi: int

    def acc(self, x):
        acc = np.asarray(x, dtype=np.int64) @ self.w + self.bias
        assert np.all((acc >= -(1 << 31)) & (acc < (1 << 31))), "accumulator overflow"
        return acc

    def __call__(self, x):
        return requant(self.acc(x), self.m0, self.s, self.out.zp, self.lo, self.hi)


def quantize_layer(w, b, qin, qout, relu, per_channel=False):
    wq, sw = quantize_weights(w, per_channel)
    s_acc = qin.scale * sw                                # scale of acc and bias, per column
    bias = np.round(b / s_acc).astype(np.int64) - qin.zp * wq.sum(axis=0)
    m0, s = quantize_multiplier(s_acc / qout.scale)
    if not per_channel:
        assert np.all(m0 == m0[0]) and np.all(s == s[0])
    lo = qout.zp if relu else -128
    return QLayer(wq, bias, m0, s, qout, lo, 127)


def quantize_mlp(weights, biases, x_calib, asym=True, per_channel=False):
    """Post-training quantisation of an MLP with ReLU between the layers.

    weights[i] is K x N, x_calib float inputs in [0, 1] (pixel / 255). The
    input quantiser is exact for 8-bit pixels: q = pixel - 128 (asymmetric).
    The ranges of the other activations come from running x_calib in float."""
    qin = QParams(1 / 255, -128) if asym else QParams(1 / 127, 0)
    layers, h, q = [], np.asarray(x_calib, dtype=np.float64), qin
    for i, (w, b) in enumerate(zip(weights, biases)):
        last = i == len(weights) - 1
        h = h @ w + b
        if not last:
            h = np.maximum(h, 0)
        qout = QParams.from_range(h.min(), h.max(), asym)
        layers.append(quantize_layer(w, b, q, qout, relu=not last, per_channel=per_channel))
        q = qout
    return qin, layers


def forward(layers, xq):
    """Integer forward pass: the int8 output of every layer."""
    outs = []
    for layer in layers:
        xq = layer(xq)
        outs.append(xq)
    return outs


def quantize_pixels(pixels, qin):
    """uint8 pixels -> int8 input codes; exact for the asymmetric input."""
    p = np.asarray(pixels, dtype=np.int64)
    if qin.zp == -128 and np.isclose(qin.scale, 1 / 255):
        return p - 128
    return qin.quantize(p / 255)
