from __future__ import annotations

from datetime import datetime
from typing import Any
from uuid import UUID

from core.camera_config import CAMERA_MODELS, CameraConfig, CameraModel, ImageOrientation, RECTIFIED_HFOV_DEFAULT_DEG
from datamodels.public_tables import CameraProfile, Device
from litestar import Request, Response, Router, delete, get, post
from litestar.di import Provide
from litestar.status_codes import (
    HTTP_200_OK,
    HTTP_201_CREATED,
    HTTP_400_BAD_REQUEST,
    HTTP_403_FORBIDDEN,
    HTTP_404_NOT_FOUND,
    HTTP_409_CONFLICT,
)
from pydantic import BaseModel, Field, FiniteFloat, ValidationError
from sqlalchemy import func, select, update
from sqlalchemy.dialects.postgresql import insert
from sqlalchemy.ext.asyncio import AsyncSession

from ..database import get_session
from ..errors import api_error, is_device

MAX_PROFILES_PER_TENANT = 50
MAX_SIDE = 16384


# The value checks are made in create_camera_profile, so that each refusal has its code: an unknown model is
# camera_model, a wrong distortion count or a value out of range is camera_params.
class CameraProfileCreate(BaseModel):
    name: str = Field(min_length=1, max_length=100)
    model: str
    width: int
    height: int
    fx: FiniteFloat
    fy: FiniteFloat
    cx: FiniteFloat
    cy: FiniteFloat
    distortion: list[FiniteFloat] = Field(default_factory=list[FiniteFloat])
    orientation: str = "TOP_LEFT"
    rectified_hfov_deg: FiniteFloat = RECTIFIED_HFOV_DEFAULT_DEG


class CameraProfileRead(BaseModel):
    id: UUID
    name: str
    model: CameraModel
    width: int
    height: int
    fx: float
    fy: float
    cx: float
    cy: float
    distortion: list[float]
    orientation: ImageOrientation
    rectified_hfov_deg: float
    created_at: datetime
    created_by_device_id: UUID | None


# Same values again (same tenant): 200 with the existing profile, so a device can post its camera at each start.
@post("", status_code=HTTP_201_CREATED)
async def create_camera_profile(
    request: Request[Any, Any, Any], session: AsyncSession, data: CameraProfileCreate
) -> Response[CameraProfileRead]:
    if data.model not in CAMERA_MODELS:
        raise api_error(
            HTTP_400_BAD_REQUEST,
            "camera_model",
            f"Unknown model {data.model[:40]!r}: one of {', '.join(CAMERA_MODELS)}",
        )
    if not (0 < data.width <= MAX_SIDE and 0 < data.height <= MAX_SIDE and data.fx > 0 and data.fy > 0):
        raise api_error(HTTP_400_BAD_REQUEST, "camera_params", f"width and height 1 to {MAX_SIDE}; fx and fy above 0")
    try:
        camera = CameraConfig.model_validate(data.model_dump(exclude={"name"}))
    except ValidationError as e:
        raise api_error(HTTP_400_BAD_REQUEST, "camera_params", _first_error(e)) from e
    params_hash = camera.params_hash()
    existing = await _by_hash(session, params_hash)
    if existing is not None:
        await _device_uses(request, session, existing.id)
        return Response(_read(existing), status_code=HTTP_200_OK)
    count = await session.scalar(select(func.count()).select_from(CameraProfile))
    if (count or 0) >= MAX_PROFILES_PER_TENANT:
        raise api_error(
            HTTP_409_CONFLICT,
            "camera_profile_limit",
            f"At most {MAX_PROFILES_PER_TENANT} camera profiles; remove one first",
        )
    device_id = request.auth.get("device_id") if is_device(request.auth) else None
    row = await session.scalar(
        insert(CameraProfile)
        .values(
            name=data.name,
            model=camera.model,
            width=camera.width,
            height=camera.height,
            fx=camera.fx,
            fy=camera.fy,
            cx=camera.cx,
            cy=camera.cy,
            distortion=camera.distortion,
            orientation=camera.orientation,
            rectified_hfov_deg=camera.rectified_hfov_deg,
            params_hash=params_hash,
            created_by_device_id=UUID(device_id) if device_id else None,
        )
        .on_conflict_do_nothing(constraint="camera_profiles_params_key")
        .returning(CameraProfile)
    )
    if row is None:  # the same profile was posted at the same time by another request
        existing = await _by_hash(session, params_hash)
        assert existing is not None
        await _device_uses(request, session, existing.id)
        return Response(_read(existing), status_code=HTTP_200_OK)
    await _device_uses(request, session, row.id)
    return Response(_read(row), status_code=HTTP_201_CREATED)


@get("")
async def get_camera_profiles(session: AsyncSession) -> list[CameraProfileRead]:
    rows = (await session.scalars(select(CameraProfile).order_by(CameraProfile.created_at))).all()
    return [_read(r) for r in rows]


@get("/{id:uuid}")
async def get_camera_profile(session: AsyncSession, id: UUID) -> CameraProfileRead:
    return _read(await fetch_camera_profile(session, id))


@delete("/{id:uuid}")
async def delete_camera_profile(request: Request[Any, Any, Any], session: AsyncSession, id: UUID) -> None:
    if is_device(request.auth):
        raise api_error(HTTP_403_FORBIDDEN, "device_scope", "A device token cannot remove a camera profile")
    await session.delete(await fetch_camera_profile(session, id))


async def fetch_camera_profile(session: AsyncSession, id: UUID) -> CameraProfile:
    row = await session.get(CameraProfile, id)
    if row is None:
        raise api_error(HTTP_404_NOT_FOUND, "camera_profile_not_found", f"No camera profile with id {id}")
    return row


def camera_of(row: CameraProfile) -> CameraConfig:
    return CameraConfig.model_validate({
        "model": row.model,
        "width": row.width,
        "height": row.height,
        "fx": row.fx,
        "fy": row.fy,
        "cx": row.cx,
        "cy": row.cy,
        "distortion": list(row.distortion),
        "orientation": row.orientation,
        "rectified_hfov_deg": row.rectified_hfov_deg,
    })


router = Router(
    "/camera-profiles",
    tags=["Camera profiles"],
    dependencies={"session": Provide(get_session)},
    route_handlers=[create_camera_profile, get_camera_profiles, get_camera_profile, delete_camera_profile],
)


# A device that posts its camera profile: the profile becomes the device's camera_profile_id (GET /devices).
async def _device_uses(request: Request[Any, Any, Any], session: AsyncSession, profile_id: UUID) -> None:
    if is_device(request.auth):
        await session.execute(
            update(Device).where(Device.id == UUID(request.auth["device_id"])).values(camera_profile_id=profile_id)
        )


def _first_error(e: ValidationError) -> str:
    error = e.errors()[0]
    where = ".".join(str(p) for p in error["loc"])
    return f"{where}: {error['msg']}" if where else error["msg"]


async def _by_hash(session: AsyncSession, params_hash: str) -> CameraProfile | None:
    return await session.scalar(select(CameraProfile).where(CameraProfile.params_hash == params_hash))


def _read(row: CameraProfile) -> CameraProfileRead:
    camera = camera_of(row)
    return CameraProfileRead(
        id=row.id,
        name=row.name,
        model=camera.model,
        width=camera.width,
        height=camera.height,
        fx=camera.fx,
        fy=camera.fy,
        cx=camera.cx,
        cy=camera.cy,
        distortion=camera.distortion,
        orientation=camera.orientation,
        rectified_hfov_deg=camera.rectified_hfov_deg,
        created_at=row.created_at,
        created_by_device_id=row.created_by_device_id,
    )
