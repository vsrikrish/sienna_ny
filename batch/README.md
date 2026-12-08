# Batch runs on Hopper, Spiedie and AWS

A batch is a set of sienna_ny jobs. Each job is one combination of run, variant, climate scenario and weather year,
and makes one call to `src/FULL_SIMULATION.jl`. The same container image and the same job script run on all three
platforms; only the launcher differs.

| step | file | what it does |
|---|---|---|
| spec | `examples/*.toml` | runs, variants (option or series changes, solver), climates, years |
| manifest | `manifest.py` | expands a spec into one CSV row per job; the row number is the array index |
| job | `job.py` | stages one job's inputs to node-local scratch, runs the year, packs and stores the results |
| pack | `pack_results.py` | PowerSimulations' tables into one NetCDF file; sienna_ny's own outputs stay CSV |
| status | `collect.py` | done, failed and missing jobs, the indices to resubmit, a table of summaries |
| image | `Dockerfile`, `.github/workflows/batch-image.yml` | Julia 1.12.6 with the Manifest precompiled, plus Python |
| SLURM | `slurm/submit.sh`, `slurm/job.sbatch`, `sites/*.env` | array jobs on Hopper or Spiedie |
| AWS | `aws/stack.yaml`, `aws/submit.sh` | AWS Batch on Spot instances, S3 for inputs and results |

## Spec and manifest

```
python batch/manifest.py batch/examples/test_run.toml        # writes batch/examples/test_run.csv
```

`manifest.py`'s docstring lists the spec keys. Each job reads `runs/<run>/config/`, `runs/<run>/simulation.json`, the
fuel-price file that simulation.json names, and the `*_<year>.csv` files of its series folders (later folders replace
earlier files of the same name), so a variant can swap one input, such as `tie_limits_<year>.csv`, by adding a
folder. Paths are relative to the data root: a checkout of this repository on a cluster, its copy on S3, or another
repository that holds its own `runs/` and series folders (set `DATA_ROOT` to that repository and, on a site that runs
jobs without the container, `CODE_ROOT` to a checkout of this one). Series folders that are not in git have to be made
on the cluster or copied there.

## Results

Each job writes to `<RESULTS_ROOT>/<batch>/<run>/<variant>/<climate>/<year>/`:

- `results.nc`: every PowerSimulations table (variables, parameters, expressions) as a (time × component) array,
  zlib-compressed and lossless. A full year of a 2040 portfolio (about 240 generating and storage units) packed 738 MB of
  CSV into a 37 MB file that read back exactly. `PACK_FLOAT32=1` keeps about 7 significant digits and halves it again.
- sienna_ny's own outputs as CSV (`unserved_*`, `ties`, `interfaces`, `curtailment_*`, `co2_*`, `zone_flows`, ...),
  gzipped above 5 MB, with `optimizer_stats.csv`, `timing.json` and `status.json`: 16 MB for the same year.
- `job.json` (the manifest row, site, host, solver, image, where each series file came from, timings) and
  `log.txt.gz`.
- either `DONE` (written last, with the objective and unserved energy) or `FAILED`: the last 40 log lines when the
  simulation fails, the Python error when staging or packing fails, or `Terminated` when the scheduler stops the job
  (time limit, `scancel`, Spot reclaim). A job killed outright for exceeding its memory leaves neither, and
  `collect.py` counts it as not finished; its scratch folder also stays in the node's `/tmp`.

```python
import xarray as xr
ds = xr.open_dataset("results.nc")
ds["ActivePowerVariable__ThermalStandard_UC"].to_pandas()        # time x component
```

A job whose `DONE` exists is skipped, so after failures you can resubmit the whole manifest, or, once the batch has
finished, only the indices `collect.py` prints:

```
python batch/collect.py --manifest <manifest.csv> --results <RESULTS_ROOT> --table summary.csv
```

## Solver

`solver = "site"` uses the site's `SOLVER_DEFAULT`: Gurobi in `sites/hopper.env`, HiGHS in the other sites and in
the AWS job definition. A spec, run or variant can set `"highs"` or `"gurobi"` instead.

- Hopper's `gurobi/13.0.0` module points to CAC's token server, which allows 4,096 Gurobi sessions at once, so the
  license does not limit a batch there; the throttle and the fair-use rule do. The image's Gurobi is 13.0.2, the same
  major version.
- Spiedie: no Gurobi license is assumed.
- AWS: Gurobi's free academic WLS license allows two sessions at once, which rules it out for large arrays.

HiGHS needs no license, so a HiGHS batch can run as many jobs at once as THROTTLE and the fair-use limit allow.
`examples/solver_timing.toml` runs one year with each solver to compare their run times.

## The image

`.github/workflows/batch-image.yml` builds the image when a `batch-image-*` tag is pushed or when run by hand from the
Actions tab, and pushes `ghcr.io/vsrikrish/sienna_ny-batch:<commit>` and `:latest`. Make the package public in its
GitHub settings so the clusters and AWS can pull it without credentials. On a cluster, convert it once:

```
module load singularity/3.7.1        # Hopper. On Spiedie use apptainer in place of singularity; confirm the module with module avail apptainer
singularity build ~/containers/sienna_ny-batch.sif docker://ghcr.io/vsrikrish/sienna_ny-batch:<commit>
```

## Hopper and Spiedie

`sites/hopper.env` and `sites/spiedie.env` hold the partition, CPUs and memory per job, the throttle, the image and
the data, results and log folders (Spiedie's partition is not yet filled in). From the data root:

```
batch/slurm/submit.sh hopper batch/examples/test_run.csv
batch/slurm/submit.sh hopper batch/examples/test_run.csv --array=1      # one job again
```

On Hopper a job asks for 2 CPUs (one physical core; SLURM counts each core as two CPUs), 6 GB and 8 hours; a full
year peaks at about 3.5 GB. A 192 GB Xeon node holds about 30 such jobs, so THROTTLE = 30 is about one node. Tell the
other groups before using more than 5 nodes (THROTTLE = 150).

Jobs work in the node's `/tmp`, a local disk with about 500 GB free, using about 0.8 GB each, and copy about 53 MB
back to the NFS home at the end. On a laptop, without the image, a
one-day job took 6.6 minutes, 1.2 of them in the simulation step; the rest (loading packages, compiling, building the
model, packing) is overhead that every job repeats.

To run without the image, set `CONTAINER_RUNTIME=none` in the environment or in the site file; jobs then use your own
Julia 1.12 (from juliaup) and uv on the cluster.

## AWS

`aws/stack.yaml` (not yet deployed) creates a Spot compute environment that scales to zero (AMD m7a and r7a
instances, where a vCPU is a physical core), a queue and a job definition (1 vCPU and 6 GB per job, retried when Spot
reclaims an instance). A retried job starts its year again from the beginning. A full year took 74 minutes on a
laptop, and AWS advises against Spot for jobs of an hour or more; if reclaims are frequent, deploy with
`Pricing=EC2` (on-demand). Copy the inputs to the bucket, then submit:

```
aws s3 sync runs/ s3://<bucket>/data/runs/ --exclude "*/output/*"
aws s3 sync time_series/ s3://<bucket>/data/time_series/
batch/aws/submit.sh batch/examples/test_run.csv s3://<bucket>
python batch/collect.py --manifest batch/examples/test_run.csv --results s3://<bucket>/results
```

## On a laptop

To run one job on a laptop without a container (needs uv and juliaup's Julia 1.12), use `sites/local.env`:

```
SITE_NAME=local BATCH_DIR=$PWD/batch MANIFEST=<manifest.csv> SLURM_ARRAY_TASK_ID=0 bash batch/slurm/job.sbatch
```
