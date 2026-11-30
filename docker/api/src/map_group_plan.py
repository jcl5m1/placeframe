from __future__ import annotations

import json
import math
import re
from dataclasses import dataclass
from os import environ
from pathlib import Path
from typing import Any

import numpy as np
from scipy.spatial.transform import Rotation

# A map group (a "place") is a set of tiles in one frame: the frame of the group's source map. The tile plan is made by
# placeframe-insta360 fleet/tiler.py (task #292) and stored as JSON, schema placeframe.map_group/1, one file per group
# in MAP_GROUPS_DIR (on this machine ~/pf_data/map_manifests/groups, mounted read-only). Each tile has a core box on
# the plan's floor plane (u min, v min, u max, v max, metres) and an overlap band.
#
# A cell is the download unit (task #296): about 1,000 images of one tile's core, made by the bisection of
# placeframe-insta360 research/bounded_builds/tile_cut.py (split the longer side of the floor box at the median until
# a part has few enough frames). A built tile gives its own frame positions; a tile that is not built yet takes the
# frames of the group's source map whose nearest core is that tile. Cells are computed, not stored: the same frames
# give the same cells.

SCHEMA = "placeframe.map_group/1"
GROUP_NAME = re.compile(r"^[A-Za-z0-9][A-Za-z0-9_.-]{0,127}$")
DEFAULT_DIR = "/map_groups"

type Box = tuple[float, float, float, float]


def groups_dir() -> Path:
    return Path(environ.get("MAP_GROUPS_DIR", DEFAULT_DIR))


def valid_name(group: str) -> bool:
    return bool(GROUP_NAME.match(group)) and ".." not in group


def load_plan(group: str, directory: Path | None = None) -> dict[str, Any] | None:
    """The stored plan of a group, or None when there is none (or the name is not a group name)."""
    if not valid_name(group):
        return None
    path = (directory or groups_dir()) / f"{group}.json"
    try:
        plan = json.loads(path.read_text())
    except (OSError, ValueError):
        return None
    if not isinstance(plan, dict) or plan.get("schema") != SCHEMA:  # pyright: ignore[reportUnknownMemberType]
        return None
    return plan  # pyright: ignore[reportUnknownVariableType]


def list_plans(directory: Path | None = None) -> list[dict[str, Any]]:
    directory = directory or groups_dir()
    try:
        names = sorted(p.stem for p in directory.glob("*.json"))
    except OSError:
        return []
    return [plan for name in names if (plan := load_plan(name, directory)) is not None]


def to_plane(plane: dict[str, Any], positions: np.ndarray) -> np.ndarray:
    """(n, 2) floor coordinates (u, v) in metres of (n, 3) positions in the group frame (as fleet/tiler.py)."""
    d = np.asarray(positions, float).reshape(-1, 3) - np.array(plane["origin"], float)
    return np.stack([d @ np.array(plane["u"], float), d @ np.array(plane["v"], float)], axis=1)


def from_plane(plane: dict[str, Any], uv: tuple[float, float], height: float = 0.0) -> np.ndarray:
    """The group-frame position of a floor point; height is along the plan's up axis from its origin."""
    origin = np.array(plane["origin"], float)
    return (
        origin
        + uv[0] * np.array(plane["u"], float)
        + uv[1] * np.array(plane["v"], float)
        + height * np.array(plane["up"], float)
    )


def box_distance(box: Box | list[float], uv: np.ndarray) -> np.ndarray:
    """Distance on the floor from each (u, v) point to a box (0 inside)."""
    uv = np.asarray(uv, float).reshape(-1, 2)
    du = np.maximum.reduce([box[0] - uv[:, 0], np.zeros(len(uv)), uv[:, 0] - box[2]])
    dv = np.maximum.reduce([box[1] - uv[:, 1], np.zeros(len(uv)), uv[:, 1] - box[3]])
    return np.hypot(du, dv)


def boxes_gap(a: Box, b: Box) -> float:
    du = max(a[0] - b[2], 0.0, b[0] - a[2])
    dv = max(a[1] - b[3], 0.0, b[1] - a[3])
    return float(math.hypot(du, dv))


def nearest_tile(plan: dict[str, Any], uv: np.ndarray) -> np.ndarray:
    """Index of the tile whose core box is nearest to each floor point (fleet/tiler.py tile_of)."""
    d = np.stack([box_distance(t["core_box"], uv) for t in plan["tiles"]], axis=1)
    return np.argmin(d, axis=1)


def images_per_frame(tile: dict[str, Any]) -> float:
    frames, images = tile.get("frames") or 0, tile.get("images") or 0
    return images / frames if frames and images else 1.0


def bisect(idx: np.ndarray, uv: np.ndarray, max_frames: int) -> list[np.ndarray]:
    """research/bounded_builds/tile_cut.py: split the longer side at the median until each part is small enough."""
    if len(idx) <= max_frames:
        return [idx]
    pts = uv[idx]
    axis = int(np.argmax(pts.max(0) - pts.min(0)))
    order = idx[np.argsort(pts[:, axis], kind="stable")]
    half = len(order) // 2
    return bisect(order[:half], uv, max_frames) + bisect(order[half:], uv, max_frames)


@dataclass
class Placement:
    """A localization map's transform: world = rotation @ map + translation (world: ECEF metres here)."""

    rotation: np.ndarray
    translation: np.ndarray

    @classmethod
    def from_row(cls, row: Any) -> Placement:
        quat = [row.rotation_x, row.rotation_y, row.rotation_z, row.rotation_w]
        return cls(Rotation.from_quat(quat).as_matrix(), np.array([row.position_x, row.position_y, row.position_z]))

    def to_world(self, p: np.ndarray) -> np.ndarray:
        return (np.asarray(p, float).reshape(-1, 3) @ self.rotation.T) + self.translation

    def from_world(self, p: np.ndarray) -> np.ndarray:
        return (np.asarray(p, float).reshape(-1, 3) - self.translation) @ self.rotation


def tile_frames(
    plan: dict[str, Any], source_positions: np.ndarray, built: dict[str, np.ndarray]
) -> dict[str, tuple[np.ndarray, str]]:
    """Per tile: its frame positions in the group frame and where they come from ("tile" or "source").

    built: tile name -> group-frame positions of the tile's own reconstruction (built tiles only). A built tile keeps
    only the frames whose nearest core is its own (its overlap band belongs to the neighbour cells)."""
    out: dict[str, tuple[np.ndarray, str]] = {}
    src_uv = to_plane(plan["plane"], source_positions) if len(source_positions) else np.zeros((0, 2))
    src_tile = nearest_tile(plan, src_uv) if len(src_uv) else np.zeros(0, int)
    for k, tile in enumerate(plan["tiles"]):
        name = tile["name"]
        if name in built and len(built[name]):
            pos = built[name]
            mine = nearest_tile(plan, to_plane(plan["plane"], pos)) == k
            out[name] = (pos[mine], "tile")
        else:
            out[name] = (np.asarray(source_positions, float).reshape(-1, 3)[src_tile == k], "source")
    return out


def make_cells(
    plan: dict[str, Any], frames: dict[str, tuple[np.ndarray, str]], images_per_cell: int = 1000
) -> list[dict[str, Any]]:
    """The cells of each tile's core (about images_per_cell images each), with their floor boxes and centres."""
    cells: list[dict[str, Any]] = []
    for tile in plan["tiles"]:
        pos, source = frames.get(tile["name"], (np.zeros((0, 3)), "source"))
        if not len(pos):
            continue
        per_frame = images_per_frame(tile)
        max_frames = max(1, int(images_per_cell // per_frame))
        uv = to_plane(plan["plane"], pos)
        up = np.array(plan["plane"]["up"], float)
        height = (pos - np.array(plan["plane"]["origin"], float)) @ up
        parts = bisect(np.arange(len(pos)), uv, max_frames)
        # Order the cells along the tile (u, then v of their centres) so that their names do not depend on the split.
        parts.sort(key=lambda p: (round(float(uv[p, 0].mean()), 3), round(float(uv[p, 1].mean()), 3)))
        for n, part in enumerate(parts):
            lo, hi = uv[part].min(0), uv[part].max(0)
            centre_uv = (float(uv[part, 0].mean()), float(uv[part, 1].mean()))
            cells.append({
                "id": f"{tile['name']}/c{n:02d}",
                "tile": tile["name"],
                "box": [round(float(lo[0]), 3), round(float(lo[1]), 3), round(float(hi[0]), 3), round(float(hi[1]), 3)],
                "centre_uv": [round(centre_uv[0], 3), round(centre_uv[1], 3)],
                "centre": from_plane(plan["plane"], centre_uv, float(height[part].mean())).round(4).tolist(),
                "frames": len(part),
                "images": round(len(part) * per_frame),
                "frames_from": source,
            })
    return cells


def add_neighbours(cells: list[dict[str, Any]], gap_m: float = 1.0) -> list[dict[str, Any]]:
    """Each cell's neighbours: the cells (of any tile) whose floor boxes are within gap_m of its box."""
    for cell in cells:
        box: Box = tuple(cell["box"])  # pyright: ignore[reportAssignmentType]
        cell["neighbours"] = [
            other["id"]
            for other in cells
            if other is not cell and boxes_gap(box, tuple(other["box"])) <= gap_m  # pyright: ignore[reportArgumentType]
        ]
    return cells


def cell_at(plan: dict[str, Any], cells: list[dict[str, Any]], position: np.ndarray) -> tuple[dict[str, Any], float]:
    """The cell that holds a group-frame position (the nearest box; 0 m inside), and its distance on the floor."""
    uv = to_plane(plan["plane"], position)
    d = [float(box_distance(c["box"], uv)[0]) for c in cells]
    k = int(np.argmin(d))
    return cells[k], d[k]


def download_cells(
    plan: dict[str, Any], cells: list[dict[str, Any]], cell: dict[str, Any], position: np.ndarray, reach_m: float
) -> list[dict[str, Any]]:
    """The cell that holds a position, then its neighbours whose box is within reach_m of the position (nearest first)."""
    uv = to_plane(plan["plane"], position)
    by_id = {c["id"]: c for c in cells}
    near = [(float(box_distance(by_id[n]["box"], uv)[0]), n) for n in cell["neighbours"]]
    return [cell, *(by_id[n] for d, n in sorted(near) if d <= reach_m)]


def tile_summary(plan: dict[str, Any], tile: dict[str, Any]) -> dict[str, Any]:
    b = tile["core_box"]
    centre = from_plane(plan["plane"], ((b[0] + b[2]) / 2, (b[1] + b[3]) / 2))
    return {
        "name": tile["name"],
        "core_box": b,
        "overlap_m": tile.get("overlap_m", plan.get("overlap_m")),
        "centre": centre.round(4).tolist(),
        "images": tile.get("images"),
        "frames": tile.get("frames"),
        "core_images": tile.get("core_images"),
        "core_frames": tile.get("core_frames"),
        "reconstruction_id": tile.get("reconstruction_id"),
        "map_id": tile.get("map_id"),
        "built": bool(tile.get("reconstruction_id") and tile.get("map_id")),
    }


def source_field(plan: dict[str, Any], key: str) -> Any:
    source: dict[str, Any] = plan.get("source") or {}
    return source.get(key)


def group_summary(plan: dict[str, Any]) -> dict[str, Any]:
    tiles = plan.get("tiles", [])
    return {
        "group": plan["group"],
        "name": plan.get("name", plan["group"]),
        "updated": plan.get("updated"),
        "source_map_id": source_field(plan, "map_id"),
        "source_reconstruction_id": source_field(plan, "reconstruction_id"),
        "convention": plan.get("convention", "OPENCV"),
        "overlap_m": plan.get("overlap_m"),
        "frames": plan.get("frames"),
        "images": plan.get("images"),
        "tile_count": len(tiles),
        "tiles_built": sum(1 for t in tiles if t.get("reconstruction_id") and t.get("map_id")),
    }


def map_ids(plan: dict[str, Any]) -> set[str]:
    """Every localization map id of a group: the source map and the built tiles."""
    ids = {t["map_id"] for t in plan.get("tiles", []) if t.get("map_id")}
    if source_field(plan, "map_id"):
        ids.add(source_field(plan, "map_id"))
    return {str(i) for i in ids}


def tiled_source_map_id(plans: list[dict[str, Any]], requested: set[str]) -> str | None:
    # The localizer routes a tiled place by one position in the group frame (the source map's frame) per request, so a
    # position is only meaningful when the requested tiles belong to exactly one group.
    sources = {
        str(source_field(plan, "map_id"))
        for plan in plans
        if source_field(plan, "map_id")
        and {str(t["map_id"]) for t in plan.get("tiles", []) if t.get("map_id")} & requested
    }
    return next(iter(sources)) if len(sources) == 1 else None
