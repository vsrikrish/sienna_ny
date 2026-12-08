"""Tests for the batch tools: spec expansion (batch/manifest.py) and resubmission ranges (batch/collect.py)."""
import importlib.util
import json
import sys
from pathlib import Path

import pytest

BATCH = Path(__file__).resolve().parents[1] / "batch"


def load(name):
    spec = importlib.util.spec_from_file_location(name, BATCH / f"{name}.py")
    mod = importlib.util.module_from_spec(spec)
    sys.modules[name] = mod
    spec.loader.exec_module(mod)
    return mod


manifest = load("manifest")


def spec(**kw):
    base = dict(name="b", years="1982-1984", climates=["historical", "rcp85cooler"],
                runs=[dict(name="r1"), dict(name="r2", series=["runs/{run}/ts/{climate}"], solver="gurobi")],
                variants=[dict(name="base"), dict(name="v", series_add=["extra/{year}"], options={"max_steps": 1},
                                                   solver="highs")])
    base.update(kw)
    return base


def test_every_combination_once_with_its_series_and_solver():
    rows = manifest.expand(spec())
    assert len(rows) == 2 * 2 * 2 * 3
    assert [r["job"] for r in rows] == list(range(24))
    outs = {r["out"] for r in rows}
    assert len(outs) == 24 and "b/r2/v/rcp85cooler/1984" in outs
    r = next(r for r in rows if r["run"] == "r2" and r["variant"] == "v" and r["climate"] == "rcp85cooler")
    assert json.loads(r["series"]) == ["runs/r2/ts/rcp85cooler", f"extra/{r['year']}"]
    assert json.loads(r["options"]) == {"max_steps": 1}
    assert r["solver"] == "highs"                                    # the variant's solver wins
    r = next(r for r in rows if r["run"] == "r2" and r["variant"] == "base")
    assert r["solver"] == "gurobi"                                   # then the run's
    r = next(r for r in rows if r["run"] == "r1" and r["variant"] == "base")
    assert r["solver"] == "site" and json.loads(r["series"]) == [f"time_series/{r['climate']}"]


def test_options_merge_batch_then_run_then_variant():
    s = spec(options={"a": 1, "b": 1}, runs=[dict(name="r", options={"b": 2, "c": 2})],
             variants=[dict(name="v", options={"c": 3})])
    (r, *_) = manifest.expand(s)
    assert json.loads(r["options"]) == {"a": 1, "b": 2, "c": 3}


def test_bad_specs_are_refused():
    with pytest.raises(ValueError, match="solver"):
        manifest.expand(spec(solver="cplex"))
    with pytest.raises(ValueError, match="solver key"):
        manifest.expand(spec(options={"solver": "highs"}))
    with pytest.raises(ValueError, match="repeat"):
        manifest.expand(spec(variants=[dict(name="a"), dict(name="a")]))
    with pytest.raises(ValueError, match="no \\[\\[runs\\]\\]"):
        manifest.expand(spec(runs=[]))


def test_resubmit_ranges():
    collect = load("collect")
    assert collect.ranges([7, 3, 8, 9, 0, 1]) == "0-1,3,7-9"
    assert collect.ranges([]) == ""
