import json
import os
import time
import zlib
from datetime import UTC, datetime
from pathlib import Path
from typing import Annotated, Any, cast
from uuid import UUID

from common.multipart_requests import (
    MultipartRequestModel,
    MultipartRequestOperation,
    multipart_json,
    multipart_json_list,
)
from core.axis_convention import AxisConvention
from core.camera_config import CameraConfig, PinholeCameraConfig
from core.localization_metrics import LocalizationMetrics
from core.transform import Float3, Float4, Transform
from datamodels.public_tables import LocalizationMap, Reconstruction
import httpx
from litestar import Request, Router, get, post
from litestar.datastructures import UploadFile
from litestar.di import Provide
from litestar.enums import RequestEncodingType
from litestar.exceptions import HTTPException
from litestar.params import Body
from litestar.status_codes import (
    HTTP_400_BAD_REQUEST,
    HTTP_404_NOT_FOUND,
    HTTP_413_REQUEST_ENTITY_TOO_LARGE,
    HTTP_415_UNSUPPORTED_MEDIA_TYPE,
    HTTP_422_UNPROCESSABLE_ENTITY,
    HTTP_502_BAD_GATEWAY,
    HTTP_503_SERVICE_UNAVAILABLE,
)
from placeframe_localizer_client import ApiClient, ApiException, Configuration
from placeframe_localizer_client.api.default_api import DefaultApi
from placeframe_localizer_client.models.axis_convention import AxisConvention as LocalizerAxisConvention
from placeframe_localizer_client.models.pinhole_camera_config import PinholeCameraConfig as LocalizerPinholeCameraConfig
from placeframe_localizer_client.models.reconstruction_metrics import (
    ReconstructionMetrics as LocalizerReconstructionMetrics,
)
from pydantic import AwareDatetime, BaseModel, BeforeValidator, Json
from sqlalchemy import select
from sqlalchemy.ext.asyncio import AsyncSession

from .. import map_group_plan as mg
from ..age_gate import refuse_minor
from ..database import get_session
from ..errors import api_error, is_device
from ..geofence import caller_roles, refuse_maps, refuse_point
from ..geofence_core import STATUS as GEOFENCE_STATUS
from ..position_hint import PositionHint, PositionHintField, position_in_map_frame
from ..settings import get_settings
from .camera_profiles import camera_of, fetch_camera_profile
from .localization_maps import fetch_localization_maps

settings = get_settings()
# Local addition: when set, every /localize request (image + parameters + response + latency) is written here
# so real client sessions can be replayed for localization metrics, regression tests and load simulation.
RECORD_DIR = os.environ.get("LOCALIZATION_RECORD_DIR")
# Images of device tokens (small embedded clients): a 640 x 480 JPEG is 30-60 KB.
DEVICE_MAX_IMAGE_BYTES = 512 * 1024
# The localizer's 4xx answers that the client can act on, with their extra.code; any other answer is a backend error.
LOCALIZER_CLIENT_ERRORS = {
    HTTP_400_BAD_REQUEST: "bad_request",
    HTTP_413_REQUEST_ENTITY_TOO_LARGE: "image_too_large",
    HTTP_415_UNSUPPORTED_MEDIA_TYPE: "image_format",
    HTTP_422_UNPROCESSABLE_ENTITY: "not_localized",
}


# The camera is camera_config (pinhole intrinsics of this image) or camera_profile_id (a registered camera profile,
# camera_profiles.py), exactly one of the two.
class LocalizationRequest(MultipartRequestModel):
    # Optional for a device token: then the device's maps (set at pairing).
    map_ids: Annotated[Json[list[UUID]], BeforeValidator(multipart_json_list)] | None = None
    camera_config: Annotated[Json[PinholeCameraConfig], BeforeValidator(multipart_json)] | None = None
    camera_profile_id: UUID | None = None
    axis_convention: AxisConvention
    retrieval_top_k: int | None = None
    ransac_threshold: float | None = None
    captured_at: AwareDatetime | None = None
    image: UploadFile


class MapLocalization(BaseModel):
    id: UUID
    camera_from_map_transform: Transform
    map_transform: Transform
    metrics: LocalizationMetrics


@post("/", operation_class=MultipartRequestOperation, guards=[refuse_minor])
async def localize_image(
    request: Request[Any, Any, Any],
    session: AsyncSession,
    data: Annotated[LocalizationRequest, Body(media_type=RequestEncodingType.MULTI_PART)],
) -> list[MapLocalization]:
    started = time.monotonic()
    received_at = datetime.now(UTC)
    image = await data.image.read()
    landmarks: list[dict[str, Any]] = []  # recorded only, not in the answer (task #352)
    data.map_ids = request_map_ids(request, data.map_ids)
    try:
        _check_image_size(request, image)
        camera = await request_camera(session, data.camera_config, data.camera_profile_id)
        result = await _localize(session, data, camera, image, landmarks, caller_roles(request.auth))
    except HTTPException as e:
        _record(request, data, image, received_at, started, None, e.status_code, landmarks)
        raise
    _record(request, data, image, received_at, started, result, 201, landmarks)
    return result


# The maps of a request: its map_ids, or for a device token without map_ids the device's maps.
def request_map_ids(request: Request[Any, Any, Any], map_ids: list[UUID] | None) -> list[UUID]:
    if map_ids is not None:
        return map_ids
    if is_device(request.auth):
        return [UUID(m) for m in request.auth["device"]["map_ids"]]
    raise api_error(HTTP_400_BAD_REQUEST, "bad_request", "map_ids is missing")


# The camera of a request: its pinhole camera_config, or the camera of its camera_profile_id (exactly one).
async def request_camera(
    session: AsyncSession, camera_config: PinholeCameraConfig | None, camera_profile_id: UUID | None
) -> CameraConfig:
    if (camera_config is None) == (camera_profile_id is None):
        raise api_error(HTTP_400_BAD_REQUEST, "bad_request", "Send camera_config or camera_profile_id, one of the two")
    if camera_profile_id is not None:
        return camera_of(await fetch_camera_profile(session, camera_profile_id))
    assert camera_config is not None
    return CameraConfig.model_validate(camera_config.model_dump())


async def _localize(
    session: AsyncSession,
    data: LocalizationRequest,
    camera: CameraConfig,
    image: bytes,
    landmarks: list[dict[str, Any]],
    roles: list[str],
) -> list[MapLocalization]:
    reconstruction_id_to_map_id = {
        map.reconstruction_id: map for map in await fetch_localization_maps(session, data.map_ids or [])
    }
    if not reconstruction_id_to_map_id:
        raise _no_maps(data.map_ids or [])
    refuse_maps(reconstruction_id_to_map_id.values(), roles)
    manifest_rows = (
        await session.execute(
            select(Reconstruction.id, Reconstruction.manifest).where(
                Reconstruction.id.in_(reconstruction_id_to_map_id.keys())
            )
        )
    ).all()

    async with _localizer_api() as api_client:
        try:
            localizations = await DefaultApi(api_client).localize_image(
                reconstruction_ids=list(reconstruction_id_to_map_id.keys()),
                metrics={
                    str(row_id): LocalizerReconstructionMetrics.model_validate(manifest["metrics"])
                    for row_id, manifest in manifest_rows
                },
                # The localizer reads the lens model fields of a camera profile (model, distortion,
                # rectified_hfov_deg) as additional properties of its camera_config.
                camera_config=cast(
                    LocalizerPinholeCameraConfig, LocalizerPinholeCameraConfig.from_dict(_localizer_camera(camera))
                ),
                axis_convention=LocalizerAxisConvention(data.axis_convention.value),
                image=image,
                retrieval_top_k=data.retrieval_top_k,
                ransac_threshold=data.ransac_threshold,
            )
            for localization in localizations:
                if (record := _landmarks_of(localization)) is not None:
                    landmarks.append(_with_map_id(record, reconstruction_id_to_map_id))

            return [
                MapLocalization(
                    id=reconstruction_id_to_map_id[localization.id].id,
                    camera_from_map_transform=Transform.model_validate(localization.transform.model_dump()),
                    map_transform=Transform(
                        translation=Float3(
                            x=reconstruction_id_to_map_id[localization.id].position_x,
                            y=reconstruction_id_to_map_id[localization.id].position_y,
                            z=reconstruction_id_to_map_id[localization.id].position_z,
                        ),
                        rotation=Float4(
                            x=reconstruction_id_to_map_id[localization.id].rotation_x,
                            y=reconstruction_id_to_map_id[localization.id].rotation_y,
                            z=reconstruction_id_to_map_id[localization.id].rotation_z,
                            w=reconstruction_id_to_map_id[localization.id].rotation_w,
                        ),
                    ),
                    metrics=LocalizationMetrics.model_validate(localization.metrics.model_dump()),
                )
                for localization in localizations
            ]

        except ApiException as e:
            status = cast(int | None, e.status)
            landmarks.extend(_with_map_id(r, reconstruction_id_to_map_id) for r in _failed_landmarks(e))
            if (loading := _map_loading(status, cast(str | None, e.body), e.headers)) is not None:
                raise loading from e
            if (missing := _map_files_missing(status, cast(str | None, e.body))) is not None:
                raise missing from e
            if status in LOCALIZER_CLIENT_ERRORS:
                # The localizer's reason (no matches, confidence below the gate, an unreadable image, ...) tells
                # clients why a frame failed.
                raise api_error(status, LOCALIZER_CLIENT_ERRORS[status], _localizer_detail(e)) from e
            raise api_error(HTTP_502_BAD_GATEWAY, "localizer_unavailable", "Localization session backend error") from e


class TrackedLocalizationRequest(MultipartRequestModel):
    # Optional for a device token: then the device's maps (set at pairing).
    map_ids: Annotated[Json[list[UUID]], BeforeValidator(multipart_json_list)] | None = None
    camera_config: Annotated[Json[PinholeCameraConfig], BeforeValidator(multipart_json)] | None = None
    camera_profile_id: UUID | None = None
    session_id: str
    odometry_from_camera: Annotated[Json[Transform], BeforeValidator(multipart_json)]
    image: UploadFile
    position_hint: PositionHintField = None
    captured_at: AwareDatetime | None = None


class TrackedMapLocalization(BaseModel):
    map_id: UUID | None
    probability: float
    sigma_m: float | None
    fixes: int
    hypotheses: int
    unknown: float
    camera_from_map_transform: Transform | None
    odometry_from_map_transform: Transform | None
    map_transform: Transform | None
    frame_candidates: int
    frame_agreed: bool
    frame_confidence: float | None
    frame_inliers: int | None
    frame_source: str | None


# Localization of a moving client (OpenCV axes): each frame carries its pose in the client's odometry frame
# (ARCore/ARKit world) and a per-session id. The localizer tracks every place the frames could be from and returns
# the most probable one, with its probability; weak matches that fit the trajectory count, stray ones are ignored.
@post("/track", operation_class=MultipartRequestOperation, guards=[refuse_minor])
async def localize_tracked(
    request: Request[Any, Any, Any],
    session: AsyncSession,
    data: Annotated[TrackedLocalizationRequest, Body(media_type=RequestEncodingType.MULTI_PART)],
) -> TrackedMapLocalization:
    started = time.monotonic()
    received_at = datetime.now(UTC)
    image = await data.image.read()
    data.map_ids = request_map_ids(request, data.map_ids)
    try:
        _check_image_size(request, image)
        camera = await request_camera(session, data.camera_config, data.camera_profile_id)
    except HTTPException as e:
        _record_tracked(request, data, image, received_at, started, None, e.status_code, None)
        raise
    maps = {m.reconstruction_id: m for m in await fetch_localization_maps(session, data.map_ids)}
    if not maps:  # unknown map ids: nothing to localize against
        raise _no_maps(data.map_ids)
    if data.position_hint is not None:
        refuse_point(data.position_hint.latitude, data.position_hint.longitude)
    refuse_maps(maps.values(), caller_roles(request.auth))
    manifest_rows = (
        await session.execute(
            select(Reconstruction.id, Reconstruction.manifest).where(Reconstruction.id.in_(maps.keys()))
        )
    ).all()
    form = {
        "reconstruction_ids": json.dumps([str(r) for r in maps]),
        "metrics": json.dumps({str(row_id): manifest["metrics"] for row_id, manifest in manifest_rows}),
        "camera_config": json.dumps(_localizer_camera(camera)),
        "session_id": data.session_id,
        "odometry_from_camera": data.odometry_from_camera.model_dump_json(),
    }
    if (hint := await _group_frame_hint(session, data.map_ids, data.position_hint)) is not None:
        form["position_hint"] = json.dumps(hint)
    try:
        async with httpx.AsyncClient(
            base_url=_tracking_localizer(data.session_id),
            timeout=60,
            headers=LOCALIZER_HEADERS,
        ) as client:
            response = await client.post(
                "/localization/track",
                data=form,
                files={"image": ("frame.jpg", image, "image/jpeg")},
            )
    except httpx.HTTPError as e:
        _record_tracked(request, data, image, received_at, started, None, HTTP_502_BAD_GATEWAY, None)
        raise api_error(HTTP_502_BAD_GATEWAY, "localizer_unavailable", f"Localizer: {type(e).__name__}") from e
    if response.status_code >= 400:
        _record_tracked(request, data, image, received_at, started, None, response.status_code, None)
        if (loading := _map_loading(response.status_code, response.text, response.headers)) is not None:
            raise loading
        if (missing := _map_files_missing(response.status_code, response.text)) is not None:
            raise missing
        if response.status_code in LOCALIZER_CLIENT_ERRORS:  # the image or a field was refused: the same 4xx
            raise api_error(
                response.status_code, LOCALIZER_CLIENT_ERRORS[response.status_code], _tracked_detail(response)
            )
        raise api_error(HTTP_502_BAD_GATEWAY, "localizer_unavailable", f"Localizer: {response.text[:300]}")
    tracked = response.json()
    landmarks = tracked.get("landmarks")  # recorded only, not in the answer (task #352)
    map_row = maps.get(UUID(tracked["id"])) if tracked["id"] else None
    result = TrackedMapLocalization(
        map_id=map_row.id if map_row else None,
        probability=tracked["probability"],
        sigma_m=tracked["sigma_m"],
        fixes=tracked["fixes"],
        hypotheses=tracked["hypotheses"],
        unknown=tracked["unknown"],
        camera_from_map_transform=tracked["camera_from_map"],
        odometry_from_map_transform=tracked["odometry_from_map"],
        map_transform=Transform(
            translation=Float3(x=map_row.position_x, y=map_row.position_y, z=map_row.position_z),
            rotation=Float4(x=map_row.rotation_x, y=map_row.rotation_y, z=map_row.rotation_z, w=map_row.rotation_w),
        )
        if map_row
        else None,
        frame_candidates=tracked["frame_candidates"],
        frame_agreed=tracked["frame_agreed"],
        frame_confidence=tracked["frame_confidence"],
        frame_inliers=tracked["frame_inliers"],
        frame_source=tracked["frame_source"],
    )
    _record_tracked(
        request, data, image, received_at, started, result, 201, _with_map_id(landmarks, maps) if landmarks else None
    )
    return result


def _check_image_size(request: Request[Any, Any, Any], image: bytes) -> None:
    if is_device(request.auth) and len(image) > DEVICE_MAX_IMAGE_BYTES:
        raise api_error(
            HTTP_413_REQUEST_ENTITY_TOO_LARGE,
            "image_too_large",
            f"The image is {len(image)} bytes; a device sends at most {DEVICE_MAX_IMAGE_BYTES} bytes",
        )


# The camera as the localizer reads it: the pinhole fields, and the lens model fields when it has a lens model.
def _localizer_camera(camera: CameraConfig) -> dict[str, Any]:
    if camera.model == "PINHOLE":
        return camera.model_dump(include=set(PinholeCameraConfig.model_fields))
    return camera.model_dump()


def _no_maps(map_ids: list[UUID]) -> HTTPException:
    return api_error(
        HTTP_404_NOT_FOUND,
        "map_not_found",
        f"No localization map with id {', '.join(str(i) for i in map_ids) or '(none given)'}",
    )


# The localizer answers 503 with extra.code "map_loading" and Retry-After while a map loads in the background
# (task #445): the client gets the same 503, code and Retry-After, and tries again; not a 502.
def _map_loading(status: int | None, body: str | None, headers: Any) -> HTTPException | None:
    if status != HTTP_503_SERVICE_UNAVAILABLE:
        return None
    try:
        answer = json.loads(body or "")
        extra = answer.get("extra") or {}
    except (TypeError, ValueError, AttributeError):
        return None
    if not isinstance(extra, dict) or extra.get("code") != "map_loading":
        return None
    retry_after = str((headers or {}).get("Retry-After") or "5")
    if not retry_after.isdigit():
        retry_after = "5"
    return api_error(
        HTTP_503_SERVICE_UNAVAILABLE,
        "map_loading",
        f"The map is loading; try again in {retry_after} s",
        headers={"Retry-After": retry_after},
    )


# The localizer answers 404 with extra.code "map_files_missing" when a map's files are missing in the bucket (task
# #532): the client gets the same 404 and code, not a 502.
def _map_files_missing(status: int | None, body: str | None) -> HTTPException | None:
    if status != HTTP_404_NOT_FOUND:
        return None
    try:
        answer = cast(object, json.loads(body or ""))
    except (TypeError, ValueError):
        return None
    extra = cast(dict[str, object], answer).get("extra") if isinstance(answer, dict) else None
    if not isinstance(extra, dict) or cast(dict[str, object], extra).get("code") != "map_files_missing":
        return None
    return api_error(HTTP_404_NOT_FOUND, "map_files_missing", "The map's files are missing on the server")


def _tracked_detail(response: httpx.Response) -> str:
    try:
        detail = response.json().get("detail")
    except (ValueError, AttributeError):
        return response.text[:300]
    return detail if isinstance(detail, str) else response.text[:300]


# A fix less accurate than this does not narrow the tiles down (a tile core is some tens of metres across).
MAX_HINT_ACCURACY_M = 100.0


async def _group_frame_hint(
    session: AsyncSession, map_ids: list[UUID], hint: PositionHint | None
) -> list[float] | None:
    if hint is None or hint.horizontal_accuracy > MAX_HINT_ACCURACY_M:
        return None
    source_id = mg.tiled_source_map_id(mg.list_plans(), {str(i) for i in map_ids})
    source = await session.get(LocalizationMap, UUID(source_id)) if source_id else None
    return position_in_map_frame(hint, mg.Placement.from_row(source)) if source is not None else None


# Localizer processes for tracked sessions. A session's tracker state lives in one process, so each session always goes
# to the same one (by a hash of its id); several processes use a GPU more fully than one.
# The localizer behind LOCALIZER_CONTAINER_URL may be the edge GPU pool (the Worker's /edge/localizer path), which
# needs the shared secret LOCALIZER_SECRET in the header X-PF-Localizer.
LOCALIZER_HEADERS = {"X-PF-Localizer": settings.localizer_secret} if settings.localizer_secret else {}
TRACK_URLS = [u.strip() for u in os.environ.get("LOCALIZER_TRACK_URLS", "").split(",") if u.strip()]


def _localizer_api() -> ApiClient:
    client = ApiClient(Configuration(host=str(settings.localizer_container_url)))
    for name, value in LOCALIZER_HEADERS.items():
        client.set_default_header(name, value)
    return client


def _tracking_localizer(session_id: str) -> str:
    if not TRACK_URLS:
        return str(settings.localizer_container_url)
    return TRACK_URLS[zlib.crc32(session_id.encode()) % len(TRACK_URLS)]


def _record_tracked(
    request: Request[Any, Any, Any],
    data: TrackedLocalizationRequest,
    image: bytes,
    received_at: datetime,
    started: float,
    result: TrackedMapLocalization | None,
    status: int,
    landmarks: dict[str, Any] | None,
) -> None:
    if not RECORD_DIR or request.headers.get("x-placeframe-replay"):
        return
    day = Path(RECORD_DIR) / received_at.strftime("%Y-%m-%d")
    stem = received_at.strftime("%H%M%S_%f")
    entry = {
        "received_at": received_at.isoformat(),
        "endpoint": "track",
        "latency_ms": round((time.monotonic() - started) * 1000, 1),
        "status": status,
        "user_agent": request.headers.get("user-agent"),
        "device_id": request.auth["device"]["id"] if is_device(request.auth) else None,
        "image": f"{stem}.jpg",
        "image_bytes": len(image),
        "request": {
            "map_ids": [str(m) for m in data.map_ids or []],
            "camera_config": data.camera_config.model_dump(mode="json") if data.camera_config else None,
            "camera_profile_id": str(data.camera_profile_id) if data.camera_profile_id else None,
            "captured_at": data.captured_at.isoformat() if data.captured_at else None,
            "axis_convention": "OPENCV",
            "session_id": data.session_id,
            "odometry_from_camera": data.odometry_from_camera.model_dump(mode="json"),
            "position_hint": data.position_hint.model_dump(mode="json") if data.position_hint else None,
        },
        "response": result.model_dump(mode="json") if result is not None else None,
        # The frame's reconstruction, PnP inlier point3D ids and gate results (task #352; localizer landmarks.py).
        "landmarks": [landmarks] if landmarks else [],
    }
    write_record(day, stem, image, entry)


def _record(
    request: Request[Any, Any, Any],
    data: LocalizationRequest,
    image: bytes,
    received_at: datetime,
    started: float,
    result: list[MapLocalization] | None,
    status: int,
    landmarks: list[dict[str, Any]],
) -> None:
    # A frame refused by the geo-fence (451) is not kept: no data from a place where Placeframe is not offered.
    if not RECORD_DIR or request.headers.get("x-placeframe-replay") or status == GEOFENCE_STATUS:
        return
    day = Path(RECORD_DIR) / received_at.strftime("%Y-%m-%d")
    stem = received_at.strftime("%H%M%S_%f")
    entry = {
        "received_at": received_at.isoformat(),
        "latency_ms": round((time.monotonic() - started) * 1000, 1),
        "status": status,
        "client": request.headers.get("x-forwarded-for") or (request.client.host if request.client else None),
        "user_agent": request.headers.get("user-agent"),
        "device_id": request.auth["device"]["id"] if is_device(request.auth) else None,
        "image": f"{stem}.jpg",
        "image_bytes": len(image),
        "image_content_type": data.image.content_type,
        "request": {
            "map_ids": [str(m) for m in data.map_ids or []],
            "camera_config": data.camera_config.model_dump(mode="json") if data.camera_config else None,
            "camera_profile_id": str(data.camera_profile_id) if data.camera_profile_id else None,
            "captured_at": data.captured_at.isoformat() if data.captured_at else None,
            "axis_convention": data.axis_convention.value,
            "retrieval_top_k": data.retrieval_top_k,
            "ransac_threshold": data.ransac_threshold,
        },
        "response": [r.model_dump(mode="json") for r in result] if result is not None else None,
        # Per map tried: its reconstruction, the PnP inlier point3D ids and gate results (task #352).
        "landmarks": landmarks,
    }
    write_record(day, stem, image, entry)


def write_record(day: Path, stem: str, image: bytes, entry: dict[str, Any]) -> None:
    try:
        day.mkdir(parents=True, exist_ok=True)
        (day / f"{stem}.jpg").write_bytes(image)
        with (day / "requests.jsonl").open("a") as f:
            f.write(json.dumps(entry, default=str) + "\n")
        _give_to_owner_of(day.parent, [day, day / f"{stem}.jpg", day / "requests.jsonl"])
    except Exception as e:
        print(f"[localization-recorder] failed to record request: {e!r}")


# The API container runs as root, so without this the day folders on the host bind mount are root:root 755 and the
# host user that owns the recordings folder (the backup's archive and retention step) cannot remove old days.
def _give_to_owner_of(root: Path, paths: list[Path]) -> None:
    owner = root.stat()
    for path in paths:
        st = path.stat()
        if (st.st_uid, st.st_gid) != (owner.st_uid, owner.st_gid):
            os.chown(path, owner.st_uid, owner.st_gid)


@get("/version")
async def get_localizer_version() -> str:
    async with _localizer_api() as api_client:
        return await DefaultApi(api_client).get_localizer_version()


router = Router(
    "/localize",
    tags=["Localization"],
    dependencies={"session": Provide(get_session)},
    route_handlers=[localize_image, localize_tracked, get_localizer_version],
)


# The localizer's landmark record of a frame (task #352; localizer landmarks.py): a typed field in a client generated
# after #352, else an additional property.
def _landmarks_of(localization: Any) -> dict[str, Any] | None:
    record = getattr(localization, "landmarks", None) or localization.additional_properties.get("landmarks")
    if record is None:
        return None
    return record.to_dict() if hasattr(record, "to_dict") else dict(record)


def _failed_landmarks(e: ApiException) -> list[dict[str, Any]]:
    """The landmark records of the maps that did not localize: the "extra" of the localizer's 422 answer."""
    try:
        extra = json.loads(cast(str, e.body)).get("extra")
        records = extra.get("landmarks") if isinstance(extra, dict) else None
    except (TypeError, ValueError, AttributeError):
        return []
    return [r for r in records if isinstance(r, dict)] if isinstance(records, list) else []


def _with_map_id(record: dict[str, Any], maps: dict[Any, Any]) -> dict[str, Any]:
    """The record with the map id of its reconstruction (or of its tile's place) first."""
    rid = record.get("reconstruction_id")
    row = next((m for r, m in maps.items() if str(r) == str(rid)), None)
    return {"map_id": str(row.id) if row else None, **record}


def _localizer_detail(e: ApiException) -> str:
    try:
        detail = json.loads(cast(str, e.body)).get("detail")
    except (TypeError, ValueError, AttributeError):
        return "Not localized"
    return detail if isinstance(detail, str) else "Not localized"
