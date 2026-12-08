"""Compare a sienna_ny run's NY load in one weather year with a GenX case's NY demand, by GenX zone.

Usage: uv run python scripts/load_vs_genx.py <run dir> <time-series dir> <year> <GenX case dir>

The sienna_ny load is built as FULL_SIMULATION.jl builds it: for each component (baseline, ResStock, ComStock, EV),
load_scaling x participation factor x zone series. Gross is that sum; net is gross minus distributed solar and small
hydro (Pmax x capacity factor), which FULL_SIMULATION.jl subtracts from the bus loads. GenX's Demand_data.csv is compared with gross: in a
PowerGenome case with dg_as_resource true (as in NY_EnergyMasterPlan_v15), distributed generation is a resource and
the demand is gross.

Prints each component's unscaled and scaled energy and peak, annual energy and peak per GenX zone, and NY's monthly
peaks and each component's monthly energy.
"""
import json
import sys
from pathlib import Path

import pandas as pd

GENX_ZONES = {2: "A", 3: "B", 4: "C&E", 5: "D", 6: "F", 7: "G-I", 8: "J", 9: "K"}
POOL = {"A": "A", "B": "B", "C": "C&E", "E": "C&E", "D": "D", "F": "F", "G": "G-I", "H": "G-I", "I": "G-I",
        "J": "J", "K": "K"}
COMPONENTS = [("base", "baseline"), ("res", "resstock"), ("com", "comstock"), ("ev", "ev")]


def main(run, ts, year, genx):
    scaling = json.loads((run / "simulation.json").read_text())["load_scaling"]
    comp = {}
    for key, name in COMPONENTS:
        cfg = pd.read_csv(run / "config" / "load" / f"load_{name}_config.csv")
        s = pd.read_csv(ts / f"load_{name}_{year}.csv", index_col=0)
        pf = cfg.groupby("zone").participation_factor.sum()
        by_pool = {}
        for z in pf.index:
            by_pool[POOL[z]] = by_pool.get(POOL[z], 0) + scaling[key] * pf[z] * s[z].to_numpy(float)
        comp[name] = pd.DataFrame(by_pool)
        raw = sum(pf[z] * s[z].to_numpy(float) for z in pf.index)
        print(f"{name:9s} scaling {scaling[key]:<7} unscaled NY {raw.sum() / 1e6:6.1f} TWh, peak {raw.max() / 1e3:5.1f} "
              f"GW -> scaled {raw.sum() * scaling[key] / 1e6:6.1f} TWh, peak {raw.max() * scaling[key] / 1e3:5.1f} GW")

    gross = sum(comp.values())
    gen = run / "config" / "gen"
    dpv = pd.read_csv(gen / "solar_dpv_config.csv")
    solar = pd.read_csv(ts / f"solar_{year}.csv", index_col=0)
    hyd = pd.read_csv(gen / "hydro_config.csv")
    hydro = pd.read_csv(ts / f"hydro_{year}.csv", index_col=0)
    small = hyd[hyd.is_small.astype(str).str.lower().isin(["true", "1"])]
    offset = pd.DataFrame(0.0, index=gross.index, columns=gross.columns)
    for r in dpv.itertuples():
        offset[POOL[r.zone]] += r.Pmax * solar[r.Name].to_numpy(float)
    for r in small.itertuples():
        offset[POOL[r.zone]] += r.Pmax * hydro[r.Name].to_numpy(float)
    net = gross - offset

    d = pd.read_csv(genx / "system" / "Demand_data.csv")
    g = pd.DataFrame({GENX_ZONES[k]: d[f"Demand_MW_z{k}"].to_numpy(float) for k in GENX_ZONES})
    print(f"\nGenX Demand_data: {len(d)} hours")
    t = pd.DataFrame({"genx_twh": g.sum() / 1e6, "sienna_gross_twh": gross.sum() / 1e6, "sienna_net_twh": net.sum() / 1e6,
                      "genx_peak_gw": g.max() / 1e3, "sienna_gross_peak_gw": gross.max() / 1e3,
                      "sienna_net_peak_gw": net.max() / 1e3}).loc[list(GENX_ZONES.values())]
    t.loc["NY"] = [g.sum(1).sum() / 1e6, gross.sum(1).sum() / 1e6, net.sum(1).sum() / 1e6,
                   g.sum(1).max() / 1e3, gross.sum(1).max() / 1e3, net.sum(1).max() / 1e3]
    pd.set_option("display.width", 200)
    pd.set_option("display.max_columns", None)
    print(t.round(2))

    idx = pd.date_range("2019-01-01", periods=len(gross), freq="h")
    gm = pd.Series(g.sum(1).to_numpy()[:len(idx)], index=idx[:len(g)]).resample("MS").max() / 1e3
    sm = pd.Series(gross.sum(1).to_numpy(), index=idx).resample("MS").max() / 1e3
    print("\nNY monthly peak, GW (GenX / sienna gross):", " ".join(f"{a:.0f}/{b:.0f}" for a, b in zip(gm, sm)))
    for name, c in comp.items():
        cm = pd.Series(c.sum(1).to_numpy(), index=idx).resample("MS").sum() / 1e6
        print(f"  {name:9s} monthly TWh:", " ".join(f"{v:.1f}" for v in cm))
    print(f"distributed solar {dpv.Pmax.sum():.0f} MW and small hydro {small.Pmax.sum():.0f} MW net "
          f"{offset.sum().sum() / 1e6:.1f} TWh from load")


if __name__ == "__main__":
    a = sys.argv[1:]
    main(Path(a[0]), Path(a[1]), int(a[2]), Path(a[3]))
