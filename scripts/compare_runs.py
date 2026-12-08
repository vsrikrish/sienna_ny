"""Yearly totals side by side for several sienna_ny results folders.

Usage: uv run python scripts/compare_runs.py label=<results dir> [label=<results dir> ...]

Rows: the number of steps, the objective summed over steps (each step's objective covers its whole horizon, so with a
48 h horizon and a 24 h interval every hour is counted about twice), run time, steps not solved to optimality,
shedding by zone, hydrogen generation by zone and its peak, gas generation, CO2, imports and exports in total, imports
per Source that imports, and the share curtailed by type.
"""
import json
import sys
from pathlib import Path

import pandas as pd


def summary(R):
    r = {}
    t = json.loads((R / "timing.json").read_text())
    r["steps"] = t["steps"]
    r["objective (summed over steps), $M"] = t["objective_total"] / 1e6
    r["execute, min"] = t["execute_seconds"] / 60
    st = pd.read_csv(R / "optimizer_stats.csv")
    term = [c for c in st.columns if "termination" in c.lower()]
    if term:                    # MOI TerminationStatusCode as an integer; 1 = OPTIMAL
        s = st[term[0]].astype(str).str.strip()
        r["steps not optimal"] = int((~s.isin(["1", "OPTIMAL"])).sum())
    u = pd.read_csv(R / "unserved_summary.csv").set_index("zone")
    r["shed, MWh"] = u.unserved_mwh.sum()
    for z in u.index[u.unserved_mwh > 0]:
        r[f"shed {z}, MWh / h / peak MW"] = f"{u.unserved_mwh[z]:.0f} / {u.hours[z]} / {u.peak_mw[z]:.0f}"
    th = pd.read_csv(R / "ActivePowerVariable__ThermalStandard_UC.csv")
    h2 = th[th.name.str.startswith("Hydrogen_")]
    r["hydrogen, GWh"] = h2.value.sum() / 1e3
    for z, g in h2.groupby(h2.name.str.split("_").str[1]):
        r[f"hydrogen {z}, GWh"] = g.value.sum() / 1e3
    r["hydrogen peak, MW"] = h2.groupby("DateTime").value.sum().max()
    co2 = pd.read_csv(R / "co2_by_unit.csv")
    r["gas, GWh"] = co2[co2.fuel == "Natural Gas"].generation_mwh.sum() / 1e3
    r["CO2, Mt"] = co2.co2_t.sum() / 1e6
    ties = pd.read_csv(R / "ties.csv")
    r["imports, GWh"] = ties.import_mw.sum() / 1e3
    r["exports, GWh"] = ties.export_mw.sum() / 1e3
    for s, x in ties.groupby("source"):
        if x.import_mw.sum() > 0:
            r[f"{s.removeprefix('Source_')} import, GWh"] = x.import_mw.sum() / 1e3
    c = pd.read_csv(R / "curtailment_summary.csv").groupby("type")[["available_mwh", "curtailed_mwh"]].sum()
    for k in c.index:
        r[f"curtailed {k}, %"] = 100 * c.curtailed_mwh[k] / c.available_mwh[k]
    return r


def main(argv):
    runs = dict(a.split("=", 1) for a in argv)
    out = pd.DataFrame({label: summary(Path(path)) for label, path in runs.items()})
    with pd.option_context("display.float_format", "{:,.1f}".format, "display.width", 200):
        print(out.to_string())


if __name__ == "__main__":
    main(sys.argv[1:])
