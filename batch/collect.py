# /// script
# requires-python = ">=3.11"
# dependencies = ["fsspec>=2024.2", "s3fs>=2024.2"]
# ///
"""Status of a batch: which jobs are done, failed or missing, and a table of their summaries.

Usage: python batch/collect.py --manifest <manifest.csv> --results <RESULTS_ROOT> [--table <out.csv>]

Prints the counts, the first error line of each failed job (the first 20), and the indices to resubmit, for
batch/slurm/submit.sh <site> <manifest> --array=<ranges>. Run it after the batch has finished: jobs still running
count as not finished. With --table, writes one row per finished job (objective, steps, unserved energy by zone,
minutes).
"""
import argparse
import csv
import json

import fsspec


def ranges(indices):
    out, start, prev = [], None, None
    for i in sorted(indices):
        if start is None:
            start = prev = i
        elif i == prev + 1:
            prev = i
        else:
            out.append(f"{start}-{prev}" if prev > start else str(start))
            start = prev = i
    if start is not None:
        out.append(f"{start}-{prev}" if prev > start else str(start))
    return ",".join(out)


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--manifest", required=True)
    ap.add_argument("--results", required=True, help="RESULTS_ROOT, local or s3://")
    ap.add_argument("--table", help="write a CSV of the finished jobs' summaries")
    a = ap.parse_args(argv)
    with fsspec.open(a.manifest, "r") as f:
        rows = list(csv.DictReader(f))
    fs, root = fsspec.core.url_to_fs(a.results)
    root = root.rstrip("/")
    done, failed, missing, table = [], [], [], []
    for i, r in enumerate(rows):
        d = f"{root}/{r['out']}"
        if fs.exists(f"{d}/DONE"):
            done.append(i)
            s = json.loads(fs.cat(f"{d}/DONE") or b"{}")
            table.append(dict(index=i, run=r["run"], variant=r["variant"], climate=r["climate"], year=r["year"],
                              objective=s.get("objective"), steps=s.get("steps"),
                              steps_not_optimal=s.get("steps_not_optimal"), execute_min=s.get("execute_min"),
                              unserved_mwh=sum(s.get("unserved_mwh", {}).values()),
                              unserved_by_zone=json.dumps(s.get("unserved_mwh", {}))))
        elif fs.exists(f"{d}/FAILED"):
            failed.append((i, fs.cat(f"{d}/FAILED").decode(errors="replace").splitlines()[:1]))
        else:
            missing.append(i)
    print(f"{len(rows)} jobs: {len(done)} done, {len(failed)} failed, {len(missing)} not finished or not started")
    for i, msg in failed[:20]:
        print(f"  failed {i} ({rows[i]['out']}): {msg[0] if msg else ''}")
    redo = [i for i, _ in failed] + missing
    if redo:
        print(f"resubmit: --array={ranges(redo)}")
    if a.table and table:
        with open(a.table, "w", newline="") as f:
            w = csv.DictWriter(f, fieldnames=list(table[0]))
            w.writeheader()
            w.writerows(table)
        print(f"wrote {a.table}: {len(table)} finished jobs")


if __name__ == "__main__":
    main()
