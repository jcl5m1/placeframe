from __future__ import annotations

import copy
import json
import tarfile
from shutil import copyfileobj, disk_usage, rmtree
from collections.abc import Callable
from pathlib import Path
from time import perf_counter
from typing import Any
from uuid import UUID

from core.axis_convention import AxisConvention
from core.camera_config import PinholeCameraConfig
from core.capture_session_manifest import CaptureSessionManifest
from core.image_preprocess import canonicalize_image, tile_image
from core.h5 import (
    FEATURES_FILE,
    GLOBAL_DESCRIPTORS_FILE,
    KEYPOINTS_DATASET_NAME,
    PQ_CODES_DATASET_NAME,
    GLOBAL_DESCRIPTORS_DATASET_NAME,
    _create_dataset,
    write_features,
    write_global_descriptors,
)
from core.lightglue import DescriptorsArrays, KeypointsArrays, MatchIndices
from core.model_wrappers import (
    LocalFeatureOutput,
    make_global_descriptor_extractor,
    make_local_feature_extractor,
    make_local_feature_matcher_for_arrays,
)
from core.opq import (
    OPQ_MATRIX_FILE,
    PQ_QUANTIZER_FILE,
    encode_descriptors,
    read_opq_matrix,
    read_pq_quantizer,
    train_opq_matrix,
    train_pq_quantizer,
    write_opq_matrix,
    write_pq_quantizer,
)
from core.reconstruction_metrics import ReconstructionMetrics
from core.reconstruction_options import ReconstructionOptions
from core.model_wrappers import RetrievalDim
from core.tensor_types import TT
from neural_networks.models import load_aliked, load_DIR, load_lightglue
from numpy import (
    array,
    asarray,
    ascontiguousarray,
    bool_,
    cumsum,
    float16,
    float32,
    float64,
    intp,
    random,
    stack,
    vstack,
    where,
)
from numpy.typing import NDArray  # noqa: TID251 — Phase T piece 3 follow-up migration
from placeframe_api_client import ReconstructionStatus
from pycolmap._core import set_random_seed  # noqa: PLC2701 — no public API
from torch import Tensor, cuda, from_numpy, inference_mode  # type: ignore

from . import checkpoints
from .colmap import run_colmap_reconstruction
from .memory_log import StageMemory, release_memory
from .object_store import create_object_store
from .merge_new import BASE_MODEL_FILES, MergeRequest, image_rig, read_merge_request, split_pairs
from .metrics_builder import MetricsBuilder
from .options_builder import OptionsBuilder
from .pairs import generate_image_pairs, write_pairs
from .progress_publisher import ReconstructionPublisher
from .rig import Rig
from .settings import get_settings

DEVICE = "cuda" if cuda.is_available() else "cpu"

WORK_DIR = Path("/tmp/reconstruction")
CAPTURE_SESSION_DIRECTORY = WORK_DIR / "capture_session"
LOCATION_FILE = "location.json"
PERSON_MASK_SUFFIX = ".mask.png"
WORK_DIR_OWNER = ".reconstruction_id"
# The camera of the image turned upright (camera_config orientation) from the sensor camera, per orientation: a
# rotation about the optical axis (OpenCV camera axes). A phone capture holds the sensor images and the poses of the
# sensor camera (frames.csv: world from sensor camera, as ARCore and ARKit give them), and its camera_config names the
# turn. Features, intrinsics (canonicalize_intrinsics) and the map use the turned image, so the frame poses must be
# turned too: world_from_upright = world_from_sensor @ upright_from_sensor.T. Without the turn every prior is 90
# degrees off in roll for a phone held in portrait (RIGHT_TOP); the pose-prior mapper then bent the map to fit the
# wrong rotations (task #798: map 816d007a at scale 0.70 of the AR poses, frames up to 5.5 m from their priors).
# The mirror orientations (TOP_RIGHT, BOTTOM_LEFT, LEFT_TOP, RIGHT_BOTTOM) are not rotations; no app writes them.
UPRIGHT_FROM_SENSOR: dict[str, NDArray[float64]] = {
    "RIGHT_TOP": array([[0.0, -1.0, 0.0], [1.0, 0.0, 0.0], [0.0, 0.0, 1.0]]),
    "LEFT_BOTTOM": array([[0.0, 1.0, 0.0], [-1.0, 0.0, 0.0], [0.0, 0.0, 1.0]]),
    "BOTTOM_RIGHT": array([[-1.0, 0.0, 0.0], [0.0, -1.0, 0.0], [0.0, 0.0, 1.0]]),
}

global_descriptor_extractor: Callable[[Tensor], TT[RetrievalDim]]
local_feature_extractor: Callable[[Tensor], LocalFeatureOutput]
local_feature_matcher: Callable[
    [
        list[tuple[str, str]],
        KeypointsArrays,
        DescriptorsArrays,
        dict[str, tuple[int, int]],
        int,
        Callable[[int], None] | None,
    ],
    MatchIndices,
]

# Underlying ALIKED model retained for per-job `dkd.n_limit` configuration; the typed wrapper
# above is the call-path entry point.
_aliked_model: Any = None


def load_models():
    print(f"Using device: {DEVICE}")

    global _aliked_model, global_descriptor_extractor, local_feature_extractor, local_feature_matcher
    _aliked_model = load_aliked(device=DEVICE)
    global_descriptor_extractor = make_global_descriptor_extractor(load_DIR(DEVICE))
    local_feature_extractor = make_local_feature_extractor(_aliked_model)
    local_feature_matcher = make_local_feature_matcher_for_arrays(load_lightglue(DEVICE), DEVICE)


@inference_mode()
def run_reconstruction(
    reconstruction_id: UUID,
    capture_id: UUID,
    reconstruction_options: ReconstructionOptions,
    publisher: ReconstructionPublisher,
) -> ReconstructionMetrics:
    memory = StageMemory()
    try:
        return _run_reconstruction(reconstruction_id, capture_id, reconstruction_options, publisher, memory)
    finally:
        memory.close()


# The build frees each large piece of data when no later stage needs it (task #291): the capture archive after the
# unpack, the descriptors after the matching, the matches and keypoints after the geometric verification (COLMAP's
# database holds them for the mapper). Before, all of them stayed in memory to the end: about 40% of the mapper peak
# of a merge.
def _run_reconstruction(
    reconstruction_id: UUID,
    capture_id: UUID,
    reconstruction_options: ReconstructionOptions,
    publisher: ReconstructionPublisher,
    memory: StageMemory,
) -> ReconstructionMetrics:

    settings = get_settings()
    s3_client = create_object_store(settings)

    prepare_work_dir(reconstruction_id)

    memory.mark("download_unpack")
    publisher.set_phase(ReconstructionStatus.DOWNLOADING)
    print(
        f"Downloading capture session archive for capture session ID: {capture_id} from bucket {settings.captures_bucket}"
    )
    _download_and_unpack(s3_client, settings.captures_bucket, f"{capture_id}.tar")

    with open(CAPTURE_SESSION_DIRECTORY / "manifest.json", "rb") as file:
        capture_session_manifest = CaptureSessionManifest.model_validate_json(file.read().decode("utf-8"))

    _store_capture_location(
        s3_client, settings.reconstructions_bucket, reconstruction_id, capture_session_manifest.axis_convention
    )

    held_out = (
        set(reconstruction_options.held_out_frame_timestamps)
        if reconstruction_options.held_out_frame_timestamps
        else None
    )

    # Load rigs (applying axis convention transformations as needed)
    rigs = {
        rig.id: Rig(
            rig,
            capture_session_manifest.axis_convention,
            (CAPTURE_SESSION_DIRECTORY / f"{rig.id}/frames.csv").read_text(),
            held_out_frame_timestamps=held_out,
        )
        for rig in capture_session_manifest.rigs
    }
    for rig_id, rig in rigs.items():
        turned = turn_priors_upright(rig)
        if turned:
            print(f"[rig] {rig_id}: {turned}")

    options = OptionsBuilder(reconstruction_options)
    metrics = MetricsBuilder()

    if reconstruction_options.random_seed is not None:
        random.seed(reconstruction_options.random_seed)  # noqa: NPY002 — pycolmap reads numpy's global random state; can't use default_rng()
        set_random_seed(reconstruction_options.random_seed)

    # Apply per-reconstruction keypoint cap by mutating the DKD module's threshold-mode n_limit.
    # ALIKED itself is loaded once at startup; only this cap is per-job.
    _aliked_model.dkd.n_limit = options.max_keypoints_per_image()

    # Generate image pairs
    memory.mark("pairs")
    pairs = generate_image_pairs(rigs, options.neighbors_count(), options.rotation_threshold_deg())
    # Merge only the new recording (task #269, reuse.json "mapper_mode": "merge_new"): only the pairs with a new image,
    # and only the new frames and their ring of map frames go on; the map's other images are not read.
    merge = read_merge_request(CAPTURE_SESSION_DIRECTORY)
    if merge is not None:
        all_pairs = len(pairs)
        pairs, ring = split_pairs(pairs, merge.new_rigs)
        rigs = _working_rigs(rigs, merge.new_rigs, ring)
        print(f"[merge-new] base {merge.base_id}, new rigs {sorted(merge.new_rigs)}: {len(pairs)}/{all_pairs} pairs, "
              f"{len(ring)} ring frames, {sum(len(r.frame_poses) for r in rigs.values())} frames in the working set")
    file_name, file_bytes = write_pairs(pairs, WORK_DIR)
    _put_artifact(s3_client, settings.reconstructions_bucket, reconstruction_id, file_name, file_bytes)

    # Extract features
    global_descriptors: dict[str, NDArray[float32]] = {}  # noqa: TID251 — Phase T piece 3 follow-up migration
    keypoints = KeypointsArrays({})
    descriptors = DescriptorsArrays({})
    sizes: dict[str, tuple[int, int]] = {}
    image_list: list[tuple[str, PinholeCameraConfig]] = [
        (f"{rig_id}/{camera[0].id}/{frame_id}.jpg", camera[0].camera_config)
        for rig_id, rig in rigs.items()
        for camera in rig.cameras.values()
        for frame_id in rig.frame_poses.keys()
    ]
    memory.mark("features")
    publisher.set_phase(ReconstructionStatus.EXTRACTING_FEATURES, total=len(image_list))
    wanted = {name for name, _ in image_list}
    loaded = checkpoints.load_features(s3_client, settings.reconstructions_bucket, reconstruction_id, names=wanted)
    resumed = loaded is not None
    if loaded is not None:
        keypoints, descriptors, global_descriptors, sizes = loaded
        keypoints, descriptors = KeypointsArrays(keypoints), DescriptorsArrays(descriptors)
    del loaded
    reuse_from = _reuse_base()
    features_from_base = 0
    if not resumed and reuse_from is not None:
        # A merge into an existing map: the map's images are the same files, so their features are taken from the
        # base map's build; only the new recording's images are extracted.
        base = checkpoints.load_features(
            s3_client, settings.reconstructions_bucket, reuse_from, reuse=True, names=wanted
        )
        if base is not None:
            for name in wanted & set(base[0]):
                keypoints[name], descriptors[name] = base[0][name], base[1][name]
                global_descriptors[name], sizes[name] = base[2][name], base[3][name]
            features_from_base = len(keypoints)
            print(f"[reuse] features of {len(keypoints)}/{len(image_list)} images from {reuse_from}")
        del base  # also the base map's images that this build does not use
    if merge is not None:
        missing = [name for name in wanted if image_rig(name) not in merge.new_rigs and name not in keypoints]
        if missing:
            # The ring images need the map's own keypoints (the map's points name them by index).
            raise RuntimeError(f"merge_new: {len(missing)} ring images have no features in the features checkpoint "
                               f"of {merge.base_id} (e.g. {missing[0]}); build a full merge instead")
    # Keypoints dropped from features that came from storage (resumed or reused): old index -> new index (-1 =
    # dropped), so the stored matches between those images can be renumbered.
    renumbered: dict[str, NDArray[intp]] = {}  # noqa: TID251
    masked_images = dropped_keypoints = 0
    for index, (image_name, camera_config) in enumerate(image_list):
        publisher.on_progress(index + 1)

        image_path = CAPTURE_SESSION_DIRECTORY / image_name
        image = canonicalize_image(image_path.read_bytes(), camera_config.orientation)
        person_mask = _person_mask(image_name, camera_config, image.size)

        # Write image back to disk, so incremental_mapping samples the processed image for point cloud colorization
        image.save(image_path)
        if resumed or image_name in keypoints:
            if person_mask is not None:
                keep = _outside_mask(keypoints[image_name], person_mask)
                if not keep.all():
                    masked_images += 1
                    dropped_keypoints += int((~keep).sum())
                    renumbered[image_name] = where(keep, cumsum(keep) - 1, -1)
                    keypoints[image_name] = keypoints[image_name][keep]
                    descriptors[image_name] = descriptors[image_name][keep]
            continue
        rgb_tensor = from_numpy(asarray(image, dtype=float32)).permute(2, 0, 1).div(255.0)

        tile_descriptors: list[TT[RetrievalDim]] = []
        for tile in tile_image(image):
            tile_tensor = from_numpy(asarray(tile, dtype=float32)).permute(2, 0, 1).div(255.0)
            tile_descriptors.append(global_descriptor_extractor(tile_tensor.unsqueeze(0).to(device=DEVICE)))

        image_keypoints, image_descriptors = local_feature_extractor(rgb_tensor.unsqueeze(0).to(device=DEVICE))

        global_descriptors[image_name] = stack(
            [tile_descriptor.cpu().numpy().astype(float32, copy=False) for tile_descriptor in tile_descriptors], axis=0
        )
        keypoints[image_name] = image_keypoints.cpu().numpy().astype(float32, copy=False)
        # Half precision: matching is insensitive to it, and it halves the build's largest memory use.
        descriptors[image_name] = image_descriptors.cpu().numpy().astype(float16, copy=False)
        sizes[image_name] = (image.height, image.width)
        if person_mask is not None:
            # People move: their keypoints would only add wrong matches, and the map must not keep them.
            keep = _outside_mask(keypoints[image_name], person_mask)
            if not keep.all():
                masked_images += 1
                dropped_keypoints += int((~keep).sum())
                keypoints[image_name] = keypoints[image_name][keep]
                descriptors[image_name] = descriptors[image_name][keep]
    print(f"[person masks] dropped {dropped_keypoints} keypoints inside person masks in {masked_images} images")

    if not resumed and merge is not None:
        memory.mark("features_checkpoint")
        new_names = [name for name in keypoints if image_rig(name) in merge.new_rigs]
        checkpoints.extend_features(
            s3_client,
            settings.reconstructions_bucket,
            merge.base_id,
            reconstruction_id,
            {n: keypoints[n] for n in new_names},
            {n: descriptors[n] for n in new_names},
            {n: global_descriptors[n] for n in new_names},
            {n: sizes[n] for n in new_names},
        )
    elif not resumed:
        memory.mark("features_checkpoint")
        # The base's checkpoint can hold more images than this build: every load names the images it wants, so the
        # extra ones are never read.
        unchanged = reuse_from is not None and features_from_base == len(image_list) and not renumbered
        if not (
            unchanged
            and checkpoints.copy_checkpoint(
                s3_client, settings.reconstructions_bucket, reuse_from, reconstruction_id, "features"
            )
        ):
            checkpoints.save_features(
                s3_client,
                settings.reconstructions_bucket,
                reconstruction_id,
                keypoints,
                descriptors,
                global_descriptors,
                sizes,
            )

    # Update metrics
    metrics.metrics.average_keypoints_per_image = float(
        sum(len(keypoints[name]) for name in keypoints.keys()) / len(keypoints)
    )

    memory.mark("compression")
    if merge is not None:
        _extend_localizer_files(s3_client, settings.reconstructions_bucket, reconstruction_id, merge, keypoints,
                                descriptors, global_descriptors)
        del global_descriptors
    else:
        _compress(s3_client, settings.reconstructions_bucket, reconstruction_id, options, publisher, keypoints,
                  descriptors, global_descriptors)
        del global_descriptors

    # Match features

    # Match features
    memory.mark("matching")
    publisher.set_phase(ReconstructionStatus.MATCHING_FEATURES, total=len(pairs))
    matching_t0 = perf_counter()
    match_indices = checkpoints.load_matches(
        s3_client, settings.reconstructions_bucket, reconstruction_id, pairs=set(pairs) if merge is not None else None
    )
    if match_indices is not None and renumbered:
        match_indices = _renumber_matches(match_indices, renumbered)
    if match_indices is None:
        # A merge of only the new recording has no map-map pairs: nothing to reuse.
        reused, whole_base = _reused_matches(
            s3_client, settings.reconstructions_bucket, None if merge else reuse_from, pairs
        )
        reused = _renumber_matches(reused, renumbered)
        todo = [pair for pair in pairs if pair not in reused]
        match_indices = (
            local_feature_matcher(
                todo,
                keypoints,
                descriptors,
                sizes,
                options.lightglue_batch_size(),
                publisher.on_progress,
            )
            if todo
            else {}
        )
        match_indices.update(reused)
        if reused:
            print(f"[reuse] matches of {len(reused)}/{len(pairs)} pairs from {reuse_from}")
        del reused  # the same arrays as in match_indices: COLMAP frees them after the verification
        memory.mark("matches_checkpoint")
        if merge is not None:
            checkpoints.extend_matches(
                s3_client, settings.reconstructions_bucket, merge.base_id, reconstruction_id, match_indices
            )
        elif not (
            whole_base
            and not todo
            and not renumbered
            and checkpoints.copy_checkpoint(
                s3_client, settings.reconstructions_bucket, reuse_from, reconstruction_id, "matches"
            )
        ):
            checkpoints.save_matches(s3_client, settings.reconstructions_bucket, reconstruction_id, match_indices)
    print(f"matching_features wall_time={perf_counter() - matching_t0:.2f}s pairs={len(pairs)}")
    # No later stage reads the local descriptors (the map keeps the PQ codes in features.h5).
    del descriptors
    if cuda.is_available():
        cuda.empty_cache()
    release_memory("after_matching")  # the descriptors' free heap pages (task #484)

    # Run COLMAP reconstruction
    sfm_output_path = WORK_DIR / "sfm_output"
    sfm_output_path.mkdir(parents=True, exist_ok=True)
    base_model = None
    if merge is not None:
        base_model = WORK_DIR / "base_model"
        _download_dir(s3_client, settings.reconstructions_bucket, f"{merge.base_id}/sfm_model", BASE_MODEL_FILES,
                      base_model)
    reconstruction = run_colmap_reconstruction(
        WORK_DIR,
        sfm_output_path,
        CAPTURE_SESSION_DIRECTORY,
        options,
        metrics,
        rigs,
        keypoints,
        pairs,
        match_indices,
        publisher,
        stage=memory.mark,
        merge=(merge, base_model) if merge is not None and base_model is not None else None,
    )

    # Verify reconstruction was successful and write to storage

    if reconstruction is None:
        print("Reconstruction failed, no model was created")
        raise RuntimeError("No model was created")

    memory.mark("upload")
    publisher.set_phase(ReconstructionStatus.UPLOADING)
    check_work_dir(reconstruction_id)
    for file_path in sfm_output_path.rglob("*"):
        if file_path.is_file():
            key = f"{reconstruction_id}/sfm_model/{file_path.relative_to(sfm_output_path)}"
            print(f"Putting object in bucket {settings.reconstructions_bucket} with key {key}")
            checkpoints.upload_file(s3_client, file_path, settings.reconstructions_bucket, key)

    return metrics.metrics


# A capture may carry a person mask beside each image ("rig0/camera0/123.mask.png": white = person, written by the
# ingestion tools), in the image's own pixel frame. It is oriented and resized like the image, so it lines up with
# the keypoints. None when the image has no mask.
def _person_mask(image_name: str, camera_config: PinholeCameraConfig, size: tuple[int, int]) -> NDArray[bool_] | None:  # noqa: TID251
    path = CAPTURE_SESSION_DIRECTORY / (image_name.rsplit(".", 1)[0] + PERSON_MASK_SUFFIX)
    if not path.exists():
        return None
    mask = canonicalize_image(path.read_bytes(), camera_config.orientation).convert("L")
    if mask.size != size:
        mask = mask.resize(size)
    array = asarray(mask) > 127
    return array if array.any() else None


def _outside_mask(image_keypoints: Any, mask: Any) -> Any:
    height, width = mask.shape
    x = image_keypoints[:, 0].astype(intp).clip(0, width - 1)
    y = image_keypoints[:, 1].astype(intp).clip(0, height - 1)
    return ~mask[y, x]


# Matches loaded from storage index the stored keypoints; renumber them to the masked ones, dropping matches with a
# removed keypoint.
def _renumber_matches(matches: dict[tuple[str, str], tuple[Any, Any]], renumbered: dict[str, Any]) -> Any:
    if not renumbered:
        return matches
    out: dict[tuple[str, str], tuple[Any, Any]] = {}
    for (a, b), (index_a, index_b) in matches.items():
        if a in renumbered:
            index_a = renumbered[a][index_a]
        if b in renumbered:
            index_b = renumbered[b][index_b]
        keep = (index_a >= 0) & (index_b >= 0)
        out[(a, b)] = (index_a[keep], index_b[keep])
    return out


# Every build starts from an empty work folder. The capture is unpacked there and its files are read by name
# (location.json, reuse.json, person masks, frames, images): a file left by an earlier build would be read as this
# build's. Until 2026-11-17 the folder was never emptied: a lakehouse build stored a Fairhills Ct recording's
# location.json and was placed 115 km away, and test builds reused another map's features through a leftover
# reuse.json (tasks #166, #167). A folder that cannot be emptied stops the build instead of being built in.
def prepare_work_dir(reconstruction_id: object, work_dir: Path = WORK_DIR) -> None:
    if work_dir.exists() or work_dir.is_symlink():
        if work_dir.is_symlink() or not work_dir.is_dir():
            work_dir.unlink()
        else:
            rmtree(work_dir)  # errors raise: never build in a folder that still holds another build's files
    if work_dir.exists():
        raise RuntimeError(f"work folder {work_dir} could not be emptied; refusing to build in it")
    (work_dir / CAPTURE_SESSION_DIRECTORY.name).mkdir(parents=True)
    (work_dir / WORK_DIR_OWNER).write_text(str(reconstruction_id))


# Before a build's results leave the worker: the work folder is still this build's (no other job in the same
# container emptied or took it over meanwhile).
def check_work_dir(reconstruction_id: object, work_dir: Path = WORK_DIR) -> None:
    owner = work_dir / WORK_DIR_OWNER
    found = owner.read_text() if owner.exists() else None
    if found != str(reconstruction_id):
        raise RuntimeError(f"work folder {work_dir} belongs to build {found}, not {reconstruction_id}")


# Free space the capture unpack leaves on the work disk: the file system of WORK_DIR, the container's own layer (on
# 28palomas the Docker data folder on the 12 TB disk, not the system SSD).
UNPACK_FREE_RESERVE_BYTES = 5 * 10**9


# Only a plain (uncompressed) capture tar is unpacked (#697, user decision 12-08); the API refuses compressed uploads
# too. These first bytes are refused before tarfile reads the archive, so nothing is decompressed.
COMPRESSED_MAGIC = (b"\x1f\x8b", b"\xfd7zXZ\x00", b"\x28\xb5\x2f\xfd", b"\x04\x22\x4d\x18", b"\x1f\x9d") + tuple(
    b"BZh" + bytes([level]) for level in b"123456789"
)


def _refuse_compressed(archive: Path) -> None:
    with archive.open("rb") as f:
        head = f.read(8)
    if head.startswith(COMPRESSED_MAGIC):
        raise RuntimeError("compressed tar not accepted; the capture must be a plain .tar")


# The capture archive goes to a file and is deleted after the unpack (task #291): it was one bytes object held for the
# whole build (2.4 GB at 19,974 images). A storage client without download_file streams the body into the file.
def _download_and_unpack(s3_client: Any, bucket: str, key: str, work_dir: Path = WORK_DIR) -> None:
    archive = work_dir / "capture.tar"
    try:
        if hasattr(s3_client, "download_file"):
            s3_client.download_file(bucket, key, str(archive))
        else:
            body = s3_client.get_object(Bucket=bucket, Key=key)["Body"]
            with archive.open("wb") as f:
                copyfileobj(body, f, 16 * 2**20)
            del body
        print(f"Downloaded capture session archive, size: {archive.stat().st_size} bytes")
        _refuse_compressed(archive)
        with tarfile.open(archive, mode="r:") as tar:
            # A capture is uploaded by any signed-in user: the "data" filter refuses absolute paths, "..", links out
            # of the folder and device files (Python 3.13 extracts everything by default), task #162. Sparse members
            # can declare more than the file holds: the sum of the member sizes must leave
            # UNPACK_FREE_RESERVE_BYTES free on the work disk, else nothing is unpacked.
            unpacked = sum(member.size for member in tar.getmembers())
            free = disk_usage(work_dir).free
            if unpacked > free - UNPACK_FREE_RESERVE_BYTES:
                raise RuntimeError(
                    f"capture unpacks to {unpacked / 1e9:.1f} GB; the work disk has {free / 1e9:.1f} GB free "
                    f"and keeps {UNPACK_FREE_RESERVE_BYTES / 1e9:.0f} GB"
                )
            tar.extractall(path=work_dir / CAPTURE_SESSION_DIRECTORY.name, filter="data")
    finally:
        archive.unlink(missing_ok=True)


def _store_capture_location(
    s3_client: Any, bucket: str, reconstruction_id: UUID, axis_convention: AxisConvention
) -> None:
    # A capture may carry the device's location (location.json: latitude, longitude, altitude). It is kept with the
    # reconstruction so the API can place a map built from it on the globe. The map's frame is OpenCV-based; Unity
    # captures are y-up, which becomes -y there, so that hint is added when the capture did not give one.
    location_path = CAPTURE_SESSION_DIRECTORY / LOCATION_FILE
    if not location_path.exists():
        return
    location = json.loads(location_path.read_text())
    if axis_convention == AxisConvention.UNITY:
        location.setdefault("map_up_axis", "-y")
    body = json.dumps(location).encode()
    _put_artifact(s3_client, bucket, reconstruction_id, LOCATION_FILE, body)


def _put_artifact(s3_client: Any, bucket: str, reconstruction_id: UUID, key: str, body: bytes) -> None:
    print(f"Putting object in bucket {bucket} with key {reconstruction_id}/{key}")
    s3_client.put_object(Bucket=bucket, Key=f"{reconstruction_id}/{key}", Body=body)


# The compression (OPQ rotation, product quantizer) is trained on at most this many descriptors, drawn evenly from
# all images: training on every descriptor of a large map needed a float32 copy of all of them (~12 GB for 9,000
# images) for no benefit in the trained codebooks.
OPQ_TRAINING_DESCRIPTORS = 1_000_000


def _training_sample(descriptors: dict[str, Any], limit: int) -> Any:
    total = sum(len(d) for d in descriptors.values())
    rng = random.default_rng(0)
    keep = min(1.0, limit / max(total, 1))
    parts = [d if keep >= 1.0 else d[rng.random(len(d)) < keep] for d in descriptors.values()]
    return ascontiguousarray(vstack(parts), dtype=float32)


# A merged capture names the map it extends (reuse.json, written by the merge tool), whose build kept its features
# and matches; None for any other capture.
def _reuse_base() -> str | None:
    path = CAPTURE_SESSION_DIRECTORY / "reuse.json"
    if not path.exists():
        return None
    return str(json.loads(path.read_text())["base_reconstruction_id"])


# Matches of this build's pairs that the base map's build already computed (between two of the map's images, in
# either order: indices are swapped for a reversed pair). The flag: the base's checkpoint holds exactly these pairs in
# the same order of images, so it is this build's matches checkpoint as it is.
def _reused_matches(
    s3_client: Any, bucket: str, base_id: str | None, pairs: list[tuple[str, str]]
) -> tuple[dict[tuple[str, str], tuple[Any, Any]], bool]:
    if base_id is None:
        return {}, False
    base = checkpoints.load_matches(s3_client, bucket, base_id, reuse=True)
    if base is None:
        return {}, False
    reused: dict[tuple[str, str], tuple[Any, Any]] = {}
    for a, b in pairs:
        if (a, b) in base:
            reused[(a, b)] = base[(a, b)]
        elif (b, a) in base:
            first, second = base[(b, a)]
            reused[(a, b)] = (second, first)
    whole = len(base) == len(set(pairs)) and all(pair in base for pair in pairs)
    return reused, whole


def _compress(
    s3_client: Any,
    bucket: str,
    reconstruction_id: UUID,
    options: OptionsBuilder,
    publisher: ReconstructionPublisher,
    keypoints: dict[str, Any],
    descriptors: dict[str, Any],
    global_descriptors: dict[str, Any],
) -> None:
    # The localizer files of a full build: global descriptors, the OPQ matrix and the PQ quantizer trained on this
    # build's descriptors, and the PQ codes of every image.
    _put_artifact(s3_client, bucket, reconstruction_id, *write_global_descriptors(WORK_DIR, global_descriptors))
    global_descriptors.clear()  # the caller's dict: not needed after this (task #291)

    # Combine all descriptors into a single array for training OPQ and PQ
    descriptor_array = _training_sample(descriptors, OPQ_TRAINING_DESCRIPTORS)

    # Train OPQ matrix
    publisher.set_phase(ReconstructionStatus.TRAINING_OPQ_MATRIX)
    opq_matrix = train_opq_matrix(
        options.compression_opq_number_of_subvectors(),
        options.compression_opq_number_of_training_iterations(),
        descriptor_array,
    )
    file_name, file_bytes = write_opq_matrix(opq_matrix, WORK_DIR)
    _put_artifact(s3_client, bucket, reconstruction_id, file_name, file_bytes)

    # Train PQ quantizer
    publisher.set_phase(ReconstructionStatus.TRAINING_PRODUCT_QUANTIZER)
    product_quantizer = train_pq_quantizer(
        options.compression_opq_number_of_subvectors(),
        options.compression_opq_number_of_bits_per_subvector(),
        opq_matrix,
        descriptor_array,
    )
    file_name, file_bytes = write_pq_quantizer(product_quantizer, WORK_DIR)
    _put_artifact(s3_client, bucket, reconstruction_id, file_name, file_bytes)
    del descriptor_array, file_bytes

    # Encode image descriptors
    image_codes = encode_descriptors(opq_matrix, product_quantizer, descriptors)
    _put_artifact(s3_client, bucket, reconstruction_id, *write_features(WORK_DIR, keypoints, image_codes))
    del image_codes


# Task #269: the base map's localizer files with the new images added. The OPQ matrix and the PQ quantizer stay the
# map's (the map's PQ codes need them); the new images are encoded with them. The ring images are already in the
# files with the same keypoints.
def _extend_localizer_files(
    s3_client: Any,
    bucket: str,
    reconstruction_id: UUID,
    merge: MergeRequest,
    keypoints: dict[str, Any],
    descriptors: dict[str, Any],
    global_descriptors: dict[str, Any],
) -> None:
    from h5py import File  # noqa: PLC0415

    base_dir = WORK_DIR / "base_files"
    files = (GLOBAL_DESCRIPTORS_FILE, FEATURES_FILE, OPQ_MATRIX_FILE, PQ_QUANTIZER_FILE)
    _download_dir(s3_client, bucket, merge.base_id, files, base_dir)
    new_names = [name for name in keypoints if image_rig(name) in merge.new_rigs]
    with File(str(base_dir / GLOBAL_DESCRIPTORS_FILE), "a") as file:
        for name in new_names:
            if name in file:
                del file[name]
            _create_dataset(file.create_group(name), GLOBAL_DESCRIPTORS_DATASET_NAME, global_descriptors[name])
    global_descriptors.clear()
    codes = encode_descriptors(read_opq_matrix(base_dir), read_pq_quantizer(base_dir),
                               {name: descriptors[name] for name in new_names})
    with File(str(base_dir / FEATURES_FILE), "a") as file:
        for name in new_names:
            if name in file:
                del file[name]
            group = file.create_group(name)
            _create_dataset(group, KEYPOINTS_DATASET_NAME, keypoints[name])
            _create_dataset(group, PQ_CODES_DATASET_NAME, codes[name])
    del codes
    for file_name in files:
        checkpoints.upload_file(s3_client, base_dir / file_name, bucket, f"{reconstruction_id}/{file_name}")
    print(f"[merge-new] localizer files of {merge.base_id} + {len(new_names)} new images (OPQ and PQ of the map)")
    rmtree(base_dir, ignore_errors=True)


def _download_dir(s3_client: Any, bucket: str, prefix: str, names: tuple[str, ...], directory: Path) -> None:
    directory.mkdir(parents=True, exist_ok=True)
    for name in names:
        key, path = f"{prefix}/{name}", directory / name
        if hasattr(s3_client, "download_file"):
            s3_client.download_file(bucket, key, str(path))
        else:
            with path.open("wb") as f:
                copyfileobj(s3_client.get_object(Bucket=bucket, Key=key)["Body"], f, 16 * 2**20)


# Turns the frame poses of a one-camera rig whose images are turned upright (UPRIGHT_FROM_SENSOR): the poses then
# belong to the camera of the turned image. A rig with more cameras is not turned: the rig frame is the reference
# camera, so the other cameras' cam_from_rig would need the turn too (no capture has that). Returns what was done, or
# None (nothing to turn).
def turn_priors_upright(rig: Rig) -> str | None:
    reference = next(camera for camera, _ in rig.cameras.values() if camera.ref_sensor)
    orientation = reference.camera_config.orientation
    turn = UPRIGHT_FROM_SENSOR.get(orientation)
    if turn is None:
        return None
    if len(rig.cameras) > 1:
        return f"reference camera {orientation} in a rig of {len(rig.cameras)} cameras: frame poses NOT turned"
    for transform in rig.frame_poses.values():
        transform.rotation = transform.rotation @ turn.T
    return f"{len(rig.frame_poses)} frame poses turned upright ({orientation}: sensor camera to the turned image)"


def _working_rigs(rigs: dict[str, Rig], new_rigs: frozenset[str], ring: set[tuple[str, str]]) -> dict[str, Rig]:
    """The new rigs with all their frames, the map's rigs with their ring frames only (task #269)."""
    out: dict[str, Rig] = {}
    for rig_id, rig in rigs.items():
        frames = rig.frame_poses if rig_id in new_rigs else {
            f: t for f, t in rig.frame_poses.items() if (rig_id, f) in ring
        }
        if frames:
            working = copy.copy(rig)
            working.frame_poses = dict(frames)
            out[rig_id] = working
    return out
