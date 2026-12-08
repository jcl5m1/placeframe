from __future__ import annotations

from io import BytesIO
from struct import pack
from typing import TYPE_CHECKING, Annotated, Any, Optional, cast
from uuid import UUID

if TYPE_CHECKING:
    from mypy_boto3_s3.type_defs import ObjectIdentifierTypeDef

from core.axis_convention import (
    AxisConvention,
    change_basis_unity_from_opencv_points,
    change_basis_unity_from_opencv_poses,
)
from core.reconstruction_manifest import MANIFEST_VERSION, Manifest
from core.reconstruction_metrics import ReconstructionMetrics
from core.reconstruction_options import ReconstructionOptions
from datamodels.public_dtos import (
    ReconstructionCreate,
    ReconstructionRead,
    reconstruction_from_dto,
    reconstruction_to_dto,
)
from datamodels.public_tables import CaptureSession, LocalizationMap, Reconstruction, ReconstructionStatus
from litestar import Request, Router, delete, get, post, put
from litestar.di import Provide
from litestar.exceptions import ClientException, HTTPException, NotFoundException
from litestar.params import KwargDefinition, Parameter
from litestar.response import Stream
from litestar.status_codes import HTTP_409_CONFLICT
from numpy import ascontiguousarray, float32, load, uint8
from pydantic import BaseModel, Field
from sqlalchemy import select
from sqlalchemy.ext.asyncio import AsyncSession

from .. import lease_lanes
from ..database import get_session, orchestration_session
from ..object_reads import bytes_response, object_stream, read_object
from ..settings import get_settings
from ..stores import create_store_client
from .leases import open_jobs

settings = get_settings()
BUCKET = "dev-reconstructions"


s3_client = create_store_client()


# A queued reconstruction also tells why it waits: queue_position (1 = the next job of its lane) and waiting_for.
class ReconstructionQueueRead(ReconstructionRead):
    queue_position: Optional[int] = Field(default=None, description="Place in the queue of its lane; 1 is next.")
    waiting_for: Optional[str] = Field(default=None, description="Why a queued reconstruction waits, in words.")


class ReconstructionCreateWithOptions(BaseModel):
    create: ReconstructionCreate
    options: Optional[ReconstructionOptions] = Field(
        default=None, description="Optional reconstruction options to use during reconstruction."
    )


@post("")
async def create_reconstruction(session: AsyncSession, data: ReconstructionCreateWithOptions) -> ReconstructionRead:
    # If we were provided an ID, ensure it doesn't already exist
    if data.create.id is not None:
        result = await session.execute(select(Reconstruction).where(Reconstruction.id == data.create.id))
        existing_row = result.scalar_one_or_none()

        if existing_row is not None:
            raise HTTPException(
                status_code=HTTP_409_CONFLICT, detail=f"Reconstruction with id {data.create.id} already exists"
            )

    capture_session = await session.get(CaptureSession, data.create.capture_session_id)
    if not capture_session:
        raise NotFoundException(f"Capture session with id {data.create.capture_session_id} not found")

    manifest = Manifest(options=data.options or ReconstructionOptions(), metrics=ReconstructionMetrics())

    row = reconstruction_from_dto(data.create)
    row.status = ReconstructionStatus.QUEUED
    row.manifest = manifest.model_dump(mode="json")
    row.manifest_version = MANIFEST_VERSION

    session.add(row)

    await session.flush()
    await session.refresh(row)

    return reconstruction_to_dto(row)


@delete("/{id:uuid}")
async def delete_reconstruction(session: AsyncSession, id: UUID) -> None:
    row = await session.get(Reconstruction, id)

    if not row:
        raise NotFoundException(f"Reconstruction with id {id} not found")

    result = await session.execute(select(LocalizationMap).where(LocalizationMap.reconstruction_id == id))
    localization_map = result.scalar_one_or_none()

    if localization_map:
        raise NotFoundException(f"Reconstruction with id {id} has an associated localization map and cannot be deleted")

    # Delete S3 objects before the row so a synchronous failure leaves a recoverable state.
    # The row id is the only handle to find these objects in MinIO.
    prefix = f"{id}/"
    paginator = s3_client.get_paginator("list_objects_v2")
    for page in paginator.paginate(Bucket=settings.reconstructions_bucket, Prefix=prefix):
        objects: list[ObjectIdentifierTypeDef] = [
            {"Key": key} for obj in page.get("Contents", []) if (key := obj.get("Key")) is not None
        ]
        if objects:
            response = s3_client.delete_objects(Bucket=settings.reconstructions_bucket, Delete={"Objects": objects})
            errors = response.get("Errors", [])
            if errors:
                raise RuntimeError(f"S3 delete failed for {len(errors)} objects under {prefix}")

    await session.delete(row)

    await session.flush()
    return None


@get("")
async def get_reconstructions(
    session: AsyncSession,
    ids: Annotated[list[UUID] | None, Parameter(description="Optional list of Ids to filter by")] = None,
    capture_session_ids: Annotated[
        list[UUID] | None, Parameter(description="Optional list of capture session Ids to filter by")
    ] = None,
    capture_session_name: Annotated[
        Optional[str], Parameter(description="Optional capture session name to filter by")
    ] = None,
) -> list[ReconstructionRead]:
    if capture_session_name and capture_session_ids:
        raise ClientException("Cannot provide both capture_session_ids and capture_session_name")

    query = select(Reconstruction)

    if ids:
        query = query.where(Reconstruction.id.in_(ids))

    if capture_session_ids:
        query = query.where(Reconstruction.capture_session_id.in_(capture_session_ids))

    if capture_session_name:
        result = await session.execute(select(CaptureSession.id).where(CaptureSession.name == capture_session_name))
        capture_session_row = result.scalar_one_or_none()
        if not capture_session_row:
            raise NotFoundException(f"Capture session with name {capture_session_name} not found")
        query = query.where(Reconstruction.capture_session_id == capture_session_row)

    result = await session.execute(query)

    return [reconstruction_to_dto(row) for row in result.scalars().all()]


@get("/{id:uuid}")
async def get_reconstruction(session: AsyncSession, id: UUID) -> ReconstructionQueueRead:
    row = await session.get(Reconstruction, id)

    if not row:
        raise NotFoundException(f"Reconstruction with id {id} not found")

    read = ReconstructionQueueRead.model_validate(reconstruction_to_dto(row).model_dump())
    if row.status != ReconstructionStatus.QUEUED:
        return read
    async with orchestration_session() as orchestration:
        queued, running = await open_jobs(orchestration)
    job = next((j for j in queued if j.id == row.id), None)
    if job is None:
        return read
    return read.model_copy(update=lease_lanes.queue_info(job, queued, running, lease_lanes.STATE.small_active()))


async def fetch_reconstruction_status(session: AsyncSession, id: UUID) -> ReconstructionStatus:
    row = await session.get(Reconstruction, id)

    if not row:
        raise NotFoundException(f"Reconstruction with id {id} not found")
    return row.status


@get("/{id:uuid}/localization_map")
async def get_reconstruction_localization_map(session: AsyncSession, id: UUID) -> UUID:
    row = await session.get(Reconstruction, id)

    if not row:
        raise NotFoundException(f"Reconstruction with id {id} not found")

    result = await session.execute(select(LocalizationMap.id).where(LocalizationMap.reconstruction_id == id))

    localization_map = result.scalar_one_or_none()

    if localization_map is None:
        raise NotFoundException(f"Localization map for reconstruction with id {id} not found")

    return localization_map


@put("/{id:uuid}/retry")
async def retry_reconstruction(session: AsyncSession, id: UUID) -> ReconstructionRead:
    row = await session.get(Reconstruction, id)

    if not row:
        raise NotFoundException(f"Reconstruction with id {id} not found")

    if row.status not in (ReconstructionStatus.FAILED, ReconstructionStatus.CANCELLED):
        raise HTTPException(
            status_code=HTTP_409_CONFLICT,
            detail=f"Reconstruction with id {id} is in state {row.status.value} and cannot be retried",
        )

    row.status = ReconstructionStatus.QUEUED
    row.error = None
    row.progress_current = None
    row.progress_total = None
    row.progress_attempt = None

    await session.flush()
    await session.refresh(row)

    return reconstruction_to_dto(row)


@get("/{id:uuid}/points", media_type="application/octet-stream")
async def get_reconstruction_points(
    request: Request[Any, Any, Any],
    session: AsyncSession,
    id: UUID,
    axis_convention: Annotated[AxisConvention, Parameter(description="List of Ids to delete")],
) -> Annotated[bytes, KwargDefinition(format="binary")]:
    row = await session.get(Reconstruction, id)
    if not row:
        raise NotFoundException(f"Reconstruction with id {id} not found")

    npz_bytes = read_object(s3_client, settings.reconstructions_bucket, f"{row.id}/sfm_model/points3D.npz", "points")

    # Extract positions and colors
    with load(BytesIO(npz_bytes)) as npz:
        point_cloud_positions = npz["positions"]
        point_cloud_colors = npz["colors"]

    # Change basis if needed
    if axis_convention == AxisConvention.UNITY:
        point_cloud_positions = change_basis_unity_from_opencv_points(point_cloud_positions)

    return cast(
        bytes,
        bytes_response(
            request,
            pack("<I", int(point_cloud_positions.shape[0]))
            + ascontiguousarray(point_cloud_positions, dtype=float32).astype("<f4", copy=False).tobytes()
            + ascontiguousarray(point_cloud_colors, dtype=uint8).tobytes(),
            "application/octet-stream",
        ),
    )


@get("/{id:uuid}/frame_poses", media_type="application/octet-stream")
async def get_reconstruction_frame_poses(
    request: Request[Any, Any, Any],
    session: AsyncSession,
    id: UUID,
    axis_convention: Annotated[AxisConvention, Parameter(description="Axis convention for returned poses")],
) -> Annotated[bytes, KwargDefinition(format="binary")]:
    row = await session.get(Reconstruction, id)
    if not row:
        raise NotFoundException(f"Reconstruction with id {id} not found")

    npz_bytes = read_object(
        s3_client, settings.reconstructions_bucket, f"{row.id}/sfm_model/frame_poses.npz", "frame poses"
    )

    # Extract positions and orientations
    with load(BytesIO(npz_bytes)) as npz:
        frame_positions = npz["positions"]
        frame_orientations = npz["orientations"]

    # Change basis if needed
    if axis_convention == AxisConvention.UNITY:
        frame_positions, frame_orientations = change_basis_unity_from_opencv_poses(frame_positions, frame_orientations)

    return cast(
        bytes,
        bytes_response(
            request,
            pack("<I", int(frame_positions.shape[0]))
            + ascontiguousarray(frame_positions, dtype=float32).astype("<f4", copy=False).tobytes()
            + ascontiguousarray(frame_orientations, dtype=float32).astype("<f4", copy=False).tobytes(),
            "application/octet-stream",
        ),
    )


# The download form of a map (task #297): the binary COLMAP model and the localizer files (features, global
# descriptors, OPQ matrix, PQ quantizer) in one zstd tar, made once per map from its text files by
# placeframe-insta360 ops/map_binary.py (schema placeframe.map_bundle/1). Lossless, about half the size of the text
# map. The text files stay in the bucket for the tools that read them; the other endpoints do not change.
MAP_BUNDLE_KEY = "download/map.tar.zst"
MAP_BUNDLE_FORMAT = "placeframe.map_bundle/1"


@get(
    "/{id:uuid}/map_bundle",
    media_type="application/zstd",
    content_encoding="binary",
    content_media_type="application/zstd",
)
async def get_reconstruction_map_bundle(request: Request[Any, Any, Any], session: AsyncSession, id: UUID) -> Stream:
    row = await session.get(Reconstruction, id)
    if not row:
        raise NotFoundException(f"Reconstruction with id {id} not found")
    return object_stream(
        request,
        s3_client,
        settings.reconstructions_bucket,
        f"{row.id}/{MAP_BUNDLE_KEY}",
        NotFoundException(f"Reconstruction {id} has no download bundle yet"),
        "application/zstd",
        {"Content-Disposition": f'attachment; filename="{id}.map.tar.zst"', "X-Map-Format": MAP_BUNDLE_FORMAT},
    )


router = Router(
    "/reconstructions",
    tags=["Reconstructions"],
    dependencies={"session": Provide(get_session)},
    route_handlers=[
        create_reconstruction,
        delete_reconstruction,
        get_reconstructions,
        get_reconstruction,
        get_reconstruction_localization_map,
        retry_reconstruction,
        get_reconstruction_points,
        get_reconstruction_frame_poses,
        get_reconstruction_map_bundle,
    ],
)
