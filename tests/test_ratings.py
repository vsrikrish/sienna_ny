"""Tests for preprocessing.ratings and preprocessing.make_ratings (run: uv run --with pytest pytest tests)."""
from pathlib import Path

import numpy as np
import pandas as pd
import pytest

from preprocessing import grid, ratings
from preprocessing.make_ratings import build
from preprocessing.weather.base import WeatherSeries, standard_hours

ROOT = Path(__file__).resolve().parents[1]
GRID = ROOT / "runs" / "test_run" / "config" / "grid"
TABLE = ratings.conductor_table(ratings.default_conductor_path(GRID))


def matlab_dynamicrating(V, D, R25, R50, R75, N, Tamb, delta, windv, k300=36.3e-3, offset=273.1, nu_inside=False):
    """dynamicrating.m transcribed line by line; the keyword arguments switch on the corrections made in ratings.py."""
    Tcond = 75 + offset
    Tamb = Tamb + offset
    eps, sigma, a_s = 0.7, 5.670e-8, 0.9
    temp = np.arange(200, 601, 50)
    vsample = np.array([7.59, 11.44, 15.89, 20.92, 26.41, 32.39, 38.79, 45.57, 52.69]) * 1e-6
    tcsample = np.array([18.1, 22.3, k300 * 1e3, 30.0, 33.8, 37.3, 40.7, 43.9, 46.9]) * 1e-3
    prsample = np.array([0.737, 0.720, 0.707, 0.700, 0.690, 0.686, 0.684, 0.683, 0.685])
    film = 0.5 * (Tcond + Tamb)
    v, Pr, k = (np.interp(film, temp, s) for s in (vsample, prsample, tcsample))
    rest = (0.62 * (windv * D / v) ** 0.5 * Pr ** (1 / 3)) / (1 + (0.4 / Pr) ** (2 / 3)) ** 0.25 \
        * (1 + (windv * D / v / 282000) ** (5 / 8)) ** (4 / 5)
    hbar = (0.3 + rest) * k / D if nu_inside else 0.3 + rest * k / D
    R = (R50 + (R50 - R75) / (50 - 75) * (75 - 50)) / N        # RTcond at 75 C
    I = np.sqrt((np.pi * hbar * D * (Tcond - Tamb) + np.pi * eps * sigma * D * (Tcond ** 4 - Tamb ** 4)
                 - delta * D * a_s) / R)
    return I * V * 1e3 * np.sqrt(3) / 1e6


@pytest.mark.parametrize("kv", [500, 345, 230, 115, 69])
@pytest.mark.parametrize("t,g,w", [(25, 1000, 0.61), (-10, 0, 5.0), (32, 900, 1.5), (15, 400, 3.0)])
def test_formula_matches_corrected_matlab(kv, t, g, w):
    row = TABLE.loc[kv]
    cond = ratings.conductor_for(kv, TABLE)
    ref = matlab_dynamicrating(kv, row.D / 100, row.R25 / 1000, row.R50 / 1000, row.R75 / 1000, int(row.N), t, g, w,
                               k300=26.3e-3, offset=273.15, nu_inside=True)
    # ratings.py carries N times one conductor's current; the MATLAB sqrt(N) times
    assert ratings.rating_mva(cond, t, g, w) == pytest.approx(ref * np.sqrt(row.N), rel=1e-10)


def test_matlab_as_written_differs_by_the_documented_corrections():
    row = TABLE.loc[345]
    as_written = matlab_dynamicrating(345, row.D / 100, row.R25 / 1000, row.R50 / 1000, row.R75 / 1000, 2, 25, 1000, 0.61)
    corrected = matlab_dynamicrating(345, row.D / 100, row.R25 / 1000, row.R50 / 1000, row.R75 / 1000, 2, 25, 1000,
                                     0.61, k300=26.3e-3, offset=273.15, nu_inside=True)
    assert as_written != pytest.approx(corrected, rel=1e-3)


def test_ratio_is_one_at_normal_conditions_and_moves_the_right_way():
    cond = ratings.conductor_for(345, TABLE)
    assert ratings.rating_ratio(cond, **ratings.NORMAL) == pytest.approx(1.0)
    t = np.linspace(-20, 40, 7)
    assert np.all(np.diff(ratings.rating_ratio(cond, t, 500, 1.0, cap=False)) < 0)      # hotter -> lower
    g = np.linspace(0, 1100, 7)
    assert np.all(np.diff(ratings.rating_ratio(cond, 30, g, 1.0, cap=False)) < 0)      # sunnier -> lower
    w = np.linspace(0.2, 10, 7)
    assert np.all(np.diff(ratings.rating_ratio(cond, 30, 500, w, cap=False)) > 0)      # windier -> higher
    assert ratings.rating_ratio(cond, -20, 0, 10) == 1.0                                 # capped at 1


def test_calm_hot_sunny_gives_zero_and_min_wind_lifts_it():
    cond = ratings.conductor_for(115, TABLE)
    assert ratings.rating_ratio(cond, 45, 1100, 0.0) == 0.0
    assert ratings.rating_ratio(cond, 45, 1100, 0.0, min_wind=0.61) > 0.3


def test_voltage_classes():
    assert ratings.conductor_for(220, TABLE)["kv"] == 230
    assert ratings.conductor_for(138, TABLE)["kv"] == 115
    assert ratings.conductor_for(22, TABLE, strict=False) is None
    with pytest.raises(KeyError):
        ratings.conductor_for(22, TABLE)


def test_nearest_cells_uses_the_segment_not_the_line():
    lines = pd.DataFrame(dict(lat_from=[42.0], lon_from=[-75.0], lat_to=[42.0], lon_to=[-74.0]))
    # cell 0 sits on the extension of the line beyond its end; cells 1-3 are near the middle
    lat = np.array([42.0, 42.05, 41.95, 42.1, 43.0])
    lon = np.array([-72.0, -74.5, -74.4, -74.6, -74.5])
    got = set(ratings.nearest_cells(lines, lat, lon, k=3)[0])
    assert got == {1, 2, 3}


def test_interface_ratio_is_the_rating_weighted_mean_capped_at_one():
    branches = pd.DataFrame(dict(kv_from=[345.0, 115.0, 22.0], kv_to=[345.0, 115.0, 22.0]),
                            index=["a", "b", "c"])
    r = pd.DataFrame(dict(a=[0.5, 1.5], b=[1.0, 1.5], c=[0.0, 0.0]))
    out, used = ratings.interface_ratios(r, branches, {"IF_x": ["a", "b", "c"]}, TABLE)
    wa = ratings.normal_mva(ratings.conductor_for(345, TABLE))
    wb = ratings.normal_mva(ratings.conductor_for(115, TABLE))
    assert out.IF_x[0] == pytest.approx((0.5 * wa + 1.0 * wb) / (wa + wb))
    assert out.IF_x[1] == 1.0                                         # uncapped members, capped sum
    assert used.set_index("branch").normal_mva["c"] == 0.0            # 22 kV left out


def test_standard_hours_drops_leap_day():
    t = pd.date_range("1984-01-01", "1984-12-31 23:00", freq="h")
    x = np.arange(len(t))[:, None] * 1.0
    time, y = standard_hours(t, x)
    assert len(time) == 8760 and not ((time.month == 2) & (time.day == 29)).any()
    assert y.shape == (8760, 1)


class FakeSource:
    """A 0.1-degree grid over New York with weather that depends on the cell's latitude."""
    name = "fake"

    def __init__(self):
        la, lo = np.meshgrid(np.arange(39.5, 46.0, 0.1), np.arange(-81.0, -70.5, 0.1), indexing="ij")
        self.lat, self.lon = la.ravel(), lo.ravel()

    def grid(self):
        return self.lat, self.lon

    def read(self, year, cells):
        time = pd.date_range(f"{year}-01-01", f"{year}-12-31 23:00", freq="h")
        hour = np.asarray(time.hour)[:, None]
        day = np.asarray(time.day_of_year)[:, None]
        # UTC hours: warmest and calmest at 17-18 UTC (early afternoon in NY), sun from 11 to 23 UTC
        t = 10 - 15 * np.cos(2 * np.pi * day / 365) + 5 * np.cos(2 * np.pi * (hour - 18) / 24) \
            - (self.lat[cells][None, :] - 42)
        g = np.clip(900 * np.sin(np.pi * (hour - 11) / 12), 0, None) * np.ones((1, len(cells)))
        w = 0.3 + 2 * (1 - np.cos(2 * np.pi * (hour - 17) / 24)) * np.ones((1, len(cells)))
        return WeatherSeries(time=time, t_air_c=t, wind_ms=w, ghi_wm2=g)


def test_make_ratings_end_to_end(tmp_path, monkeypatch):
    import preprocessing.make_ratings as mr
    monkeypatch.setattr(mr, "get_source", lambda name, **kw: FakeSource())
    iface, line, info = build(GRID, tmp_path, 1983, source="fake", year=1983)
    members = grid.interface_members(GRID)
    assert list(iface.columns) == list(members) and len(iface) == 8760
    assert list(line.columns) == list(grid.derated_lines(grid.branch_table(GRID)).name)
    assert ((iface >= 0) & (iface <= 1)).all().all() and ((line >= 0) & (line <= 1)).all().all()
    assert iface.min().min() < 1.0                                     # hot afternoons derate something
    # IF_11 has only a 22 kV member: no conductor model, so it is never derated
    assert (iface["IF_11"] == 1.0).all()
    saved = pd.read_csv(tmp_path / "interface_ratings_1983.csv", index_col=0, parse_dates=True)
    assert saved.index[0] == pd.Timestamp("2019-01-01") and saved.shape == (8760, len(members))
    for f in ("line_ratings_1983.csv", "ratings_1983_branches.csv", "ratings_1983_summary.csv"):
        assert (tmp_path / f).exists()


def test_constant_mode(tmp_path):
    iface, line, _ = build(GRID, tmp_path, 1983, constant=1.0)
    assert (iface == 1.0).all().all() and (line == 1.0).all().all()
