"""Groups of NY zones that binding limits cut off from each other, hour by hour, in sienna_ny results.

Usage: uv run python scripts/pockets.py [--through-neighbors] <run>/config/grid label=<results dir> [label=...]

Nodes are the NY zones A-K; edges are the branches between different zones (branches.csv). An edge is cut in an hour
when an interface it belongs to (IF_1..IF_11 in interfaceflow_mapping.csv) is at a limit (within 0.1%) or the branch
itself is at its rating. The groups are the connected components of what remains; a group smaller than NY is a
pocket. A group is "importing" when the net flow into it over its cut edges is positive, "exporting" when negative.

By default the branches to IESO, PJM and ISONE are left out. Under DC power flow a path through a neighbor carries a
fixed share of any transfer between two NY zones, so it cannot route power around a binding NY interface; counting it
as a connection hides pockets (A+B behind IF_2 in 1983 runs of a 2040 portfolio). --through-neighbors keeps those
branches (cut when IF_IESO_corridor, IF_PJM_corridor or IF_NEISO_corridor binds), for comparison.

This tests which limits bind, not prices: two zones on opposite sides of a cut need not have different LMPs. With
price_duals on, scripts/nodal_prices.py gives the prices to check against.

Prints the edges between zones with the limits that can cut each, then, for each results folder, the most common
partitions, the hours each group smaller than NY imports or exports at its limits (groups with 20 h or more), and the
groups in hours with load shedding.
"""
import re
import sys
from collections import Counter
from pathlib import Path

import pandas as pd

NY = list("ABCDEFGHIJK")
AREAS = ["IESO", "PJM", "ISONE"]
AREA_OF_CORRIDOR = {"IF_IESO_corridor": "IESO", "IF_PJM_corridor": "PJM", "IF_NEISO_corridor": "ISONE"}
TOL = 0.999


def bus_pair(name):
    a, b = re.match(r"(\d+)-(\d+)", name).groups()
    return tuple(sorted((int(a), int(b))))


def components(edges, cut):
    parent = {n: n for n in NY + AREAS}

    def find(x):
        while parent[x] != x:
            parent[x] = parent[parent[x]]
            x = parent[x]
        return x
    for name, (a, b) in edges.items():
        if name not in cut:
            parent[find(a)] = find(b)
    groups = {}
    for z in NY:
        groups.setdefault(find(z), []).append(z)
    return sorted(("".join(sorted(g)) for g in groups.values()), key=lambda s: (s[0], len(s)))


def main(argv):
    through = "--through-neighbors" in argv
    argv = [a for a in argv if a != "--through-neighbors"]
    grid = Path(argv[0])
    runs = {a.split("=", 1)[0]: Path(a.split("=", 1)[1]) for a in argv[1:]}
    mp = pd.read_csv(grid / "interfaceflow_mapping.csv")
    iface_of = {}
    for r in mp.itertuples():
        iface_of.setdefault(bus_pair(r.mapping), set()).add(f"IF_{r.index}")

    for n, (lab, d) in enumerate(runs.items()):
        br = pd.read_csv(d / "branches.csv")
        br = br[br.from_zone != br.to_zone]
        if not through:
            br = br[br.from_zone.isin(NY) & br.to_zone.isin(NY)]
        edges = {r.branch: (r.from_zone, r.to_zone) for r in br.itertuples()}
        member = {}
        for r in br.itertuples():
            m = set(iface_of.get(bus_pair(r.branch), set()))
            for c, area in AREA_OF_CORRIDOR.items():
                if area in (r.from_zone, r.to_zone):
                    m.add(c)
            member[r.branch] = m
        if n == 0:
            print("Edges between zones and the limits that can cut them:")
            pairs = {}
            for name, (a, b) in edges.items():
                pairs.setdefault(tuple(sorted((a, b))), set()).update(member[name] or {"(none)"})
            for (a, b), m in sorted(pairs.items()):
                print(f"  {a}-{b}: {', '.join(sorted(m))}")

        f = pd.read_csv(d / "interfaces.csv")
        f["at"] = (f.flow_mw >= TOL * f.ub_mw) | (f.flow_mw <= TOL * f.lb_mw)
        at = f.pivot(index="DateTime", columns="interface", values="at")
        flows = pd.read_csv(d / "branch_flows.csv", index_col=0)
        rated = br[br.rating_mw.notna()]
        shed = pd.read_csv(d / "unserved_by_zone.csv", index_col=0)
        shed_hours = set(shed.index[shed.sum(axis=1) > 1e-6])

        pattern, pockets, during = Counter(), Counter(), Counter()
        for t in at.index:
            bound = set(at.columns[at.loc[t].to_numpy()])
            cut = {name for name, m in member.items() if m & bound}
            for r in rated.itertuples():
                if abs(flows.at[t, r.branch]) >= TOL * r.rating_mw:
                    cut.add(r.branch)
            groups = components(edges, cut)
            pattern[" | ".join(groups)] += 1
            if len(groups) == 1:
                continue
            for g in groups:
                inflow = 0.0
                for name in cut:
                    a, b = edges[name]
                    x = flows.at[t, name]                     # from -> to
                    if a in g and b not in g:
                        inflow -= x
                    elif b in g and a not in g:
                        inflow += x
                direction = "importing" if inflow > 1e-6 else "exporting"
                pockets[(g, direction)] += 1
                if t in shed_hours:
                    during[(g, direction)] += 1
        print(f"\n{lab}: {len(at)} hours; NY splits into more than one group in "
              f"{sum(k for p, k in pattern.items() if '|' in p)} hours")
        print("  most common partitions:")
        for p, k in pattern.most_common(8):
            print(f"    {k:5d} h  {p}")
        print("  groups smaller than NY, with hours importing or exporting at their limits (20 h or more):")
        for (g, direction), k in sorted(pockets.items(), key=lambda kv: -kv[1]):
            if len(g) < len(NY) and k >= 20:
                print(f"    {g:11s} {direction:9s} {k:5d} h")
        print(f"  in the {len(shed_hours)} hours with shedding:",
              {f"{g} {d}": k for (g, d), k in during.items() if len(g) < len(NY)} or "NY not split")


if __name__ == "__main__":
    main(sys.argv[1:])
