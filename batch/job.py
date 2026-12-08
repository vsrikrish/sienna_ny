# /// script
# requires-python = ">=3.11"
# dependencies = ["pandas>=2.2", "xarray>=2024.1", "netCDF4>=1.7", "fsspec>=2024.2", "s3fs>=2024.2"]
# ///
"""Run one sienna_ny job from a batch manifest: stage its inputs, run the year, pack and store the results.

Usage: python batch/job.py --manifest <manifest.csv> [--index N] [--offset K] [--force]

The job is row N + K of the manifest (batch/manifest.py writes it). N defaults to SLURM_ARRAY_TASK_ID or
AWS_BATCH_JOB_ARRAY_INDEX, or 0 for a one-row manifest; the offset lets one manifest be split over several arrays.
The same script runs on Hopper, Spiedie, AWS Batch and a laptop. Environment variables describe the platform
(batch/sites/*.env sets them on SLURM and a laptop; batch/aws/stack.yaml and batch/aws/submit.sh on AWS):

  DATA_ROOT       where runs/ and time_series/ are: a local path or s3://bucket/prefix (default: the repository)
  RESULTS_ROOT    where results go: a local path or s3://... (required)
  CODE_ROOT       the sienna_ny code (src/, Project.toml); default the repository holding this script
  SCRATCH         node-local working space (default $TMPDIR or /tmp)
  JULIA_CMD       Julia command (default "julia"; e.g. "julia +1.12.6" with juliaup)
  SOLVER_DEFAULT  solver for jobs whose manifest solver is "site" (default "highs")
  SOLVER_THREADS  solver threads (default 1)
  PACK_FLOAT32    "1" to store PowerSimulations tables as float32 (default lossless float64)
  KEEP_WORK       "1" to keep the job's scratch folder (default: deleted at the end)
  SITE, IMAGE, CODE_VERSION   labels recorded in job.json

Steps:
  1. Copy runs/<run>/config/, runs/<run>/simulation.json, the fuel-price file and each series folder's *_<year>.csv
     to SCRATCH; later folders replace earlier files of the same name.
  2. Write simulation.json with the job's options, sim_years, solver and threads.
  3. Run src/FULL_SIMULATION.jl.
  4. Pack the results (batch/pack_results.py).
  5. Copy them to RESULTS_ROOT/<out>/ with job.json and log.txt.gz.
  6. Write DONE last, with the objective and unserved energy.

A job whose DONE exists is skipped unless --force, so a batch can be resubmitted whole after failures; --force deletes
the old DONE first. A failed job leaves FAILED instead: the last 40 log lines if the simulation failed, the Python
error if staging or packing failed, or "Terminated" if the scheduler stopped it with SIGTERM (time limit,
cancellation, Spot reclaim). A job killed outright, as for exceeding its memory, leaves neither, nor does it delete
its scratch folder.
"""
import argparse
import csv
import gzip
import json
import os
import platform
import shlex
import shutil
import signal
import subprocess
import sys
import time
from datetime import datetime, timezone
from pathlib import Path

import fsspec

sys.path.insert(0, str(Path(__file__).resolve().parent))
from pack_results import pack  # noqa: E402

HERE = Path(__file__).resolve().parent


class Terminated(Exception):
    """SIGTERM: SLURM at the time limit or on scancel, AWS Batch at its timeout or when Spot reclaims the instance."""


def _terminate(signum, frame):
    # Raising here lets the job write FAILED and delete its scratch folder in the seconds before SIGKILL
    # (SLURM's KillWait, 30 s by default); subprocess.run kills Julia on the way out.
    raise Terminated("the scheduler stopped the job (time limit, cancellation or Spot reclaim)")


def fs_root(url):
    fs, path = fsspec.core.url_to_fs(url)
    return fs, path.rstrip("/")


def read_manifest(url):
    with fsspec.open(url, "r") as f:
        return list(csv.DictReader(f))


def job_index(a, n_rows):
    if a.index is not None:
        i = a.index
    else:
        env = os.environ.get("SLURM_ARRAY_TASK_ID") or os.environ.get("AWS_BATCH_JOB_ARRAY_INDEX")
        if env is None and n_rows == 1:      # AWS Batch submits a one-job manifest as a plain job, not an array
            env = "0"
        if env is None:
            sys.exit("no --index, SLURM_ARRAY_TASK_ID or AWS_BATCH_JOB_ARRAY_INDEX")
        i = int(env)
    return i + a.offset


def stage(row, data_url, work):
    fs, data = fs_root(data_url)
    run, year = row["run"], int(row["year"])
    run_dir = work / "run"
    fs.get(f"{data}/runs/{run}/config/", str(run_dir / "config"), recursive=True)
    fs.get(f"{data}/runs/{run}/simulation.json", str(run_dir / "simulation.json"))
    config = json.loads((run_dir / "simulation.json").read_text())
    fuel = config["fuel_price_file"]
    (work / "project" / fuel).parent.mkdir(parents=True, exist_ok=True)
    fs.get(f"{data}/{fuel}", str(work / "project" / fuel))
    series = work / "series"
    series.mkdir()
    sources = {}
    for layer in json.loads(row["series"]):
        if not fs.isdir(f"{data}/{layer}"):
            raise FileNotFoundError(f"series folder {layer} is not under {data_url}")
        for path in fs.glob(f"{data}/{layer}/*_{year}.csv"):
            name = path.rsplit("/", 1)[-1]
            fs.get(path, str(series / name))
            sources[name] = layer
    needed = [f"load_{c}_{year}.csv" for c in ("baseline", "resstock", "comstock", "ev")] + \
             [f"{k}_{year}.csv" for k in ("wind", "solar", "hydro")]
    missing = [n for n in needed if n not in sources]
    if missing:
        raise FileNotFoundError(f"series files not found in {json.loads(row['series'])}: {missing}")
    return config, sources


def run_julia(row, config, work, code_root):
    year = int(row["year"])
    solver = row["solver"] if row["solver"] != "site" else os.environ.get("SOLVER_DEFAULT", "highs")
    threads = int(os.environ.get("SOLVER_THREADS", "1"))
    config = {**config, **json.loads(row["options"]), "sim_years": year, "solver": solver, "threads": threads}
    sim = work / "run" / "simulation.json"
    sim.write_text(json.dumps(config, indent=2))
    env = {**os.environ, "PROJECT_DIR": str(work / "project"), "RUN_NAME": row["run"], "RUN_DIR": str(work / "run"),
           "TIMESERIES_DIR": str(work / "series"), "OUTPUT_DIR": str(work / "output"),
           "CLIMATE_SCENARIO": row["climate"], "JULIA_PROJECT": str(code_root)}
    cmd = shlex.split(os.environ.get("JULIA_CMD", "julia")) + [str(code_root / "src" / "FULL_SIMULATION.jl"),
                                                               str(sim), str(year)]
    with open(work / "log.txt", "w") as log:
        code = subprocess.run(cmd, env=env, stdout=log, stderr=subprocess.STDOUT).returncode
    results = work / "output" / str(year) / f"{row['run']}_{year}" / "results"
    status = json.loads((results / "status.json").read_text()).get("run_status") \
        if (results / "status.json").exists() else None
    return code, status, results, solver, threads


def summary(results):
    """A few numbers for DONE and collect.py: objective, steps, unserved energy."""
    s = {}
    if (results / "timing.json").exists():
        t = json.loads((results / "timing.json").read_text())
        s.update(objective=t.get("objective_total"), steps=t.get("steps"),
                 execute_min=round(t.get("execute_seconds", 0) / 60, 1))
    if (results / "unserved_summary.csv").exists():
        with open(results / "unserved_summary.csv") as f:
            rows = list(csv.DictReader(f))
        s["unserved_mwh"] = {r["zone"]: round(float(r["unserved_mwh"]), 1) for r in rows if float(r["unserved_mwh"]) > 0}
    if (results / "optimizer_stats.csv").exists():
        with open(results / "optimizer_stats.csv") as f:
            st = [r.get("termination_status") for r in csv.DictReader(f)]
        s["steps_not_optimal"] = sum(x not in ("1", "OPTIMAL") for x in st)
    return s


def upload(local_dir, results_url, out):
    fs, root = fs_root(results_url)
    dest = f"{root}/{out}"
    fs.makedirs(dest, exist_ok=True)
    for p in sorted(Path(local_dir).iterdir()):
        fs.put_file(str(p), f"{dest}/{p.name}")
    return fs, dest


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--manifest", required=True, help="manifest CSV, local or s3://")
    ap.add_argument("--index", type=int, help="row number (default: the array task index)")
    ap.add_argument("--offset", type=int, default=0, help="added to the index (default 0)")
    ap.add_argument("--force", action="store_true", help="rerun even if the job's DONE exists")
    a = ap.parse_args(argv)

    rows = read_manifest(a.manifest)
    i = job_index(a, len(rows))
    if not 0 <= i < len(rows):
        sys.exit(f"index {i} is outside the manifest's {len(rows)} rows")
    row = rows[i]
    results_url = os.environ.get("RESULTS_ROOT") or sys.exit("RESULTS_ROOT is not set")
    data_url = os.environ.get("DATA_ROOT", str(HERE.parent))
    code_root = Path(os.environ.get("CODE_ROOT", str(HERE.parent)))
    fs, root = fs_root(results_url)
    dest = f"{root}/{row['out']}"
    print(f"job {i}: {row['run']} / {row['variant']} / {row['climate']} / {row['year']} -> {results_url}/{row['out']}")
    if fs.exists(f"{dest}/DONE"):
        if not a.force:
            print("  DONE exists; skipping (--force reruns it)")
            return 0
        fs.rm(f"{dest}/DONE")         # so that a forced rerun that fails is not counted as done

    signal.signal(signal.SIGTERM, _terminate)
    scratch = Path(os.environ.get("SCRATCH") or os.environ.get("TMPDIR") or "/tmp")
    work = scratch / f"sienna_{row['batch']}_{row['job']}_{os.getpid()}"
    work.mkdir(parents=True)
    started = time.time()
    info = dict(row, index=i, site=os.environ.get("SITE"), image=os.environ.get("IMAGE"),
                code_version=os.environ.get("CODE_VERSION"), host=platform.node(),
                started=datetime.now(timezone.utc).isoformat(timespec="seconds"))
    try:
        config, sources = stage(row, data_url, work)
        info["series_sources"] = sources
        code, status, results, solver, threads = run_julia(row, config, work, code_root)
        info.update(julia_exit=code, run_status=status, solver=solver, threads=threads)
        packed = work / "packed"
        if status == "SUCCESSFULLY_FINALIZED" and code == 0:
            info["pack"] = pack(results, packed, os.environ.get("PACK_FLOAT32") == "1")
            info["summary"] = summary(results)
        else:
            packed.mkdir()
        with open(work / "log.txt", "rb") as f, gzip.open(packed / "log.txt.gz", "wb") as g:
            shutil.copyfileobj(f, g)
        info["elapsed_min"] = round((time.time() - started) / 60, 1)
        (packed / "job.json").write_text(json.dumps(info, indent=2))
        fs, dest = upload(packed, results_url, row["out"])
        if status == "SUCCESSFULLY_FINALIZED" and code == 0:
            if fs.exists(f"{dest}/FAILED"):
                fs.rm(f"{dest}/FAILED")
            fs.pipe(f"{dest}/DONE", json.dumps(info.get("summary", {})).encode())
            print(f"  done in {info['elapsed_min']} min: {info.get('summary')}")
            return 0
        tail = (work / "log.txt").read_text(errors="replace").splitlines()[-40:]
        fs.pipe(f"{dest}/FAILED", "\n".join([f"julia exit {code}, run status {status}"] + tail).encode())
        print(f"  FAILED: julia exit {code}, run status {status}; last log lines:\n" + "\n".join(tail))
        return 1
    except Exception as e:
        fs.makedirs(dest, exist_ok=True)
        fs.pipe(f"{dest}/FAILED", f"{type(e).__name__}: {e}".encode())
        raise
    finally:
        if os.environ.get("KEEP_WORK") != "1":
            shutil.rmtree(work, ignore_errors=True)


if __name__ == "__main__":
    sys.exit(main())
