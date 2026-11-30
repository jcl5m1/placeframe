"""Tile routing of tracked frames (src/tiles.py, task #295)."""

import json
import tempfile
from pathlib import Path
from types import SimpleNamespace

import numpy as np
from src.tiles import MAP_GROUP_SCHEMA, TileGroups, TileRouter, most_inliers, tiles_to_try

# The floor plane of a map whose up axis is -y, turned 30 degrees about it (as fleet/tiler.py fits it).
C, S = np.cos(np.radians(30)), np.sin(np.radians(30))
PLANE = {"origin": [1.0, 0.5, 2.0], "u": [C, 0.0, -S], "v": [S, 0.0, C], "up": [0.0, -1.0, 0.0]}


def plan(ids=("a", "b", "c", "d", None), overlap=8.0) -> dict:
    # Five 20 m cores in a row along u, the last one not built yet.
    tiles = [
        {"name": f"tile_{k:02d}", "core_box": [20.0 * k, 0.0, 20.0 * (k + 1), 10.0], "reconstruction_id": rid}
        for k, rid in enumerate(ids)
    ]
    return {"schema": MAP_GROUP_SCHEMA, "group": "place", "overlap_m": overlap, "plane": PLANE, "tiles": tiles}


def at(u: float, v: float, height: float = 1.5) -> np.ndarray:
    """A camera pose at (u, v) on the plane, `height` above it."""
    m = np.eye(4)
    m[:3, 3] = (
        np.array(PLANE["origin"]) + u * np.array(PLANE["u"]) + v * np.array(PLANE["v"]) + height * np.array(PLANE["up"])
    )
    return m


def test_map_group_plan_projects_onto_its_plane() -> None:
    router = TileRouter.from_plan(plan())
    assert sorted(router.cores) == ["a", "b", "c", "d"]  # the tile without a reconstruction is left out
    assert router.hysteresis_m == 4.0
    assert router.choose(None, at(5, 5)) == "a"
    assert router.choose(None, at(30, 5, height=-3.0)) == "b"  # height above the plane does not count
    assert router.choose(None, at(65, 5)) == "d"
    assert router.choose(None, at(95, 5)) == "d"  # beyond the built tiles: the nearest


def test_hysteresis_is_half_the_overlap() -> None:
    router = TileRouter.from_plan(plan())
    assert router.choose("a", at(23.9, 5)) == "a"  # 3.9 m into b: stays in a
    assert router.choose("a", at(24.1, 5)) == "b"
    assert router.choose("b", at(16.5, 5)) == "b"
    assert router.choose("b", at(15.9, 5)) == "a"
    assert router.choose("a", None) is None


def test_old_tiles_json_uses_x_and_z() -> None:
    old = {"overlap_m": 6.0, "tiles": [{"name": "t0", "core_bbox_xz": [0, 0, 10, 10]}, {"name": "t1", "core_bbox_xz": [10, 0, 20, 10]}]}
    router = TileRouter.from_plan(old, {"t0": "A", "t1": "B"})
    m = np.eye(4)
    m[:3, 3] = [14, 100, 5]
    assert router.choose(None, m) == "b"
    assert router.hysteresis_m == 3.0


def test_first_frame_tries_the_tiles_within_one_tile_of_the_gps_position() -> None:
    router = TileRouter.from_plan(plan())
    assert router.near(at(30, 5)[:3, 3]) == ["b", "a", "c"]  # inside b; a and c touch it; d is 30 m away
    assert router.near(at(45, 5)[:3, 3])[:2] == ["c", "b"]
    assert router.near(at(-10, 5)[:3, 3]) == ["a"]  # b is 30 m away, more than one tile
    assert len(router.near(at(40, 5)[:3, 3], max_tiles=4)) <= 4
    assert sorted(router.near(None)) == ["a", "b", "c", "d"]
    assert router.neighbours("b") == ["b", "a", "c", "d"]  # d is 20 m from b: one tile


def test_tiles_to_try_and_the_most_inliers() -> None:
    router = TileRouter.from_plan(plan())
    assert tiles_to_try(router, "a", at(5, 5), at(65, 5)[:3, 3]) == (["a"], "routed")
    assert tiles_to_try(router, "a", None, at(65, 5)[:3, 3]) == (["d", "c"], "gps")
    assert tiles_to_try(router, "c", None, None) == (["c", "b", "d", "a"], "last")  # a is 20 m from c: one tile
    assert tiles_to_try(router, None, None, None)[1] == "all"
    c = lambda n: SimpleNamespace(num_inliers=n)  # noqa: E731
    assert most_inliers({"a": [c(40), c(90)], "b": [c(120)], "c": []}) == "b"
    assert most_inliers({"a": [], "b": []}) is None


def test_groups_from_the_folder() -> None:
    with tempfile.TemporaryDirectory() as d:
        groups = TileGroups(Path(d))
        assert groups.split(["a", "x"]) == ({}, ["a", "x"])
        (Path(d) / "place.json").write_text(json.dumps(plan()))
        (Path(d) / "empty.json").write_text(json.dumps(plan(ids=(None, None))))  # no tile built: not a group
        (Path(d) / "broken.json").write_text("{")
        tiled, single = groups.split(["a", "c", "x", "d"])
        assert single == ["x"]
        router, tiles = tiled["place"]
        assert tiles == ["a", "c", "d"]
        assert sorted(router.cores) == ["a", "c", "d"]  # only the requested tiles
        assert groups.split(["b", "x"]) == ({}, ["b", "x"])  # one tile alone is an ordinary map


def test_localize_in_tiles_keeps_the_tile_with_the_most_inliers() -> None:
    import asyncio

    from src.tiles import localize_in_tiles

    router = TileRouter.from_plan(plan())
    # b and a see the same place (b's overlap), c another one
    found = {"b": [(80, at(19.8, 5))], "a": [(200, at(20.0, 5))], "c": [(50, at(50, 5))]}
    asked: list[str] = []

    async def candidates_for(tile: str) -> list:
        asked.append(tile)
        return [SimpleNamespace(num_inliers=n, map_from_camera=m) for n, m in found.get(tile, [])]

    tile, cands, tried, why = asyncio.run(localize_in_tiles(router, None, None, at(30, 5)[:3, 3], candidates_for))
    assert (tile, why, tried, asked) == ("a", "gps", ["b", "a", "c"], ["b", "a", "c"])
    assert [c.num_inliers for c in cands] == [200, 50]  # all tiles' candidates, a's first; b's copy of a's place left out
    asked.clear()
    tile, cands, tried, why = asyncio.run(localize_in_tiles(router, "a", at(21, 5), None, candidates_for))
    assert (tile, tried, why) == ("a", ["a"], "routed")  # confident, 1 m into b: hysteresis keeps a
    assert [c.num_inliers for c in cands] == [200]
    tile, cands, tried, why = asyncio.run(localize_in_tiles(router, "a", at(21, 5), None, candidates_for, confident=False))
    assert (tried, why) == (["a", "b", "c"], "routed+near")  # not confident yet: the tiles near the prediction too
