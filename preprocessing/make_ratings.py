"""Write hourly weather-dependent transmission ratios for one year, for `"transmission_ratings": "dynamic"`.

Writes to --out-dir (normally the climate's time_series directory), for year label Y:
  interface_ratings_Y.csv   ratio (0-1) for each internal interface IF_1..IF_n: multiplies both of its limits;
  line_ratings_Y.csv        ratio (0-1) for each line that has its own rating (three border lines in sienna_ny);
  ratings_Y_branches.csv    per branch used: voltage, conductor class, weather cells, summary of its ratio;
  ratings_Y_summary.csv     per interface and rated line: minimum, 1st percentile, mean, hours below 0.9 / 0.8 / at 0.
Each CSV has a `datetime` column on sienna_ny's 2019 calendar. See preprocessing/ratings.py for the method.

Examples (from the repository root):
  # TGW, historical 1983 (<TGW directory> holds one folder per experiment)
  python -m preprocessing.make_ratings --grid runs/test_run/config/grid --out-dir time_series/historical \\
      --source tgw --source-arg root=<TGW directory> \\
      --source-arg scenario_years=historical_1980_2019 --year 1983
  # TGW rcp85cooler: weather year 2023 is the warmed 1983; write it under the run's year label
  python -m preprocessing.make_ratings ... --source-arg scenario_years=rcp85cooler_2020_2059 --year 2023 --label 1983
  # all ratios 1: static limits through the dynamic code path (plumbing check)
  python -m preprocessing.make_ratings --grid runs/test_run/config/grid --out-dir time_series/historical \\
      --constant 1 --label 1983
"""
import argparse
import time
from pathlib import Path

import numpy as np
import pandas as pd

from . import grid, ratings
from .weather import get_source


def build(grid_dir, out_dir, label, source=None, source_args=None, year=None, k=3, min_wind=0.0, conductors=None,
          constant=None):
    t0 = time.time()
    tab = grid.branch_table(grid_dir)
    by_name = tab.set_index("name")
    members = grid.interface_members(grid_dir)
    rated = grid.derated_lines(tab)
    needed = sorted(set(sum(members.values(), [])) | set(rated.name), key=list(tab.name).index)
    branches = by_name.loc[needed].reset_index()
    table = ratings.conductor_table(conductors or ratings.default_conductor_path(grid_dir))
    out_dir = Path(out_dir)
    out_dir.mkdir(parents=True, exist_ok=True)
    stamps = pd.date_range("2019-01-01", "2019-12-31 23:00", freq="h", name="datetime")

    if constant is not None:
        br = pd.DataFrame(float(constant), index=stamps, columns=branches.name)
        cells_info = {}
    else:
        src = get_source(source, **(source_args or {}))
        lat, lon = src.grid()
        pad = 0.5                                   # only cells near the branches, to keep the search small
        box = ((lat >= branches[["lat_from", "lat_to"]].min().min() - pad)
               & (lat <= branches[["lat_from", "lat_to"]].max().max() + pad)
               & (lon >= branches[["lon_from", "lon_to"]].min().min() - pad)
               & (lon <= branches[["lon_from", "lon_to"]].max().max() + pad))
        sub = np.flatnonzero(box)
        cells = sub[ratings.nearest_cells(branches, lat[sub], lon[sub], k=k)]
        weather = src.read(year, np.unique(cells))
        br = ratings.to_sienna_index(ratings.branch_ratios(branches, cells, weather, table, min_wind))
        cells_info = {n: ";".join(f"{int(c)}({lat[c]:.3f},{lon[c]:.3f})" for c in row)
                      for n, row in zip(branches.name, cells)}

    if constant is not None:
        iface = pd.DataFrame(float(constant), index=stamps, columns=list(members))
        used = pd.DataFrame([dict(interface=i, branch=b) for i, bs in members.items() for b in bs])
    else:
        iface, used = ratings.interface_ratios(br, by_name, members, table)
    line = br[list(rated.name)].clip(upper=1.0) if len(rated) else pd.DataFrame(index=br.index)
    for df in (iface, line):
        df.index.name = "datetime"
    iface.clip(0.0, 1.0).to_csv(out_dir / f"interface_ratings_{label}.csv", float_format="%.5f")
    line.clip(0.0, 1.0).to_csv(out_dir / f"line_ratings_{label}.csv", float_format="%.5f")

    info = branches.set_index("name")[["from_zone", "to_zone", "kind", "is_line", "kv_from", "kv_to", "rating_mw"]]
    info["rated_kv"] = [ratings.branch_kv(r) for r in branches.itertuples(index=False)]
    cond = [ratings.conductor_for(v, table, strict=False) for v in info.rated_kv]
    info["conductor_kv"] = [c["kv"] if c else np.nan for c in cond]
    info["interfaces"] = branches.set_index("name").interfaces
    info["own_rating_derated"] = info.index.isin(rated.name)
    info["cells"] = info.index.map(cells_info)
    info = info.join(ratings.summarise(br).add_prefix("ratio_"))
    info.rename_axis("branch").to_csv(out_dir / f"ratings_{label}_branches.csv")
    summ = pd.concat([ratings.summarise(iface).assign(kind="interface"), ratings.summarise(line).assign(kind="line")])
    summ.rename_axis("name").to_csv(out_dir / f"ratings_{label}_summary.csv")

    skipped = sorted(set(info.index[info.conductor_kv.isna()]))
    print(f"wrote {out_dir}/interface_ratings_{label}.csv ({iface.shape[1]} interfaces) and line_ratings_{label}.csv "
          f"({line.shape[1]} lines) in {time.time() - t0:.0f} s; lowest interface ratio {iface.min().min():.3f}")
    if skipped:
        print(f"  no conductor model, left out of the interface sums: {', '.join(skipped)}")
    return iface, line, info


def _kv(pairs):
    out = {}
    for p in pairs or []:
        key, eq, value = p.partition("=")
        if not eq:
            raise SystemExit(f"--source-arg expects KEY=VALUE, got {p!r}")
        out[key] = value
    return out


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--grid", required=True, help="the run's config/grid directory")
    ap.add_argument("--out-dir", required=True, help="where to write, normally time_series/<climate>")
    ap.add_argument("--label", help="year label in the file names (default: --year)")
    ap.add_argument("--source", help="weather product (tgw)")
    ap.add_argument("--source-arg", action="append", metavar="KEY=VALUE", help="argument for the weather product")
    ap.add_argument("--year", type=int, help="year in the weather product's files")
    ap.add_argument("--k", type=int, default=3, help="weather cells per branch (default 3, as in the MATLAB code)")
    ap.add_argument("--min-wind", type=float, default=0.0, help="floor on wind speed, m/s (default 0)")
    ap.add_argument("--conductors", help="conductor table (default: the run's, else preprocessing/data)")
    ap.add_argument("--constant", type=float, help="write this ratio everywhere instead of reading weather")
    a = ap.parse_args(argv)
    if a.constant is None and (a.source is None or a.year is None):
        ap.error("give --source and --year, or --constant")
    label = a.label or a.year
    if label is None:
        ap.error("give --label with --constant")
    build(a.grid, a.out_dir, label, a.source, _kv(a.source_arg), a.year, a.k, a.min_wind, a.conductors, a.constant)


if __name__ == "__main__":
    main()
