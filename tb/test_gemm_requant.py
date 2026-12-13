"""cocotb tests for gemm_requant: every output against model/quant.py."""

import os
import random
import sys
from pathlib import Path

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import ClockCycles, ReadOnly, RisingEdge, with_timeout

sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "model"))
from quant import requant  # noqa: E402
from vectors import edge_cases, is_tie, random_bursts  # noqa: E402

SEED = int(os.environ.get("TB_SEED", "1"))
CLK_NS = 10
LATENCY = 11         # accepted in cycle c, first offered on m_axis in cycle c + 11


def golden(acc, m0, s, zp, lo, hi):
    return int(requant([acc], m0, s, zp, lo, hi)[0])


def wrap(dut, acc):
    """acc as the ACC_W-bit input sees it: the vectors are int32."""
    w = len(dut.s_data_i)
    acc &= (1 << w) - 1
    return acc - (1 << w) if acc >> (w - 1) else acc


async def setup(dut):
    cocotb.start_soon(Clock(dut.clk, CLK_NS, unit="ns").start())
    dut.rst_n.value = 0
    dut.s_valid_i.value = 0
    dut.s_data_i.value = 0
    dut.s_last_i.value = 0
    dut.m_ready_i.value = 0
    configure(dut, True, 1 << 15, 16, 0, -128, 127)
    await ClockCycles(dut.clk, 3)
    dut.rst_n.value = 1
    await RisingEdge(dut.clk)


def configure(dut, en, m0, s, zp, lo, hi):
    dut.en_i.value = int(en)
    dut.m0_i.value = m0
    dut.s_i.value = s
    dut.zp_i.value = zp & 0xFF
    dut.lo_i.value = lo & 0xFF
    dut.hi_i.value = hi & 0xFF


async def source(dut, items, rng, p_valid):
    """items: (acc, last). Garbage on the data and last while valid is low."""
    acc_w = len(dut.s_data_i)
    for acc, last in items:
        while rng.random() >= p_valid:
            dut.s_valid_i.value = 0
            dut.s_data_i.value = rng.getrandbits(acc_w)
            dut.s_last_i.value = rng.getrandbits(1)
            await RisingEdge(dut.clk)
        dut.s_valid_i.value = 1
        dut.s_data_i.value = acc & ((1 << acc_w) - 1)
        dut.s_last_i.value = int(last)
        while True:
            await ReadOnly()
            fired = int(dut.s_ready_o.value)
            await RisingEdge(dut.clk)
            if fired:
                break
    dut.s_valid_i.value = 0


async def sink(dut, n, rng, p_ready):
    """Collect n elements as (signed value, last)."""
    out = []
    w = len(dut.m_data_o)
    while len(out) < n:
        dut.m_ready_i.value = 1 if rng.random() < p_ready else 0
        await ReadOnly()
        if int(dut.m_valid_o.value) and int(dut.m_ready_i.value):
            v = int(dut.m_data_o.value)
            out.append((v - (1 << w) if v >> (w - 1) else v, int(dut.m_last_o.value)))
        await RisingEdge(dut.clk)
    dut.m_ready_i.value = 0
    return out


async def burst(dut, cfg, accs, rng, p_valid=1.0, p_ready=1.0):
    """One configuration, a list of accumulators; returns the outputs."""
    configure(dut, True, *cfg)
    items = [(a, i == len(accs) - 1) for i, a in enumerate(accs)]
    snk = cocotb.start_soon(sink(dut, len(items), rng, p_ready))
    await source(dut, items, rng, p_valid)
    got = await with_timeout(snk, (len(items) * 20 + 100) * CLK_NS, "ns")
    assert [last for _, last in got] == [last for _, last in items], "last flags"
    return [v for v, _ in got]


def by_config(cases):
    """Group (acc, M0, S, zp, lo, hi) cases by configuration, keeping order."""
    groups = {}
    for acc, *cfg in cases:
        groups.setdefault(tuple(cfg), []).append(acc)
    return groups


async def check_cases(dut, cases, rng, p_valid=1.0, p_ready=1.0):
    n = ties = 0
    for cfg, accs in by_config(cases).items():
        accs = [wrap(dut, a) for a in accs]
        got = await burst(dut, cfg, accs, rng, p_valid, p_ready)
        exp = [golden(a, *cfg) for a in accs]
        for a, g, e in zip(accs, got, exp):
            assert g == e, f"acc {a}, (M0, S, zp, lo, hi) = {cfg}: got {g}, expected {e}"
        n += len(accs)
        ties += sum(is_tie(a, *cfg) for a in accs)
    return n, ties


@cocotb.test()
async def edges(dut):
    """Extreme accumulators and parameters, and exact ties for every S."""
    await setup(dut)
    rng = random.Random(SEED)
    n, ties = await check_cases(dut, list(edge_cases(random.Random(1))), rng)
    dut._log.info("%d edge cases, %d of them exact ties", n, ties)
    assert ties >= 32


@cocotb.test()
async def random_stalls(dut):
    """Random cases with a slow source and a slow sink."""
    await setup(dut)
    rng = random.Random(SEED + 1)
    vec = random.Random(SEED + 2)
    for p_valid, p_ready in ((1.0, 1.0), (0.5, 1.0), (1.0, 0.3), (0.6, 0.4)):
        n, _ = await check_cases(dut, list(random_bursts(vec, 25, 40)), rng, p_valid, p_ready)
    dut._log.info("%d random cases per stall pattern", n)


@cocotb.test()
async def pass_through(dut):
    """en_i low: the int32 values come out unchanged, sign extended."""
    await setup(dut)
    rng = random.Random(SEED + 3)
    w = len(dut.s_data_i)
    accs = [-(1 << (w - 1)), (1 << (w - 1)) - 1, 0, -1] + [
        rng.randint(-(1 << (w - 1)), (1 << (w - 1)) - 1) for _ in range(300)]
    configure(dut, False, rng.getrandbits(16), 20, 3, -4, 5)   # ignored
    items = [(a, rng.random() < 0.1) for a in accs]
    snk = cocotb.start_soon(sink(dut, len(items), rng, 0.7))
    await source(dut, items, rng, 0.7)
    got = await with_timeout(snk, 20000 * CLK_NS, "ns")
    assert got == [(a, int(last)) for a, last in items]


@cocotb.test()
async def throughput_and_latency(dut):
    """One element per cycle with an always-ready sink, a fixed latency, and
    a sink that stops for long never overflows the FIFO (gemm_fifo stops the
    simulation on a push into a full FIFO)."""
    await setup(dut)
    rng = random.Random(SEED + 4)
    cfg = (0xB504, 30, -128, -128, 127)
    accs = [wrap(dut, rng.randint(-(1 << 22), 1 << 22)) for _ in range(200)]
    configure(dut, True, *cfg)
    dut.m_ready_i.value = 1
    await ClockCycles(dut.clk, 2)       # ready comes from a register after reset

    accept, offer, got = [], [], []
    cycle = 0
    i = 0
    while len(got) < len(accs):
        if i < len(accs):
            dut.s_valid_i.value = 1
            dut.s_data_i.value = accs[i] & ((1 << len(dut.s_data_i)) - 1)
            dut.s_last_i.value = int(i == len(accs) - 1)
        else:
            dut.s_valid_i.value = 0
        await ReadOnly()
        if i < len(accs) and int(dut.s_ready_o.value):
            accept.append(cycle)
            i += 1
        if int(dut.m_valid_o.value):
            offer.append(cycle)
            v = int(dut.m_data_o.value)
            got.append(v - (1 << 32) if v >> 31 else v)
        await RisingEdge(dut.clk)
        cycle += 1
    dut.s_valid_i.value = 0
    assert got == [golden(a, *cfg) for a in accs]
    assert accept == list(range(accept[0], accept[0] + len(accs))), "a gap in the input"
    assert [o - a for o, a in zip(offer, accept)] == [LATENCY] * len(accs), "latency"

    # Sink stopped: the stage fills up, then refuses input; nothing is lost.
    dut.m_ready_i.value = 0
    items = [(a, False) for a in accs[:40]]
    src = cocotb.start_soon(source(dut, items, rng, 1.0))
    await ClockCycles(dut.clk, 60)
    assert int(dut.s_ready_o.value) == 0
    got = await sink(dut, len(items), rng, 0.5)
    await src
    assert [v for v, _ in got] == [golden(a, *cfg) for a, _ in items]
