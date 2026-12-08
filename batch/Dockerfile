# The sienna_ny batch image: Julia 1.12.6 with this repository's Manifest instantiated and precompiled, and Python
# for batch/job.py. AWS Batch runs it directly; Hopper and Spiedie run it through Singularity or Apptainer.
#
# Build from the repository root (the GitHub workflow .github/workflows/batch-image.yml does this and pushes to
# ghcr.io):
#   docker build -f batch/Dockerfile --build-arg CODE_VERSION=$(git rev-parse HEAD) -t sienna_ny-batch .
# On a cluster, convert it once (Singularity/Apptainer, no root needed):
#   singularity build ~/containers/sienna_ny-batch.sif docker://ghcr.io/vsrikrish/sienna_ny-batch:<tag>
FROM julia:1.12.6-bookworm

ARG CODE_VERSION=unknown
# JULIA_CPU_TARGET compiles package images for a generic x86-64 CPU with extra Haswell (AVX2) and Skylake-AVX512 code
# paths, so that one image should load without recompiling on Hopper's Xeon Gold 5218R and EPYC 9454 nodes, Spiedie
# and AWS (untested until the image is built).
ENV CODE_VERSION=$CODE_VERSION \
    JULIA_CPU_TARGET="generic;haswell,clone_all;skylake-avx512,clone_all" \
    JULIA_PROJECT=/opt/sienna_ny \
    JULIA_DEPOT_PATH=/opt/julia-depot

RUN apt-get update \
    && apt-get install -y --no-install-recommends python3 python3-venv ca-certificates \
    && rm -rf /var/lib/apt/lists/*
RUN python3 -m venv /opt/venv \
    && /opt/venv/bin/pip install --no-cache-dir \
        "pandas>=2.2" "xarray>=2024.1" "netCDF4>=1.7" "fsspec>=2024.2" "s3fs>=2024.2"

WORKDIR /opt/sienna_ny
COPY Project.toml Manifest.toml ./
RUN julia -e 'using Pkg; Pkg.instantiate(); Pkg.precompile(); using HiGHS, Gurobi'
COPY src ./src
COPY batch ./batch
RUN chmod -R a+rX /opt/julia-depot /opt/sienna_ny /opt/venv

# At run time a writable depot comes first (logs, anything recompiled); the precompiled one stays read-only below it.
# Gurobi needs a license at run time: on Hopper, the license file that GRB_LICENSE_FILE names, bound into the
# container by batch/slurm/job.sbatch.
ENV JULIA_DEPOT_PATH=/tmp/julia-depot:/opt/julia-depot \
    PATH=/opt/venv/bin:$PATH \
    CODE_ROOT=/opt/sienna_ny \
    SCRATCH=/tmp \
    IMAGE=sienna_ny-batch:$CODE_VERSION
CMD ["python3", "/opt/sienna_ny/batch/job.py", "--help"]
