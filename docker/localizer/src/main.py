from __future__ import annotations

import json
from asyncio import get_running_loop
from concurrent.futures import ThreadPoolExecutor
from io import BytesIO
from functools import partial
from os import environ
from pathlib import Path
from threading import Lock
from typing import Annotated, TypedDict
from uuid import UUID

from common.boto_clients import create_s3_client
from common.litestar import create_litestar_app
from common.multipart_requests import (
    MultipartRequestModel,
    MultipartRequestOperation,
    multipart_json,
    multipart_json_list,
)
from core.axis_convention import AxisConvention
from core.camera_config import CameraConfig
from core.reconstruction_metrics import ReconstructionMetrics
import numpy as np
from litestar import get, post
from litestar.datastructures import UploadFile
from litestar.enums import RequestEncodingType
from litestar.exceptions import HTTPException
from litestar.openapi.config import OpenAPIConfig
from litestar.openapi.spec import Server
from litestar.params import Body
from litestar.status_codes import (
    HTTP_400_BAD_REQUEST,
    HTTP_409_CONFLICT,
    HTTP_413_REQUEST_ENTITY_TOO_LARGE,
    HTTP_415_UNSUPPORTED_MEDIA_TYPE,
    HTTP_422_UNPROCESSABLE_ENTITY,
)
from PIL import Image as PILImage, UnidentifiedImageError
from core.transform import Float3, Float4, Transform
from pydantic import BeforeValidator, Json
from scipy.spatial.transform import Rotation

from core.calibration import CalibrationArtifact
from . import warmup
from .map import MAP_MANIFESTS, Map, ledgers, load_map
from .map_cache import MapCache
from .rectify import CameraImageMismatch, rectify
from .landmarks import FrameLandmarks, NotLocalized, frame_landmarks, not_localized_response
from .schemas import LoadState, Localization, TrackedLocalization
from .settings import get_settings
from .tiles import TileGroups, localize_in_tiles
from .tracker import Candidate, FrameResult, Sessions, Tracker, pose_from_quaternion, sigma

RECONSTRUCTIONS_DIR = Path("/tmp/reconstructions")
CALIBRATION_GLOBAL_PATH = Path("/etc/placeframe/calibration/global.json")


_executor = ThreadPoolExecutor(max_workers=2)
_track_executor = ThreadPoolExecutor(max_workers=int(environ.get("LOCALIZER_TRACK_WORKERS", "2")))
_load_lock = Lock()
_load_state: dict[UUID, LoadState] = {}
_load_error: dict[UUID, str] = {}


def _forget_map(key: int) -> None:
    from .tracked import forget_map

    forget_map(key)


# Loaded maps of this process: least recently used ones dropped above LOCALIZER_MAP_CACHE_GB (map_cache.py, #295).
_maps: MapCache[Map] = MapCache(on_free=_forget_map)
_sessions = Sessions()
# Tile plans of places built as tiles (fleet/tiler.py map groups, mounted with the manifests; tiles.py, #295).
_tile_groups = TileGroups(MAP_MANIFESTS / "groups")

settings = get_settings()
s3_client = create_s3_client(
    minio_endpoint_url=settings.minio_endpoint_url,
    minio_access_key=settings.minio_access_key,
    minio_secret_key=settings.minio_secret_key,
)

pipeline_version: str = ""
calibration: CalibrationArtifact | None = None

if not environ.get("CODEGEN"):
    from core.calibration import load_global_calibration
    from .localize import load_models

    load_models()
    _maps.start_idle_sweep()
    pipeline_version = environ["LOCALIZER_SHA"]
    calibration = load_global_calibration(CALIBRATION_GLOBAL_PATH, pipeline_version)
    print(f"Loaded global calibration (pipeline_version={pipeline_version[:12]}…)")


class LocalizationRequest(MultipartRequestModel):
    reconstruction_ids: Annotated[Json[list[UUID]], BeforeValidator(multipart_json_list)]
    metrics: Annotated[Json[dict[UUID, ReconstructionMetrics]], BeforeValidator(multipart_json)]
    camera_config: Annotated[Json[CameraConfig], BeforeValidator(multipart_json)]
    axis_convention: AxisConvention
    retrieval_top_k: int | None = None
    ransac_threshold: float | None = None
    image: UploadFile


def checked_load_map(id: UUID, metrics: ReconstructionMetrics) -> Map:
    # A map whose files differ from the sha256 manifest of its build is refused (task #163; map.verify_map_files).
    from .map import MapChanged

    try:
        return load_map(id, s3_client, settings.reconstructions_bucket, RECONSTRUCTIONS_DIR, metrics)
    except MapChanged as e:
        print(f"REFUSED: {e}")
        raise HTTPException(status_code=HTTP_409_CONFLICT, detail=str(e)) from e


def get_map(id: UUID, metrics: ReconstructionMetrics) -> Map:
    fresh = id not in _maps
    m = _maps.get(id, partial(checked_load_map, id, metrics))
    # Approved landmark removals (task #330, map.py): a map whose ledger's approved list changed since it was
    # loaded is loaded again. A request that already holds the old copy finishes with it.
    if ledgers.approved(id)[0] != m.ledger_stamp:
        print(f"map {id}: its approved landmark removals changed; loading the map again")
        _maps.discard(id, m)
        fresh = True
        m = _maps.get(id, partial(checked_load_map, id, metrics))
    if fresh:
        warmup.record_map(RECONSTRUCTIONS_DIR, id, metrics)  # so a restart warms it (warmup.py, task #378)
    return m


def warm_map(id: UUID, metrics: ReconstructionMetrics) -> None:
    """Load a map of the warm list through the map cache: a request for it shares the load, never doubles it."""
    _maps.get(id, partial(checked_load_map, id, metrics))


# Query images come from any signed-in user. Phones send JPEG, at most 1920 x 1080 so far (2,484 recorded queries,
# 2026-11-16 to 11-18, largest 367 KB); larger or other formats are refused before any decoder parses them (task #162).
QUERY_FORMATS = {"JPEG", "PNG"}
QUERY_MAX_SIDE, QUERY_MAX_PIXELS, QUERY_MAX_BYTES = 8192, 40_000_000, 20 << 20


# 413 for an image that is too large, 415 for one that is not a JPEG or PNG file or cannot be read.
def check_query_image(image: bytes) -> None:
    def refuse(status: int, why: str):
        return HTTPException(status_code=status, detail=f"The image could not be read: {why}")

    if len(image) > QUERY_MAX_BYTES:
        raise refuse(HTTP_413_REQUEST_ENTITY_TOO_LARGE, f"larger than {QUERY_MAX_BYTES >> 20} MB")
    try:
        with PILImage.open(BytesIO(image), formats=sorted(QUERY_FORMATS)) as img:  # reads the header only
            w, h = img.size
            img.verify()
    except (UnidentifiedImageError, OSError, PILImage.DecompressionBombError) as e:
        raise refuse(HTTP_415_UNSUPPORTED_MEDIA_TYPE, "JPEG or PNG only") from e
    if max(w, h) > QUERY_MAX_SIDE or w * h > QUERY_MAX_PIXELS:
        raise refuse(
            HTTP_413_REQUEST_ENTITY_TOO_LARGE,
            f"{w} x {h} is larger than {QUERY_MAX_SIDE} pixels a side or {QUERY_MAX_PIXELS // 10**6} MP",
        )


# The query as a pinhole image (rectify.py): 400 when the image does not fit the camera's calibration.
def rectified_query(camera: CameraConfig, image: bytes):
    try:
        return rectify(camera, image)
    except CameraImageMismatch as e:
        raise HTTPException(status_code=HTTP_400_BAD_REQUEST, detail=str(e)) from e
    except (UnidentifiedImageError, OSError) as e:
        raise HTTPException(status_code=HTTP_415_UNSUPPORTED_MEDIA_TYPE, detail="The image could not be read") from e


@post(
    "/localization",
    operation_class=MultipartRequestOperation,
    exception_handlers={NotLocalized: not_localized_response},
)
async def localize_image(
    data: Annotated[LocalizationRequest, Body(media_type=RequestEncodingType.MULTI_PART)],
) -> list[Localization]:
    if environ.get("CODEGEN"):
        raise

    # Import here to avoid importing torch during codegen
    from .localize import LocalizationError, localize_image_against_reconstruction
    from .tracked import release_gpu_memory

    image = await data.image.read()
    check_query_image(image)
    camera, query = rectified_query(data.camera_config, image)

    localizations: list[Localization] = []
    errors: list[str] = []
    failed: list[dict] = []  # the landmark records of the maps that did not localize (task #352)

    for id in data.reconstruction_ids:
        map = get_map(id, data.metrics[id])

        try:
            assert calibration is not None  # CODEGEN-guarded; runtime always has it
            result = localize_image_against_reconstruction(
                map,
                camera,
                data.axis_convention,
                query,
                data.retrieval_top_k,
                data.ransac_threshold,
                pipeline_version,
                calibration,
            )

            result[2].reconstruction_id = id
            localizations.append(Localization(id=id, transform=result[0], metrics=result[1], landmarks=result[2]))
        except LocalizationError as e:
            errors.append(f"Reconstruction {id}: {str(e)}")
            if e.landmarks is not None:
                e.landmarks.reconstruction_id = id
                failed.append(e.landmarks.model_dump(mode="json"))

    # Release PyTorch's cached GPU memory between requests: otherwise the localizer keeps 15-20 GB reserved, which a
    # reconstruction on the same GPU can't get.
    release_gpu_memory()
    if not localizations:
        raise NotLocalized("; ".join(errors), failed)

    return localizations


class TrackedLocalizationRequest(MultipartRequestModel):
    reconstruction_ids: Annotated[Json[list[UUID]], BeforeValidator(multipart_json_list)]
    metrics: Annotated[Json[dict[UUID, ReconstructionMetrics]], BeforeValidator(multipart_json)]
    camera_config: Annotated[Json[CameraConfig], BeforeValidator(multipart_json)]
    session_id: str
    odometry_from_camera: Annotated[Json[Transform], BeforeValidator(multipart_json)]
    image: UploadFile
    # Optional: the client's GPS position in the frame of the requested maps, JSON [x, y, z] (the tiles of a place share
    # one frame). Without a prediction, a tiled place is localized against the tiles near it (at most 4; tiles.py).
    position_hint: str | None = None


# Localization of a moving client: each frame comes with its odometry pose, and a per-session multi-hypothesis
# tracker keeps every place the frames could be from, returning the most probable one (OpenCV axes only).
@post("/localization/track", operation_class=MultipartRequestOperation)
async def localize_tracked(
    data: Annotated[TrackedLocalizationRequest, Body(media_type=RequestEncodingType.MULTI_PART)],
) -> TrackedLocalization:
    if environ.get("CODEGEN"):
        raise

    from .tracked import localize_candidates

    image = await data.image.read()
    t, q = data.odometry_from_camera.translation, data.odometry_from_camera.rotation
    odom_from_camera = pose_from_quaternion([t.x, t.y, t.z], [q.x, q.y, q.z, q.w])
    if not data.reconstruction_ids:
        raise HTTPException(status_code=HTTP_422_UNPROCESSABLE_ENTITY, detail="No reconstructions to localize against")
    check_query_image(image)
    camera, query = rectified_query(data.camera_config, image)
    assert calibration is not None  # CODEGEN-guarded; runtime always has it
    hint = _position_hint(data.position_hint)
    groups, single = _tile_groups.split([str(i) for i in data.reconstruction_ids])

    async def candidates_for(id: UUID, tracker: Tracker) -> list[Candidate]:
        map = get_map(id, data.metrics[id])
        # On a worker thread: one request's CPU work (decoding, pose estimation) overlaps another's GPU work, and
        # the server keeps answering while a frame is processed.
        candidates = await get_running_loop().run_in_executor(
            _track_executor,
            partial(
                localize_candidates,
                map,
                camera,
                query,
                tracker.predicted_map_from_camera(odom_from_camera),
                tracker.confident,
                pipeline_version,
                calibration,
            ),
        )
        for c in candidates:
            if c.landmarks is not None:
                c.landmarks.reconstruction_id = id
        return candidates

    def log(tracker: Tracker, label: str, candidates: list[Candidate]) -> None:
        print(
            f"track session={data.session_id[:8]} {label} candidates="
            + ",".join(f"{c.source}:{c.confidence:.2f}/{c.num_inliers}" for c in candidates)
            + f" best={tracker.best.probability if tracker.best else 0:.3f} hyps={len(tracker.hypotheses)}"
            + (f" held top={top.probability:.3f}" if (top := tracker.most_probable) is not tracker.best and top else "")
        )

    results: list[tuple[UUID, Tracker, FrameResult, list[Candidate]]] = []
    for id in (UUID(i) for i in single):
        tracker = _sessions.get(data.session_id, str(id))
        candidates = await candidates_for(id, tracker)
        results.append((id, tracker, tracker.update(odom_from_camera, candidates), candidates))
        log(tracker, f"map={str(id)[:8]}", candidates)
    # A tiled place: one tracker per session for all its tiles (one world frame); each frame is matched against the
    # routed tile only, or, without a prediction, against the tiles near the phone, and the most inliers win.
    for group, (router, _) in groups.items():
        tracker = _sessions.get(data.session_id, f"group:{group}")
        tracker.tile, candidates, tiles, why = await localize_in_tiles(
            router,
            tracker.tile,
            tracker.predicted_map_from_camera(odom_from_camera),
            hint,
            partial(lambda tile, tracker: candidates_for(UUID(tile), tracker), tracker=tracker),
            tracker.confident,
        )
        for c in candidates:
            if c.landmarks is not None:
                c.landmarks.tile_id, c.landmarks.tile_group = c.landmarks.reconstruction_id, group
        frame = tracker.update(odom_from_camera, candidates)
        # The tile of the place the tracker holds now (its most probable hypothesis), with the hysteresis.
        tracker.tile = router.choose(tracker.tile, tracker.predicted_map_from_camera(odom_from_camera, 0.0)) or tracker.tile
        results.append((UUID(tracker.tile), tracker, frame, candidates))
        log(tracker, f"group={group} tile={tracker.tile[:8]} ({why}: " + ",".join(t[:8] for t in tiles) + ")", candidates)
    id, tracker, frame, candidates = max(results, key=lambda r: r[1].best.probability if r[1].best else 0.0)
    best = tracker.best
    frame_info: _FrameInfo = {
        "frame_candidates": len(candidates),
        "frame_agreed": frame.agreed,
        "frame_confidence": frame.selected.confidence if frame.selected else None,
        "frame_inliers": frame.selected.num_inliers if frame.selected else None,
        "frame_source": frame.selected.source if frame.selected else None,
        "landmarks": frame_landmarks(frame, candidates),
    }
    if best is None:
        return TrackedLocalization(
            id=None,
            probability=0.0,
            sigma_m=None,
            fixes=0,
            hypotheses=0,
            unknown=tracker.unknown,
            camera_from_map=None,
            odometry_from_map=None,
            **frame_info,
        )
    map_from_camera = np.linalg.inv(best.odom_from_map) @ odom_from_camera
    return TrackedLocalization(
        id=id,
        probability=best.probability,
        sigma_m=sigma(best),
        fixes=best.fixes,
        hypotheses=len(tracker.hypotheses),
        unknown=tracker.unknown,
        camera_from_map=_transform(np.linalg.inv(map_from_camera)),
        odometry_from_map=_transform(best.odom_from_map),
        **frame_info,
    )


def _position_hint(text: str | None) -> np.ndarray | None:
    if not text:
        return None
    try:
        p = np.asarray(json.loads(text), dtype=float)
    except (ValueError, TypeError) as e:
        raise HTTPException(status_code=HTTP_422_UNPROCESSABLE_ENTITY, detail="position_hint: JSON [x, y, z]") from e
    if p.shape != (3,) or not np.isfinite(p).all():
        raise HTTPException(status_code=HTTP_422_UNPROCESSABLE_ENTITY, detail="position_hint: JSON [x, y, z]")
    return p


class _FrameInfo(TypedDict):
    frame_candidates: int
    frame_agreed: bool
    frame_confidence: float | None
    frame_inliers: int | None
    frame_source: str | None
    landmarks: FrameLandmarks | None


@get("/version")
async def get_localizer_version() -> str:
    return pipeline_version


openapi_config = OpenAPIConfig("Localizer", "0.1.0", servers=[Server(url="http://localhost:8000")])


app = create_litestar_app([localize_image, localize_tracked, get_localizer_version], openapi_config)

# Warm the models and the maps this deployment used before a restart, in the background (task #378): the first
# request after a restart then finds them loaded instead of paying the download and the reads inline.
if not environ.get("CODEGEN"):
    warmup.start(RECONSTRUCTIONS_DIR, warm_map)


def _transform(m: np.ndarray) -> Transform:
    q = Rotation.from_matrix(m[:3, :3]).as_quat()
    return Transform(
        translation=Float3(x=float(m[0, 3]), y=float(m[1, 3]), z=float(m[2, 3])),
        rotation=Float4(x=float(q[0]), y=float(q[1]), z=float(q[2]), w=float(q[3])),
    )
