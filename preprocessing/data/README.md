Reference data for the preprocessing scripts.

- `conductor_types.csv`: `Data/Cablemodel.csv` from AndersonEnergyLab-Cornell/ny-clcpa2050 (nominal voltage `V` in
  kV, conductor diameter `D` in cm, resistance at 25, 50 and 75 deg C in ohm/km, conductors per phase `N`). A run can
  override it with its own `config/grid/conductor_types.csv`.

The data for GenX downscaling (the existing thermal fleet, Gold Book in-service dates and the GenX tie map) is in the
`genx-downscale` submodule, under `src/genx_downscale/data/`.
