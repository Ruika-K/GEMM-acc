"""Test vectors for the requantisation, shared by model/test_quant.py and the
cocotb testbench of gemm_requant: (acc, M0, S, zp, lo, hi) tuples."""

from quant import M0_BITS, S_MAX, S_MIN

ACC_MIN, ACC_MAX = -(1 << 31), (1 << 31) - 1


def edge_cases(rng):
    accs = [0, 1, -1, ACC_MAX, ACC_MIN, ACC_MAX - 1, ACC_MIN + 1, 1 << 20, -(1 << 20)]
    m0s = [0, 1, 0x8000, 0xFFFF, 0x7FFF, 0x80FF, 0xFF00]
    for acc in accs:
        for m0 in m0s:
            for s in (S_MIN, S_MIN + 1, 31, S_MAX - 1, S_MAX):
                for zp, lo, hi in ((0, -128, 127), (-128, -128, 127), (127, -128, 127),
                                   (-128, -128, -128), (5, 5, 5), (0, 0, 127)):
                    yield acc, m0, s, zp, lo, hi
    # Exact ties for every S: acc * M0 = (2j + 1) * 2^(S-1).
    for s in range(S_MIN, S_MAX + 1):
        for _ in range(20):
            m0 = 1 << rng.randint(0, M0_BITS - 1)
            shift = s - 1 - m0.bit_length() + 1           # acc = odd * 2^shift
            if shift < 0 or shift > 30:
                continue
            odd = rng.randrange(-(1 << (30 - shift)) + 1, 1 << (30 - shift), 2) | 1
            acc = odd << shift
            if ACC_MIN <= acc <= ACC_MAX:
                yield acc, m0, s, rng.randint(-128, 127), -128, 127


def random_cases(rng, n):
    for _ in range(n):
        lo = rng.randint(-128, 127)
        hi = rng.randint(lo, 127)
        s = rng.randint(S_MIN, S_MAX)
        m0 = rng.randrange(1 << M0_BITS)
        # Accumulators around the range where the output does not saturate.
        centre = ((rng.randint(-300, 300)) << s) // max(m0, 1)
        acc = rng.choice([rng.randint(ACC_MIN, ACC_MAX),
                          max(ACC_MIN, min(ACC_MAX, centre + rng.randint(-3, 3)))])
        yield acc, m0, s, rng.randint(-128, 127), lo, hi


def is_tie(acc, m0, s, *_):
    """acc * M0 / 2^S is exactly half-way between two integers."""
    return (acc * m0) % (1 << s) == 1 << (s - 1)


def random_bursts(rng, n_cfg, per_cfg):
    """n_cfg random configurations with per_cfg accumulators each, most of
    them in the range where the output does not saturate."""
    for _ in range(n_cfg):
        lo = rng.randint(-128, 127)
        hi = rng.randint(lo, 127)
        s = rng.randint(S_MIN, S_MAX)
        m0 = rng.randrange(1 << M0_BITS)
        zp = rng.randint(-128, 127)
        for _ in range(per_cfg):
            centre = (rng.randint(-300, 300) << s) // max(m0, 1)
            acc = max(ACC_MIN, min(ACC_MAX, centre + rng.randint(-3, 3)))
            if rng.random() < 0.1:
                acc = rng.randint(ACC_MIN, ACC_MAX)
            yield acc, m0, s, zp, lo, hi
