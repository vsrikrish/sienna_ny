"""Load-shedding events by zone, and the hours each interface is at a limit, side by side for several results folders.

Usage: uv run python scripts/shed_compare.py label=<results dir> [label=<results dir> ...]

An event is a local day (NY standard time, UTC-5) with shedding in a zone. For each pair of folders it prints how
many shedding hours they share, and for each folder the interfaces at a limit during its shedding hours.
"""
import sys
from pathlib import Path

import pandas as pd

TOL = 0.999


def main(argv):
    runs = {a.split("=", 1)[0]: Path(a.split("=", 1)[1]) for a in argv}
    shed = {}
    for lab, d in runs.items():
        u = pd.read_csv(d / "unserved_by_zone.csv", parse_dates=["DateTime"]).set_index("DateTime")
        zones = [c for c in u.columns if len(c) == 1]                 # NY zones A-K, not reference_bus_slack
        shed[lab] = u[zones]
    zones = sorted({z for s in shed.values() for z in s.columns if s[z].sum() > 1e-6})
    print("zones with shedding:", zones or "none")

    rows = []
    for lab, s in shed.items():
        for z in zones:
            x = s[z][s[z] > 1e-6]
            local = x.index - pd.Timedelta(hours=5)
            for day, g in x.groupby(local.date):
                hrs = (g.index - pd.Timedelta(hours=5)).hour
                rows.append(dict(run=lab, zone=z, day=str(day), hours=len(g), mwh=round(g.sum(), 1),
                                 peak_mw=round(g.max(), 1), local_hours=f"{hrs.min()}-{hrs.max()}"))
    pd.set_option("display.width", 200)
    if rows:
        ev = pd.DataFrame(rows)
        print(ev.pivot_table(index=["zone", "day"], columns="run", values="mwh", aggfunc="sum").fillna(0).round(0))
        print(ev.to_string(index=False))

    hours = {lab: set(s.index[s.sum(axis=1) > 1e-6]) for lab, s in shed.items()}
    labs = list(shed)
    for i in range(len(labs)):
        for j in range(i + 1, len(labs)):
            a, b = hours[labs[i]], hours[labs[j]]
            print(f"shedding hours: {labs[i]} {len(a)}, {labs[j]} {len(b)}, shared {len(a & b)}")

    print(f"\nhours at an interface limit (flow within {100 * (1 - TOL):.1f}% of it):")
    tab = {}
    for lab, d in runs.items():
        f = pd.read_csv(d / "interfaces.csv", parse_dates=["DateTime"])
        f["at_ub"] = f.flow_mw >= TOL * f.ub_mw
        f["at_lb"] = f.flow_mw <= TOL * f.lb_mw
        g = f.groupby("interface")[["at_ub", "at_lb"]].sum()
        tab[(lab, "ub")] = g.at_ub
        tab[(lab, "lb")] = g.at_lb
        fb = f[f.DateTime.isin(hours[lab])]
        if len(fb):
            print(f"  {lab}: interfaces at a limit during shedding:",
                  fb[fb.at_ub | fb.at_lb].groupby("interface").size().to_dict())
    t = pd.DataFrame(tab).astype(int)
    print(t[(t > 0).any(axis=1)])


if __name__ == "__main__":
    main(sys.argv[1:])
