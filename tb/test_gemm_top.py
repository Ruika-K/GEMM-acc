"""cocotb tests for gemm_top: the accelerator as a host sees it."""

import os
import random
import sys
from pathlib import Path

import cocotb
import numpy as np
from cocotb.clock import Clock
from cocotb.triggers import ClockCycles, ReadOnly, RisingEdge, with_timeout

from gemm_host import (
    CFG_BIAS_EN,
    CFG_REQ_EN,
    CTRL_LOAD_A,
    CTRL_LOAD_B,
    CTRL_START,
    REG_CFG,
    REG_CTRL,
    REG_DIM_K,
    REG_DIM_M,
    REG_DIM_N,
    REG_INFO,
    REG_QOUT,
    REG_QSCALE,
    REG_STATUS,
    ST_BUSY,
    ST_DONE,
    ST_ERR,
    ST_LOADING,
    Host,
    stream_send,
    tile_order,
    untile,
)
from util import cpa_latency, in_pipe, random_matrix, requant_latency

sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "model"))
from quant import forward, quantize_multiplier, quantize_mlp, quantize_pixels, requant  # noqa: E402

CLK_NS = 10
SEED = int(os.environ.get("TB_SEED", "1"))


class TopParams:
    def __init__(self, dut):
        for name in (
            "DATA_W", "ACC_W", "ROWS", "COLS", "PE_PIPE", "K_MAX",
            "OUT_DEPTH", "A_DEPTH", "B_DEPTH", "BIAS_DEPTH",
        ):
            setattr(self, name.lower(), int(getattr(dut, name).value))

    def fits(self, m, k, n):
        mt, nt = -(-m // self.rows), -(-n // self.cols)
        return (
            k <= self.k_max
            and mt * k <= self.a_depth
            and nt * k <= self.b_depth
            and nt <= self.bias_depth
        )


async def setup(dut, seed, **host_args):
    cocotb.start_soon(Clock(dut.aclk, CLK_NS, unit="ns").start())
    dut.aresetn.value = 0
    dut.s_axis_tvalid.value = 0
    dut.s_axis_tdata.value = 0
    dut.m_axis_tready.value = 0
    rng = random.Random(seed)
    host = Host(dut, rng, **host_args)
    for _ in range(3):
        await RisingEdge(dut.aclk)
    dut.aresetn.value = 1
    await RisingEdge(dut.aclk)
    return TopParams(dut), rng, host


def operands(p, rng, m, k, n, bias=True, mode="random"):
    assert p.fits(m, k, n), f"test bug: {m}x{k}x{n} does not fit"
    a = random_matrix(rng, (m, k), p.data_w, mode)
    b = random_matrix(rng, (k, n), p.data_w, mode)
    d = random_matrix(rng, (1, n), 2 * p.data_w) if bias else None
    return a, b, d


def reference(a, b, bias):
    c = a @ b
    return c + bias if bias is not None else c


async def check(host, a, b, bias, budget_cycles=60000):
    got, cycles = await with_timeout(host.gemm(a, b, bias), budget_cycles * CLK_NS, "ns")
    exp = reference(a, b, bias)
    assert np.array_equal(got, exp), f"mismatch\nexpected:\n{exp}\ngot:\n{got}"
    return cycles


def random_dims(p, rng, max_tiles=3, k_hi=12):
    while True:
        m = rng.randint(1, max_tiles * p.rows)
        n = rng.randint(1, max_tiles * p.cols)
        k = rng.randint(1, k_hi)
        if p.fits(m, k, n):
            return m, k, n


@cocotb.test()
async def registers(dut):
    """Reset values, read-back and the INFO word."""
    p, _, host = await setup(dut, SEED)
    info = await host.axil.read(REG_INFO)
    assert info == (p.acc_w << 24) | (p.data_w << 16) | (p.cols << 8) | p.rows
    assert await host.status() == 0
    for reg, val in ((REG_DIM_M, 0x1234), (REG_DIM_K, 0x0055), (REG_DIM_N, 0xBEEF), (REG_CFG, 1)):
        assert await host.axil.read(reg) == 0
        await host.axil.write(reg, val)
        assert await host.axil.read(reg) == val
    # Byte strobes: only the low byte of DIM_M is replaced.
    await host.axil.write(REG_DIM_M, 0xFFFFFFAB, strb=0x1)
    assert await host.axil.read(REG_DIM_M) == 0x12AB
    assert await host.axil.read(REG_CTRL) == 0


@cocotb.test()
async def tile_order_model(dut):
    """The host-side reordering helpers are inverses of each other."""
    p, rng, _ = await setup(dut, SEED)
    c = random_matrix(rng, (2 * p.rows + 1, 3 * p.cols - 1 if p.cols > 1 else 3), 16)
    assert np.array_equal(untile(tile_order(c, p.rows, p.cols), *c.shape, p.rows, p.cols), c)


@cocotb.test()
async def single_tile(dut):
    p, rng, host = await setup(dut, SEED + 1)
    await check(host, *operands(p, rng, p.rows, 5, p.cols, bias=False))


@cocotb.test()
async def exact_tiles_with_bias(dut):
    p, rng, host = await setup(dut, SEED + 2)
    await check(host, *operands(p, rng, 2 * p.rows, 7, 3 * p.cols))


@cocotb.test()
async def ragged_shapes(dut):
    """Dimensions that are not multiples of the array size, K down to 1."""
    p, rng, host = await setup(dut, SEED + 3)
    shapes = [
        (2 * p.rows + 1, 3, p.cols + 1),
        (1, 1, 1),
        (p.rows + 1, 1, 2 * p.cols + 1),
        (3 * p.rows - 1 if p.rows > 1 else 3, 9, 1),
    ]
    for m, k, n in shapes:
        await check(host, *operands(p, rng, m, k, n, bias=rng.random() < 0.5))


@cocotb.test()
async def long_rows(dut):
    """K above 256 and N above 256: the loader's element counters (gemm_dcnt)
    cross the boundary of their low half, which the other tests never reach."""
    p, rng, host = await setup(dut, SEED + 6)
    assert p.fits(2, 300, 3), "the test needs K_MAX and A_DEPTH of at least 300"
    await check(host, *operands(p, rng, 2, 300, 3, bias=False))
    if p.fits(1, 2, 260):      # needs a bias memory of ceil(260 / COLS) words
        await check(host, *operands(p, rng, 1, 2, 260))


@cocotb.test()
async def random_runs(dut):
    """Back-to-back runs with unrelated shapes: every run leaves stale data in
    the memories and in the unused lanes of the next one."""
    p, rng, host = await setup(dut, SEED + 4)
    for _ in range(8):
        m, k, n = random_dims(p, rng)
        await check(host, *operands(p, rng, m, k, n, bias=rng.random() < 0.5))


@cocotb.test()
async def reuse_operands(dut):
    """B and the bias stay loaded; only A is replaced between runs."""
    p, rng, host = await setup(dut, SEED + 5)
    m, k, n = 2 * p.rows, 6, 2 * p.cols + 1
    a, b, bias = operands(p, rng, m, k, n)
    await check(host, a, b, bias)
    for m2 in (m, p.rows + 1, 1):
        a2 = random_matrix(rng, (m2, k), p.data_w)
        await host.set_dims(m2, k, n, True)
        await host.load_a(a2)
        got, _ = await with_timeout(host.run(m2, n), 100000 * CLK_NS, "ns")
        assert np.array_equal(got, reference(a2, b, bias))
    # Same operands again, bias switched off by configuration only.
    await host.set_dims(1, k, n, False)
    got, _ = await with_timeout(host.run(1, n), 100000 * CLK_NS, "ns")
    assert np.array_equal(got, reference(a2, b, None))


@cocotb.test()
async def immediate_restart(dut):
    """START again right after TLAST, while the core may still be shifting the
    unused rows of the previous run out of the array."""
    p, rng, host = await setup(dut, SEED + 11)
    for m, k, n in ((1, 2, 1), (p.rows + 1, 3, p.cols + 1)):
        a, b, bias = operands(p, rng, m, k, n)
        exp = reference(a, b, bias)
        got, _ = await with_timeout(host.gemm(a, b, bias), 60000 * CLK_NS, "ns")
        assert np.array_equal(got, exp)
        for _ in range(3):
            got, _ = await with_timeout(host.run(m, n), 60000 * CLK_NS, "ns")
            assert np.array_equal(got, exp)


@cocotb.test()
async def stalls(dut):
    """Slow source, slow sink and delayed register accesses."""
    p, rng, host = await setup(dut, SEED + 6, p_valid=0.4, p_ready=0.3, axil_delay=3)
    for _ in range(4):
        m, k, n = random_dims(p, rng)
        await check(host, *operands(p, rng, m, k, n, bias=rng.random() < 0.5))


@cocotb.test()
async def extreme_values(dut):
    p, rng, host = await setup(dut, SEED + 7)
    k = min(64, p.a_depth // 2, p.b_depth // 2)
    for mode in ("min", "max"):
        await check(host, *operands(p, rng, p.rows + 1, k, p.cols + 1, mode=mode))


@cocotb.test()
async def rejected_requests(dut):
    """Illegal requests set ERR and change nothing."""
    p, rng, host = await setup(dut, SEED + 8)
    ax = host.axil

    # START with K = 0.
    await host.set_dims(2, 0, 2)
    await ax.write(REG_CTRL, CTRL_START)
    assert await host.status() == ST_ERR
    await ax.write(REG_STATUS, ST_ERR)          # write 1 to clear
    assert await host.status() == 0

    # K above K_MAX.
    await host.set_dims(2, p.k_max + 1, 2)
    await ax.write(REG_CTRL, CTRL_LOAD_A)
    assert await host.status() == ST_ERR
    await ax.write(REG_STATUS, ST_ERR)

    # Two requests in one write.
    await host.set_dims(2, 2, 2)
    await ax.write(REG_CTRL, CTRL_START | CTRL_LOAD_B)
    assert await host.status() == ST_ERR
    await ax.write(REG_STATUS, ST_ERR)

    # While loading: START is refused and the dimensions are write-protected.
    await ax.write(REG_CTRL, CTRL_LOAD_A)
    assert await host.status() == ST_LOADING
    await ax.write(REG_CTRL, CTRL_START)
    await ax.write(REG_DIM_M, 99)
    assert await host.status() == ST_LOADING | ST_ERR
    assert await ax.read(REG_DIM_M) == 2
    await stream_send(dut, [1, 2, 3, 4], rng)
    await ax.write(REG_STATUS, ST_ERR)
    assert await host.status() == 0

    # The accelerator still works afterwards.
    await check(host, *operands(p, rng, p.rows + 1, 3, p.cols + 1))


@cocotb.test()
async def load_overflow(dut):
    """A matrix that does not fit raises ERR; the stream is still consumed."""
    p, rng, host = await setup(dut, SEED + 9)
    k = p.a_depth // 2 + 1                       # two bands of K words: too many
    if k > p.k_max:
        return
    m = p.rows + 1
    await host.set_dims(m, k, 1)
    await host.load(CTRL_LOAD_A, [rng.randint(-128, 127) for _ in range(m * k)])
    assert await host.status() == ST_ERR
    await host.axil.write(REG_STATUS, ST_ERR)
    await check(host, *operands(p, rng, p.rows + 1, 4, p.cols + 1))


@cocotb.test()
async def throughput(dut):
    """Sixteen full tiles: the run takes one tile period per tile plus a fixed
    overhead, i.e. the drain / preload overlap survives the whole pipeline."""
    p, rng, host = await setup(dut, SEED + 10)
    k = p.rows * p.cols + 8                      # long enough that output keeps up
    m, n = 4 * p.rows, 4 * p.cols
    if not p.fits(m, k, n):
        return
    cycles = await check(host, *operands(p, rng, m, k, n))
    period = k + 2 * p.rows - 1
    ideal = 16 * period
    overhead = cycles - ideal
    dut._log.info("run: %d cycles = 16 x %d + %d", cycles, period, overhead)
    assert overhead >= 0
    if p.out_depth >= p.rows:
        # Preload of the first tile plus serialising the last one, plus the
        # final adders at the north edge when carries are saved, plus the
        # extra stages in front of the array and the requantisation stage.
        bound = (p.rows * p.cols + p.rows + 8 + cpa_latency(dut) + in_pipe(dut)
                 + requant_latency(dut, enabled=False))
        assert overhead <= bound, f"overhead {overhead} > {bound}"


async def edges(sig, cycles, clk):
    """Rising edges of sig during the given number of cycles of clk."""
    count = 0

    async def counter():
        nonlocal count
        while True:
            await RisingEdge(sig)
            count += 1

    task = cocotb.start_soon(counter())
    await ClockCycles(clk, cycles)
    task.cancel()
    return count


@cocotb.test()
async def clock_gating(dut):
    """With CLOCK_GATING, the datapath clock of the core stops once a run has
    finished and the core is idle, and runs again for the next run (RTL only:
    the netlist has no such signal by name)."""
    try:
        if int(dut.CLOCK_GATING.value) == 0:
            return
        dclk = dut.u_core.dclk
    except AttributeError:
        return
    p, rng, host = await setup(dut, SEED + 11)
    await ClockCycles(dut.aclk, 2)     # the gate's enable is a register: a cycle late
    assert await edges(dclk, 20, dut.aclk) == 0, "datapath clock runs after reset"
    await check(host, *operands(p, rng, p.rows, 5, p.cols))
    await ClockCycles(dut.aclk, 5)
    assert await edges(dclk, 20, dut.aclk) == 0, "datapath clock runs while idle"
    await check(host, *operands(p, rng, 2 * p.rows, 7, p.cols + 1))



# ----------------------------------------------------------------------------
# Output requantisation (REQUANT = 1, CFG.REQ_EN): docs/numerics.md
# ----------------------------------------------------------------------------

def has_requant(dut):
    return requant_latency(dut) > 0


def requant_params(rng, k, relu=False, bias=True):
    """(M0, S, zp, lo, hi) that spread the results over the int8 range: the
    sum of k products of random int8 values has a standard deviation of about
    128 * 128 / 3 * sqrt(k), a random 16-bit bias one of 2^16 / sqrt(12)."""
    std = ((128 * 128 / 3) ** 2 * max(k, 1) + (bias * 2 ** 16 / 12 ** 0.5) ** 2) ** 0.5
    m0, s = quantize_multiplier(rng.uniform(15, 50) / std)
    if relu:
        zp = rng.randint(-128, -40)
        lo, hi = zp, 127
    else:
        zp = rng.randint(-40, 40)
        lo, hi = -128, 127
        if rng.random() < 0.3:
            lo, hi = rng.randint(-128, -60), rng.randint(60, 127)
    return int(m0), int(s), zp, lo, hi


async def check_requant(host, a, b, bias, rq, budget_cycles=60000):
    got, cycles = await with_timeout(host.gemm(a, b, bias, requant=rq), budget_cycles * CLK_NS, "ns")
    exp = requant(reference(a, b, bias), *rq)
    assert np.array_equal(got, exp), f"mismatch, requant {rq}\nexpected:\n{exp}\ngot:\n{got}"
    return got, cycles


@cocotb.test()
async def requant_registers(dut):
    """QSCALE / QOUT / CFG.REQ_EN: read-back, field widths, byte strobes,
    write protection, and the legality checks of START."""
    p, rng, host = await setup(dut, SEED + 20)
    ax = host.axil
    await ax.write(REG_CFG, CFG_BIAS_EN | CFG_REQ_EN)
    if not has_requant(dut):
        assert await ax.read(REG_CFG) == CFG_BIAS_EN, "REQ_EN must read 0 without the stage"
        return
    assert await ax.read(REG_CFG) == CFG_BIAS_EN | CFG_REQ_EN
    for reg in (REG_QSCALE, REG_QOUT):
        assert await ax.read(reg) == 0
    await ax.write(REG_QSCALE, 0xFFFFFFFF)
    await ax.write(REG_QOUT, 0xFFFFFFFF)
    assert await ax.read(REG_QSCALE) == 0x3FFFFF
    assert await ax.read(REG_QOUT) == 0xFFFFFF
    await ax.write(REG_QOUT, 0x00123456, strb=0x2)               # only LO
    assert await ax.read(REG_QOUT) == 0xFF34FF

    # START with REQ_EN and S or LO / HI out of range is refused.
    await host.set_dims(1, 1, 1, req_en=True)
    for m0, s, zp, lo, hi in ((0x8000, 15, 0, -128, 127), (0x8000, 48, 0, -128, 127),
                              (0x8000, 20, 0, 5, 4), (0x8000, 63, 0, -128, 127)):
        await host.set_requant(m0, s, zp, lo, hi)
        await ax.write(REG_CTRL, CTRL_START)
        assert await host.status() == ST_ERR, (m0, s, zp, lo, hi)
        await ax.write(REG_STATUS, ST_ERR)
    # ... and not checked while REQ_EN is off: the int32 results as before.
    a, b, bias = operands(p, rng, p.rows + 1, 3, p.cols + 1)
    await check(host, a, b, bias)

    # Write-protected while loading.
    await host.set_requant(0x8000, 20, 1, -2, 3)
    await ax.write(REG_CTRL, CTRL_LOAD_A)
    await ax.write(REG_QSCALE, 0x00101234)
    await ax.write(REG_QOUT, 0)
    assert await ax.read(REG_QSCALE) == (20 << 16) | 0x8000
    assert await ax.read(REG_QOUT) == (3 << 16) | (0xFE << 8) | 1
    await stream_send(dut, [0] * (p.rows + 1) * 3, rng)
    while (await host.status()) & ST_LOADING:
        pass
    assert await host.status() == ST_DONE          # from the run above


@cocotb.test()
async def requant_runs(dut):
    """Random shapes and parameters, with and without ReLU and bias; the same
    run again right after TLAST; and the same run with REQ_EN off differs
    only by the difference of the two latencies of the stage."""
    if not has_requant(dut):
        return
    p, rng, host = await setup(dut, SEED + 21)
    inside = clamped = 0
    for i in range(6):
        m, k, n = random_dims(p, rng, k_hi=40)
        a, b, bias = operands(p, rng, m, k, n, bias=rng.random() < 0.7)
        rq = requant_params(rng, k, relu=i % 3 == 1, bias=bias is not None)
        got, cycles = await check_requant(host, a, b, bias, rq)
        lo, hi = rq[3], rq[4]
        clamped += int(np.sum((got == lo) | (got == hi)))
        inside += int(np.sum((got > lo) & (got < hi)))
        got2, cycles2 = await with_timeout(host.run(m, n), 60000 * CLK_NS, "ns")
        assert np.array_equal(got2, got) and cycles2 == cycles
        cycles_int32 = await check(host, a, b, bias)
        diff = requant_latency(dut) - requant_latency(dut, enabled=False)
        assert cycles - cycles_int32 == diff, \
            f"cycles with REQ_EN {cycles}, without {cycles_int32}, expected a difference of {diff}"
    dut._log.info("%d outputs inside lo .. hi, %d clamped", inside, clamped)
    assert inside > clamped > 0, "the runs do not exercise both rounding and clamping"


@cocotb.test()
async def requant_stalls(dut):
    """Slow source, slow sink and delayed register accesses, with requantisation."""
    if not has_requant(dut):
        return
    p, rng, host = await setup(dut, SEED + 22, p_valid=0.5, p_ready=0.3, axil_delay=3)
    for i in range(3):
        m, k, n = random_dims(p, rng, k_hi=20)
        a, b, bias = operands(p, rng, m, k, n)
        await check_requant(host, a, b, bias, requant_params(rng, k, relu=i == 1))


@cocotb.test()
async def requant_two_layers(dut):
    """A small quantised MLP built by model/quant.py, run layer by layer: the
    int8 output of the first layer is the A operand of the second."""
    if not has_requant(dut):
        return
    p, rng, host = await setup(dut, SEED + 23)
    nrng = np.random.default_rng(SEED)
    k0, k1, n = 48, 2 * p.cols + 3, p.cols + 1
    m = p.rows + 2
    if not (p.fits(m, k0, k1) and p.fits(m, k1, n)):
        return
    w0, b0 = nrng.normal(0, 0.2, (k0, k1)), nrng.normal(0, 0.1, k1)
    w1, b1 = nrng.normal(0, 0.3, (k1, n)), nrng.normal(0, 0.1, n)
    x_calib = nrng.uniform(0, 1, (256, k0))
    qin, layers = quantize_mlp([w0, w1], [b0, b1], x_calib)
    pixels = nrng.integers(0, 256, (m, k0))
    x = quantize_pixels(pixels, qin)
    exp = forward(layers, x)
    for layer, e in zip(layers, exp):
        rq = (int(layer.m0[0]), int(layer.s[0]), layer.out.zp, layer.lo, layer.hi)
        x, _ = await check_requant(host, x, layer.w, layer.bias[None, :], rq)
        assert np.array_equal(x, e)
    dut._log.info("two layers: %s", exp[-1][0])
