<#
.SYNOPSIS
    Parse and simulate years in parallel, one year per Julia process.
    Windows/PowerShell port of run_simulation_parallel.sh (replaces GNU parallel).
.EXAMPLE
    # 8 jobs, 2 Gurobi threads each -- the measured optimum here, all by default
    .\run_simulation_parallel.ps1

    # override the job count; Gurobi threads follow automatically
    .\run_simulation_parallel.ps1 -Jobs 12

    # a different run, and a hand-picked thread count
    .\run_simulation_parallel.ps1 -Config runs\other_run\simulation.json -Jobs 6 -GurobiThreads 2
.NOTES
    Each year's stdout/stderr goes to <OUTPUT_DIR>\logs\year_<YEAR>.log because
    interleaving several solvers on one console is unreadable. A large .err.log is
    normal: Julia sends @info/@warn and the progress bar to stderr.

    Measured throughput on the 12-physical-core Xeon w5-3425 (solves/min, all jobs
    combined; higher is better). Threads is Gurobi's per-solve thread count:

        Jobs=1  Threads=2    23.0    1.00x
        Jobs=4  Threads=0    78.0    3.39x   <- old default, Gurobi grabbing all cores
        Jobs=4  Threads=2    82.0    3.57x
        Jobs=8  Threads=0   109.7    4.77x
        Jobs=8  Threads=2   142.5    6.20x   <- default
        Jobs=12 Threads=2   158.7    6.90x

    Capping Threads matters more the more jobs there are (+5% at 4 jobs, +30% at 8),
    because these models solve at the root with concurrent primal/dual simplex, where
    only ~2 threads do useful work -- the rest just contend. Past 8 jobs the gain is
    small (+11%) for 50% more memory and the whole machine, so 8 is the default.
#>
[CmdletBinding()]
param(
    [string]$Config = "",
    [int]$Jobs = 8,        # measured optimum on the 12-core Xeon; see .NOTES
    [int]$JuliaThreads = 1,
    [int]$GurobiThreads = 0   # 0 = derive from -Jobs and the physical core count
)

$ErrorActionPreference = "Stop"

$PROJECT_DIR = $PSScriptRoot
if (-not $PROJECT_DIR) { $PROJECT_DIR = (Get-Location).Path }

function Read-EnvFile {
    param([string]$Path, [hashtable]$Vars)

    if (-not (Test-Path -LiteralPath $Path)) {
        throw "config.env not found at: $Path"
    }

    foreach ($line in (Get-Content -LiteralPath $Path)) {
        $t = $line.Trim()
        if ($t -eq '' -or $t.StartsWith('#')) { continue }

        if ($t -match '^\s*(?:export\s+)?([A-Za-z_][A-Za-z0-9_]*)\s*=\s*(.*)$') {
            $name = $Matches[1]
            $val  = $Matches[2].Trim()

            if ($val.Length -ge 2) {
                $first = $val.Substring(0,1); $last = $val.Substring($val.Length-1,1)
                if (($first -eq '"' -and $last -eq '"') -or ($first -eq "'" -and $last -eq "'")) {
                    $val = $val.Substring(1, $val.Length - 2)
                }
            }

            $val = [regex]::Replace($val, '\$\{?([A-Za-z_][A-Za-z0-9_]*)\}?', {
                param($m)
                $k = $m.Groups[1].Value
                if ($Vars.ContainsKey($k)) { $Vars[$k] } else { '' }
            })

            $Vars[$name] = $val

            # bash `export` puts these in the environment; Julia reads them
            # via ENV["..."], so we must do the same. Start-Process inherits
            # the current process environment, so child julia.exe sees them.
            Set-Item -Path "Env:$name" -Value $val
        }
    }
}

$Cfg = @{ PROJECT_DIR = $PROJECT_DIR }
$env:PROJECT_DIR = $PROJECT_DIR
Read-EnvFile -Path (Join-Path $PROJECT_DIR "config.env") -Vars $Cfg

# FULL_SIMULATION.jl reads all of these via ENV["..."]
$RequiredEnv = @('PROJECT_DIR','RUN_NAME','CLIMATE_SCENARIO',
                 'TIMESERIES_DIR','SRC_DIR','RUN_DIR','OUTPUT_DIR')
foreach ($k in $RequiredEnv) {
    $v = [Environment]::GetEnvironmentVariable($k)
    if ([string]::IsNullOrWhiteSpace($v)) {
        throw "Required variable $k is not set (check config.env)"
    }
}

if ([string]::IsNullOrWhiteSpace($Config)) {
    $Config = Join-Path $Cfg['RUN_DIR'] "simulation.json"
}
if (-not (Test-Path -LiteralPath $Config)) {
    throw "Simulation config not found: $Config"
}
$Config = (Resolve-Path -LiteralPath $Config).Path

$Script = Join-Path $Cfg['SRC_DIR'] "FULL_SIMULATION.jl"
if (-not (Test-Path -LiteralPath $Script)) {
    throw "Julia entry point not found: $Script"
}

$julia = Get-Command julia -ErrorAction SilentlyContinue
if (-not $julia) { throw "julia was not found on PATH." }
$juliaExe = $julia.Source

$env:JULIA_PROJECT = $PROJECT_DIR
$env:JULIA_NUM_THREADS = "$JuliaThreads"   # parallelism is at the process level

# Gurobi defaults to one thread per core, so N concurrent years ask for N x cores threads.
# Give each job a share of the physical cores instead, floored at 2 and capped at 4: these
# models solve at the root with concurrent primal/dual simplex, so only ~2 threads do useful
# work and extra ones only contend -- Threads=2 measured faster than Gurobi's default even
# with a single job. FULL_SIMULATION.jl reads this as the Gurobi "Threads" attribute.
if ($GurobiThreads -le 0) {
    $physicalCores = (Get-CimInstance Win32_Processor | Measure-Object NumberOfCores -Sum).Sum
    $share = [Math]::Floor($physicalCores / $Jobs)
    $GurobiThreads = [Math]::Min(4, [Math]::Max(2, $share))
}
$env:GUROBI_THREADS = "$GurobiThreads"

$json = Get-Content -Raw -LiteralPath $Config | ConvertFrom-Json
$sy   = $json.sim_years

if ($null -eq $sy) {
    throw "sim_years missing from $Config"
} elseif ($sy -is [System.Array]) {
    $YEARS = @($sy)
} elseif ($sy -is [System.Management.Automation.PSCustomObject]) {
    $YEARS = @([int]$sy.start .. [int]$sy.end)
} else {
    $YEARS = @($sy)
}

$LogDir = Join-Path $Cfg['OUTPUT_DIR'] "logs"
New-Item -ItemType Directory -Force -Path $LogDir | Out-Null

Write-Host "Run name:         $($Cfg['RUN_NAME'])"
Write-Host "Simulation years: $($YEARS -join ' ')"
Write-Host "Parallel jobs:    $Jobs"
Write-Host "Gurobi threads:   $GurobiThreads (per job)"
Write-Host "Logs:             $LogDir"
Write-Host ""

# --- Launch with a throttle -------------------------------------------------
$all = New-Object System.Collections.ArrayList

foreach ($YEAR in $YEARS) {

    # wait for a free slot
    while (@($all | Where-Object { -not $_.Proc.HasExited }).Count -ge $Jobs) {
        Start-Sleep -Seconds 2
    }

    $outLog = Join-Path $LogDir "year_$YEAR.log"
    $errLog = Join-Path $LogDir "year_$YEAR.err.log"

    Write-Host ("=== Year {0} started  ({1:HH:mm:ss}) ===" -f $YEAR, (Get-Date))

    $p = Start-Process -FilePath $juliaExe `
                       -ArgumentList @("`"$Script`"", "`"$Config`"", "$YEAR") `
                       -NoNewWindow -PassThru `
                       -RedirectStandardOutput $outLog `
                       -RedirectStandardError  $errLog

    # Touching .Handle caches the process handle in the Process object. Without this,
    # .NET releases the handle once the process ends and .ExitCode reads back as $null,
    # which made every year report "FAILED (exit )" even after a clean run.
    $null = $p.Handle

    [void]$all.Add([pscustomobject]@{ Year = $YEAR; Proc = $p })
}

Write-Host ""
Write-Host "All years launched; waiting for completion..."
foreach ($job in $all) { $job.Proc.WaitForExit() }

# --- Report -----------------------------------------------------------------
# Note: a large year_<YEAR>.err.log is normal, not a sign of failure. Julia sends @info /
# @warn and the simulation progress bar to stderr, so that file holds ordinary output.
Write-Host ""
$failed  = @()
$unknown = @()
foreach ($job in $all) {
    $code = $job.Proc.ExitCode
    if ($null -eq $code) {
        Write-Host "Year $($job.Year): exit code unavailable -- check $LogDir\year_$($job.Year).err.log"
        $unknown += $job.Year
    } elseif ($code -eq 0) {
        Write-Host "Year $($job.Year): OK"
    } else {
        Write-Host "Year $($job.Year): FAILED (exit $code) -- see $LogDir\year_$($job.Year).err.log"
        $failed += $job.Year
    }
}

if ($unknown.Count -gt 0) {
    Write-Host ""
    Write-Host "Could not read an exit code for: $($unknown -join ', ')"
}

if ($failed.Count -gt 0) {
    Write-Host ""
    throw "Failed years: $($failed -join ', ')"
}

Write-Host ""
Write-Host "=== All years complete ==="
