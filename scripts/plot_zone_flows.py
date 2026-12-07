"""Heatmap of hourly net flow between zones for one week of a simulated year, from export_network_flows' outputs.

Rows are the zone and area pairs joined by at least one branch (NY zones A-K and the ISONE, IESO, PJM and HQ areas);
color is the net flow in MW, positive from the first-named zone to the second. The week defaults to the seven days
around the hour of peak NY load (ActivePowerTimeSeriesParameter__StandardLoad_UC.csv), or the first week when that
file is absent. Unserved energy by zone (unserved_by_zone.csv) is drawn below the heatmap when any occurs.

Example:
  python scripts/plot_zone_flows.py runs/<run>/output/1983/<simulation>/results --out zone_flows_1983.png
"""
import argparse
from pathlib import Path

import matplotlib.pyplot as plt
import numpy as np
import pandas as pd


def peak_load_week(results, days):
    f = results / "ActivePowerTimeSeriesParameter__StandardLoad_UC.csv"
    if not f.exists():
        return None
    load = pd.read_csv(f, parse_dates=["DateTime"]).groupby("DateTime").value.sum().abs()
    start = load.idxmax() - pd.Timedelta(hours=12 * days)
    # keep the window inside the simulated hours
    start = min(start, load.index[-1] - pd.Timedelta(days=days) + pd.Timedelta(hours=1))
    return max(start, load.index[0])


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("results", type=Path, help="results directory with zone_flows.csv")
    ap.add_argument("--start", help="first hour of the week, e.g. 1983-07-20 (default: around the peak load hour)")
    ap.add_argument("--days", type=int, default=7)
    ap.add_argument("--out", type=Path, default=Path("zone_flows.png"))
    a = ap.parse_args(argv)

    flows = pd.read_csv(a.results / "zone_flows.csv", parse_dates=["DateTime"]).set_index("DateTime")
    start = pd.Timestamp(a.start) if a.start else (peak_load_week(a.results, a.days) or flows.index[0])
    week = flows.loc[start:start + pd.Timedelta(days=a.days) - pd.Timedelta(hours=1)]
    ny = set("ABCDEFGHIJK")
    rows = sorted(week.columns, key=lambda c: (not set(c.split("->")) <= ny, c))   # NY-internal pairs first
    data = week[rows].T.to_numpy()

    shed_file = a.results / "unserved_by_zone.csv"
    shed = None
    if shed_file.exists():
        s = pd.read_csv(shed_file, parse_dates=["DateTime"]).set_index("DateTime").loc[week.index[0]:week.index[-1]]
        if (s.drop(columns=["reference_bus_excess_mw"], errors="ignore") > 1e-3).any().any():
            shed = s

    fig, axes = plt.subplots(2 if shed is not None else 1, 1, figsize=(12, 0.32 * len(rows) + (3 if shed is not None else 1.5)),
                             sharex=True, squeeze=False, gridspec_kw={"height_ratios": [3, 1] if shed is not None else [1]})
    ax = axes[0, 0]
    lim = np.nanmax(np.abs(data)) or 1.0
    im = ax.imshow(data, aspect="auto", cmap="PuOr_r", vmin=-lim, vmax=lim, interpolation="nearest",
                   extent=(0, data.shape[1], len(rows) - 0.5, -0.5))
    ax.set_yticks(range(len(rows)), [r.replace("->", " → ") for r in rows])
    ax.set_ylabel("Zone pair (flow positive left → right)")
    ax.set_title(f"Net flow between zones, {a.days} days from {week.index[0]:%Y-%m-%d %H:%M} UTC")
    fig.colorbar(im, ax=ax, label="Net flow (MW)", pad=0.01)
    if shed is not None:
        b = axes[1, 0]
        hours = np.arange(len(shed))
        for col in shed.columns:
            if col != "reference_bus_excess_mw" and shed[col].max() > 1e-3:
                b.plot(hours + 0.5, shed[col], label=col.replace("_mw", "").replace("_", " "))
        b.set_ylabel("Unserved (MW)")
        b.legend(ncol=4, fontsize=8, frameon=False)
    axes[-1, 0].set_xlabel("Hour from the start of the window")
    fig.tight_layout()
    fig.savefig(a.out, dpi=150)
    print(f"wrote {a.out}: {len(rows)} zone pairs, {len(week)} hours")


if __name__ == "__main__":
    main()
