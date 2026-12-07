"""Hourly nodal and zonal energy prices from a run with "price_duals": true.

For a PTDF model, the price at bus b in hour t is the change in cost from serving one more MW there:

    LMP_b = (lambda + sum_l PTDF_lb * (mu_ub_l + mu_lb_l) + sum_i sum_(l in i) d_il * PTDF_lb * (nu_ub_i + nu_lb_i)) / base

lambda: dual of the system balance (CopperPlateBalanceConstraint); mu: duals of the branch flow limits
(FlowRateConstraint, ub and lb); nu: duals of the interface limits (InterfaceFlowLimit, ub and lb), with d_il the
direction of branch l in interface i. For a minimization such as PSI's, JuMP's duals are derivatives of the
objective with respect to each constraint's right-hand side, and PSI states flows in per-unit of the system base, so
dividing by base (100 MVA) gives $/MWh. Interface and branch slacks, where allowed, cap the congestion terms at the
slack penalty. PSI computes the duals with the binaries (storage and Source reservation, unit commitment) fixed at
their solution values.

Zonal prices are load-weighted means of the bus prices. --check compares the price at each fuel-burning unit's bus
with its marginal cost (heat rate x fuel price) in hours when it runs strictly between 1 MW and Pmax - 1 MW and
carries no reserve. With "thermal_formulation": "dispatch_no_min" the two should agree except in hours when a ramp
limit binds.

Writes nodal_prices.csv (DateTime, bus, zone, lmp) and zonal_prices.csv (DateTime, one column per zone) in the results
directory, and prints the mean zonal prices.

Example:
  python scripts/nodal_prices.py runs/<run>/output/1983/<simulation>/results --grid runs/<run>/config/grid --check runs/<run>/config/gen
"""
import argparse
from pathlib import Path

import numpy as np
import pandas as pd


def read_dual(res, stem):
    f = res / f"{stem}_UC.csv"
    if not f.exists():
        return None
    d = pd.read_csv(f, parse_dates=["DateTime"])
    return d.pivot(index="DateTime", columns="name", values="value")


def interface_branches(res, grid):
    f = res / "interface_branches.csv"
    if f.exists():
        return pd.read_csv(f)
    # rebuild from the grid config, as FULL_SIMULATION.jl builds the interfaces
    m = pd.read_csv(grid / "interfaceflow_mapping.csv")
    rows = [(f"IF_{int(r['index'])}", str(r.mapping).strip(), float(r.sign)) for _, r in m.iterrows()]
    ext = pd.read_csv(grid / "external_interconnects.csv").dropna(subset=["border_branches"])
    for iface, g in ext.groupby("interface"):
        brs = sorted({b.strip() for s in g.border_branches for b in str(s).split(",") if b.strip()})
        rows += [(f"IF_{iface}_corridor", b, 1.0) for b in brs]
    return pd.DataFrame(rows, columns=["interface", "branch", "direction"])


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("results", type=Path)
    ap.add_argument("--grid", type=Path, required=True, help="the run's config/grid (bus zones)")
    ap.add_argument("--base", type=float, default=100.0, help="system base power (MVA), as base_power in simulation.json")
    ap.add_argument("--check", type=Path, help="the run's config/gen: compare prices with marginal units' costs")
    a = ap.parse_args(argv)
    res = a.results

    ptdf = pd.read_csv(res / "ptdf.csv").set_index("branch")
    ptdf.columns = ptdf.columns.astype(int)
    # PowerNetworkMatrices merges parallel circuits a-b and a-b~2 into one arc whose limit constraint is named
    # "a-bdouble_circuit" and bounds their total flow: its PTDF row is the sum of the circuits' rows.
    arcs = {}
    for name in ptdf.index:
        arcs.setdefault(name.split("~")[0], []).append(name)
    merged = pd.DataFrame({f"{a}double_circuit": ptdf.loc[names].sum() for a, names in arcs.items() if len(names) > 1}).T
    ptdf = pd.concat([ptdf, merged])
    lam = read_dual(res, "CopperPlateBalanceConstraint__System")
    if lam is None:
        raise SystemExit("no CopperPlateBalanceConstraint duals: run with \"price_duals\": true")
    lam = lam.sum(axis=1)                                   # one subnetwork
    congestion = pd.DataFrame(0.0, index=lam.index, columns=ptdf.columns)

    missing = set()
    for kind in ("Line", "Transformer2W"):
        for side in ("ub", "lb"):
            mu = read_dual(res, f"FlowRateConstraint__{kind}__{side}")
            if mu is None:
                continue
            missing |= set(mu.columns) - set(ptdf.index)
            cols = [c for c in mu.columns if c in ptdf.index]
            congestion += mu[cols].fillna(0.0).to_numpy() @ ptdf.loc[cols].to_numpy()
    ib = interface_branches(res, a.grid)
    for side in ("ub", "lb"):
        nu = read_dual(res, f"InterfaceFlowLimit__TransmissionInterface__{side}")
        if nu is None:
            continue
        for iface in nu.columns:
            mem = ib[(ib.interface == iface) & ib.branch.isin(ptdf.index)]
            row = (mem.direction.to_numpy()[:, None] * ptdf.loc[mem.branch].to_numpy()).sum(axis=0)
            congestion += np.outer(nu[iface].fillna(0.0).to_numpy(), row)
    if missing:
        print("warning: duals for branches not in ptdf.csv (left out):", sorted(missing))

    lmp = congestion.add(lam, axis=0) / a.base
    bus = pd.read_csv(a.grid / "bus_config.csv").set_index("busIdx")
    nodal = lmp.stack().rename("lmp").reset_index().rename(columns={"level_1": "bus", "name": "bus"})
    nodal.columns = ["DateTime", "bus", "lmp"]
    nodal["zone"] = nodal.bus.map(bus.zone)
    nodal[["DateTime", "bus", "zone", "lmp"]].to_csv(res / "nodal_prices.csv", index=False, float_format="%.3f")

    load = pd.read_csv(res / "ActivePowerTimeSeriesParameter__StandardLoad_UC.csv", parse_dates=["DateTime"])
    load["bus"] = load.name.str.replace("load_", "").astype(int)
    load["mw"] = load.value.abs()
    w = load.merge(nodal, on=["DateTime", "bus"])
    w["x"] = w.mw * w.lmp
    g = w.groupby(["DateTime", "zone"])
    zonal = (g.x.sum() / g.mw.sum()).unstack()
    zonal.to_csv(res / "zonal_prices.csv", float_format="%.3f")
    print("mean zonal price ($/MWh):", zonal.mean().round(2).to_dict())
    print("system lambda / base: mean", round((lam / a.base).mean(), 2), "range",
          round((lam / a.base).min(), 2), "to", round((lam / a.base).max(), 2))

    if a.check:
        th = pd.read_csv(a.check / "thermal_config.csv")
        gen = pd.read_csv(res / "ActivePowerVariable__ThermalStandard_UC.csv", parse_dates=["DateTime"])
        fuel = pd.read_csv(res / "FuelCostParameter__ThermalStandard_UC.csv", parse_dates=["DateTime"])
        d = gen.merge(fuel.rename(columns={"value": "fuel_price"}), on=["DateTime", "name"])
        d = d.merge(th[["Name", "bus_id", "Pmax", "HeatRateLM_1"]], left_on="name", right_on="Name")
        reserve = [pd.read_csv(f, parse_dates=["DateTime"]) for f in res.glob("ActivePowerReserveVariable__*_UC.csv")]
        if reserve:
            r = pd.concat(reserve).groupby(["DateTime", "name"]).value.sum().rename("reserve").reset_index()
            d = d.merge(r, on=["DateTime", "name"], how="left").fillna({"reserve": 0.0})
        else:
            d["reserve"] = 0.0
        d = d[(d.value > 1) & (d.value < d.Pmax - 1) & (d.reserve < 1e-3)]
        d["mc"] = d.HeatRateLM_1 * d.fuel_price
        d = d.merge(nodal, left_on=["DateTime", "bus_id"], right_on=["DateTime", "bus"])
        diff = (d.lmp - d.mc)
        congested = (d.lmp - d.DateTime.map(lam / a.base)).abs() > 0.5
        print(f"check: {len(d)} unit-hours strictly inside their range with no reserve "
              f"({congested.sum()} at buses whose price differs from lambda by > $0.5, zones "
              f"{sorted(d.zone[congested].unique())}); |LMP - marginal cost| median {diff.abs().median():.3f}, "
              f"90th pct {diff.abs().quantile(0.9):.3f} $/MWh; share within $0.5: {(diff.abs() < 0.5).mean():.2f}")


if __name__ == "__main__":
    main()
