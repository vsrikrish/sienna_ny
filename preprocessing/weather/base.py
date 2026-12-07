"""The interface every weather product implements.

Variables and units are fixed here so that rating and derating code never sees a product's own names:
  t_air_c   near-surface air temperature, deg C
  wind_ms   near-surface wind speed, m/s
  ghi_wm2   downward shortwave radiation at the surface, W/m2
Times are UTC, hourly, 8760 per year with 29 February removed (sienna_ny's convention).
"""
from dataclasses import dataclass
from typing import Protocol

import numpy as np
import pandas as pd


@dataclass
class WeatherSeries:
    time: pd.DatetimeIndex          # UTC, length 8760
    t_air_c: np.ndarray             # (time, cell)
    wind_ms: np.ndarray             # (time, cell)
    ghi_wm2: np.ndarray             # (time, cell)

    def __post_init__(self):
        n = len(self.time)
        for v in (self.t_air_c, self.wind_ms, self.ghi_wm2):
            assert v.shape[0] == n, (v.shape, n)


class WeatherSource(Protocol):
    name: str

    def grid(self) -> tuple[np.ndarray, np.ndarray]:
        """Latitude and longitude of every cell, as flat arrays (cell index = position)."""

    def read(self, year: int, cells: np.ndarray) -> WeatherSeries:
        """Hourly weather for one year at the given cell indices."""


def standard_hours(time, *arrays):
    """Drop 29 February and check that a full year of hourly UTC steps remains."""
    time = pd.DatetimeIndex(time)
    keep = ~((time.month == 2) & (time.day == 29))
    time = time[keep]
    year = time[0].year
    expected = pd.date_range(f"{year}-01-01", f"{year}-12-31 23:00", freq="h")
    expected = expected[~((expected.month == 2) & (expected.day == 29))]
    if len(time) != 8760 or not (time == expected).all():
        missing = expected.difference(time)
        raise ValueError(f"{year}: expected 8760 hourly steps, got {len(time)}; first missing: {list(missing[:3])}")
    return (time,) + tuple(a[keep] for a in arrays)
