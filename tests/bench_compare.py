#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""Run bench_delalloc.sh on two kernels in alternating boots and compare them.

    tests/bench_compare.py OLD_BUILD NEW_BUILD WORKDIR [--boots N] [--rounds N]
                           [--clusters "4096 65536"] [--cases a,b] [--parse]

OLD_BUILD and NEW_BUILD are OUT directories of "build_kernel.sh SRC OUT fast",
built with the same compiler. Every boot runs each case --rounds times
(default 4); the boots go old, new, new, old, ... (--boots per side, default
4). Per case the table has the median time and its range on both sides, new /
old, "slower" or "faster" when the ranges of the per-boot medians do not
overlap and the medians differ by more than 5 percent, and the MiB and the
number of writes that reached the device. --parse only reads the logs of an
earlier run in WORKDIR.

Example:
  tests/bench_compare.py ../build-next ../build-delalloc /var/tmp/bench --boots 5
"""
import argparse
import os
import re
import statistics as st
import subprocess
import sys
from collections import defaultdict
from pathlib import Path

ap = argparse.ArgumentParser(usage=__doc__)
ap.add_argument("old")
ap.add_argument("new")
ap.add_argument("work", type=Path)
ap.add_argument("--boots", type=int, default=4)
ap.add_argument("--rounds", type=int, default=4)
ap.add_argument("--clusters", default="4096 65536")
ap.add_argument("--cases", default="")
ap.add_argument("--parse", action="store_true")
a = ap.parse_args()
here = Path(__file__).resolve().parent
order = [s for i in range(a.boots) for s in (("old", "new") if i % 2 == 0 else ("new", "old"))]
if not a.parse:
    seen = defaultdict(int)
    for side in order:
        w = a.work / f"{side}{seen[side]}"
        seen[side] += 1
        env = {**os.environ, "MEM": "5G", "SMP": os.environ.get("SMP", "4"), "CLUSTERS": a.clusters,
               "GUEST_ENV": f"ROUNDS={a.rounds} CASES={a.cases}"}
        subprocess.run([here / "run_guest_script.sh", a.old if side == "old" else a.new, w,
                        here / "bench_delalloc.sh"], env=env, check=True, stdout=subprocess.DEVNULL)
data = defaultdict(lambda: defaultdict(list))     # (cluster, case) -> side -> [per boot [(s, mib, writes)]]
for side in ("old", "new"):
    for i in range(a.boots):
        boot = defaultdict(list)
        for m in re.finditer(r"^BENCH (\d+) (\S+) (\S+) \d+ (\S+) (\d+)$",
                             (a.work / f"{side}{i}/shell.log").read_text(errors="replace"), re.M):
            boot[int(m[1]), m[2]].append((float(m[3]), float(m[4]), int(m[5])))
        for k, v in boot.items():
            data[k][side].append(v)
print(f"{'cluster':>7} {'case':17} {'old ms (range of boots)':>27} {'new ms (range of boots)':>27} {'new/old':>7}"
      f" {'':7} {'MiB old/new':>13} {'writes old/new':>15}")
for (cs, case), sides in data.items():
    if len(sides["old"]) != a.boots or len(sides["new"]) != a.boots:
        sys.exit(f"{case} c{cs}: a boot has no result")
    med = {s: [st.median(x[0] for x in b) * 1000 for b in sides[s]] for s in sides}
    m = {s: st.median(med[s]) for s in med}
    ratio = m["new"] / m["old"]
    word = ""
    if min(med["new"]) > max(med["old"]) and ratio > 1.05:
        word = "slower"
    elif max(med["new"]) < min(med["old"]) and ratio < 0.95:
        word = "faster"
    io = {s: [st.median(x[j] for b in sides[s] for x in b) for j in (1, 2)] for s in sides}
    rng = {s: f"{m[s]:9.2f} ({min(med[s]):.2f}-{max(med[s]):.2f})" for s in med}
    print(f"{cs:7} {case:17} {rng['old']:>27} {rng['new']:>27} {ratio:7.2f} {word:7}"
          f" {io['old'][0]:6.1f}/{io['new'][0]:<6.1f} {io['old'][1]:7.0f}/{io['new'][1]:<7.0f}")
