from __future__ import annotations

import json
import tarfile
from shutil import copyfileobj, rmtree
from collections.abc import Callable
from pathlib import Path
from time import perf_counter
from typing import Any
from uuid import UUID

from common.boto_clients import create_s3_client
from core.axis_convention import AxisConvention
from core.camera_config import PinholeCameraConfig
from core.capture_session_manifest import CaptureSessionManifest
from core.image_preprocess import canonicalize_image, tile_image
from core.h5 import write_features, write_global_descriptors
from core.lightglue import DescriptorsArrays, KeypointsArrays, MatchIndices
from core.model_wrappers import (
    LocalFeatureOutput,
    make_global_descriptor_extractor,
    make_local_feature_extractor,
    make_local_feature_matcher_for_arrays,
)
from core.opq import encode_descriptors, train_opq_matrix, train_pq_quantizer, write_opq_matrix, write_pq_quantizer
from core.reconstruction_metrics import ReconstructionMetrics
from core.reconstruction_options import ReconstructionOptions
from core.model_wrappers import RetrievalDim
from core.tensor_types import TT
from neural_networks.models import load_aliked, load_DIR, load_lightglue
from numpy import asarray, ascontiguousarray, bool_, cumsum, float16, float32, intp, random, stack, vstack, where
from numpy.typing import NDArray  # noqa: TID251 — Phase T piece 3 follow-up migration
from placeframe_api_client import ReconstructionStatus
from pycolmap._core import set_random_seed  # noqa: PLC2701 — no public API
from torch import Tensor, cuda, from_numpy, inference_mode  # type: ignore

from . import checkpoints
from .colmap import run_colmap_reconstruction
from .memory_log import StageMemory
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
    s3_client = create_s3_client(
        minio_endpoint_url=settings.minio_endpoint_url,
        minio_access_key=settings.minio_access_key,
        minio_secret_key=settings.minio_secret_key,
    )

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
    loaded = checkpoints.load_features(s3_client, settings.reconstructions_bucket, reconstruction_id)
    resumed = loaded is not None
    if loaded is not None:
        keypoints, descriptors, global_descriptors, sizes = loaded
        keypoints, descriptors = KeypointsArrays(keypoints), DescriptorsArrays(descriptors)
    del loaded
    reuse_from = _reuse_base()
    if not resumed and reuse_from is not None:
        # A merge into an existing map: the map's images are the same files, so their features are taken from the
        # base map's build; only the new recording's images are extracted.
        base = checkpoints.load_features(s3_client, settings.reconstructions_bucket, reuse_from, reuse=True)
        if base is not None:
            wanted = {name for name, _ in image_list}
            for name in wanted & set(base[0]):
                keypoints[name], descriptors[name] = base[0][name], base[1][name]
                global_descriptors[name], sizes[name] = base[2][name], base[3][name]
            print(f"[reuse] features of {len(keypoints)}/{len(image_list)} images from {reuse_from}")
        del base  # also the base map's images that this build does not use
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

    if not resumed:
        memory.mark("features_checkpoint")
        checkpoints.save_features(
            s3_client,
            settings.reconstructions_bucket,
            reconstruction_id,
            keypoints,
            descriptors,
            global_descriptors,
            sizes,
        )

    # Write global descriptors to storage
    memory.mark("compression")
    _put_artifact(
        s3_client, settings.reconstructions_bucket, reconstruction_id, *write_global_descriptors(WORK_DIR, global_descriptors)
    )
    del global_descriptors

    # Update metrics
    metrics.metrics.average_keypoints_per_image = float(
        sum(len(keypoints[name]) for name in keypoints.keys()) / len(keypoints)
    )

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
    _put_artifact(s3_client, settings.reconstructions_bucket, reconstruction_id, file_name, file_bytes)

    # Train PQ quantizer
    publisher.set_phase(ReconstructionStatus.TRAINING_PRODUCT_QUANTIZER)
    product_quantizer = train_pq_quantizer(
        options.compression_opq_number_of_subvectors(),
        options.compression_opq_number_of_bits_per_subvector(),
        opq_matrix,
        descriptor_array,
    )
    file_name, file_bytes = write_pq_quantizer(product_quantizer, WORK_DIR)
    _put_artifact(s3_client, settings.reconstructions_bucket, reconstruction_id, file_name, file_bytes)
    del descriptor_array, file_bytes

    # Encode image descriptors
    image_codes = encode_descriptors(opq_matrix, product_quantizer, descriptors)
    _put_artifact(
        s3_client, settings.reconstructions_bucket, reconstruction_id, *write_features(WORK_DIR, keypoints, image_codes)
    )
    del image_codes

    # Match features
    memory.mark("matching")
    publisher.set_phase(ReconstructionStatus.MATCHING_FEATURES, total=len(pairs))
    matching_t0 = perf_counter()
    match_indices = checkpoints.load_matches(s3_client, settings.reconstructions_bucket, reconstruction_id)
    if match_indices is not None and renumbered:
        match_indices = _renumber_matches(match_indices, renumbered)
    if match_indices is None:
        reused = _renumber_matches(
            _reused_matches(s3_client, settings.reconstructions_bucket, reuse_from, pairs), renumbered
        )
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
        checkpoints.save_matches(s3_client, settings.reconstructions_bucket, reconstruction_id, match_indices)
    print(f"matching_features wall_time={perf_counter() - matching_t0:.2f}s pairs={len(pairs)}")
    # No later stage reads the local descriptors (the map keeps the PQ codes in features.h5).
    del descriptors
    if cuda.is_available():
        cuda.empty_cache()

    # Run COLMAP reconstruction
    sfm_output_path = WORK_DIR / "sfm_output"
    sfm_output_path.mkdir(parents=True, exist_ok=True)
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
        with tarfile.open(archive, mode="r:*") as tar:
            # A capture is uploaded by any signed-in user: the "data" filter refuses absolute paths, "..", links out
            # of the folder and device files (Python 3.13 extracts everything by default), task #162.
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
# either order: indices are swapped for a reversed pair).
def _reused_matches(
    s3_client: Any, bucket: str, base_id: str | None, pairs: list[tuple[str, str]]
) -> dict[tuple[str, str], tuple[Any, Any]]:
    if base_id is None:
        return {}
    base = checkpoints.load_matches(s3_client, bucket, base_id, reuse=True)
    if base is None:
        return {}
    reused: dict[tuple[str, str], tuple[Any, Any]] = {}
    for a, b in pairs:
        if (a, b) in base:
            reused[(a, b)] = base[(a, b)]
        elif (b, a) in base:
            first, second = base[(b, a)]
            reused[(a, b)] = (second, first)
    return reused
