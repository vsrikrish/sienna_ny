"""IM3/HyperFACETS Thermodynamic Global Warming (TGW) WRF output.

Directory layout as used in srikrishnan-lab/acorn-julia (`generate_tgw_filelist`):
  <root>/<scenario>_<first>_<last>/hourly/tgw_wrf_<scenario>_hourly_<year>*.nc
e.g. scenario_years="historical_1980_2019", with root the directory that holds the experiments' folders.

Variables read: T2 (K), U10 and V10 (m/s; grid-relative, but only the speed is used), SWDOWN (W/m2), on the WRF
mass grid (XLAT, XLONG). Times come from the WRF `Times` character variable, or from `XTIME`/`Time` if decoded.
"""
from glob import glob
from pathlib import Path

import numpy as np
import pandas as pd
import xarray as xr

from .base import WeatherSeries, standard_hours

VARS = ["T2", "U10", "V10", "SWDOWN"]


class TGW:
    name = "tgw"

    def __init__(self, root, scenario_years):
        self.root = Path(root)
        self.scenario_years = scenario_years
        self.scenario = scenario_years.split("_")[0]
        self._shape = None

    def files(self, year=None):
        stem = f"tgw_wrf_{self.scenario}_hourly_{'' if year is None else year}*.nc"
        files = sorted(glob(str(self.root / self.scenario_years / "hourly" / stem)))
        if not files:
            raise FileNotFoundError(self.root / self.scenario_years / "hourly" / stem)
        return files

    def grid(self):
        with xr.open_dataset(self.files()[0]) as ds:
            lat, lon = ds["XLAT"], ds["XLONG"]
            if lat.ndim == 3:
                lat, lon = lat.isel({lat.dims[0]: 0}), lon.isel({lon.dims[0]: 0})
            self._shape = lat.shape
            return lat.values.ravel(), lon.values.ravel()

    def read(self, year, cells):
        if self._shape is None:
            self.grid()
        iy, ix = np.unravel_index(np.asarray(cells), self._shape)
        parts, times = {v: [] for v in VARS}, []
        for f in self.files(year):
            with xr.open_dataset(f, decode_times=False) as ds:
                tdim, ydim, xdim = ds["T2"].dims
                sel = {ydim: xr.DataArray(iy, dims="cell"), xdim: xr.DataArray(ix, dims="cell")}
                for v in VARS:
                    parts[v].append(ds[v].isel(sel).transpose(tdim, "cell").values)
                times.append(_times(ds, tdim))
        time = pd.DatetimeIndex(np.concatenate(times))
        order = np.argsort(time.values, kind="stable")
        time = time[order]
        keep = ~time.duplicated()
        data = {v: np.concatenate(parts[v])[order][keep] for v in VARS}
        time = time[keep]
        inyear = time.year == year
        time, t2, u, v, sw = standard_hours(time[inyear], *(data[k][inyear] for k in VARS))
        return WeatherSeries(time=time, t_air_c=t2 - 273.15, wind_ms=np.hypot(u, v), ghi_wm2=sw)


def _times(ds, tdim):
    if "Times" in ds.variables:
        raw = ds["Times"].values
        txt = [b"".join(r).decode() if raw.dtype.kind == "S" and raw.ndim == 2 else
               (r.decode() if isinstance(r, bytes) else str(r)) for r in raw]
        return pd.to_datetime([t.replace("_", " ") for t in txt]).values
    for name in ("XTIME", tdim):
        if name in ds.variables:
            return xr.decode_cf(ds[[name]])[name].values.astype("datetime64[ns]")
    raise ValueError("no time variable (Times, XTIME or a decoded time coordinate) in TGW file")
