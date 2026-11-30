import json
from pathlib import Path
from types import SimpleNamespace
from typing import Any

import numpy as np
import pytest
from scipy.spatial.transform import Rotation
from src import map_group_plan as mg


def _plan(tiles: list[dict[str, Any]], **extra: Any) -> dict[str, Any]:
    return {
        "schema": mg.SCHEMA,
        "group": "place",
        "name": "place",
        "updated": "2026-11-29T20:00:00-0800",
        "source": {"map_id": "00000000-0000-0000-0000-000000000001", "reconstruction_id": "r0"},
        "convention": "OPENCV",
        "overlap_m": 8.0,
        # Floor plane: OPENCV, y down; u = x, v = z, up = -y.
        "plane": {"origin": [0.0, 0.0, 0.0], "u": [1.0, 0.0, 0.0], "v": [0.0, 0.0, 1.0], "up": [0.0, -1.0, 0.0]},
        "tiles": tiles,
        **extra,
    }


def _tile(name: str, box: list[float], frames: int, **extra: Any) -> dict[str, Any]:
    return {"name": name, "core_box": box, "overlap_m": 8.0, "frames": frames, "images": frames * 6, **extra}


def _grid(u0: float, u1: float, v0: float, v1: float, step: float) -> np.ndarray:
    us, vs = np.meshgrid(np.arange(u0, u1, step), np.arange(v0, v1, step))
    return np.stack([us.ravel(), np.full(us.size, -1.5), vs.ravel()], axis=1)  # 1.5 m above the floor (y down)


def test_name_check_refuses_paths(tmp_path: Path):
    (tmp_path / "ok.json").write_text(json.dumps(_plan([])))
    assert mg.load_plan("ok", tmp_path) is not None
    for bad in ("../ok", "a/b", "", ".hidden", "x..y"):
        assert mg.load_plan(bad, tmp_path) is None


def test_list_skips_other_schemas_and_bad_json(tmp_path: Path):
    (tmp_path / "a.json").write_text(json.dumps(_plan([])))
    (tmp_path / "b.json").write_text(json.dumps({"schema": "other"}))
    (tmp_path / "c.json").write_text("{not json")
    assert [p["group"] for p in mg.list_plans(tmp_path)] == ["place"]
    assert mg.list_plans(tmp_path / "missing") == []


def test_placement_round_trip():
    row = SimpleNamespace(
        position_x=1066032.0,
        position_y=-4914156.0,
        position_z=3910664.0,
        **dict(
            zip(
                ("rotation_x", "rotation_y", "rotation_z", "rotation_w"),
                Rotation.from_euler("xyz", [10, 70, -30], degrees=True).as_quat(),
            )
        ),
    )
    p = mg.Placement.from_row(row)
    local = np.array([[1.0, 2.0, 3.0], [-5.0, 0.5, 9.0]])
    world = p.to_world(local)
    assert np.allclose(world[0] - world[1], p.rotation @ (local[0] - local[1]))
    assert np.allclose(p.from_world(world), local, atol=1e-6)


def test_cells_cover_each_core_once_and_stay_under_the_cap():
    plan = _plan([_tile("tile_00", [0, 0, 20, 20], 1600), _tile("tile_01", [20, 0, 40, 20], 1600)])
    pos = _grid(0, 40, 0, 20, 0.5)  # 3,200 frames, 6 images each
    cells = mg.make_cells(plan, mg.tile_frames(plan, pos, {}), images_per_cell=1000)
    assert sum(c["frames"] for c in cells) == len(pos)
    assert all(c["images"] <= 1000 for c in cells)
    assert {c["tile"] for c in cells} == {"tile_00", "tile_01"}
    assert all(c["frames_from"] == "source" for c in cells)
    # 1,600 frames per tile, at most 166 per cell: 16 cells per tile (bisection gives powers of two).
    assert len(cells) == 32
    assert len({c["id"] for c in cells}) == 32
    for c in cells:  # each centre is inside its box, at the frames' height
        u, v = c["centre_uv"]
        assert c["box"][0] <= u <= c["box"][2] and c["box"][1] <= v <= c["box"][3]
        assert abs(c["centre"][1] + 1.5) < 1e-6


def test_neighbours_are_the_adjacent_cells_also_across_tiles():
    plan = _plan([_tile("tile_00", [0, 0, 20, 20], 1600), _tile("tile_01", [20, 0, 40, 20], 1600)])
    cells = mg.add_neighbours(mg.make_cells(plan, mg.tile_frames(plan, _grid(0, 40, 0, 20, 0.5), {}), 1000))
    by_id = {c["id"]: c for c in cells}
    for c in cells:
        assert c["id"] not in c["neighbours"]
        assert 2 <= len(c["neighbours"]) <= 8
        for n in c["neighbours"]:
            assert c["id"] in by_id[n]["neighbours"]  # symmetric
    border = [c for c in cells if c["tile"] == "tile_00" and c["box"][2] > 19]
    assert border and all(any(by_id[n]["tile"] == "tile_01" for n in c["neighbours"]) for c in border)


def test_cell_at_finds_the_cell_that_holds_the_position():
    plan = _plan([_tile("tile_00", [0, 0, 20, 20], 1600)])
    cells = mg.add_neighbours(mg.make_cells(plan, mg.tile_frames(plan, _grid(0, 20, 0, 20, 0.5), {}), 1000))
    cell, d = mg.cell_at(plan, cells, np.array([3.2, -1.0, 17.7]))
    assert d == 0.0
    assert cell["box"][0] <= 3.2 <= cell["box"][2] and cell["box"][1] <= 17.7 <= cell["box"][3]
    _, far = mg.cell_at(plan, cells, np.array([60.0, 0.0, 10.0]))
    assert abs(far - 40.5) < 1e-6  # the last frames are at u = 19.5


def test_download_takes_only_the_neighbours_near_the_position():
    plan = _plan([_tile("tile_00", [0, 0, 40, 40], 6400)])
    cells = mg.add_neighbours(mg.make_cells(plan, mg.tile_frames(plan, _grid(0, 40, 0, 40, 0.5), {}), 1000))
    here = np.array([20.2, -1.0, 20.2])  # near the centre: up to 4 cells meet there
    cell, _ = mg.cell_at(plan, cells, here)
    near = mg.download_cells(plan, cells, cell, here, 1.0)
    assert near[0] is cell and 2 <= len(near) <= 4
    assert len(mg.download_cells(plan, cells, cell, here, 0.0)) <= 4
    assert len(mg.download_cells(plan, cells, cell, here, 100.0)) == 1 + len(cell["neighbours"])


def test_built_tile_uses_its_own_frames_and_keeps_only_its_core():
    plan = _plan([
        _tile("tile_00", [0, 0, 20, 20], 1600, reconstruction_id="r1", map_id="m1"),
        _tile("tile_01", [20, 0, 40, 20], 1600),
    ])
    source = _grid(0, 40, 0, 20, 0.5)
    tile0 = _grid(0, 28, 0, 20, 1.0)  # the built tile: core plus an 8 m band into tile_01
    frames = mg.tile_frames(plan, source, {"tile_00": tile0})
    assert frames["tile_00"][1] == "tile" and frames["tile_01"][1] == "source"
    # u = 0..20 (21 columns; u = 20 is on the shared border, the first tile takes it): the band frames go to
    # tile_01's cells, not to tile_00's.
    assert len(frames["tile_00"][0]) == 21 * 20
    assert len(frames["tile_01"][0]) == 1600 - 40  # the source frames at u = 20 also go to the first tile


def test_summaries():
    plan = _plan([
        _tile("tile_00", [0, 0, 20, 10], 100, reconstruction_id="r1", map_id="m1"),
        _tile("tile_01", [20, 0, 40, 10], 100),
    ])
    s = mg.group_summary(plan)
    assert (s["tile_count"], s["tiles_built"]) == (2, 1)
    t = mg.tile_summary(plan, plan["tiles"][0])
    assert t["built"] and t["centre"] == [10.0, 0.0, 5.0]
    assert mg.map_ids(plan) == {"m1", "00000000-0000-0000-0000-000000000001"}


LAKEHOUSE = Path.home() / "pf_data/map_manifests/groups/lakehouse.json"


@pytest.mark.skipif(not LAKEHOUSE.is_file(), reason="lakehouse plan not on this machine")
def test_lakehouse_plan_gives_cells_of_about_1000_images():
    plan = json.loads(LAKEHOUSE.read_text())
    # No map download here: frame positions spread over the core boxes, about the lakehouse's 3,300 frames.
    rng = np.random.default_rng(0)
    uv = np.concatenate([
        rng.uniform(t["core_box"][:2], t["core_box"][2:], size=(t["core_frames"], 2)) for t in plan["tiles"]
    ])
    pos = np.array([mg.from_plane(plan["plane"], (u, v), 1.5) for u, v in uv])
    cells = mg.add_neighbours(mg.make_cells(plan, mg.tile_frames(plan, pos, {}), 1000))
    assert sum(c["frames"] for c in cells) == len(pos)
    assert all(500 <= c["images"] <= 1000 for c in cells)
    assert 20 <= len(cells) <= 40
