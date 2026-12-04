from __future__ import annotations

import json
from collections.abc import Callable
from os import environ
from time import perf_counter
from typing import Any, cast

from core.axis_convention import AxisConvention, change_basis_unity_from_opencv_pose
from core.camera_config import PinholeCameraConfig
from core.image_preprocess import canonicalize_image, canonicalize_intrinsics, tile_image
from core.lightglue import Descriptors, Keypoints, MatchIndices
from core.localization_metrics import RANSAC_THRESHOLD_DEFAULT, RETRIEVAL_TOP_K_DEFAULT, LocalizationMetrics
from core.model_wrappers import (
    LocalFeatureOutput,
    make_global_descriptor_extractor,
    make_local_feature_extractor,
    make_local_feature_matcher_for_tensors,
)
from core.opq import decode_descriptors
from core.image_preprocess import NumQueryTiles
from core.model_wrappers import RetrievalDim
from core.tensor_types import TT
from core.transform import Float3, Float4, Transform
from PIL import Image as PILImage
from numpy import array, asarray, float32, ndarray, sort, vstack
from pycolmap import AbsolutePoseEstimationOptions, RANSACOptions
from pycolmap import Camera as ColmapCamera
from pycolmap._core import Rigid3d, estimate_and_refine_absolute_pose, set_random_seed  # type: ignore  # noqa: PLC2701 — no public API
from scipy.spatial.transform import Rotation
from torch import Tensor, cuda, inference_mode, manual_seed, topk  # type: ignore

from .build_metrics import build_localization_metrics
from .landmarks import FrameLandmarks, gate_result, unique_inlier_ids
from core.calibration import CalibrationArtifact
from .map import Map
from .pose_gate import PoseGate
from .pose_signals import MapGeometry, map_geometry, pose_signals, second_pose_signals, spread_signals
from .torch_ops import amax, from_numpy, matmul, permute, stack, to, transpose

DEVICE = "cuda" if cuda.is_available() else "cpu"
POSE_GATE = PoseGate.from_environment()
# "1": one log line "pose_signals {json}" for each frame that gets a pose from PnP, accepted or not, with every signal
# of pose_signals.py and the pose. For offline studies of the gate; the second pose costs one more PnP.
LOG_POSE_SIGNALS = environ.get("LOCALIZER_POSE_SIGNALS_LOG", "0") == "1"
_map_geometry: dict[int, MapGeometry] = {}


# Seeded each call so localization_evaluations cache rows keyed on pipeline_version are
# reproducible — fit_calibration treats (reconstruction_id, frame_timestamp, retrieval_top_k,
# ransac_threshold, pipeline_version) as a deterministic cache key. cudnn-deterministic and
# CUBLAS_WORKSPACE_CONFIG are deliberately not enabled: the 10–30% latency cost outweighs
# the residual non-determinism, which is below the discrete inlier-set threshold the fit cares about.
LOCALIZER_RANDOM_SEED = 0

global_descriptor_extractor: Callable[[Tensor], TT[RetrievalDim]]
local_feature_extractor: Callable[[Tensor], LocalFeatureOutput]
local_feature_matcher: Callable[
    [list[tuple[str, str]], Keypoints, Descriptors, dict[str, tuple[int, int]], int],
    MatchIndices,
]


class LocalizationError(ValueError):
    def __init__(self, message: str, landmarks: FrameLandmarks | None = None):
        super().__init__(message)
        self.landmarks = landmarks  # what the frame matched before it failed (task #352); ids empty


def load_models():
    if environ.get("CODEGEN"):
        return

    from neural_networks.models import load_aliked, load_DIR, load_lightglue

    print(f"Using device: {DEVICE}")
    print(f"Pose gate ({'on' if POSE_GATE.active else 'off'}): {POSE_GATE}")

    global global_descriptor_extractor, local_feature_extractor, local_feature_matcher
    global_descriptor_extractor = make_global_descriptor_extractor(load_DIR(DEVICE))
    local_feature_extractor = make_local_feature_extractor(load_aliked(device=DEVICE))
    local_feature_matcher = make_local_feature_matcher_for_tensors(load_lightglue(DEVICE), DEVICE)


@inference_mode()
def localize_image_against_reconstruction(
    map: Map,
    camera: PinholeCameraConfig,
    axis_convention: AxisConvention,
    image_buffer: bytes | PILImage.Image,
    retrieval_top_k: int | None,
    ransac_threshold: float | None,
    pipeline_version: str,
    calibration: CalibrationArtifact,
) -> tuple[Transform, LocalizationMetrics, FrameLandmarks]:

    set_random_seed(LOCALIZER_RANDOM_SEED)
    manual_seed(LOCALIZER_RANDOM_SEED)

    # Per-stage timing instrumentation. CUDA kernels are async, so each GPU-bound stage ends
    # with cuda.synchronize() to attribute its true wall time rather than just kernel-launch.
    timings: dict[str, float] = {}

    def _gpu_sync() -> None:
        if DEVICE == "cuda":
            cuda.synchronize()

    t0 = perf_counter()

    # Extract features from query image
    image = canonicalize_image(image_buffer, camera.orientation)
    timings["canonicalize"] = perf_counter() - t0

    t = perf_counter()
    rgb_tensor = from_numpy(asarray(image, dtype=float32)).permute(2, 0, 1).div(255.0)
    query_keypoints_tensor, query_descriptors_tensor = local_feature_extractor(
        rgb_tensor.unsqueeze(0).to(device=DEVICE)
    )
    _gpu_sync()
    timings["aliked"] = perf_counter() - t

    t = perf_counter()
    descriptor_per_query_tile: list[TT[RetrievalDim]] = []
    for tile in tile_image(image):
        tile_tensor = from_numpy(asarray(tile, dtype=float32)).permute(2, 0, 1).div(255.0)
        descriptor_per_query_tile.append(global_descriptor_extractor(tile_tensor.unsqueeze(0).to(device=DEVICE)))
    query_tile_descriptors: TT[NumQueryTiles, RetrievalDim] = stack(descriptor_per_query_tile, dim=0)
    _gpu_sync()
    timings["dir_tiles"] = perf_counter() - t

    t = perf_counter()
    # Per-database-image similarity is the max over all (query_tile, database_tile) pairs for that image.
    database_descriptors = to(from_numpy(map.tile_descriptors), DEVICE)
    similarity_pairs = permute(matmul(query_tile_descriptors, transpose(database_descriptors, 1, 2)), (1, 0, 2))
    per_image_similarity = amax(similarity_pairs, dim=(0, 2))
    top_k = retrieval_top_k if retrieval_top_k is not None else RETRIEVAL_TOP_K_DEFAULT
    top_k_image_indices: list[int] = topk(per_image_similarity, top_k).indices.cpu().tolist()  # type: ignore
    matched_image_ids = [map.ordered_image_ids[i] for i in top_k_image_indices]
    timings["retrieval"] = perf_counter() - t

    t = perf_counter()
    # Decode descriptors of matched database images
    descriptors = decode_descriptors(
        map.opq_matrix, map.product_quantizer, {image_id: map.pq_codes[image_id] for image_id in matched_image_ids}
    )

    # Prepare database image data for matching
    keypoints = Keypoints({
        str(image_id): from_numpy(map.keypoints[image_id]).to(DEVICE) for image_id in matched_image_ids
    })
    descriptors = Descriptors({
        str(image_id): from_numpy(descriptors[image_id]).to(DEVICE) for image_id in matched_image_ids
    })
    sizes = {str(image_id): map.image_sizes[str(image_id)] for image_id in matched_image_ids}

    # Prepare query image data for matching
    keypoints["query"] = query_keypoints_tensor.to(DEVICE)
    descriptors["query"] = query_descriptors_tensor.to(DEVICE)
    sizes["query"] = (image.height, image.width)
    _gpu_sync()
    timings["matching_setup"] = perf_counter() - t

    t = perf_counter()
    # Match features between query and database images
    pairs = [(str(image_id), "query") for image_id in matched_image_ids]

    match_indices = match_with_oom_retry(pairs, keypoints, descriptors, sizes, len(pairs))
    _gpu_sync()
    timings["matching"] = perf_counter() - t

    # Count raw LightGlue matches before 3D filtering
    num_matches = sum(match_indices[key][0].shape[0] for key in match_indices)

    # Collect 2D-3D correspondences
    query_keypoint_indices: list[int] = []
    point3d_indices: list[int] = []
    source_images: list[int] = []
    for source_image, image_id in enumerate(matched_image_ids):
        for database_image_keypoint_index, query_image_keypoint_index in zip(*match_indices[(str(image_id), "query")]):
            point2D = map.images[image_id].points2D[int(database_image_keypoint_index)]  # noqa: N806 — pycolmap CV notation

            if not point2D.has_point3D():
                continue

            query_keypoint_indices.append(int(query_image_keypoint_index))
            point3d_indices.append(int(point2D.point3D_id))
            source_images.append(source_image)

    # The frame's landmark record (task #352, landmarks.py); completed below, ids only for an accepted pose.
    landmarks = FrameLandmarks(
        inlier_point3d_ids=[],
        n_matches=num_matches,
        n_correspondences=len(point3d_indices),
        n_inliers=0,
        confidence=None,
        pose_gate="not_run",
        pose_accepted=False,
    )

    # Verify we have enough correspondences
    if not query_keypoint_indices:
        raise LocalizationError("No matching keypoints found", landmarks)

    # Create COLMAP camera model
    width, height, *params = canonicalize_intrinsics(camera)
    pycolmap_camera = ColmapCamera(width=width, height=height, model="PINHOLE", params=params)

    # Set estimation options
    ransac_options = RANSACOptions()
    ransac_options.max_error = ransac_threshold if ransac_threshold is not None else RANSAC_THRESHOLD_DEFAULT
    estimation_options = AbsolutePoseEstimationOptions()
    estimation_options.ransac = ransac_options

    # Estimate pose
    t = perf_counter()
    points2D = keypoints["query"][query_keypoint_indices].cpu().numpy()  # noqa: N806 — pycolmap CV notation
    points3D = vstack([map.points3D[i].xyz for i in point3d_indices])  # noqa: N806 — pycolmap CV notation
    pnp_result = cast(
        dict[str, Any] | None,
        estimate_and_refine_absolute_pose(
            points2D, points3D, pycolmap_camera, estimation_options, return_covariance=True
        ),
    )
    timings["pnp"] = perf_counter() - t

    # Check if pose estimation was successful
    if pnp_result is None:
        raise LocalizationError("Pose estimation failed", landmarks)

    # Change basis if needed
    cam_from_world = cast(Rigid3d, pnp_result["cam_from_world"])
    translation = cam_from_world.translation
    rotation = cam_from_world.rotation.matrix()
    if axis_convention == AxisConvention.UNITY:
        translation, rotation = change_basis_unity_from_opencv_pose(translation, rotation)
    rotation = Rotation.from_matrix(rotation).as_quat()

    # Build final transform
    transform = Transform(
        translation=Float3(x=translation[0], y=translation[1], z=translation[2]),
        rotation=Float4(x=rotation[0], y=rotation[1], z=rotation[2], w=rotation[3]),
    )

    # Build metrics
    metrics = build_localization_metrics(
        pnp_result,
        points2D,
        points3D,
        pycolmap_camera,
        num_matches,
        width,
        height,
        pipeline_version,
        calibration,
        map,
    )

    landmarks.n_inliers = metrics.num_inliers
    landmarks.confidence = float(metrics.confidence_loose)
    rotation_cam_from_world = asarray(cam_from_world.rotation.matrix())
    translation_cam_from_world = asarray(cam_from_world.translation)
    retrieved_centres = vstack([map.images[image_id].projection_center() for image_id in matched_image_ids])
    inlier_mask = asarray(pnp_result["inlier_mask"], dtype=bool).reshape(-1)

    def second_pose(remaining_points2d: ndarray, remaining_points3d: ndarray):
        return _second_pose(remaining_points2d, remaining_points3d, pycolmap_camera, estimation_options)

    if LOG_POSE_SIGNALS:
        signals = pose_signals(
            points2d=points2D,
            points3d=points3D,
            point_ids=asarray(point3d_indices),
            source_images=asarray(source_images),
            inlier_mask=inlier_mask,
            rotation=rotation_cam_from_world,
            translation=translation_cam_from_world,
            width=width,
            height=height,
            retrieved_centres=retrieved_centres,
            similarity=sort(per_image_similarity.cpu().numpy())[::-1],
            geometry=_geometry_of(map),
            second_pose=second_pose,
        )
        print(
            "pose_signals "
            + json.dumps({
                "n_matches": num_matches,
                "n_correspondences": metrics.num_correspondences,
                "n_inliers": metrics.num_inliers,
                "inlier_ratio": metrics.inlier_ratio,
                "reprojection_px": metrics.reprojection_error_median,
                "coverage": metrics.inlier_coverage,
                "confidence": float(metrics.confidence_loose),
                **signals.values,
                "centre": (-rotation_cam_from_world.T @ translation_cam_from_world).tolist(),
                "quat_xyzw": Rotation.from_matrix(rotation_cam_from_world).as_quat().tolist(),
            })
        )
    # "not >=": a confidence that is not a number does not pass (a NaN reprojection error gave a NaN confidence,
    # and "NaN < min" is false: a pose of 13 inliers was accepted; task #468).
    if not (metrics.confidence_loose >= calibration.loose_min and metrics.confidence_tight >= calibration.tight_min):
        raise LocalizationError(
            f"Confidence below gate: "
            f"loose={metrics.confidence_loose:.3f} (min {calibration.loose_min}), "
            f"tight={metrics.confidence_tight:.3f} (min {calibration.tight_min})",
            landmarks,
        )

    # Plausibility gate (LOCALIZER_POSE_GATE, pose_gate.py; off when unset): refuses a confident pose whose inliers
    # cover a small part of the image, or that lies far from every retrieved image with a low inlier ratio, the
    # marks of a place mistaken for another (task #160); and a pose whose image fits a second place (task #468).
    # The second pose costs one more PnP, so it is estimated only for a pose that passes the other rules.
    refusals: list[str] = []
    if POSE_GATE.active:
        t = perf_counter()
        refusals = POSE_GATE.refusals(
            num_inliers=metrics.num_inliers,
            num_correspondences=metrics.num_correspondences,
            coverage=metrics.inlier_coverage,
            camera_centre=-rotation_cam_from_world.T @ translation_cam_from_world,
            retrieved_centres=retrieved_centres,
            grid_cells=spread_signals(points2D[inlier_mask], width, height)["grid_cells"],
        )
        if not refusals and POSE_GATE.needs_second_pose:
            second = second_pose_signals(
                points2D, points3D, inlier_mask, rotation_cam_from_world, translation_cam_from_world, second_pose
            )
            refusals = POSE_GATE.second_pose_refusals(second["second_ratio"], second["second_distance_m"])
        timings["gate"] = perf_counter() - t
    landmarks.pose_gate = gate_result(POSE_GATE, refusals)
    if refusals:
        raise LocalizationError(
            f"Pose not plausible ({metrics.num_inliers} inliers): " + "; ".join(refusals), landmarks
        )
    landmarks.pose_accepted = True
    landmarks.inlier_point3d_ids = unique_inlier_ids(point3d_indices, pnp_result["inlier_mask"])

    timings["total"] = perf_counter() - t0
    print("localize timings(ms): " + " ".join(f"{k}={v * 1000:.0f}" for k, v in timings.items()))

    # Success
    print(transform.model_dump_json(indent=2))
    print(metrics.model_dump_json(indent=2))
    return transform, metrics, landmarks


def match_with_oom_retry(pairs, keypoints, descriptors, sizes, batch_size: int, matcher=None):
    """LightGlue matching; on CUDA out of memory, the cached GPU memory is freed and the pairs are matched again in
    smaller batches (a quarter each time, down to 1) instead of failing the request with 500 (task #445: in the
    12-04/12-05 offline tests two single frames failed on a 2.24 GiB block for all their pairs in one batch while the
    process's other requests held GPU memory). The answer is the same pairs' matches; only the batching differs."""
    import torch

    match = matcher or local_feature_matcher
    while True:
        try:
            return match(pairs, keypoints, descriptors, sizes, batch_size)
        except torch.OutOfMemoryError:
            if batch_size <= 1:
                raise
            torch.cuda.empty_cache()
            batch_size = max(1, batch_size // 4)
            print(f"localize: CUDA out of memory while matching {len(pairs)} pairs; again in batches of {batch_size}")


def _geometry_of(map: Map) -> MapGeometry:
    key = id(map)
    if key not in _map_geometry:
        images = [map.images[i] for i in map.ordered_image_ids]
        poses = [im.cam_from_world() if callable(im.cam_from_world) else im.cam_from_world for im in images]
        _map_geometry[key] = map_geometry(
            array([asarray(p.rotation.matrix()) for p in poses]), array([im.projection_center() for im in images])
        )
    return _map_geometry[key]


def forget_map_geometry(key: int) -> None:
    _map_geometry.pop(key, None)


def _second_pose(
    points2d: ndarray, points3d: ndarray, camera: ColmapCamera, options: AbsolutePoseEstimationOptions
) -> tuple[ndarray, ndarray, ndarray] | None:
    result = cast(dict[str, Any] | None, estimate_and_refine_absolute_pose(points2d, points3d, camera, options))
    if result is None:
        return None
    pose = cast(Rigid3d, result["cam_from_world"])
    return asarray(pose.rotation.matrix()), asarray(pose.translation), asarray(result["inlier_mask"], dtype=bool)
