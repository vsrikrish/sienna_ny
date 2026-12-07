"""Weather-dependent transmission limits, ported from ny-clcpa2050 `dynamicrating.m` and `processclimatefactor.m`.

Steady-state heat balance of a bare overhead conductor held at 75 deg C (as in the MATLAB code):
    q_conv + q_rad = I^2 R(75 C) + q_sun
    q_conv = pi h D (Tc - Ta),  h = Nu k / D,  Nu from Churchill-Bernstein for a cylinder in cross-flow
    q_rad  = pi D eps sigma (Tc^4 - Ta^4)
    q_sun  = a_s D G
There is no natural-convection term (IEEE 738 takes the larger of forced and natural convection), so in calm, hot,
sunny hours the rating falls towards 0. `min_wind` floors the wind speed for sensitivity runs.

How the ratings reach the model. The reduced NYgrid network in sienna_ny has no ratings on lines inside New York
(rating_A = 0, i.e. unlimited); flows inside NY are limited only by the 11 NYISO interfaces. So, as in
processclimatefactor.m, the line physics is aggregated to each interface:
    ratio_IF(t) = min(1, sum_l dynamic_l(t) / sum_l normal_l)    over the interface's member branches,
and the interface limits are multiplied by ratio_IF. Each member is rated as a conductor of the higher of its two end
voltages (transformers included, as in the MATLAB). Members at a voltage with no conductor model (22 kV equivalents)
are left out of both sums. The few lines that do have a rating (on the border) get their own ratio, capped at 1.

Changes from the MATLAB code, all deliberate:
  - each line's weather comes from its own 3 nearest cells (the MATLAB loop used a stale index, so every line got
    the weather of one location), measured to the line segment rather than the infinite line;
  - air conductivity at 300 K is 26.3e-3 W/(m K) (the MATLAB table has 36.3e-3 between 22.3e-3 and 30.0e-3);
  - h = Nu k / D with the 0.3 inside Nu (MATLAB adds 0.3 to h after scaling the rest by k / D);
  - 273.15 K offset (MATLAB 273.1);
  - a negative heat balance (calm, hot, sunny) gives rating 0 instead of a complex number;
  - a bundle of N conductors carries N times the current of one (MATLAB divides R by N, i.e. sqrt(N) times). This
    changes the weights of 345 and 500 kV members in an interface sum, not the ratio of any single line;
  - wind is used as given in m/s (MATLAB divided by 3.6066 for the dynamic ratings but not for the normal ones).
Normal conditions are 25 deg C, 1000 W/m2 and 0.61 m/s, as in processclimatefactor.m.
"""
from pathlib import Path

import numpy as np
import pandas as pd

T_COND_C = 75.0
EMISSIVITY = 0.7
ABSORPTIVITY = 0.9
SIGMA = 5.670e-8
NORMAL = dict(t_air_c=25.0, ghi_wm2=1000.0, wind_ms=0.61)

# Air properties at 200, 250, ..., 600 K (kinematic viscosity m2/s, conductivity W/(m K), Prandtl number)
_T_K = np.arange(200.0, 601.0, 50.0)
_NU = np.array([7.59, 11.44, 15.89, 20.92, 26.41, 32.39, 38.79, 45.57, 52.69]) * 1e-6
_K = np.array([18.1, 22.3, 26.3, 30.0, 33.8, 37.3, 40.7, 43.9, 46.9]) * 1e-3
_PR = np.array([0.737, 0.720, 0.707, 0.700, 0.690, 0.686, 0.684, 0.683, 0.685])

# 220 kV is treated as 230 kV, as in processclimatefactor.m. 138 kV has no entry in Cablemodel.csv; 115 kV is the
# nearest class and is used for it (an assumption to revisit).
VOLTAGE_CLASS = {220.0: 230.0, 138.0: 115.0}


def conductor_table(path):
    """Cablemodel.csv from ny-clcpa2050: V (kV), D (cm), R25/R50/R75 (ohm/km), N (conductors per phase)."""
    t = pd.read_csv(path).rename(columns=lambda c: c.strip().lstrip("﻿"))
    return t.set_index("V")


def conductor_for(kv, table, strict=True):
    """Conductor model for a voltage (D in m, R75 in ohm/m, N); None for an unknown voltage unless strict."""
    kv = VOLTAGE_CLASS.get(float(kv), float(kv))
    if kv not in table.index:
        if strict:
            raise KeyError(f"no conductor model for {kv} kV")
        return None
    row = table.loc[kv]
    return dict(kv=kv, D=row.D / 100.0, R75=row.R75 / 1000.0, N=int(row.N))


def heat_balance(D, t_air_c, ghi_wm2, wind_ms, min_wind=0.0):
    """Net heat the conductor can shed per metre at 75 deg C, after solar gain (W/m), floored at 0."""
    ta = np.asarray(t_air_c, float) + 273.15
    tc = T_COND_C + 273.15
    film = 0.5 * (tc + ta)
    nu, k, pr = (np.interp(film, _T_K, p) for p in (_NU, _K, _PR))
    re = np.maximum(np.asarray(wind_ms, float), min_wind) * D / nu
    nus = 0.3 + (0.62 * np.sqrt(re) * pr ** (1 / 3)) / (1 + (0.4 / pr) ** (2 / 3)) ** 0.25 \
        * (1 + (re / 282000.0) ** (5 / 8)) ** (4 / 5)
    h = nus * k / D
    q = np.pi * h * D * (tc - ta) + np.pi * D * EMISSIVITY * SIGMA * (tc ** 4 - ta ** 4) \
        - ABSORPTIVITY * D * np.asarray(ghi_wm2, float)
    return np.maximum(q, 0.0)


def rating_mva(cond, t_air_c, ghi_wm2, wind_ms, min_wind=0.0):
    """Thermal rating of a three-phase line (MVA) at the conductor's voltage class."""
    i = cond["N"] * np.sqrt(heat_balance(cond["D"], t_air_c, ghi_wm2, wind_ms, min_wind) / cond["R75"])
    return np.sqrt(3.0) * cond["kv"] * i / 1000.0


def normal_mva(cond):
    return float(rating_mva(cond, **NORMAL))


def rating_ratio(cond, t_air_c, ghi_wm2, wind_ms, min_wind=0.0, cap=True):
    """Rating relative to normal conditions (R and N cancel); capped at 1 unless cap=False. Arrays broadcast."""
    q = heat_balance(cond["D"], t_air_c, ghi_wm2, wind_ms, min_wind)
    q0 = heat_balance(cond["D"], **NORMAL)
    r = np.sqrt(q / q0)
    return np.minimum(r, 1.0) if cap else r


# ---------------------------------------------------------------------------------------------- geometry


def nearest_cells(lines, cell_lat, cell_lon, k=3):
    """Indices of the k weather cells nearest each line segment (lines: rows with lat/lon of both ends).

    Distances are to the segment, on a local equirectangular projection, which is accurate enough for picking the
    nearest ~12 km cells.
    """
    lat0 = np.deg2rad(np.mean(cell_lat))
    kx, ky = 111.32 * np.cos(lat0), 110.57

    def xy(lat, lon):
        return np.asarray(lon) * kx, np.asarray(lat) * ky

    px, py = xy(cell_lat, cell_lon)
    out = np.empty((len(lines), k), dtype=int)
    for i, r in enumerate(lines.itertuples(index=False)):
        ax, ay = xy(r.lat_from, r.lon_from)
        bx, by = xy(r.lat_to, r.lon_to)
        dx, dy = bx - ax, by - ay
        L2 = dx * dx + dy * dy
        s = np.clip(((px - ax) * dx + (py - ay) * dy) / L2, 0, 1) if L2 > 0 else np.zeros_like(px)
        d2 = (px - (ax + s * dx)) ** 2 + (py - (ay + s * dy)) ** 2
        out[i] = np.argpartition(d2, k)[:k]
    return out


def branch_kv(r):
    """Voltage a branch is rated at: the higher of its two ends, as in processclimatefactor.m."""
    return max(float(r.kv_from), float(r.kv_to))


def branch_ratios(branches, cells, weather, table, min_wind=0.0):
    """Hourly uncapped rating ratio per branch: the lowest over the branch's k nearest cells (hours x branches).

    `cells` is the (branches, k) array from nearest_cells; `weather` a WeatherSeries read at np.unique(cells).
    Branches with no conductor model for their voltage get NaN.
    """
    used = np.unique(cells)
    col = {c: j for j, c in enumerate(used)}
    out = {}
    for i, r in enumerate(branches.itertuples(index=False)):
        cond = conductor_for(branch_kv(r), table, strict=False)
        if cond is None:
            out[r.name] = np.full(len(weather.time), np.nan)
            continue
        j = [col[c] for c in cells[i]]
        ratio = rating_ratio(cond, weather.t_air_c[:, j], weather.ghi_wm2[:, j], weather.wind_ms[:, j], min_wind,
                             cap=False)
        out[r.name] = ratio.min(axis=1)
    return pd.DataFrame(out, index=weather.time)


def interface_ratios(ratios, branches, members, table):
    """min(1, sum dynamic / sum normal) over each interface's members, as processclimatefactor.m.

    ratios: hours x branches (uncapped, from branch_ratios); branches: the branch table indexed by name;
    members: {interface name: [branch names]}. Returns hours x interfaces and a table of the members used.
    """
    out, used = {}, []
    for name, names in members.items():
        num = np.zeros(len(ratios))
        den = 0.0
        for b in names:
            cond = conductor_for(branch_kv(branches.loc[b]), table, strict=False)
            w = normal_mva(cond) if cond is not None else 0.0
            used.append(dict(interface=name, branch=b, kv=branch_kv(branches.loc[b]),
                             conductor_kv=None if cond is None else cond["kv"], normal_mva=w))
            if cond is None:
                continue
            num += w * ratios[b].to_numpy()
            den += w
        out[name] = np.minimum(num / den, 1.0) if den > 0 else np.ones(len(ratios))
    return pd.DataFrame(out, index=ratios.index), pd.DataFrame(used)


def to_sienna_index(df):
    """Relabel a UTC year of 8760 hours onto sienna_ny's 2019 calendar (no 29 Feb), as the other series are.

    sienna_ny's series are in UTC: the 1983 solar profile peaks at hour 16, NY solar noon in UTC. So no shift.
    """
    stamps = pd.date_range("2019-01-01", "2019-12-31 23:00", freq="h")
    assert len(df) == len(stamps) == 8760
    out = df.copy()
    out.index = stamps
    out.index.name = "datetime"
    return out


def summarise(ratios):
    return pd.DataFrame({
        "min": ratios.min(), "p01": ratios.quantile(0.01), "mean": ratios.mean(),
        "hours_below_0.9": (ratios < 0.9).sum(), "hours_below_0.8": (ratios < 0.8).sum(),
        "hours_at_0": (ratios <= 0).sum(),
    })


def default_conductor_path(grid_dir):
    """The run's config/grid/conductor_types.csv if it has one, else the copy in preprocessing/data."""
    own = Path(grid_dir) / "conductor_types.csv"
    return own if own.exists() else Path(__file__).parent / "data" / "conductor_types.csv"
