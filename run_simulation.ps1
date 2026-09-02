<#
.SYNOPSIS
    Parse and simulate each year sequentially. Windows/PowerShell port of run_simulation.sh
.EXAMPLE
    .\run_simulation.ps1
    .\run_simulation.ps1 -Config runs\other_run\simulation.json
#>
[CmdletBinding()]
param(
    [string]$Config = ""
)

$ErrorActionPreference = "Stop"

# --- PROJECT_DIR = directory containing this script -------------------------
$PROJECT_DIR = $PSScriptRoot
if (-not $PROJECT_DIR) { $PROJECT_DIR = (Get-Location).Path }

# --- Parse config.env -------------------------------------------------------
function Read-EnvFile {
    param([string]$Path, [hashtable]$Vars)

    if (-not (Test-Path -LiteralPath $Path)) {
        throw "config.env not found at: $Path"
    }

    foreach ($line in (Get-Content -LiteralPath $Path)) {
        $t = $line.Trim()                       # .Trim() also strips stray CR
        if ($t -eq '' -or $t.StartsWith('#')) { continue }

        if ($t -match '^\s*(?:export\s+)?([A-Za-z_][A-Za-z0-9_]*)\s*=\s*(.*)$') {
            $name = $Matches[1]
            $val  = $Matches[2].Trim()

            # strip one layer of surrounding quotes
            if ($val.Length -ge 2) {
                $first = $val.Substring(0,1); $last = $val.Substring($val.Length-1,1)
                if (($first -eq '"' -and $last -eq '"') -or ($first -eq "'" -and $last -eq "'")) {
                    $val = $val.Substring(1, $val.Length - 2)
                }
            }

            # expand $VAR and ${VAR} against what we've parsed so far
            $val = [regex]::Replace($val, '\$\{?([A-Za-z_][A-Za-z0-9_]*)\}?', {
                param($m)
                $k = $m.Groups[1].Value
                if ($Vars.ContainsKey($k)) { $Vars[$k] } else { '' }
            })

            $Vars[$name] = $val

            # bash `export` puts these in the environment; Julia reads them
            # via ENV["..."], so we must do the same.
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

# --- Resolve config path ----------------------------------------------------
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

if (-not (Get-Command julia -ErrorAction SilentlyContinue)) {
    throw "julia was not found on PATH."
}

$env:JULIA_PROJECT = $PROJECT_DIR

# --- Read sim_years and expand to a list ------------------------------------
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

Write-Host "Run name:         $($Cfg['RUN_NAME'])"
Write-Host "Climate scenario: $($Cfg['CLIMATE_SCENARIO'])"
Write-Host "Simulation years: $($YEARS -join ' ')"
Write-Host ""

# --- Run --------------------------------------------------------------------
foreach ($YEAR in $YEARS) {
    Write-Host "=== Year $YEAR ==="
    & julia $Script $Config "$YEAR"
    if ($LASTEXITCODE -ne 0) {
        throw "Year $YEAR failed with exit code $LASTEXITCODE"
    }
}

Write-Host "=== All years complete ==="
