"""Weather products for line ratings (and, later, thermal derating).

Each product is one module with a class implementing `base.WeatherSource`. Add a product by writing a new module
and a branch in `get_source`; nothing downstream depends on which product supplied the weather.
"""
from .base import WeatherSeries, WeatherSource  # noqa: F401


def get_source(name, **kwargs):
    if name == "tgw":
        from .tgw import TGW
        return TGW(**kwargs)
    raise ValueError(f"unknown weather source {name!r}; known: tgw")
