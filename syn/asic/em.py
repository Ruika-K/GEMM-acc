#!/usr/bin/env python3
"""Electromigration check of the power grid: the current in every piece of
the grid against the process limits.

    python3 syn/asic/em.py chip_8_m4

Needs ir_drop.py chip_8_m4, which writes the current of every resistor of the
grid (PDNSim, -enable_em) and the grid's shapes (ir_drop.tcl, IR_EM).

Electromigration: a steady current pushes the metal atoms along with the
electrons; where the current density is high, a wire thins out and breaks
over the years, or metal piles up and shorts to its neighbour. The process
gives a limit for the average current at a junction temperature of 90 C
(DCCURRENTDENSITY AVERAGE in the technology LEF): per um of wire width for
the metal layers, per cut for the vias. The grid carries direct current, so
the average limits are the ones that apply.

* Each resistor of PDNSim's network is a piece of wire between two nodes on
  one layer, or a via between two layers. A wire piece is matched to the
  shapes of the grid on its layer that contain both nodes (stripes, rings,
  rails, the power pins of macros): its width is the narrowest of them
  across the current (overlapping shapes conduct in parallel, so this is the
  pessimistic choice). A via is matched to the via of the grid at its node:
  its limit is the number of cuts times the limit per cut.
* The currents are those of the compute workload at 100 MHz (ir_drop.py),
  scaled to the slow-corner frequency like the IR drop; the SRAMs draw what
  their models say, an upper end.
* Both ways of feeding the chip (core edges, bumps) and the PE on its own.
  Inside the cells (li1 and the contacts to it) is the cell library's
  business and not part of the grid.

Signal nets (em_nets.tcl, OpenSTA): every output pin of a standard cell
moves the charge Q = C V of its net at every transition, through the wires
next to it. With the transition as a triangle of the pin's transition time
t, a net switching D times a second carries in RMS 2 Q sqrt(D / 3 t) and at
its peak 2 Q / t; in each direction (out of the driver at the rising
transitions, back at the falling ones) on average Q D / 2. The activity is the simulated one
(the clock: two transitions per cycle), scaled to the slow-corner frequency.
The check is pessimistic in two ways: the whole current is put through the
narrowest wire the net uses anywhere (the routed layers from the DEF, at
their default widths: the clock rules widen spacing, not width), and
through a single via cut. The RMS current is held against the metal's RMS
limit (ACCURRENTDENSITY RMS), the average current of one direction against
the average limits of the metal and of the via cuts. Those are meant for
direct current; the current in the other direction, which undoes part of
the damage, is not credited.

Results in syn/asic/em_results.csv (power grid: the worst piece per layer
and case; signal nets: the worst net per check).
"""

import argparse
import csv
import re
import sys
from collections import defaultdict
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import pnr  # noqa: E402
import ir_drop  # noqa: E402
import min_area  # noqa: E402

TECH_LEF = Path(pnr.PDK_ROOT) / "sky130A" / "libs.ref" / "sky130_fd_sc_hd" / "techlef" / "sky130_fd_sc_hd__nom.tlef"
RESULTS = HERE / "em_results.csv"
CUT = {("met1", "met2"): "via", ("met2", "met3"): "via2", ("met3", "met4"): "via3",
       ("met4", "met5"): "via4", ("li1", "met1"): "mcon"}
FIELDS = ["job", "case", "net", "layer", "pieces", "unmatched", "clk_mhz", "worst_ma", "width_or_cuts",
          "limit_ma", "worst_ratio", "over", "x", "y"]
BUCKET = 10.0


def limits(path=TECH_LEF, kind="DCCURRENTDENSITY AVERAGE"):
    """Current limit per layer: mA per um of width (metal) or per cut (via).
    kind: "DCCURRENTDENSITY AVERAGE" or "ACCURRENTDENSITY RMS"."""
    out = {}
    for m in re.finditer(r"^LAYER (\S+)(.*?)^END \1", open(path).read(), flags=re.M | re.S):
        d = re.search(rf"{kind} ([\d.]+)", m.group(2))
        if d:
            out[m.group(1)] = float(d.group(1))
    return out


def widths(path=TECH_LEF):
    out = {}
    for m in re.finditer(r"^LAYER (\S+)(.*?)^END \1", open(path).read(), flags=re.M | re.S):
        w = re.search(r"^\s*WIDTH ([\d.]+)", m.group(2), flags=re.M)
        if w:
            out[m.group(1)] = float(w.group(1))
    return out


def net_layers(def_path):
    """Per net of a DEF's NETS section (backslashes taken out of the name):
    the routing layers and the cut layers of the vias it uses, the widths of
    its non-default rule, if it has one ({layer: um}), and its TAPER pieces
    ([(layer, x, y)], um): in a net with a non-default rule, the pieces at
    pins that keep the default width."""
    text = open(def_path).read()
    dbu = int(re.search(r"UNITS DISTANCE MICRONS (\d+)", text).group(1))
    _, vias = min_area.lef_rules(TECH_LEF)
    vias.update(min_area.def_vias(text, dbu))
    cut_of = {}
    for name, layers in vias.items():
        cuts = [l for l in layers if l.startswith("via") or l == "mcon"]
        if cuts:
            cut_of[name] = cuts[0]
    ndr = min_area.ndr_widths(text, dbu)
    out = {}
    sec = re.search(r"^NETS \d+ ;(.*?)^END NETS", text, flags=re.M | re.S).group(1)
    for m in re.finditer(r"^\s*- (\S+)(.*?);\s*$", sec, flags=re.M | re.S):
        metals, cuts, tapers = set(), set(), []
        toks = m.group(2).split()
        for i, tok in enumerate(toks):
            if tok in ("ROUTED", "NEW", "FIXED", "COVER") and i + 1 < len(toks):
                if toks[i + 2:i + 3] == ["TAPER"] and toks[i + 3:i + 4] == ["("]:
                    tapers.append((toks[i + 1], int(toks[i + 4]) / dbu, int(toks[i + 5]) / dbu))
                else:
                    metals.add(toks[i + 1])
            elif tok in cut_of:
                cuts.add(cut_of[tok])
        r = re.search(r"\+ NONDEFAULTRULE (\S+)", m.group(2))
        wide = ndr.get(r.group(1), {}) if r else {}
        if not wide:
            # Without a rule of its own every piece has the default width.
            metals |= {l for l, _, _ in tapers}
            tapers = []
        out[m.group(1).replace("\\", "")] = (metals, cuts, wide, tapers)
    return out


def signal(j, scale):
    """Signal nets against the limits; returns rows of em_results.csv."""
    nets_file = j.out / "em_nets.txt"
    dc, ac, wid = limits(), limits(kind="ACCURRENTDENSITY RMS"), widths()
    top_text = (j.work / f"{j.top}.def").read_text()
    top = net_layers(j.work / f"{j.top}.def")
    pe = net_layers(j.mdir / f"{j.cell}.def")
    s = int(re.search(r"UNITS DISTANCE MICRONS (\d+)", top_text).group(1))
    where = {i.replace("\\", ""): (int(x) / s, int(y) / s) for i, x, y in
             re.findall(r"^\s*- (\S+) \S+ \+ (?:PLACED|FIXED) \( (\d+) (\d+) \)", top_text, flags=re.M)}
    pe_re = re.compile(r"^(u_core/u_array/g_row\[\d+\]\.g_col\[\d+\]\.u_pe)/(.*)$")
    worst = {}
    over = defaultdict(int)
    count = unmatched = 0
    v = 1.8
    for line in open(nets_file):
        pin, cell, net, cap, slew, act = line.split()
        d = float(act) * scale
        if d <= 0:
            continue
        q = float(cap) * v
        t = max(float(slew), 0.01) * 1e-9
        # Average of one direction: Q at each of the D / 2 rising transitions.
        i_avg, i_rms, i_pk = q * d / 2 * 1e3, 2 * q * (d / (3 * t)) ** 0.5 * 1e3, 2 * q / t * 1e3
        m = pe_re.match(net)
        layers = pe.get(m.group(2)) if m else top.get(net)
        count += 1
        if layers is None:
            unmatched += 1
            continue
        metals, cuts, wide, tapers = layers
        # TAPER pieces (default width) next to the driver carry the whole
        # current; those at the far pins only the current into that pin.
        drv = where.get(pin.rsplit("/", 1)[0]) if not m else None
        metals = set(metals)
        for l, x, y in tapers:
            if drv is None or abs(x - drv[0]) + abs(y - drv[1]) < 20.0:
                metals.add(l + "@taper")
        checks = []
        for l in metals:
            if l.endswith("@taper"):
                l = l[:-len("@taper")]
                if l in ac and l in wid:
                    checks.append(("metal_rms", l, i_rms, ac[l] * wid[l]))
                    checks.append(("metal_avg", l, i_avg, dc[l] * wid[l]))
                continue
            if l in ac and l in wid:
                w = wide.get(l, wid[l])
                checks.append(("metal_rms", l, i_rms, ac[l] * w))
                checks.append(("metal_avg", l, i_avg, dc[l] * w))
        for l in cuts:
            if l in dc:
                checks.append(("via_avg", l, i_avg, dc[l]))
        for kind, l, i, lim in checks:
            r = i / lim
            if r > 1.0:
                over[kind] += 1
            if kind not in worst or r > worst[kind][0]:
                worst[kind] = (r, net, cell, l, i, lim, i_pk)
    rows = []
    for kind in ("metal_rms", "metal_avg", "via_avg"):
        r, net, cell, l, i, lim, i_pk = worst[kind]
        rows.append(dict(job=j.name, case=f"signal {kind}", net=net, layer=l, pieces=count,
                         unmatched=unmatched, clk_mhz="", worst_ma=f"{i:.3f}", width_or_cuts=cell,
                         limit_ma=f"{lim:.3f}", worst_ratio=f"{r:.3f}", over=over[kind], x="", y=""))
    return rows


def run_nets(j):
    """em_nets.tcl with the activity of the compute workload."""
    import json
    import os
    import subprocess
    job, mjob = j.job, j.mjob
    info = json.loads((j.work / "power" / "compute.json").read_text())
    env = dict(os.environ, PDK_ROOT=pnr.PDK_ROOT, STA_TOP=j.top,
               STA_EXTRA_LIBS=" ".join(str(j.work / f.name) for f in pnr.SRAM_LIBS),
               STA_SDC=str(j.work / "constraints.sdc"), STA_TOP_V=str(j.work / f"{j.top}.pnr.v"),
               STA_TOP_SPEF=str(j.work / f"{j.top}.spef"), STA_MACRO_V=str(j.mdir / f"{j.cell}.pnr.v"),
               STA_MACRO_SPEF=str(j.mdir / f"{j.cell}.spef"), STA_MACRO_CELL=j.cell,
               POWER_VCD=str(j.vcd), POWER_SCOPE="gemm_top_gls/u_netlist",
               POWER_PERIOD=str(info["clk_ns"]), EM_NETS_OUT=str(j.out / "em_nets.txt"))
    with open(j.out / "em_nets.log", "w") as f:
        subprocess.run(["sta", "-no_init", "-exit", str(HERE / "em_nets.tcl")],
                       stdout=f, stderr=subprocess.STDOUT, env=env, check=True)


class Shapes:
    """The grid's shapes of one net, by layer, in buckets of BUCKET um."""

    def __init__(self, path, net):
        self.wires = defaultdict(list)     # (layer, bx, by) -> rects
        self.vias = defaultdict(list)      # (cut layer, bx, by) -> (rect, cuts)
        for line in open(path):
            f = line.split()
            if f[1] != net:
                continue
            if f[0] in ("W", "P"):
                r = tuple(map(float, f[3:7]))
                for k in self._keys(f[2], r):
                    self.wires[k].append(r)
            elif f[0] == "V":
                r = tuple(map(float, f[4:8]))
                for k in self._keys(f[2], r):
                    self.vias[k].append((r, int(f[3])))

    @staticmethod
    def _keys(layer, r):
        for bx in range(int(r[0] // BUCKET), int(r[2] // BUCKET) + 1):
            for by in range(int(r[1] // BUCKET), int(r[3] // BUCKET) + 1):
                yield (layer, bx, by)

    @staticmethod
    def _inside(r, x, y, tol):
        return r[0] - tol <= x <= r[2] + tol and r[1] - tol <= y <= r[3] + tol

    def width(self, layer, x0, y0, x1, y1):
        """Width across the current of the narrowest shape that holds the
        piece, or None."""
        best = None
        key = (layer, int((x0 + x1) / 2 // BUCKET), int((y0 + y1) / 2 // BUCKET))
        horizontal = abs(y1 - y0) < abs(x1 - x0)
        for r in self.wires.get(key, ()):
            if self._inside(r, x0, y0, 0.005) and self._inside(r, x1, y1, 0.005):
                w = (r[3] - r[1]) if horizontal else (r[2] - r[0])
                best = w if best is None else min(best, w)
        return best

    def cuts(self, cut, x, y):
        best = None
        for r, n in self.vias.get((cut, int(x // BUCKET), int(y // BUCKET)), ()):
            if self._inside(r, x, y, 0.5):
                best = n if best is None else min(best, n)
        return best


def check(em_file, shapes, lim, scale):
    """Per layer: pieces, unmatched, and the worst one (ratio to the limit)."""
    per = {}
    with open(em_file) as f:
        next(f)
        for line in f:
            l0, x0, y0, l1, x1, y1, cur = line.rstrip().split(",")
            x0, y0, x1, y1 = float(x0), float(y0), float(x1), float(y1)
            i_ma = abs(float(cur)) * 1e3 * scale
            if l0 == l1:
                layer = l0
                if x0 == x1 and y0 == y1:
                    continue
                size = shapes.width(layer, x0, y0, x1, y1)
            else:
                layer = CUT[tuple(sorted((l0, l1), key=lambda s: (s != "li1", s)))]
                # The two nodes of a via can sit apart, each on its own
                # stripe (met4 runs vertically, met5 across): the via is at
                # one of them or where the two stripes cross.
                found = [c for c in (shapes.cuts(layer, x, y) for x, y in
                                     ((x0, y0), (x1, y1), (x0, y1), (x1, y0))) if c is not None]
                size = min(found) if found else None
            s = per.setdefault(layer, dict(pieces=0, unmatched=0, worst=None, over=0, unmatched_ma=0.0))
            s["pieces"] += 1
            if size is None or layer not in lim:
                s["unmatched"] += 1
                s["unmatched_ma"] = max(s["unmatched_ma"], i_ma)
                continue
            limit = lim[layer] * size
            ratio = i_ma / limit
            if ratio > 1.0:
                s["over"] += 1
            if s["worst"] is None or ratio > s["worst"][0]:
                s["worst"] = (ratio, i_ma, size, limit, (x0 + x1) / 2, (y0 + y1) / 2)
    return per


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("job")
    ap.add_argument("--parse", action="store_true", help="do not run em_nets.tcl again")
    args = ap.parse_args()
    j = ir_drop.Job(args.job)
    lim = limits()
    rows_ir = list(csv.DictReader(open(ir_drop.RESULTS)))
    f_ss = float(next(r["fmax_ss_mhz"] for r in rows_ir if r["job"] == args.job))
    clk = 1000 / float(re.search(r'"clk_ns":\s*([0-9.]+)', (j.work / "power" / "compute.json").read_text()).group(1))
    scale = f_ss / clk
    rows = []
    for case, shapes_file in (("edge", "chip"), ("bumps", "chip"), ("pe", "pe")):
        for net in ("VPWR", "VGND"):
            shapes = Shapes(j.out / f"{shapes_file}_shapes.txt", net)
            per = check(j.out / f"{case}_{net}_em.csv", shapes, lim, scale)
            for layer in sorted(per, key=lambda s: (s[0] != "m", s)):
                s = per[layer]
                w = s["worst"]
                rows.append(dict(job=args.job, case=case, net=net, layer=layer, pieces=s["pieces"],
                                 unmatched=s["unmatched"], clk_mhz=f"{f_ss:.0f}",
                                 worst_ma=f"{w[1]:.3f}" if w else "", width_or_cuts=f"{w[2]:g}" if w else "",
                                 limit_ma=f"{w[3]:.2f}" if w else "", worst_ratio=f"{w[0]:.3f}" if w else "",
                                 over=s["over"], x=f"{w[4]:.2f}" if w else "", y=f"{w[5]:.2f}" if w else ""))
                if s["unmatched"]:
                    print(f"{case} {net} {layer}: {s['unmatched']} of {s['pieces']} pieces not matched to a shape "
                          f"(largest current {s['unmatched_ma']:.3f} mA)")
    if not args.parse or not (j.out / "em_nets.txt").exists():
        run_nets(j)
    rows += signal(j, scale)
    old = [r for r in csv.DictReader(open(RESULTS))] if RESULTS.exists() else []
    merged = [r for r in old if r["job"] != args.job] + rows
    with open(RESULTS, "w", newline="") as f:
        w = csv.DictWriter(f, fieldnames=FIELDS)
        w.writeheader()
        w.writerows(merged)
    for r in rows:
        print(", ".join(f"{k}={v}" for k, v in r.items() if k != "job"))
    grid = [r for r in rows if not r["case"].startswith("signal")]
    worst = max(grid, key=lambda r: float(r["worst_ratio"] or 0))
    print(f"power grid, worst: {worst['case']} {worst['net']} {worst['layer']}, "
          f"{float(worst['worst_ratio']) * 100:.0f} % of the limit; pieces over it: {sum(int(r['over']) for r in grid)}")
    for r in rows:
        if r["case"].startswith("signal"):
            print(f"{r['case']}: worst {r['net']} ({r['width_or_cuts']}, {r['layer']}) {r['worst_ma']} mA, "
                  f"{float(r['worst_ratio']) * 100:.0f} % of {r['limit_ma']} mA; nets over: {r['over']}")


if __name__ == "__main__":
    main()
