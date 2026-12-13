"""Tests of the bit-accurate model, and of the way the RTL computes it.

    python3 -m pytest model/ -v
"""

import random

import numpy as np
import pytest

from quant import QParams, quantize_multiplier, requant, M0_BITS, S_MAX, S_MIN
from vectors import edge_cases, is_tie, random_cases


def rtl_requant(acc, m0, s, zp, lo, hi):
    """gemm_requant step by step, in Python integers.

    Each line is one piece of the hardware; the test below checks that the
    pieces together are exactly `requant`."""
    pw = 49
    rnd = 1 << (s - 1)                              # from S, registered ahead
    lo_m, hi_m = lo - zp, hi - zp                   # from QOUT, registered ahead
    # stages 1 - 2: 16 partial products and the rounding constant as a 17th
    # row, compressor tree; the two rows are only known modulo 2^49
    rows = [(acc << i) % (1 << pw) for i in range(16) if m0 >> i & 1] + [rnd]
    total = sum(rows) % (1 << pw)
    sum_row = random.Random(acc ^ m0 ^ s).randrange(1 << pw)   # any split of
    carry_row = (total - sum_row) % (1 << pw)                  # the same sum
    # stage 3: low 24 bits, carry out; stage 4: high 25 bits plus that carry
    lo24 = (sum_row % (1 << 24)) + (carry_row % (1 << 24))
    c24, p_lo = lo24 >> 24, (lo24 % (1 << 24)) >> 16
    p_hi = ((sum_row >> 24) + (carry_row >> 24) + c24) % (1 << (pw - 24))
    p16 = (p_hi << 8) | p_lo                        # p >> 16, 33 bits, unsigned
    p16 -= (1 << 33) if p16 >> 32 else 0            # as a signed value
    assert p16 == (acc * m0 + rnd) >> 16
    t = p16 >> (s - 16)                             # stage 5: shift by S - 16
    # stage 6: all-zero / all-one flags of 4-bit groups of t[32:8];
    # stage 7: combine them, saturate to 9 bits
    hi_bits = (t % (1 << 33)) >> 8
    groups = [(hi_bits >> (4 * g)) % (1 << min(4, 25 - 4 * g)) for g in range(7)]
    zero = all(v == 0 for v in groups)
    one = all(v == (1 << min(4, 25 - 4 * g)) - 1 for g, v in enumerate(groups))
    sign = (t % (1 << 33)) >> 32
    y = (t % (1 << 9)) - ((1 << 9) if (t >> 8) & 1 else 0) if (zero or one) else (-256 if sign else 255)
    lt, gt = y < lo_m, y > hi_m                     # stage 8: comparisons only
    # stage 9: + zp in 8 bits, then the clamp chooses
    return lo if lt else hi if gt else ((y + zp + 128) & 0xFF) - 128


def golden(acc, m0, s, zp, lo, hi):
    return int(requant(np.array([acc]), m0, s, zp, lo, hi)[0])


# Ties of docs/numerics.md section 5: M0 = 2^15, S = 16 is a multiplication by 1/2.
TIES = [(3, 2), (-3, -1), (5, 3), (-5, -2), (1, 1), (-1, 0)]


@pytest.mark.parametrize("acc,exp", TIES)
def test_ties(acc, exp):
    assert golden(acc, 1 << 15, 16, 0, -128, 127) == exp
    assert rtl_requant(acc, 1 << 15, 16, 0, -128, 127) == exp


def test_rtl_decomposition_is_exact():
    rng = random.Random(1)
    edges = list(edge_cases(rng))
    tie_s = {case[2] for case in edges if is_tie(*case)}
    assert tie_s == set(range(S_MIN, S_MAX + 1)), "exact ties missing for some S"
    n = 0
    for case in edges + list(random_cases(rng, 200_000)):
        assert rtl_requant(*case) == golden(*case), case
        n += 1
    assert n > 200_000


def test_rounding_identity():
    """(p + 2^(S-1)) >> S == ((p >> (S-1)) + 1) >> 1, docs/numerics.md section 5."""
    rng = random.Random(2)
    for _ in range(100_000):
        s = rng.randint(S_MIN, S_MAX)
        p = rng.randint(-(1 << 47), (1 << 47) - 1)
        assert (p + (1 << (s - 1))) >> s == ((p >> (s - 1)) + 1) >> 1


def test_quantize_multiplier():
    rng = np.random.default_rng(3)
    m = np.exp(rng.uniform(np.log(2.0 ** -31), np.log(0.999), 10_000))
    m0, s = quantize_multiplier(m)
    assert np.all((m0 >= 1 << (M0_BITS - 1)) & (m0 < 1 << M0_BITS))
    rel = np.abs(np.ldexp(m0.astype(np.float64), -s) - m) / m
    assert rel.max() <= 2.0 ** -M0_BITS                    # the bound of section 3
    # Rounding up to 2^16 renormalises: just below a power of two.
    m0, s = quantize_multiplier(np.array([0.5 * (1 - 1e-9)]))
    assert m0[0] == 1 << 15 and s[0] == 16


def test_requant_vectorised():
    """Per-channel parameters broadcast over the columns."""
    acc = np.array([[100_000, -100_000], [7, -7]])
    m0 = np.array([1 << 15, 0xC000])
    s = np.array([20, 22])
    got = requant(acc, m0, s, -3, -128, 127)
    exp = [[golden(int(acc[i, j]), int(m0[j]), int(s[j]), -3, -128, 127) for j in range(2)]
           for i in range(2)]
    assert np.array_equal(got, exp)


def test_qparams():
    q = QParams.from_range(0.0, 10.0)                       # after ReLU
    assert q.zp == -128 and np.isclose(q.scale, 10 / 255)
    assert q.quantize(np.array([0.0, 10.0]))[0] == -128
    assert q.quantize(np.array([10.0]))[0] == 127
    q = QParams.from_range(-2.0, 3.0, asym=False)
    assert q.zp == 0 and np.isclose(q.scale, 3 / 127)
