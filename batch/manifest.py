"""Expand a batch spec (TOML) into a manifest: one row per sienna_ny job (run x variant x climate x year).

Usage: python batch/manifest.py <spec.toml> [--out <manifest.csv>]

The manifest is what every platform's launcher reads; a job's row number is its array index (SLURM_ARRAY_TASK_ID or
AWS_BATCH_JOB_ARRAY_INDEX). Paths in it are relative to the data root (a checkout of this repository on a cluster, or
its copy on S3), so one manifest works on every platform.

Spec keys (batch/examples/genx_lc_htp.toml and solver_timing.toml show most of them):
  name       batch name; results go to <results root>/<name>/<run>/<variant>/<climate>/<year>/
  years      a list, or "first-last"
  climates   list of climate scenarios (default ["historical"]); {climate}, {run} and {year} in a series path are
             filled in for each job
  solver     "site" (the default: the site's SOLVER_DEFAULT, Gurobi in batch/sites/hopper.env and HiGHS in the other
             sites and on AWS), "gurobi" or "highs"
  series     time-series folders for every run, in order; a job copies each folder's *_<year>.csv files, later
             folders replacing earlier files of the same name (default ["time_series/{climate}"])
  options    simulation.json keys set for every job
  [[runs]]      name (runs/<name>/ holds config/ and simulation.json); optional series (replaces the batch's),
                options and solver
  [[variants]]  name; optional series_add (folders appended after the run's), options and solver. Without
                variants, each run has one variant, "base".
Options are merged in the order batch, run, variant, each overriding the one before; the solver follows the same order.
"""
import argparse
import csv
import json
import sys
import tomllib
from itertools import product
from pathlib import Path

COLUMNS = ["job", "batch", "run", "variant", "climate", "year", "solver", "series", "options", "out"]


def years_of(value):
    if isinstance(value, str):
        first, last = (int(x) for x in value.split("-"))
        return list(range(first, last + 1))
    return [int(y) for y in (value if isinstance(value, list) else [value])]


def expand(spec):
    name = spec["name"]
    years = years_of(spec["years"])
    climates = spec.get("climates", ["historical"])
    runs = spec.get("runs") or []
    if not runs:
        raise ValueError("the spec has no [[runs]]")
    variants = spec.get("variants") or [{"name": "base"}]
    names = [v["name"] for v in variants]
    if len(set(names)) != len(names):
        raise ValueError(f"variant names repeat: {names}")
    rows = []
    for run, variant, climate, year in product(runs, variants, climates, years):
        series = run.get("series", spec.get("series", ["time_series/{climate}"])) + variant.get("series_add", [])
        series = [s.format(climate=climate, run=run["name"], year=year) for s in series]
        options = {**spec.get("options", {}), **run.get("options", {}), **variant.get("options", {})}
        if "solver" in options:
            raise ValueError("set the solver with a solver key, not in options")
        solver = variant.get("solver", run.get("solver", spec.get("solver", "site")))
        if solver not in ("site", "gurobi", "highs"):
            raise ValueError(f'solver must be "site", "gurobi" or "highs", not {solver!r}')
        rows.append(dict(job=len(rows), batch=name, run=run["name"], variant=variant["name"], climate=climate,
                         year=year, solver=solver, series=json.dumps(series), options=json.dumps(options),
                         out=f"{name}/{run['name']}/{variant['name']}/{climate}/{year}"))
    return rows


def check_paths(rows, data_root):
    """Missing run folders and series folders under a local data root."""
    root = Path(data_root)
    missing = set()
    for r in rows:
        if not (root / "runs" / r["run"] / "simulation.json").exists():
            missing.add(f"runs/{r['run']}/simulation.json")
        for s in json.loads(r["series"]):
            if not (root / s).is_dir():
                missing.add(s)
    return sorted(missing)


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("spec")
    ap.add_argument("--out", help="manifest CSV (default: next to the spec, <spec>.csv)")
    ap.add_argument("--data-root", default=".", help="local data root to check paths against (default .)")
    a = ap.parse_args(argv)
    spec_path = Path(a.spec)
    rows = expand(tomllib.loads(spec_path.read_text()))
    out = Path(a.out) if a.out else spec_path.with_suffix(".csv")
    out.parent.mkdir(parents=True, exist_ok=True)
    with open(out, "w", newline="") as f:
        w = csv.DictWriter(f, fieldnames=COLUMNS)
        w.writeheader()
        w.writerows(rows)
    print(f"wrote {out}: {len(rows)} jobs (array indices 0-{len(rows) - 1})")
    missing = check_paths(rows, a.data_root)
    if missing:
        print("not found under the data root " + a.data_root + ":\n  " + "\n  ".join(missing), file=sys.stderr)


if __name__ == "__main__":
    main()
