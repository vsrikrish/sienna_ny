# /// script
# requires-python = ">=3.11"
# dependencies = ["pandas>=2.2", "xarray>=2024.1", "netCDF4>=1.7"]
# ///
"""Pack a sienna_ny results folder for storage: PowerSimulations' tables into one NetCDF file, the rest kept as CSV.

Usage: python batch/pack_results.py <results dir> <out dir> [--float32] [--gzip-over-mb 5]

PowerSimulations writes each variable, parameter and expression as a long CSV (DateTime, name, value): 738 MB of the
791 MB that a full year of a 2040 portfolio (about 240 generating and storage units) wrote. Each becomes one variable
of results.nc with dimensions (time, <variable>_component), stored losslessly with zlib and the shuffle filter; the
year's 738 MB of tables pack into 37 MB. --float32 keeps about 7 significant digits and halves the file again
(18 MB). The variable's name is the CSV's stem with characters other than letters, digits and underscores replaced by
"_"; the original file name is in its "source_file" attribute.

Every other file (sienna_ny's own outputs, optimizer_stats.csv, timing.json, status.json) is copied as it is, and CSVs
larger than --gzip-over-mb are gzipped (pandas reads .csv.gz directly). Subfolders are skipped.

Read back with xarray:
    ds = xarray.open_dataset("results.nc")
    ds["ActivePowerVariable__ThermalStandard_UC"].to_pandas()      # time x component
"""
import argparse
import gzip
import re
import shutil
from pathlib import Path

import numpy as np
import pandas as pd
import xarray as xr

LONG_HEADER = "DateTime,name,value"


def is_psi_table(path):
    with open(path) as f:
        return f.readline().strip() == LONG_HEADER


def var_name(stem):
    return re.sub(r"[^A-Za-z0-9_]", "_", stem)


def wide(path):
    df = pd.read_csv(path)
    w = df.pivot(index="DateTime", columns="name", values="value")      # raises if a (time, name) pair repeats
    w.index = pd.to_datetime(w.index)
    return w.sort_index()


def pack(results, out, float32=False, gzip_over_mb=5.0):
    results, out = Path(results), Path(out)
    out.mkdir(parents=True, exist_ok=True)
    data, encoding, raw_bytes, kept = {}, {}, 0, []
    for path in sorted(results.iterdir()):
        if path.suffix == ".csv" and is_psi_table(path):
            w = wide(path)
            name = var_name(path.stem)
            if name in data:
                raise ValueError(f"two tables map to the variable name {name}")
            comp = f"{name}_component"
            values = w.to_numpy(dtype=np.float32 if float32 else np.float64)
            data[name] = xr.Variable(("time", comp), values, attrs={"source_file": path.name})
            data[comp] = xr.Variable((comp,), w.columns.astype(str).to_numpy())
            data.setdefault("time", xr.Variable(("time",), w.index.to_numpy()))
            if len(data["time"]) != len(w.index) or not (data["time"].values == w.index.to_numpy()).all():
                raise ValueError(f"{path.name} has different hours from the other tables")
            encoding[name] = dict(zlib=True, complevel=4, shuffle=True)
            raw_bytes += path.stat().st_size
        elif path.is_file():
            size_mb = path.stat().st_size / 1e6
            if path.suffix == ".csv" and size_mb > gzip_over_mb:
                with open(path, "rb") as f, gzip.open(out / (path.name + ".gz"), "wb", compresslevel=6) as g:
                    shutil.copyfileobj(f, g)
            else:
                shutil.copy2(path, out / path.name)
            kept.append(path.name)
    nc = out / "results.nc"
    if data:
        ds = xr.Dataset({k: v for k, v in data.items() if k != "time"}, coords={"time": data["time"]})
        ds.attrs["float_storage"] = "float32" if float32 else "float64 (lossless)"
        ds.to_netcdf(nc, engine="netcdf4", encoding=encoding)
    packed = nc.stat().st_size if data else 0
    return dict(tables=sum(1 for k in data if not k.endswith("_component") and k != "time"),
                table_csv_mb=raw_bytes / 1e6, netcdf_mb=packed / 1e6, other_files=len(kept))


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("results")
    ap.add_argument("out")
    ap.add_argument("--float32", action="store_true", help="store PowerSimulations tables as float32")
    ap.add_argument("--gzip-over-mb", type=float, default=5.0, help="gzip other CSVs larger than this (default 5)")
    a = ap.parse_args(argv)
    s = pack(a.results, a.out, a.float32, a.gzip_over_mb)
    print(f"{s['tables']} PowerSimulations tables, {s['table_csv_mb']:.0f} MB of CSV -> results.nc "
          f"{s['netcdf_mb']:.1f} MB; {s['other_files']} other files copied")


if __name__ == "__main__":
    main()
