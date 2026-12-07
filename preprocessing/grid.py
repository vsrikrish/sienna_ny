"""Branch tables for a sienna_ny run, built the way FULL_SIMULATION.jl builds the network.

FULL_SIMULATION.jl names each branch "<from>-<to>" (with "~2" appended to a repeated pair), makes it a Line when
both end buses have the same nominal voltage and a Transformer2W otherwise, and treats rating_A == 0 as unlimited
(99999 MW). This module follows the same rules so that line-rating columns and flow outputs match the components in
the PowerSystems model.
"""
from pathlib import Path

import pandas as pd

NY_ZONES = list("ABCDEFGHIJK")
UNLIMITED_MW = 99999.0


def read_buses(grid_dir):
    bus = pd.read_csv(Path(grid_dir) / "bus_config.csv")
    bus["zone"] = bus["zone"].astype(str).str.strip()
    return bus.set_index("busIdx")


def branch_table(grid_dir):
    """One row per branch, in branch_config.csv order.

    kind is intra-zone or inter-zone (both ends in NY), border (one end in NY) or external (both ends outside NY).
    interfaces lists the internal NYISO interfaces the branch belongs to, with its sign; corridor names the external
    corridor it borders, if any.
    """
    grid_dir = Path(grid_dir)
    bus = read_buses(grid_dir)
    br = pd.read_csv(grid_dir / "branch_config.csv")
    rows, seen = [], set()
    for r in br.itertuples(index=False):
        fb, tb = int(r[0]), int(r[1])     # columns "from", "to"
        name = f"{fb}-{tb}"
        if name in seen:
            name += "~2"
        seen.add(name)
        f, t = bus.loc[fb], bus.loc[tb]
        unlimited = float(r.rating_A) == 0.0
        f_ny, t_ny = f.zone in NY_ZONES, t.zone in NY_ZONES
        if f_ny and t_ny:
            kind = "intra-zone" if f.zone == t.zone else "inter-zone"
        elif f_ny or t_ny:
            kind = "border"
        else:
            kind = "external"
        rows.append(dict(
            name=name, from_bus=fb, to_bus=tb, from_zone=f.zone, to_zone=t.zone,
            from_name=str(f["name"]).strip(), to_name=str(t["name"]).strip(),
            kv_from=float(f.Vn), kv_to=float(t.Vn), is_line=float(f.Vn) == float(t.Vn),
            rating_mw=UNLIMITED_MW if unlimited else float(r.rating_A), unlimited=unlimited, kind=kind,
            lon_from=float(f.xcoord), lat_from=float(f.ycoord), lon_to=float(t.xcoord), lat_to=float(t.ycoord),
        ))
    tab = pd.DataFrame(rows)
    tab["interfaces"] = tab.name.map(_interface_membership(grid_dir)).fillna("")
    tab["corridor"] = tab.name.map(_corridor_membership(grid_dir)).fillna("")
    return tab


def _interface_membership(grid_dir):
    m = pd.read_csv(Path(grid_dir) / "interfaceflow_mapping.csv")
    out = {}
    for r in m.itertuples(index=False):
        out.setdefault(str(r.mapping).strip(), []).append(f"IF_{int(r.index)}({int(r.sign):+d})")
    return {k: ";".join(v) for k, v in out.items()}


def _corridor_membership(grid_dir):
    ext = pd.read_csv(Path(grid_dir) / "external_interconnects.csv")
    out = {}
    for r in ext.itertuples(index=False):
        if isinstance(r.border_branches, str) and r.border_branches.strip():
            for b in r.border_branches.split(","):
                out[b.strip()] = r.interface
    return out


def derated_lines(tab):
    """Lines whose own rating follows the weather: lines inside NY or on the border that have a finite rating.

    In sienna_ny's grid only three border lines qualify; lines inside NY have no rating (rating_A = 0) and are limited
    through the interfaces instead (see interface_members). Transformers, unlimited branches and lines between
    external buses keep their static rating.
    """
    keep = tab.is_line & ~tab.unlimited & tab.kind.isin(["intra-zone", "inter-zone", "border"])
    return tab[keep].copy()


def interface_members(grid_dir):
    """{"IF_<index>": [branch names]} for the internal NYISO interfaces, in interfaceflow_limits.csv order."""
    m = pd.read_csv(Path(grid_dir) / "interfaceflow_mapping.csv")
    lim = pd.read_csv(Path(grid_dir) / "interfaceflow_limits.csv")
    return {f"IF_{int(i)}": [str(b).strip() for b in m.loc[m["index"] == i, "mapping"]] for i in lim["index"]}
