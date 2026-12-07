from __future__ import annotations

from io import BytesIO
from threading import Lock
from typing import Any
from uuid import UUID

import numpy as np
from common.boto_clients import create_s3_client
from datamodels.public_tables import LocalizationMap
from litestar import Router, get
from litestar.di import Provide
from litestar.exceptions import ClientException, NotFoundException
from sqlalchemy.ext.asyncio import AsyncSession

from .. import map_group_plan as mg
from ..database import get_session
from ..object_reads import read_object
from ..settings import get_settings
from .localization_maps import fetch_localization_maps

# Map groups (task #296): a place made of tiles (fleet/tiler.py plan, see map_group_plan). Read only: the map updater
# writes the plans. Positions in and out are world positions (the frame of /localization-maps, ECEF metres) unless a
# field says "group frame" (the source map's frame) or "uv" (the plan's floor plane).

_s3: Any = None
_cache: dict[tuple[Any, ...], list[dict[str, Any]]] = {}
_cache_lock = Lock()
_CACHE_SIZE = 16


def _s3_client() -> Any:
    global _s3
    if _s3 is None:
        settings = get_settings()
        _s3 = create_s3_client(
            minio_endpoint_url=settings.minio_endpoint_url,
            minio_access_key=settings.minio_access_key,
            minio_secret_key=settings.minio_secret_key,
        )
    return _s3


def _frame_positions(reconstruction_id: str) -> np.ndarray:
    body = read_object(
        _s3_client(),
        get_settings().reconstructions_bucket,
        f"{reconstruction_id}/sfm_model/frame_poses.npz",
        "frame poses",
    )
    with np.load(BytesIO(body)) as npz:
        return npz["positions"].astype("float64")


def _plan(group: str) -> dict[str, Any]:
    plan = mg.load_plan(group)
    if plan is None:
        raise NotFoundException(f"Map group {group} not found")
    return plan


async def _map_row(session: AsyncSession, map_id: str | None) -> LocalizationMap | None:
    if not map_id:
        return None
    try:
        return await session.get(LocalizationMap, UUID(str(map_id)))
    except ValueError:
        return None


async def _source(session: AsyncSession, plan: dict[str, Any]) -> tuple[LocalizationMap, mg.Placement]:
    # The source map gives the group frame. A caller who cannot read it (other tenant, deleted) does not see the group.
    row = await _map_row(session, mg.source_field(plan, "map_id"))
    if row is None:
        raise NotFoundException(f"Map group {plan['group']} not found")
    return row, mg.Placement.from_row(row)


async def _cells(
    session: AsyncSession, plan: dict[str, Any], source: LocalizationMap, placement: mg.Placement, images_per_cell: int
) -> list[dict[str, Any]]:
    built: dict[str, tuple[str, mg.Placement]] = {}
    for tile in plan["tiles"]:
        row = await _map_row(session, tile.get("map_id")) if tile.get("reconstruction_id") else None
        if row is not None:
            built[tile["name"]] = (str(row.reconstruction_id), mg.Placement.from_row(row))
    key = (
        plan["group"],
        plan.get("updated"),
        images_per_cell,
        str(source.reconstruction_id),
        tuple(placement.translation.round(4)),
        tuple(placement.rotation.round(8).ravel()),
        tuple(
            (n, r, tuple(p.translation.round(4)), tuple(p.rotation.round(8).ravel()))
            for n, (r, p) in sorted(built.items())
        ),
    )
    with _cache_lock:
        if key in _cache:
            return _cache[key]
    built_positions = {
        # A built tile's frames: tile frame -> world (its placement) -> group frame (the source map's placement).
        name: placement.from_world(p.to_world(_frame_positions(recon)))
        for name, (recon, p) in built.items()
    }
    unbuilt = [t for t in plan["tiles"] if t["name"] not in built_positions]
    source_positions = _frame_positions(str(source.reconstruction_id)) if unbuilt else np.zeros((0, 3))
    cells = mg.make_cells(plan, mg.tile_frames(plan, source_positions, built_positions), images_per_cell)
    mg.add_neighbours(cells)
    for cell in cells:
        cell["centre_world"] = placement.to_world(np.array(cell["centre"]))[0].round(4).tolist()
    with _cache_lock:
        if len(_cache) >= _CACHE_SIZE:
            _cache.pop(next(iter(_cache)))
        _cache[key] = cells
    return cells


def _check_images_per_cell(images_per_cell: int) -> None:
    if not 50 <= images_per_cell <= 20000:
        raise ClientException("images_per_cell must be between 50 and 20000")


@get("")
async def get_map_groups(
    session: AsyncSession,
    position_x: float | None = None,
    position_y: float | None = None,
    position_z: float | None = None,
    radius: float | None = None,
) -> list[dict[str, Any]]:
    """The map groups. With a position and a radius: only the groups with a map (the source map or a built tile) that
    has a camera within the radius (the spatial query of /localization-maps)."""
    plans = mg.list_plans()
    spatial = [position_x, position_y, position_z, radius]
    if any(p is not None for p in spatial):
        near = await fetch_localization_maps(session, None, None, position_x, position_y, position_z, radius)
        near_ids = {str(m.id) for m in near}
        plans = [p for p in plans if mg.map_ids(p) & near_ids]
    out: list[dict[str, Any]] = []
    for plan in plans:
        if await _map_row(session, mg.source_field(plan, "map_id")) is not None:
            out.append(mg.group_summary(plan))
    return out


@get("/{group:str}")
async def get_map_group(session: AsyncSession, group: str) -> dict[str, Any]:
    """A group and its tiles (core boxes on the plan's floor plane, centres in the world frame)."""
    plan = _plan(group)
    _, placement = await _source(session, plan)
    tiles = [mg.tile_summary(plan, t) for t in plan["tiles"]]
    for tile in tiles:
        tile["centre_world"] = placement.to_world(np.array(tile["centre"]))[0].round(4).tolist()
    return {**mg.group_summary(plan), "plane": plan["plane"], "tiles": tiles}


@get("/{group:str}/cells")
async def get_map_group_cells(session: AsyncSession, group: str, images_per_cell: int = 1000) -> list[dict[str, Any]]:
    """The download cells of a group: about images_per_cell images of one tile's core each, with their neighbours."""
    _check_images_per_cell(images_per_cell)
    plan = _plan(group)
    source, placement = await _source(session, plan)
    return await _cells(session, plan, source, placement, images_per_cell)


@get("/{group:str}/cells/near")
async def get_map_group_cells_near(
    session: AsyncSession,
    group: str,
    position_x: float,
    position_y: float,
    position_z: float,
    images_per_cell: int = 1000,
    max_distance: float = 30.0,
    reach: float | None = None,
) -> dict[str, Any]:
    """The cell that holds a world position and its neighbours: what a phone at that position downloads.

    download: the cell that holds the position and the neighbours whose box is within reach m of it (default: the
    group's overlap, 8 m), so that a phone near a cell border has the other side too."""
    _check_images_per_cell(images_per_cell)
    plan = _plan(group)
    source, placement = await _source(session, plan)
    cells = await _cells(session, plan, source, placement, images_per_cell)
    if not cells:
        raise NotFoundException(f"Map group {group} has no cells")
    local = placement.from_world(np.array([position_x, position_y, position_z]))
    cell, distance = mg.cell_at(plan, cells, local)
    if distance > max_distance:
        raise NotFoundException(f"The position is {distance:.0f} m from the nearest cell of map group {group}")
    by_id = {c["id"]: c for c in cells}
    neighbours = [by_id[n] for n in cell["neighbours"]]
    reach_m = float(reach if reach is not None else plan.get("overlap_m") or 8.0)
    download = mg.download_cells(plan, cells, cell, local, reach_m)
    return {
        "group": plan["group"],
        "position": local[0].round(4).tolist(),
        "position_uv": mg.to_plane(plan["plane"], local)[0].round(3).tolist(),
        "distance_m": round(distance, 3),
        "tile": cell["tile"],
        "cell": cell,
        "neighbours": neighbours,
        "reach_m": reach_m,
        "download": [c["id"] for c in download],
        "images": sum(c["images"] for c in download),
    }


router = Router(
    "/map-groups",
    tags=["Map Groups"],
    dependencies={"session": Provide(get_session)},
    route_handlers=[get_map_groups, get_map_group, get_map_group_cells, get_map_group_cells_near],
)
