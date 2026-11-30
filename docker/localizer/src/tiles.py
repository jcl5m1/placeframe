"""Route a tracked query to one map tile.

A large place can be built as overlapping tiles that share one world frame (fleet/tiler.py in the pipeline
repository). Each tile has a core (the frames it was cut around) and an overlap of frames shared with its
neighbours. If the overlap is wider than what a camera sees, a tracked query needs only one tile: the tile whose
core holds the predicted camera position. The current tile stays in use until the position is more than
`hysteresis_m` outside its core, so a phone near a border does not switch back and forth, and a switch happens
while the phone is still well inside the old tile's overlap. Without a prediction (first frame, lost track) the
caller queries the tiles near the GPS position (`near`), or near the last tile, and keeps the tile with the most
inliers.

The tile plan of a place is a map group (fleet/tiler.py, schema placeframe.map_group/1), stored as
<map manifests>/groups/<group>.json: a floor plane (origin, u, v, up) fitted to the frame positions, and per tile a
core box (u min, v min, u max, v max) on that plane and the tile's reconstruction id when it is built.
"""

from __future__ import annotations

import json
from collections.abc import Awaitable, Callable
from dataclasses import dataclass
from pathlib import Path
from threading import Lock

import numpy as np

MAP_GROUP_SCHEMA = "placeframe.map_group/1"
MAX_FIRST_FRAME_TILES = 4


@dataclass(frozen=True)
class Plane:
    """The floor plane of a tile plan: positions in the map frame become (u, v) on it."""

    origin: tuple[float, float, float]
    u: tuple[float, float, float]
    v: tuple[float, float, float]

    def project(self, position: np.ndarray) -> tuple[float, float]:
        d = np.asarray(position, dtype=float)[:3] - np.asarray(self.origin)
        return float(d @ np.asarray(self.u)), float(d @ np.asarray(self.v))


# The old tiles.json of the cost study: core boxes in x, z of the map frame (y vertical).
PLANE_XZ = Plane((0.0, 0.0, 0.0), (1.0, 0.0, 0.0), (0.0, 0.0, 1.0))


@dataclass(frozen=True)
class TileCore:
    """A tile's core area on the floor plane."""

    tile_id: str
    u_min: float
    v_min: float
    u_max: float
    v_max: float

    def distance(self, u: float, v: float) -> float:
        """Metres from (u, v) to this core; 0 inside it."""
        du = max(self.u_min - u, 0.0, u - self.u_max)
        dv = max(self.v_min - v, 0.0, v - self.v_max)
        return float(np.hypot(du, dv))

    @property
    def size(self) -> float:
        """The longer side of the core."""
        return max(self.u_max - self.u_min, self.v_max - self.v_min)


class TileRouter:
    def __init__(self, cores: list[TileCore], hysteresis_m: float, plane: Plane = PLANE_XZ) -> None:
        if not cores:
            raise ValueError("no tiles")
        self.cores = {c.tile_id: c for c in cores}
        self.hysteresis_m = hysteresis_m
        self.plane = plane

    def choose(self, current: str | None, map_from_camera: np.ndarray | None) -> str | None:
        """The tile for a query whose predicted pose is `map_from_camera`; None: no prediction (see `near`)."""
        if map_from_camera is None:
            return None
        u, v = self.plane.project(np.asarray(map_from_camera)[:3, 3])
        if current in self.cores and self.cores[current].distance(u, v) <= self.hysteresis_m:
            return current
        return min(self.cores.values(), key=lambda c: c.distance(u, v)).tile_id

    def near(self, position: np.ndarray | None, max_tiles: int = MAX_FIRST_FRAME_TILES) -> list[str]:
        """The tiles to try for a query without a prediction, nearest first: the tile nearest to `position` (a GPS
        position in the map frame) and the tiles within one tile size of the position, at most `max_tiles`. Without a
        position: all tiles."""
        if position is None:
            return list(self.cores)
        u, v = self.plane.project(np.asarray(position))
        ranked = sorted(self.cores.values(), key=lambda c: c.distance(u, v))
        reach = ranked[0].size
        return [c.tile_id for c in ranked if c.distance(u, v) <= reach][:max_tiles]

    def neighbours(self, tile: str, max_tiles: int = MAX_FIRST_FRAME_TILES) -> list[str]:
        """`tile` and the tiles whose cores are within one tile size of its core, nearest first (lost track)."""
        core = self.cores[tile]

        def gap(c: TileCore) -> float:  # metres between the two core boxes; -1 for the tile itself
            if c.tile_id == tile:
                return -1.0
            du = max(c.u_min - core.u_max, 0.0, core.u_min - c.u_max)
            dv = max(c.v_min - core.v_max, 0.0, core.v_min - c.v_max)
            return float(np.hypot(du, dv))

        ranked = sorted(self.cores.values(), key=gap)
        return [c.tile_id for c in ranked if gap(c) <= core.size][:max_tiles]

    @classmethod
    def from_plan(
        cls, plan: dict, tile_ids: dict[str, str] | None = None, hysteresis_m: float | None = None
    ) -> TileRouter:
        """From a map group (placeframe.map_group/1: `plane`, `core_box` per tile) or the cost study's tiles.json
        (`core_bbox_xz`). `tile_ids` maps the plan's tile names to map ids; default: each tile's `reconstruction_id`
        (tiles without one are not built yet and are left out). Default hysteresis: half the overlap, so a switch
        happens with half the overlap still around the phone in the old tile."""
        if "plane" in plan:
            p = plan["plane"]
            plane = Plane(tuple(p["origin"]), tuple(p["u"]), tuple(p["v"]))  # type: ignore[arg-type]
            box_key = "core_box"
        else:
            plane, box_key = PLANE_XZ, "core_bbox_xz"
        ids = tile_ids if tile_ids is not None else {t["name"]: t.get("reconstruction_id") for t in plan["tiles"]}
        cores = [TileCore(str(ids[t["name"]]).lower(), *t[box_key]) for t in plan["tiles"] if ids.get(t["name"])]
        return cls(cores, plan["overlap_m"] / 2 if hysteresis_m is None else hysteresis_m, plane)


class TileGroups:
    """The map groups of <manifests>/groups/*.json, read again when a file changes. `group_of(id)`: the group that
    holds a reconstruction id as one of its built tiles."""

    def __init__(self, folder: Path) -> None:
        self.folder = folder
        self._lock = Lock()
        self._stamp: tuple = ()
        self._routers: dict[str, TileRouter] = {}
        self._group_of: dict[str, str] = {}

    def _refresh(self) -> None:
        try:
            files = sorted(self.folder.glob("*.json"))
            stamp = tuple((f.name, f.stat().st_mtime_ns, f.stat().st_size) for f in files)
        except OSError:
            files, stamp = [], ()
        if stamp == self._stamp:
            return
        routers: dict[str, TileRouter] = {}
        for f in files:
            try:
                plan = json.loads(f.read_text())
                if plan.get("schema") != MAP_GROUP_SCHEMA:
                    continue
                routers[str(plan.get("group") or f.stem)] = TileRouter.from_plan(plan)
            except (OSError, ValueError, KeyError, TypeError) as e:  # no built tile yet, or a broken file
                if not (isinstance(e, ValueError) and str(e) == "no tiles"):
                    print(f"map group {f.name}: not used ({e})")
        self._routers = routers
        self._group_of = {tile: g for g, r in routers.items() for tile in r.cores}
        self._stamp = stamp

    def split(self, ids: list[str]) -> tuple[dict[str, tuple[TileRouter, list[str]]], list[str]]:
        """The requested ids by map group: {group: (router of the requested tiles, tile ids)}, and the ids of no
        group. A router holds only the requested tiles of its group."""
        with self._lock:
            self._refresh()
            groups: dict[str, list[str]] = {}
            for i in ids:
                g = self._group_of.get(i)
                if g:
                    groups.setdefault(g, []).append(i)
            # one tile of a group alone is an ordinary map
            out = {}
            for g, tiles in groups.items():
                if len(tiles) > 1:
                    full = self._routers[g]
                    out[g] = (TileRouter([full.cores[t] for t in tiles], full.hysteresis_m, full.plane), tiles)
            grouped = {t for _, tiles in out.values() for t in tiles}
            single = [i for i in ids if i not in grouped]
            return out, single


def tiles_to_try(
    router: TileRouter,
    current: str | None,
    predicted: np.ndarray | None,
    position: np.ndarray | None,
    confident: bool = True,
) -> tuple[list[str], str]:
    """The tiles that a tracked frame is localized against, and why: with a prediction of a confident track, the
    routed tile; with a prediction of a track that is not confident yet, the routed tile and the tiles near the
    predicted position (at most 4), so that the right place can still take over when it is in another tile; without a
    prediction, the tiles near the GPS position (at most 4); else the last tile and its neighbours; else every tile."""
    tile = router.choose(current, predicted)
    if tile is not None:
        if confident:
            return [tile], "routed"
        assert predicted is not None
        near = [t for t in router.near(np.asarray(predicted)[:3, 3]) if t != tile]
        return [tile, *near][:MAX_FIRST_FRAME_TILES], "routed+near"
    if position is not None:
        return router.near(position), "gps"
    if current in router.cores:
        return router.neighbours(current), "last"
    return router.near(None), "all"


def most_inliers(per_tile: dict[str, list]) -> str | None:
    """The tile whose best candidate pose has the most inliers (candidates: objects with num_inliers); None if no
    tile has a candidate."""
    scored = [(max(c.num_inliers for c in cs), t) for t, cs in per_tile.items() if cs]
    return max(scored)[1] if scored else None


SAME_CANDIDATE_M = 0.5  # candidates of two tiles closer than this are one pose (the overlap holds the same images)


def merged_candidates(per_tile: dict[str, list], first: str) -> list:
    """The candidates of all tried tiles (one world frame), those of `first` first; a candidate within
    SAME_CANDIDATE_M of one kept already is left out (the same place seen in the overlap of two tiles)."""
    out: list = []
    for t in [first, *[t for t in per_tile if t != first]]:
        for c in per_tile.get(t, []):
            p = np.asarray(c.map_from_camera)[:3, 3]
            if all(np.linalg.norm(p - np.asarray(k.map_from_camera)[:3, 3]) > SAME_CANDIDATE_M for k in out):
                out.append(c)
    return out


async def localize_in_tiles(
    router: TileRouter,
    current: str | None,
    predicted: np.ndarray | None,
    position: np.ndarray | None,
    candidates_for: Callable[[str], Awaitable[list]],
    confident: bool = True,
) -> tuple[str, list, list[str], str]:
    """One tracked frame of a tiled place. The tile is the routed one, or among several tried tiles the one with the
    most inliers. The candidates for the tracker are that tile's; when several tiles were tried, the candidates of
    all of them (the tracker weighs the places over the next frames, as it does with the places of one map).
    Returns (tile, candidates, the tiles tried, why they were tried)."""
    tiles, why = tiles_to_try(router, current, predicted, position, confident)
    per_tile = {t: await candidates_for(t) for t in tiles}
    tile = most_inliers(per_tile) or current or tiles[0]
    return tile, merged_candidates(per_tile, tile), tiles, why
