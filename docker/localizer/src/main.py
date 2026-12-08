from __future__ import annotations

import json
import struct
from asyncio import get_running_loop
from concurrent.futures import ThreadPoolExecutor
from io import BytesIO
from functools import partial
from os import environ
from pathlib import Path
from contextlib import contextmanager
from time import monotonic, sleep, time
from typing import Annotated, TypedDict, cast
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
from litestar import Response, get, post
from litestar.datastructures import UploadFile
from litestar.enums import RequestEncodingType
from litestar.exceptions import HTTPException
from litestar.openapi.config import OpenAPIConfig
from litestar.openapi.spec import Server
from litestar.params import Body
from litestar.status_codes import (
    HTTP_400_BAD_REQUEST,
    HTTP_404_NOT_FOUND,
    HTTP_409_CONFLICT,
    HTTP_413_REQUEST_ENTITY_TOO_LARGE,
    HTTP_415_UNSUPPORTED_MEDIA_TYPE,
    HTTP_422_UNPROCESSABLE_ENTITY,
    HTTP_503_SERVICE_UNAVAILABLE,
)
from PIL import Image as PILImage, UnidentifiedImageError
from core.transform import Float3, Float4, Transform
from pydantic import BeforeValidator, Json
from scipy.spatial.transform import Rotation

from core.calibration import CalibrationArtifact
from . import warmup
from .map import MAP_MANIFESTS, Map, MapFilesMissing, ledgers, load_map
from .map_cache import MapCache
from .rectify import CameraImageMismatch, rectify
from .landmarks import FrameLandmarks, NotLocalized, frame_landmarks, not_localized_response
from .schemas import Localization, TrackedLocalization
from .settings import get_settings
from .tiles import TileGroups, localize_in_tiles, tiles_to_try
from .tracker import Candidate, FrameResult, Sessions, Tracker, pose_from_quaternion, sigma

RECONSTRUCTIONS_DIR = Path("/tmp/reconstructions")
CALIBRATION_GLOBAL_PATH = Path("/etc/placeframe/calibration/global.json")


_track_executor = ThreadPoolExecutor(max_workers=int(environ.get("LOCALIZER_TRACK_WORKERS", "2")))


def _forget_map(key: int) -> None:
    from .tracked import forget_map

    forget_map(key)


def _warm_list() -> set[UUID]:
    return {id for id, _ in warmup.read_warm_maps(RECONSTRUCTIONS_DIR)}


# The size of a map in memory before it loads: 1.5 x its features.h5 + global_descriptors.h5 (12-03, 8 maps measured
# after a load: 0.7 to 2.4 x, most 1.4 to 1.8 x). 0 without a manifest.
SIZE_PER_FILE_BYTE = 1.5


def _estimate(id: UUID) -> int:
    from .map import MAP_MANIFESTS
    from core.h5 import FEATURES_FILE, GLOBAL_DESCRIPTORS_FILE

    path = MAP_MANIFESTS / f"{id}.json"
    if not path.is_file():
        return 0
    objects = json.loads(path.read_text())["objects"]
    return int(SIZE_PER_FILE_BYTE * sum(int(objects.get(f, {}).get("size", 0)) for f in (FEATURES_FILE, GLOBAL_DESCRIPTORS_FILE)))


# One map load at a time in the container (task #445): on 12-03 20:56 the three processes read the same warm map in
# the same second (the shared bundle lock lined them up), their load peaks came together and the container hit its
# 14 GiB limit (OOM). LOCALIZER_LOAD_SLOTS: the number of loads at a time (file locks in the reconstructions dir).
LOAD_SLOTS = int(environ.get("LOCALIZER_LOAD_SLOTS", "1"))


@contextmanager
def _load_slot(low: bool = False):
    """A load slot of the container; yields True when it is held. low (a warm load): one try only, and only while no
    request load waits for a slot (a request load touches load.wanted while it waits); yields False when it is not
    free, and the caller tries again later without holding any lock (map_cache.py)."""
    files = []
    wanted = RECONSTRUCTIONS_DIR / "load.wanted"
    try:
        for k in range(max(LOAD_SLOTS, 1)):
            files.append(open(RECONSTRUCTIONS_DIR / f"load.slot.{k}", "a"))
    except OSError as e:  # no slot files (a removed directory): the load goes on without a slot
        print(f"map load slot: not used ({e})")
        for f in files:
            f.close()
        yield True
        return
    try:
        if low:
            try:
                waiting = time() - wanted.stat().st_mtime < 2.0
            except OSError:
                waiting = False
            yield (not waiting) and _try_lock(files)
            return
        while not _try_lock(files):
            try:
                wanted.touch()
            except OSError:
                pass
            sleep(0.2)
        yield True
    finally:
        for f in files:
            f.close()  # releases the lock


def _try_lock(files: list) -> bool:
    import fcntl

    for f in files:
        try:
            fcntl.flock(f, fcntl.LOCK_EX | fcntl.LOCK_NB)
            return True
        except BlockingIOError:
            continue
    return False


# The host's free memory counts too (12-04, before the next live deploy): the reconstructor's cap (22g) and the
# localizer's (14g) are more than the 30 GB of the machine, so the container can have room while the host has none.
# The headroom is the smaller of the container's and the host's MemAvailable minus LOCALIZER_HOST_FLOOR_GB (1.5):
# the memory guard (1.5 GiB headroom) then keeps the host's MemAvailable above about 3 GiB.
HOST_FLOOR = int(float(environ.get("LOCALIZER_HOST_FLOOR_GB", "1.5")) * 2**30)


def _container_headroom(cgroup: Path = Path("/sys/fs/cgroup"), meminfo: Path = Path("/proc/meminfo")) -> int | None:
    """min(the cgroup limit minus its anonymous memory, the host's MemAvailable minus HOST_FLOOR); None: unknown."""
    values = []
    try:
        limit = (cgroup / "memory.max").read_text().strip()
        if limit != "max":
            stat = dict(line.split() for line in (cgroup / "memory.stat").read_text().splitlines())
            values.append(int(limit) - int(stat["anon"]) - int(stat.get("shmem", 0)))
    except (OSError, KeyError, ValueError):
        pass
    try:  # /proc/meminfo in a container shows the host's memory
        for line in meminfo.read_text().splitlines():
            if line.startswith("MemAvailable:"):
                values.append(int(line.split()[1]) * 1024 - HOST_FLOOR)
    except (OSError, ValueError, IndexError):
        pass
    return min(values) if values else None


# A big build on the home reconstructor holds bin/heavy's "hold" slot (placeframe-insta360 build_hold.py,
# reconstruct_ram.HeavyHold): an flock on <heavy dir>/hold.<n>.lock. While a hold is active, no warm load starts (the
# build may need the memory); request loads go on. The heavy dir is mounted read-only (compose.local.yml).
HEAVY_DIR = Path(environ.get("LOCALIZER_HEAVY_DIR", "/run/heavy"))


def build_hold_active(heavy_dir: Path | None = None) -> bool:
    import fcntl

    for p in sorted((heavy_dir or HEAVY_DIR).glob("hold.*.lock")):
        try:
            with open(p) as f:
                try:
                    fcntl.flock(f, fcntl.LOCK_SH | fcntl.LOCK_NB)
                    fcntl.flock(f, fcntl.LOCK_UN)
                except BlockingIOError:
                    return True
        except OSError:
            continue
    return False


# Loaded maps of this process: least recently used ones dropped above LOCALIZER_MAP_CACHE_GB (map_cache.py, #295).
# The idle drop keeps the maps of the warm list (task #445).
_maps: MapCache[Map] = MapCache(
    on_free=_forget_map,
    pinned=_warm_list,
    estimate=_estimate,
    load_slot=_load_slot,
    headroom=_container_headroom,
    final=(MapFilesMissing,),
)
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
    _maps.start_memory_guard()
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


# A request whose map is not loaded in this process does not wait for the load (task #445). The map loads in a
# background thread, and the request gets 503 with extra.code "map_loading" and a Retry-After header at once; the
# requests for the maps that are loaded go on. Before, the load ran in the request: 12-26 s of reads, up to 100 s on a
# loaded machine, and all the requests of the process waited (12-03: the API's 60 s call timed out, 502).
RETRY_AFTER_S = int(environ.get("LOCALIZER_RETRY_AFTER_S", "5"))
# A request whose map loads waits this long (async: the process serves other requests meanwhile) before it gets 503:
# a small map, or a load that is nearly done, then answers 201 at once (12-04: the first frames got 503 for loads of
# a few seconds).
LOAD_WAIT_S = float(environ.get("LOCALIZER_LOAD_WAIT_S", "8"))


async def await_maps(get):
    """get() (the maps of a request, or MapLoading); tried again every 0.25 s for up to LOAD_WAIT_S."""
    from asyncio import sleep as async_sleep

    end = monotonic() + LOAD_WAIT_S
    while True:
        try:
            return get()
        except MapLoading:
            if monotonic() >= end:
                raise
        await async_sleep(0.25)
RECORD_EVERY_S = 600.0  # a map in use goes to the front of the warm list at most this often per process
_recorded: dict[UUID, float] = {}


class MapLoading(Exception):
    def __init__(self, ids: list[UUID]) -> None:
        super().__init__(ids)
        self.ids = ids


def map_loading_response(_request: object, e: MapLoading):
    from litestar import Response

    return Response(
        {
            "status_code": HTTP_503_SERVICE_UNAVAILABLE,
            "detail": "Map loading: " + ", ".join(str(i) for i in e.ids) + f"; retry in {RETRY_AFTER_S} s",
            "extra": {"code": "map_loading", "maps": [str(i) for i in e.ids]},
        },
        status_code=HTTP_503_SERVICE_UNAVAILABLE,
        headers={"Retry-After": str(RETRY_AFTER_S)},
    )


# A map whose files are missing in the bucket (task #532; map.MapFilesMissing): 404 map_files_missing, not 500. The map
# cache keeps the answer for LOCALIZER_MISSING_S, so the bucket is not listed again on every request.
class MissingMapFiles(Exception):
    def __init__(self, ids: list[UUID]) -> None:
        super().__init__(ids)
        self.ids = ids


def map_files_missing_response(_request: object, e: MissingMapFiles) -> Response[dict[str, object]]:
    return Response(
        {
            "status_code": HTTP_404_NOT_FOUND,
            "detail": "The map's files are missing on the server",
            "extra": {"code": "map_files_missing", "maps": [str(i) for i in e.ids]},
        },
        status_code=HTTP_404_NOT_FOUND,
    )


def _load_and_record(id: UUID, metrics: ReconstructionMetrics) -> Map:
    m = checked_load_map(id, metrics)
    warmup.record_map(RECONSTRUCTIONS_DIR, id, metrics)  # so a restart warms it (warmup.py, task #378)
    _recorded[id] = monotonic()
    return m


def ready_map(id: UUID, metrics: ReconstructionMetrics) -> Map | None:
    """The loaded map, or None while it loads in the background (a load starts when none runs)."""
    m = _maps.ready(id, partial(_load_and_record, id, metrics))
    if m is None:
        return None
    # Approved landmark removals (task #330, map.py): a map whose ledger's approved list changed since it was loaded
    # is loaded again in the background; the requests use the old copy until the new one is loaded.
    if ledgers.approved(id)[0] != m.ledger_stamp and not _maps.loading(id):
        print(f"map {id}: its approved landmark removals changed; loading the map again")
        _maps.refresh(id, partial(_load_and_record, id, metrics))
    if monotonic() - _recorded.get(id, -RECORD_EVERY_S) >= RECORD_EVERY_S:
        _recorded[id] = monotonic()
        warmup.record_map(RECONSTRUCTIONS_DIR, id, metrics)  # a map in use stays in the warm list
    return m


def require_maps(ids: list[UUID], metrics: dict[UUID, ReconstructionMetrics]) -> dict[UUID, Map]:
    """The maps of a request; all loads start at once. MapLoading (503) while one of them is not loaded yet, but only
    when all of them fit in the map cache together: a request whose maps do not fit gets an answer from the maps
    that are loaded (the others load meanwhile), never 503 again and again; 503 only when none is loaded."""
    states = {id: map_state(id, metrics[id]) for id in dict.fromkeys(ids)}
    missing = [id for id, m in states.items() if isinstance(m, MapFilesMissing)]
    if missing and len(missing) == len(states):
        raise MissingMapFiles(missing)
    maps = {id: m for id, m in states.items() if not isinstance(m, MapFilesMissing)}
    loading = [id for id, m in maps.items() if m is None]
    ready = {id: m for id, m in maps.items() if m is not None}
    if loading:
        total = sum(_maps.expected_bytes(id) for id in maps)
        if not ready or _maps.limit_bytes <= 0 or total <= _maps.limit_bytes:
            raise MapLoading(loading)
        print(f"maps {', '.join(str(i)[:8] for i in maps)}: {total / 2**30:.1f} GiB together, more than the map cache; "
              f"answering from the loaded ones ({', '.join(str(i)[:8] for i in ready)})")
    return ready


def map_state(id: UUID, metrics: ReconstructionMetrics) -> Map | MapFilesMissing | None:
    try:
        return ready_map(id, metrics)
    except MapFilesMissing as e:
        return e


def warm_map(id: UUID, metrics: ReconstructionMetrics) -> None:
    """Load a map of the warm list through the map cache: a request for it gets 503 map_loading until it is loaded,
    and the map is never loaded twice. A map that does not fit next to the loaded maps is not warmed: warming never
    drops a map (12-03: the 8 maps of the warm list in a 2 GiB cache were loaded and dropped in turn)."""
    if build_hold_active():
        print(f"warm maps: {id} not warmed: a build holds the machine's memory (bin/heavy hold)")
        return
    if not _maps.fits(id):
        print(f"warm maps: {id} not warmed: the map cache is full")
        return
    if _maps.get(id, partial(checked_load_map, id, metrics), optional=True) is None:
        print(f"warm maps: {id} not warmed: the container has not the memory for it")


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
    png_problem = _png_header_problem(image)
    if png_problem is not None:
        raise refuse(*png_problem)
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


# A PNG's size and animation from its chunks, before Pillow opens it: Pillow before 13.0 allocated an animated PNG's
# whole canvas in open() (126 bytes could cost 2 GB), ahead of its own size check. Phones send still pictures.
def _png_header_problem(image: bytes) -> tuple[int, str] | None:
    if image[:8] != b"\x89PNG\r\n\x1a\n" or image[12:16] != b"IHDR" or len(image) < 24:
        return None
    width, height = struct.unpack(">II", image[16:24])
    if max(width, height) > QUERY_MAX_SIDE or width * height > QUERY_MAX_PIXELS:
        return HTTP_413_REQUEST_ENTITY_TOO_LARGE, f"{width} x {height} is larger than the query image limit"
    position = 8
    while position + 8 <= len(image):
        length, kind = struct.unpack(">I4s", image[position : position + 8])
        if kind == b"acTL":
            return HTTP_415_UNSUPPORTED_MEDIA_TYPE, "animated PNG"
        if kind == b"IDAT":
            return None
        position += 12 + length
    return None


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
    exception_handlers={
        NotLocalized: not_localized_response,
        MapLoading: map_loading_response,
        MissingMapFiles: map_files_missing_response,
    },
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

    maps = await await_maps(partial(require_maps, data.reconstruction_ids, data.metrics))
    for id in data.reconstruction_ids:
        if id not in maps:  # still loading; the request's maps do not fit in the cache together
            continue
        map = maps[id]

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
@post(
    "/localization/track",
    operation_class=MultipartRequestOperation,
    exception_handlers={MapLoading: map_loading_response, MissingMapFiles: map_files_missing_response},
)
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
    def frame_maps() -> dict[UUID, Map]:
        # The maps of this frame before any tracker update (task #445): every single map must be loaded, and of each
        # tiled place at least one of the tiles to try (the frame is localized against the loaded ones; the others load
        # meanwhile). Else the frame gets 503 map_loading and no tracker has seen it.
        maps: dict[UUID, Map] = {}
        loading: list[UUID] = []
        missing: list[UUID] = []
        if single:
            try:
                maps |= require_maps([UUID(i) for i in single], data.metrics)
            except MapLoading as e:
                loading += e.ids
            except MissingMapFiles as e:
                missing += e.ids
        for group, (router, _) in groups.items():
            tracker = _sessions.get(data.session_id, f"group:{group}")
            tiles, _why = tiles_to_try(
                router, tracker.tile, tracker.predicted_map_from_camera(odom_from_camera), hint, tracker.confident
            )
            states = {UUID(t): map_state(UUID(t), data.metrics[UUID(t)]) for t in tiles}
            ready = {i: m for i, m in states.items() if m is not None and not isinstance(m, MapFilesMissing)}
            maps |= ready
            missing += [i for i, m in states.items() if isinstance(m, MapFilesMissing)]
            if not ready:
                loading += [i for i, m in states.items() if m is None]
        if loading:
            raise MapLoading(loading)
        if missing and not maps:  # every map of the frame is missing in the bucket
            raise MissingMapFiles(missing)
        return maps

    maps = await await_maps(frame_maps)

    async def candidates_for(id: UUID, tracker: Tracker) -> list[Candidate]:
        map = maps.get(id)
        if map is None:  # a tile that still loads: no candidates from it in this frame
            return []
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
    for id in (UUID(i) for i in single if UUID(i) in maps):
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
