#!/usr/bin/env python3
"""Worst register-to-register slack per register of a synthesised job.

    python3 syn/asic/stage_slack.py requant            # slow corner
    python3 syn/asic/stage_slack.py requant --corner tt

Reads the netlist and constraints that syn/asic/run.py left in
syn/build/asic/<job>/ (run that first), has OpenSTA report the worst path to
every register input, and groups the endpoints by the name of the register
they belong to (the net on its Q pin, without the bit index). The flip-flops
of a synthesised netlist have generated names (_8601_), so a single timing
report does not say which pipeline stage a path ends in; this table does.
"""

import argparse
import re
import subprocess
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import run  # noqa: E402  (job table, library paths, build directory)


def q_nets(netlist):
    """Flip-flop instance -> name of the net on its Q pin."""
    text = netlist.read_text()
    out = {}
    for m in re.finditer(r"^\s*sky130_fd_sc_hd__\w*df\w*\s+(\S+)\s*\((.*?)\);", text, re.M | re.S):
        q = re.search(r"\.Q\(\s*(.*?)\s*\)", m.group(2), re.S)
        if q:
            out[m.group(1).replace("\\", "")] = q.group(1).replace("\\", "").replace(" ", "")
    return out


def group_name(net):
    """sum2_q[17] -> sum2_q, u_fifo.mem[3][7] -> u_fifo.mem; generated names
    (_1234_) stay a group of their own."""
    return re.sub(r"(\[\d+\])+$", "", net)


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawTextHelpFormatter)
    ap.add_argument("job")
    ap.add_argument("--corner", default="ss", choices=sorted(run.CORNERS))
    args = ap.parse_args()

    job = run.jobs()[args.job]
    work = run.BUILD / args.job
    netlist, sdc = work / "netlist.v", work / "constraints.sdc"
    for f in (netlist, sdc):
        if not f.exists():
            sys.exit(f"{f} not found: run syn/asic/run.py {args.job} first")

    extra = "".join(f"read_liberty {lib}\n" for lib in job.get("libs", []))
    tcl = work / f"stage_slack_{args.corner}.tcl"
    tcl.write_text(f"""
read_liberty {run.CORNERS[args.corner]}
{extra}read_verilog {netlist}
link_design {job['top']}
read_sdc {sdc}
set from [all_registers -clock_pins]
set to [all_registers -data_pins]
if {{[catch {{report_checks -path_delay max -from $from -to $to -group_path_count 100000 \\
        -endpoint_path_count 1 -format end -digits 3}}]}} {{
    report_checks -path_delay max -from $from -to $to -group_count 100000 \\
        -endpoint_path_count 1 -format end -digits 3
}}
""")
    log = work / f"stage_slack_{args.corner}.log"
    with open(log, "w") as f:
        subprocess.run(["sta", "-no_init", "-exit", str(tcl)], stdout=f, stderr=subprocess.STDOUT, check=True)

    qs = q_nets(netlist)
    groups = {}
    for m in re.finditer(r"^(\S+)/(\S+)\s.*?(-?\d+\.\d+)\s+(-?\d+\.\d+)\s+(-?\d+\.\d+)", log.read_text(), re.M):
        inst, slack = m.group(1).replace("\\", ""), float(m.group(5))
        name = group_name(qs.get(inst, inst))
        n, worst = groups.get(name, (0, slack))
        groups[name] = (n + 1, min(worst, slack))
    if not groups:
        sys.exit(f"no endpoints found, see {log}")

    period = job["period"]
    print(f"{args.job}, {args.corner} corner, clock {period} ns; worst register-to-register "
          f"path into each register")
    print(f"{'register':<28}{'bits':>6}{'slack ns':>10}{'MHz':>7}")
    for name, (n, worst) in sorted(groups.items(), key=lambda kv: kv[1][1]):
        print(f"{name:<28}{n:>6}{worst:>10.3f}{1000 / (period - worst):>7.0f}")
    print(f"(full report: {log})")


if __name__ == "__main__":
    main()
