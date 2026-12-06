from __future__ import annotations

import ctypes
import ctypes.util
import fcntl
import hashlib
import io
import json
import os
import shutil
import tarfile
import tempfile
import threading
import time

from collections.abc import Iterator
from contextlib import contextmanager
from dataclasses import dataclass
from pathlib import Path
from typing import TYPE_CHECKING, Any, Mapping, cast
from uuid import UUID

from core.calibration import RawMapMetrics
from core.h5 import FEATURES_FILE, GLOBAL_DESCRIPTORS_FILE, read_features, read_global_descriptors
from core.opq import OPQ_MATRIX_FILE, PQ_QUANTIZER_FILE, read_opq_matrix, read_pq_quantizer
from core.reconstruction_metrics import ReconstructionMetrics
from faiss import OPQMatrix, ProductQuantizer  # type: ignore
from numpy import dtype, float32, ndarray, uint8
from numpy.typing import NDArray  # noqa: TID251 — Phase T piece 3 follow-up migration
from pycolmap import Reconstruction
from pycolmap._core import ImageMap, Point3DMap

from core.image_preprocess import MaxTiles, NumImages
from core.model_wrappers import RetrievalDim
from core.numpy_ops import zeros

if TYPE_CHECKING:
    from mypy_boto3_s3 import S3Client
else:
    S3Client = Any


@dataclass(frozen=True)
class Map:
    points3D: Point3DMap
    images: ImageMap
    ordered_image_ids: list[int]
    image_sizes: dict[str, tuple[int, int]]
    keypoints: dict[int, NDArray[float32]]
    pq_codes: dict[int, NDArray[uint8]]
    tile_descriptors: ndarray[tuple[NumImages, MaxTiles, RetrievalDim], dtype[float32]]
    opq_matrix: OPQMatrix
    product_quantizer: ProductQuantizer
    map_metrics: RawMapMetrics
    # The approved landmark removals of the map's ledger that this copy left out (task #330): its ledger's
    # stamp at load time, and the number of points removed.
    ledger_stamp: tuple | None = None
    removed_points: int = 0


# sha256 manifests of the maps, written outside MinIO right after each build (placeframe-insta360
# ops/map_manifest.py, task #163). A map whose files differ from its manifest is not loaded: someone changed it
# after the build. A map without a manifest (built minutes ago) loads, with a warning.
MAP_MANIFESTS = Path(os.environ.get("MAP_MANIFESTS_DIR", "/etc/placeframe/map_manifests"))


# The download form of a map (task #297; placeframe-insta360 ops/map_binary.py): the binary COLMAP model and the
# localizer files in one zstd tar, made once per map from the checked text files. Its sha256 is in the derived
# manifest (<manifests>/derived/<id>.json). Without a listed bundle the text model loads as before.
# LOCALIZER_MAP_BUNDLE=0: always the text model.
BUNDLE_KEY = "download/map.tar.zst"
BUNDLE_SCHEMA = "placeframe.map_bundle/1"
BUNDLE_MEMBERS = frozenset(
    ["bundle.json", GLOBAL_DESCRIPTORS_FILE, FEATURES_FILE, OPQ_MATRIX_FILE, PQ_QUANTIZER_FILE]
    + [f"sfm_model/{m}.bin" for m in ("cameras", "images", "points3D", "rigs", "frames")]
)
USE_BUNDLE = os.environ.get("LOCALIZER_MAP_BUNDLE", "1") != "0"


class MapChanged(Exception):
    pass


# A map whose files are not in the bucket (deleted, or never uploaded; task #532): pycolmap's "sfm_model files do not
# exist" answered 500 on every request for it. It is told from a damaged map before any download, so the request gets a
# clear answer and the map cache can keep it for a while instead of listing the bucket on every request.
class MapFilesMissing(Exception):
    def __init__(self, id: UUID, why: str) -> None:
        super().__init__(f"map {id}: its files are missing in the bucket ({why})")
        self.id = id


# The objects under <id>/ that the text model needs besides sfm_model/ (_read_map reads all of them).
MODEL_FILES = (GLOBAL_DESCRIPTORS_FILE, FEATURES_FILE, OPQ_MATRIX_FILE, PQ_QUANTIZER_FILE)


# Approved landmark removals (task #330): placeframe-insta360 landmark_ledger.py (#315) keeps one ledger per map
# version, LANDMARK_LEDGER_DIR/<map id>.json, with the reconstruction it describes ("reconstruction_id") and, after an
# admin approves, "approved": {"points": [POINT3D_ID, ...], "by", "at"}. The ids are those of that reconstruction's
# model (same ids in the text model and the binary bundle). A map loads without those points: the points and their
# 2D-3D links are deleted from the model in memory (Reconstruction.delete_point3D), so retrieval and PnP do not use
# them. An approved point whose position is not the ledger's (more than LEDGER_XYZ_M away) is kept, with a warning.
# The ledger directory is read again at most every LEDGER_CHECK_S; a loaded map whose approved list changed is
# loaded again in the background (main.ready_map). No ledger, or no approved list: the map loads in full, as before.
LEDGER_DIR = Path(os.environ.get("LANDMARK_LEDGER_DIR", "/etc/placeframe/landmark_ledger"))
LEDGER_CHECK_S = float(os.environ.get("LANDMARK_LEDGER_CHECK_S", "60"))
LEDGER_XYZ_M = 0.01  # the ledger keeps positions in mm


class LedgerIndex:
    """reconstruction id -> its approved points ({POINT3D_ID: xyz}) and a stamp of the ledger file they came from."""

    def __init__(self, root: Path = LEDGER_DIR, check_s: float = LEDGER_CHECK_S, clock=time.monotonic) -> None:
        self.root, self.check_s, self._clock = root, check_s, clock
        self._files: dict[Path, tuple[tuple[int, int], str | None, dict[int, tuple[float, float, float]]]] = {}
        self._checked = -float("inf")
        self._lock = threading.Lock()

    def _refresh(self) -> None:
        if self._clock() - self._checked < self.check_s:
            return
        self._checked = self._clock()
        try:
            paths = sorted(self.root.glob("*.json"))
        except OSError:
            paths = []
        seen = set()
        for path in paths:
            try:
                st = path.stat()
            except OSError:
                continue
            seen.add(path)
            key = (st.st_mtime_ns, st.st_size)
            old = self._files.get(path)
            if old is not None and old[0] == key:
                continue
            try:
                led = json.loads(path.read_text())
                rid = led.get("reconstruction_id")
                ids = (led.get("approved") or {}).get("points") or []
                recs = led.get("points") or {}
                pts = {int(p): tuple(recs.get(str(int(p)), {}).get("xyz") or (float("nan"),) * 3) for p in ids}
            except (OSError, ValueError, TypeError, AttributeError) as e:
                print(f"landmark ledger {path.name}: not read ({e}); its approvals are not applied")
                rid, pts = None, {}
            self._files[path] = (key, rid, pts)  # type: ignore[assignment]
        for path in set(self._files) - seen:
            del self._files[path]

    def approved(self, id: UUID) -> tuple[tuple | None, dict[int, tuple[float, float, float]]]:
        """(stamp, {POINT3D_ID: xyz}) of the map's approved removals; (None, {}) when there are none."""
        with self._lock:
            self._refresh()
            for path, (key, rid, pts) in self._files.items():
                if rid == str(id) and pts:
                    return (path.name, frozenset(pts)), pts
        return None, {}


ledgers = LedgerIndex()


def remove_approved_points(reconstruction: Reconstruction, approved: Mapping[int, Any], id: object = "") -> int:
    """Delete the approved points (and their 2D-3D links) from the model; the number of points removed."""
    removed, moved = 0, 0
    for pid, xyz in approved.items():
        if not reconstruction.exists_point3D(pid):
            continue
        p = reconstruction.points3D[pid].xyz
        if not all(abs(float(a) - float(b)) <= LEDGER_XYZ_M for a, b in zip(p, xyz)):
            moved += 1
            continue
        reconstruction.delete_point3D(pid)
        removed += 1
    if approved:
        print(f"map {id}: {removed} approved landmark removals applied (ledger lists {len(approved)}"
              + (f"; {moved} kept: not at the ledger's position" if moved else "") + ")")
    return removed


def _manifest_objects(id: UUID) -> dict[str, Any] | None:
    """The build manifest's objects and the derived manifest's (download/), or None without a build manifest."""
    manifest_path = MAP_MANIFESTS / f"{id}.json"
    if not manifest_path.is_file():
        return None
    objects = dict(json.loads(manifest_path.read_text())["objects"])
    derived = MAP_MANIFESTS / "derived" / f"{id}.json"
    if derived.is_file():
        objects |= {k: v for k, v in json.loads(derived.read_text())["objects"].items() if k.startswith("download/")}
    return objects


def _sha256(path: Path) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(8 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def verify_map_files(id: UUID, files: dict[str, Path]) -> bool:
    """files: object name under <id>/ -> local copy. True when checked, False when there is no manifest."""
    objects = _manifest_objects(id)
    if objects is None:
        print(f"map {id}: no sha256 manifest yet; loaded unchecked")
        return False
    for rel, local in files.items():
        entry = objects.get(rel)
        if entry is None or entry["sha256"] != _sha256(local):
            local.unlink(missing_ok=True)
            raise MapChanged(f"map {id}: {rel} differs from its manifest; the map is not loaded")
    return True


# The map files of the text model are downloaded into one directory per map, shared by the three localizer processes
# (task #376): a process that loads a map another process already downloaded keeps a file whose sha256 is the
# manifest's (the first request of a session pinned to such a process took 52 s of downloading on 11-30 and the API's
# 60 s call timed out).
def _file_matches(objects: dict[str, Any] | None, rel: str, local: Path) -> bool:
    """True when the file is already here with the manifest's sha256: its download can be skipped."""
    return objects is not None and rel in objects and local.is_file() and _sha256(local) == objects[rel]["sha256"]


class ZstdReader(io.RawIOBase):
    """Streaming zstd decompression through the system libzstd (the image has no Python zstd module)."""

    class _Buf(ctypes.Structure):
        _fields_ = [("ptr", ctypes.c_void_p), ("size", ctypes.c_size_t), ("pos", ctypes.c_size_t)]

    def __init__(self, raw: io.BufferedIOBase, chunk: int = 1 << 20) -> None:
        super().__init__()
        lib = ctypes.CDLL(ctypes.util.find_library("zstd") or "libzstd.so.1")
        lib.ZSTD_createDStream.restype = ctypes.c_void_p
        lib.ZSTD_initDStream.argtypes = [ctypes.c_void_p]
        lib.ZSTD_initDStream.restype = ctypes.c_size_t
        lib.ZSTD_freeDStream.argtypes = [ctypes.c_void_p]
        lib.ZSTD_decompressStream.argtypes = [ctypes.c_void_p, ctypes.POINTER(self._Buf), ctypes.POINTER(self._Buf)]
        lib.ZSTD_decompressStream.restype = ctypes.c_size_t
        lib.ZSTD_isError.argtypes = [ctypes.c_size_t]
        lib.ZSTD_isError.restype = ctypes.c_uint
        self._lib, self._raw, self._chunk = lib, raw, chunk
        self._ds = lib.ZSTD_createDStream()
        if not self._ds or lib.ZSTD_isError(lib.ZSTD_initDStream(self._ds)):
            raise OSError("zstd: cannot make a decompression stream")
        self._src = ctypes.create_string_buffer(0)
        self._in = self._Buf(None, 0, 0)
        self._last = 0  # 0 after the end of a frame

    def readable(self) -> bool:
        return True

    def readinto(self, b) -> int:  # type: ignore[override]
        if not len(b):
            return 0
        dst = (ctypes.c_char * len(b)).from_buffer(b)
        while True:
            if self._in.pos == self._in.size:
                data = self._raw.read(self._chunk)
                if not data:
                    if self._last:
                        raise OSError("zstd: the file ends in a frame (truncated)")
                    return 0
                self._src = ctypes.create_string_buffer(data, len(data))
                self._in = self._Buf(ctypes.cast(self._src, ctypes.c_void_p), len(data), 0)
            out = self._Buf(ctypes.addressof(dst), len(b), 0)
            ret = self._lib.ZSTD_decompressStream(self._ds, ctypes.byref(out), ctypes.byref(self._in))
            if self._lib.ZSTD_isError(ret):
                raise OSError(f"zstd: decompression error {ret}")
            self._last = ret
            if out.pos:
                return out.pos

    def close(self) -> None:
        if getattr(self, "_ds", None):
            self._lib.ZSTD_freeDStream(self._ds)
            self._ds = None
        super().close()


def extract_bundle(id: UUID, bundle: Path, dest: Path) -> None:
    """The bundle's files into dest. Only the known names, regular files; bundle.json must name this map."""
    dest.mkdir(parents=True)
    (dest / "sfm_model").mkdir()
    seen: set[str] = set()
    with open(bundle, "rb") as f, ZstdReader(f) as z, tarfile.open(fileobj=io.BufferedReader(z, 1 << 20), mode="r|") as tar:
        for m in tar:
            if m.name not in BUNDLE_MEMBERS or not m.isfile() or m.name in seen:
                raise MapChanged(f"map {id}: unexpected bundle member {m.name!r}")
            seen.add(m.name)
            src = tar.extractfile(m)
            assert src is not None
            with open(dest / m.name, "wb") as out:
                shutil.copyfileobj(src, out, 8 << 20)
    meta = json.loads((dest / "bundle.json").read_text())
    if seen != BUNDLE_MEMBERS or meta.get("schema") != BUNDLE_SCHEMA or meta.get("reconstruction_id") != str(id):
        raise MapChanged(f"map {id}: the bundle is not a complete {BUNDLE_SCHEMA} of this map")


# The extracted bundles, shared by the three localizer processes (task #445). Before, each process downloaded the
# bundle to <id>.bundle.<pid> and extracted it on its own: one map cost 3 downloads and 3 extracts (12-03: 26.8 s
# download + 73.8 s extract and read on a loaded machine). Now the first process takes a file lock per map, downloads
# the bundle, checks its sha256, extracts it to a temporary folder and renames that folder to
# bundles/<id>.<sha256 prefix>. The other processes wait for the lock and then use that folder. The rename is atomic,
# so a process sees a complete folder or none. The folder stays (the bind mount keeps it across a restart); a
# folder of the same map with another sha256 (an older bundle) is removed.
BUNDLES_DIR = "bundles"

# The download directory is a bind mount, which keeps the directory it found when the container started. When the
# host moves or removes that directory, the container still sees a directory, with link count 0, and creating
# anything in it fails with ENOENT, so every cold map load would fail until a restart. The maps then download into
# this folder on the container's own disk.
PRIVATE_DOWNLOAD_DIR = Path("/tmp/reconstructions.private")

# A random id per extracted copy of a bundle folder. It tells a copy from a newer one at the same path; the inode
# number cannot, because a filesystem reuses a freed inode number at once (overlay and ext4 do).
COPY_ID_FILE = ".copy"


def shared_bundle(id: UUID, s3_client: S3Client, bucket: str, reconstructions_dir: Path) -> tuple[Path, str]:
    """The folder of the map's extracted bundle, and how it was got ("shared" or "downloaded")."""
    objects = _manifest_objects(id) or {}
    sha = objects[BUNDLE_KEY]["sha256"]
    root = reconstructions_dir / BUNDLES_DIR
    folder = root / f"{id}.{sha[:16]}"
    if folder.is_dir():
        return folder, "shared"
    with _map_lock(root, id):
        if folder.is_dir():  # made by another process while this one waited
            return folder, "shared"
        for old in root.glob(f"{id}.*"):  # unfinished work of a stopped process, or an older bundle of this map
            if old.is_dir():
                shutil.rmtree(old, ignore_errors=True)
        work = Path(tempfile.mkdtemp(prefix=f"{id}.", suffix=".tmp", dir=root))
        try:
            bundle = work / "map.tar.zst"
            print(f"Downloading s3://{bucket}/{id}/{BUNDLE_KEY} to {bundle}")
            s3_client.download_file(bucket, f"{id}/{BUNDLE_KEY}", str(bundle))
            verify_map_files(id, {BUNDLE_KEY: bundle})
            extract_bundle(id, bundle, work / "map")
            (work / "map" / COPY_ID_FILE).write_text(os.urandom(16).hex())
            (work / "map").rename(folder)
        finally:
            shutil.rmtree(work, ignore_errors=True)
    return folder, "downloaded"


def _listed_bundle(id: UUID) -> bool:
    objects = _manifest_objects(id)
    return bool(objects and BUNDLE_KEY in objects)


def load_map(
    id: UUID,
    s3_client: S3Client,
    reconstruction_bucket: str,
    reconstructions_dir: Path,
    raw_metrics: ReconstructionMetrics,
) -> Map:
    t0 = time.monotonic()
    reconstructions_dir = download_dir(reconstructions_dir)
    stamp, approved = ledgers.approved(id)
    keys = [
        obj["Key"]  # type: ignore
        for page in s3_client.get_paginator("list_objects_v2").paginate(Bucket=reconstruction_bucket, Prefix=f"{id}/")
        for obj in page.get("Contents", [])
    ]
    bundle = USE_BUNDLE and f"{id}/{BUNDLE_KEY}" in keys and _listed_bundle(id)
    if not bundle and (missing := missing_files(id, keys)):
        raise MapFilesMissing(id, missing)
    if bundle:
        folder, how = shared_bundle(id, s3_client, reconstruction_bucket, reconstructions_dir)
        t1 = time.monotonic()
        copy = _copy_id(folder)
        try:
            m = _read_map(folder, raw_metrics, approved, stamp, id)
        except Exception as e:
            if how != "shared":
                raise
            # A shared folder that does not read (a file removed or damaged on disk): make it again, once.
            print(f"map {id}: the shared bundle folder does not read ({e}); extracting it again")
            discard_shared_bundle(id, folder, copy)
            folder, how = shared_bundle(id, s3_client, reconstruction_bucket, reconstructions_dir)
            t1 = time.monotonic()
            m = _read_map(folder, raw_metrics, approved, stamp, id)
        print(f"map {id}: loaded from the binary bundle ({how}): download and extract {t1 - t0:.1f} s, "
              f"read {time.monotonic() - t1:.1f} s")
        return m

    objects = _manifest_objects(id)
    downloaded: dict[str, Path] = {}
    kept = 0
    for key in keys:
        if not (key.startswith(f"{id}/sfm_model/") or key in {f"{id}/{f}" for f in MODEL_FILES}):
            continue

        rel = key[len(str(id)) :].lstrip("/")
        local_path = reconstructions_dir / str(id) / rel
        local_path.parent.mkdir(parents=True, exist_ok=True)
        downloaded[rel] = local_path
        if _file_matches(objects, rel, local_path):  # downloaded by another process already (task #376)
            kept += 1
            continue
        # To a per-process name, then atomically into place: a process reading the directory shares it with the
        # downloads of the others and must never read half a file.
        part = local_path.with_name(f"{local_path.name}.{os.getpid()}.part")
        try:
            print(f"Downloading s3://{reconstruction_bucket}/{key} to {local_path}")
            s3_client.download_file(reconstruction_bucket, key, str(part))
            part.replace(local_path)
        finally:
            part.unlink(missing_ok=True)

    verify_map_files(id, downloaded)
    t1 = time.monotonic()
    m = _read_map(reconstructions_dir / str(id), raw_metrics, approved, stamp, id)
    print(f"map {id}: loaded from the text model: download {t1 - t0:.1f} s, read {time.monotonic() - t1:.1f} s"
          + (f"; {kept} of {len(downloaded)} files kept from an earlier download" if kept else ""))
    return m


def download_dir(reconstructions_dir: Path) -> Path:
    if not reconstructions_dir.is_dir() or reconstructions_dir.stat().st_nlink > 0:
        return reconstructions_dir
    print(
        f"ERROR: the map download directory {reconstructions_dir} was removed or moved on the host (a stale bind "
        f"mount: nothing can be created in it); maps download into {PRIVATE_DOWNLOAD_DIR} instead. Restart the "
        "container to use the host directory again."
    )
    PRIVATE_DOWNLOAD_DIR.mkdir(parents=True, exist_ok=True)
    return PRIVATE_DOWNLOAD_DIR


def missing_files(id: UUID, keys: list[str]) -> str | None:
    if not keys:
        return f"no object under {id}/"
    absent = [f for f in MODEL_FILES if f"{id}/{f}" not in keys]
    if not any(k.startswith(f"{id}/sfm_model/") for k in keys):
        absent.insert(0, "sfm_model/")
    return "no " + ", ".join(absent) if absent else None


def discard_shared_bundle(id: UUID, folder: Path, copy: str | None) -> None:
    # Only the copy whose read failed: a newer copy that another process made and reads stays.
    with _map_lock(folder.parent, id):
        if folder.is_dir() and _copy_id(folder) == copy:
            shutil.rmtree(folder, ignore_errors=True)


def _copy_id(folder: Path) -> str | None:
    try:
        return (folder / COPY_ID_FILE).read_text()
    except OSError:
        return None


def _read_map(
    reconstruction_path: Path,
    raw_metrics: ReconstructionMetrics,
    approved: Mapping[int, Any] | None = None,
    ledger_stamp: tuple | None = None,
    id: object = "",
) -> Map:
    reconstruction = Reconstruction(str(reconstruction_path / "sfm_model"))
    removed = remove_approved_points(reconstruction, approved or {}, id)
    ordered_image_ids: list[int] = sorted(cast(Mapping[int, Any], reconstruction.images).keys())
    ordered_image_names = [reconstruction.images[image_id].name for image_id in ordered_image_ids]
    global_descriptors_by_name = read_global_descriptors(reconstruction_path, ordered_image_names)
    (keypoints_by_name, pq_codes_by_name) = read_features(reconstruction_path, ordered_image_names)

    image_sizes: dict[str, tuple[int, int]] = {}
    keypoints: dict[int, NDArray[float32]] = {}
    pq_codes: dict[int, NDArray[uint8]] = {}
    per_image_tile_descriptors: list[NDArray[float32]] = []

    for image_id in ordered_image_ids:
        image = reconstruction.images[image_id]
        camera = reconstruction.cameras[image.camera_id]
        name = image.name
        image_sizes[str(image_id)] = (camera.height, camera.width)
        keypoints[image_id] = keypoints_by_name[name]
        pq_codes[image_id] = pq_codes_by_name[name]
        per_image_tile_descriptors.append(global_descriptors_by_name[name])

    padded_tile_descriptors = zeros(
        (
            NumImages(len(ordered_image_ids)),
            MaxTiles(max(tiles.shape[0] for tiles in per_image_tile_descriptors)),
            RetrievalDim(per_image_tile_descriptors[0].shape[1]),
        ),
        dtype=float32,
    )
    for image_index, tiles in enumerate(per_image_tile_descriptors):
        padded_tile_descriptors[image_index, : tiles.shape[0]] = tiles

    return Map(
        reconstruction.points3D,
        reconstruction.images,
        ordered_image_ids,
        image_sizes,
        keypoints,
        pq_codes,
        padded_tile_descriptors,
        read_opq_matrix(reconstruction_path),
        read_pq_quantizer(reconstruction_path),
        map_metrics=RawMapMetrics.model_validate(raw_metrics.model_dump()),
        ledger_stamp=ledger_stamp,
        removed_points=removed,
    )


@contextmanager
def _map_lock(root: Path, id: UUID) -> Iterator[None]:
    root.mkdir(parents=True, exist_ok=True)
    with open(root / f"{id}.lock", "a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)  # released when the file closes, also when the process stops
        yield
