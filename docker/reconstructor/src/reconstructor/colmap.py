from __future__ import annotations

import json
import os
from dataclasses import dataclass
from concurrent.futures import ThreadPoolExecutor, as_completed
from pathlib import Path
from shutil import rmtree
from typing import Any, Callable, Iterator, ValuesView, cast

from placeframe_api_client import ReconstructionStatus

from numpy import (
    arccos,
    array,
    asarray,
    clip,
    cross,
    degrees,
    median,
    concatenate,
    diag,
    empty,
    eye,
    float32,
    float64,
    full,
    intp,
    ones,
    percentile,
    savez_compressed,
    sign,
    stack,
    uint8,
    uint32,
    zeros,
)
from numpy.linalg import det, norm, svd
from numpy.typing import NDArray  # noqa: TID251 — Phase T piece 3 follow-up migration
from pycolmap import Camera as ColmapCamera
from pycolmap import Database, Frame, Point3D, PosePrior, PosePriorCoordinateSystem, Reconstruction, Rigid3d, Rotation3d, Sim3d
from pycolmap import Image as pycolmapImage
from pycolmap._core import apply_rig_config, estimate_two_view_geometry, incremental_mapping  # noqa: PLC2701 — no public API
from scipy.spatial.transform import Rotation

from .metrics_builder import MetricsBuilder
from .options_builder import OptionsBuilder
from .memory_log import release_memory
from .merge_new import MERGE_NEW, MergeRequest, merge_new_mapping
from . import pose_prior_rule
from .prior_mapper import prior_pose_mapping
from .progress_publisher import ReconstructionPublisher
from .rig import Rig, Transform

COLMAP_DB_FILE = "database.db"
COLMAP_SFM_DIRECTORY = "sfm_model"
# Optional per-host mapper settings, read at the start of every job so they can change between jobs:
#   {"mode": "incremental" | "prior_poses" | "auto", "incremental_completion": false, "reanchor_dropped": false,
#    "ba_use_gpu": false (needs a CUDA-enabled pycolmap),
#    "ba_global_frames_ratio": 1.1, "ba_global_points_ratio": 1.1, "ba_global_max_num_iterations": 50,
#    "gravity_align": false, "num_threads": -1, "placement": "first_frame" | "all_frames",
#    "round_refinements": null (prior_poses: the point-only bundle adjustments after each round's triangulation;
#    null keeps COLMAP's ba_global_max_refinements)}
# prior_poses starts every frame at its capture pose and refines with pose-prior bundle adjustment instead of
# growing the map frame by frame; the ba_* values thin out the incremental mapper's global bundle adjustments.
MAPPER_CONFIG_PATH = Path(os.environ.get("RECONSTRUCTOR_MAPPER_CONFIG", "/etc/placeframe/mapper.json"))
# gravity_align: after the anchor alignment, rotate the map (about its origin, yaw kept) so that the robust mean
# camera-down vector of the registered frames is map +y (map up is -y, as location.json's map_up_axis says).
# Only for rigs whose reference camera is levelled by an IMU (Insta360 equirect views): there each camera's y axis is
# gravity, with an error of a few degrees per frame. Without it the map frame is the anchor frame's pose, and that one
# frame's levelling error tilts the whole map (3.1 deg on Fairhills, 8.1 deg on the lake house).
# A capture whose cameras are not level (median tilt from the mean above this) is left as it is.
GRAVITY_ALIGN_MAX_MEDIAN_TILT_DEG = 15.0
# Placement of the map in the capture frame (SPEC decisions D1 and D3). "first_frame" (D1): the first registered frame
# is pinned to its prior. "all_frames" (D3, task #293): a robust similarity fit to the priors of all registered frames,
# for the tiles of a map group. A tile capture carries tile.json (fleet/tiler.py), and that selects all_frames; the
# mapper config key "placement" sets it for every build of a host (tests).
PLACEMENT_FIRST_FRAME = "first_frame"
PLACEMENT_ALL_FRAMES = "all_frames"
PLACEMENT_FIXED = "fixed"  # merge only the new recording (task #269): the base map's frame, no transform
TILE_FILE = "tile.json"
# The host mode "auto" takes the pose prior rule's mapper (pose_prior_rule.py, task #747; user decision 2026-12-08):
# prior_poses for every capture with 6-DoF or OpenVIO poses, whatever the sigma; incremental only without poses. Above
# 4,000 images COLMAP's incremental global bundle adjustment leaves the GPU solver (1.5-2.2 h each on the CPU; 17.8 h
# mapper for the 7,686 images of d4ad4d3b3c94, 54 min with prior_poses), while the prior-pose adjustment keeps the GPU
# solver up to GPU_SPARSE_SOLVER_MAX_IMAGES. A capture's mapper_request.json (task #446) is only logged now. The host
# modes "incremental" and "prior_poses" (tests) do not use the rule.
MAPPER_REQUEST_FILE = "mapper_request.json"
REQUESTABLE_MODES = ("prior_poses", "incremental")
# The fit: frames with a residual above max(PRIOR_FIT_MIN_THRESHOLD_M, PRIOR_FIT_MEDIAN_FACTOR x median) are left out
# and the fit is made again (3 rounds). Each frame's orientation adds 3 points at PRIOR_FIT_LEVER_M along its axes with
# weight PRIOR_FIT_ROTATION_WEIGHT: the positions alone do not fix the roll about a straight walk.
PRIOR_FIT_MIN_THRESHOLD_M = 0.10
PRIOR_FIT_MEDIAN_FACTOR = 5.0
PRIOR_FIT_LEVER_M = 1.0
PRIOR_FIT_ROTATION_WEIGHT = 0.05
MAPPER_BUNDLE_ADJUSTMENT_KEYS = (
    "ba_global_frames_ratio",
    "ba_global_points_ratio",
    "ba_global_max_num_iterations",
    "ba_use_gpu",
    # Threads of COLMAP's triangulation and bundle adjustment (-1: one per visible CPU). A rented container can see
    # 128 CPUs with a quota of 32: 128 threads made the mapper's own memory 1.75 x as large (task #291).
    "num_threads",
)
# Geometric verification runs this many pairs at a time (task #291): with all pairs submitted at once, every pair's
# match array and TwoViewGeometry stayed in memory until the last pair ended (a second copy of all matches).
VERIFY_CHUNK_PAIRS = 4096


def run_colmap_reconstruction(
    root_path: Path,
    output_path: Path,
    images_path: Path,
    options: OptionsBuilder,
    metrics: MetricsBuilder,
    rigs: dict[str, Rig],
    keypoints: dict[str, Any],
    pairs: list[tuple[str, str]],
    match_indices: dict[tuple[str, str], tuple[NDArray[intp], NDArray[intp]]],
    publisher: ReconstructionPublisher,
    stage: Callable[[str], None] = lambda _: None,
    merge: tuple[MergeRequest, Path] | None = None,
):
    # match_indices and keypoints are emptied after the geometric verification: the database holds them for the mapper,
    # and the caller does not use them after this call (task #291).
    # merge (task #269): (the request, the folder of the base map's model). rigs hold only the working set (the new
    # rigs and the ring frames); the result is the base map with the new frames added, in the map frame.
    stage("database")
    colmap_db_path = root_path / COLMAP_DB_FILE
    if colmap_db_path.exists():
        colmap_db_path.unlink()

    colmap_sfm_directory = root_path / COLMAP_SFM_DIRECTORY
    if colmap_sfm_directory.exists():
        rmtree(colmap_sfm_directory)

    colmap_sfm_directory.mkdir(parents=True)

    # The pose prior rule (pose_prior_rule.py, task #747): every capture with 6-DoF or OpenVIO poses has a prior. A
    # request without prior options (the phone app) gets the rule's prior and sigma; the client's own values stay.
    prior = pose_prior_decision(options, images_path, len(rigs))
    if prior.use_prior_position and (
        options.options.use_prior_position is None or options.options.pose_prior_position_sigma_m is None
    ):
        options.options = options.options.model_copy(
            update={"use_prior_position": True, "pose_prior_position_sigma_m": prior.sigma_m}
        )
    print(f"[mapper] pose prior: {prior.reason}")
    position_covariance = (options.pose_prior_position_sigma_m() ** 2) * eye(3, dtype=float64)

    # Create COLMAP database
    database = Database.open(str(colmap_db_path))
    # Write cameras, images, keypoints, and pose priors to database
    colmap_image_ids: dict[str, int] = {}
    image_cameras: dict[str, ColmapCamera] = {}
    for rig_id, rig in rigs.items():
        for camera_id, camera in rig.cameras.items():
            colmap_camera_id = database.write_camera(camera[1])

            for frame_id, transform in rig.frame_poses.items():
                image_name = f"{rig_id}/{camera_id}/{frame_id}.jpg"

                colmap_image_ids[image_name] = database.write_image(
                    pycolmapImage(name=image_name, camera_id=colmap_camera_id)
                )
                image_cameras[image_name] = camera[1]
                database.write_keypoints(colmap_image_ids[image_name], keypoints[image_name])

                # Only write pose prior for images from reference sensors (all others are implied by rig)
                if camera[0].ref_sensor:
                    database.write_pose_prior(
                        colmap_image_ids[image_name],
                        PosePrior(
                            position=transform.translation.reshape(3, 1),
                            position_covariance=position_covariance,
                            coordinate_system=PosePriorCoordinateSystem.CARTESIAN,
                        ),
                    )

    # Apply rig configuration to database (must be done after writing cameras and images)
    apply_rig_config([rig.colmap_rig_config for rig in rigs.values()], database)

    # Write matches to database
    for a, b in pairs:
        (image_a_indices, image_b_indices) = match_indices[(a, b)]
        database.write_matches(
            colmap_image_ids[a],
            colmap_image_ids[b],
            stack((image_a_indices, image_b_indices), axis=1).astype(uint32, copy=False),
        )

    # Per-pair so each completion ticks progress; sqlite writes stay on the main thread.
    stage("verification")
    publisher.set_phase(ReconstructionStatus.VERIFYING_GEOMETRY, len(pairs))
    verification_options = options.two_view_geometry_options()
    completed = 0
    with ThreadPoolExecutor() as pool:
        for chunk in _chunks(pairs, VERIFY_CHUNK_PAIRS):
            future_to_pair = {
                pool.submit(
                    estimate_two_view_geometry,
                    image_cameras[a],
                    keypoints[a],
                    image_cameras[b],
                    keypoints[b],
                    stack(match_indices.pop((a, b)), axis=1).astype(uint32, copy=False),
                    verification_options,
                ): (a, b)
                for a, b in chunk
            }
            for future in as_completed(future_to_pair):
                a, b = future_to_pair[future]
                database.write_two_view_geometry(colmap_image_ids[a], colmap_image_ids[b], future.result())
                completed += 1
                publisher.on_progress(completed)
            del future_to_pair
    match_indices.clear()
    keypoints.clear()

    # Close database
    database.close()

    # Compute and store verified matches metrics
    metrics.build_verified_matches_metrics(colmap_db_path, pairs)

    progress = _IncrementalMappingProgress(publisher)
    # The verification's matches and threads are gone: give their free heap pages back before the mapper (task #484).
    release_memory("mapper_start")

    # Phase total is the candidate frame count — an upper bound, since COLMAP may drop frames that fail to register
    # or get filtered after bundle adjustment. COLMAP registers a rig's frame (all its cameras) at a time: the counter
    # counts frames, so a 6-camera rig with the image count as total stopped at 1/6 (task #747).
    stage("mapper")
    frames_total = sum(len(rig.frame_poses) for rig in rigs.values())
    publisher.set_phase(ReconstructionStatus.RECONSTRUCTING, frames_total)
    mapper_config = _mapper_config()
    pipeline_options = options.incremental_pipeline_options()
    for key in MAPPER_BUNDLE_ADJUSTMENT_KEYS:
        if key in mapper_config:
            setattr(pipeline_options, key, mapper_config[key])
    mode = MERGE_NEW if merge is not None else mapper_config.get("mode", "incremental")
    if mode == "auto":
        requested = _requested_mode(images_path)
        mode = auto_mode(prior)
        if requested is not None:
            print(f"[mapper] the capture asks for {requested} ({MAPPER_REQUEST_FILE}); the pose prior rule gives {mode}")
        if mode == "incremental":
            print("[mapper] NO POSE PRIOR: the capture has no 6-DoF poses and no IMU poses; incremental mapper (#747)")
    print(f"[mapper] mode={mode} config={mapper_config}")
    if merge is not None:
        request, base_model_path = merge
        base = Reconstruction(str(base_model_path))
        print(f"[mapper] base map {request.base_id}: {base.num_reg_frames()} frames, {base.num_reg_images()} images, "
              f"{base.num_points3D()} points")
        reconstructions = merge_new_mapping(
            colmap_db_path,
            images_path,
            colmap_sfm_directory,
            base,
            request.new_rigs,
            {
                f"{rig_id}/{frame_id}": (transform.rotation, transform.translation)
                for rig_id, rig in rigs.items()
                if rig_id in request.new_rigs
                for frame_id, transform in rig.frame_poses.items()
            },
            pipeline_options,
            options.pose_prior_position_sigma_m(),
            progress=lambda share: publisher.on_progress(int(share * frames_total)),
            stage=stage,
        )
        # The result's ids are the map's, not the database's.
        colmap_image_ids = {image.name: image_id for image_id, image in reconstructions[0].images.items()}
    elif mode == "prior_poses":
        reconstructions = prior_pose_mapping(
            colmap_db_path,
            images_path,
            colmap_sfm_directory,
            {
                f"{rig_id}/{frame_id}": (transform.rotation, transform.translation)
                for rig_id, rig in rigs.items()
                for frame_id, transform in rig.frame_poses.items()
            },
            pipeline_options,
            options.pose_prior_position_sigma_m(),
            incremental_completion=bool(mapper_config.get("incremental_completion", False)),
            reanchor_dropped=bool(mapper_config.get("reanchor_dropped", False)),
            round_refinements=(
                int(mapper_config["round_refinements"]) if mapper_config.get("round_refinements") is not None else None
            ),
            progress=lambda share: publisher.on_progress(int(share * frames_total)),
            stage=stage,
        )
    else:
        reconstructions = incremental_mapping(
            database_path=str(colmap_db_path),
            image_path=str(images_path),
            output_path=str(colmap_sfm_directory),
            options=pipeline_options,
            initial_image_pair_callback=progress.on_initial_image_pair,
            next_image_callback=progress.on_next_image,
        )

    stage("export")
    # Check that at least one reconstruction was created
    if len(reconstructions) == 0:
        return None

    # Choose the reconstruction with the most registered images
    # TODO: Write information to metrics about this for visibility
    best_reconstruction = reconstructions[
        max(range(len(reconstructions)), key=lambda i: reconstructions[i].num_reg_images())
    ]

    metrics.build_reconstruction_metrics(best_reconstruction)

    placement = PLACEMENT_FIXED if merge is not None else _placement(images_path, mapper_config)
    if placement == PLACEMENT_FIXED:
        # Task #269: the map's frame; the new frames were solved in it.
        print("[mapper] placement=fixed: the base map's frame")
    elif placement == PLACEMENT_ALL_FRAMES:
        # A tile of a map group (task #293, SPEC decision D3): a similarity fit to the priors of all registered frames.
        # Neighbour tiles then agree at their shared frames; the single anchor put them 0.1-0.6 m apart (#110).
        fit = prior_similarity(*_prior_correspondences(rigs, colmap_image_ids, best_reconstruction))
        best_reconstruction.transform(Sim3d(fit.scale, Rotation3d(fit.rotation), fit.translation))
        print(f"[mapper] placement=all_frames: {fit.inliers}/{fit.frames} frames, scale {fit.scale:.5f}, "
              f"residual rms {fit.rms_m:.3f} m, p90 {fit.p90_m:.3f} m")
    else:
        # Use the first frame that is registered in the best reconstruction to determine the similarity transform
        anchor = next(_registered_frames(rigs, colmap_image_ids, best_reconstruction), None)
        if anchor is None:
            raise RuntimeError("Could not find anchor frame in best reconstruction")
        anchor_frame_prior_pose, anchor_rig_from_world_transform = anchor

        # Transform the reconstruction to align with the rig coordinate system
        best_reconstruction.transform(
            Sim3d(
                concatenate(
                    [
                        anchor_frame_prior_pose.rotation @ anchor_rig_from_world_transform.rotation.matrix(),
                        anchor_frame_prior_pose.rotation @ anchor_rig_from_world_transform.translation.reshape(3, 1)
                        + anchor_frame_prior_pose.translation.reshape(3, 1),
                    ],
                    axis=1,
                )
            )
        )

    # The all-frames fit already uses the priors' vertical; a rotation about the map origin would move the tile's far
    # side away from its neighbours.
    if mapper_config.get("gravity_align", False) and placement == PLACEMENT_FIRST_FRAME:
        _gravity_align(best_reconstruction)

    # Rigid Umeyama best-fit of map centers to truth — fit not applied; only the residual is
    # kept as the VIO-quality signal that filters unreliable captures from the calibration corpus.
    truth_centers_list: list[NDArray[float64]] = []
    map_centers_list: list[NDArray[float64]] = []
    for transform, rig_from_world in _registered_frames(rigs, colmap_image_ids, best_reconstruction):
        truth_centers_list.append(transform.translation.astype(float64))
        map_centers_list.append(-rig_from_world.rotation.matrix().T @ rig_from_world.translation)

    if len(truth_centers_list) < 3:
        raise RuntimeError(f"Need ≥3 registered frames for alignment diagnostic (got {len(truth_centers_list)})")

    truth_centers = asarray(truth_centers_list, dtype=float64)
    map_centers = asarray(map_centers_list, dtype=float64)
    truth_mean, map_mean = truth_centers.mean(axis=0), map_centers.mean(axis=0)
    u, _, vt = svd((map_centers - map_mean).T @ (truth_centers - truth_mean))
    fit_rotation = vt.T @ diag([1.0, 1.0, sign(det(vt.T @ u.T))]) @ u.T
    fit_translation = truth_mean - fit_rotation @ map_mean
    residuals = norm((fit_rotation @ map_centers.T).T + fit_translation - truth_centers, axis=1)
    metrics.metrics.truth_alignment_rms_residual_m = float((residuals**2).mean() ** 0.5)
    metrics.metrics.truth_alignment_max_residual_m = float(residuals.max())

    # Write the best reconstruction to disk in COLMAP format
    best_reconstruction.write_text(str(output_path))

    # Write point cloud to disk in NPZ format
    point_cloud_point_count = len(best_reconstruction.points3D)
    point_cloud_positions = empty((point_cloud_point_count, 3), dtype=float32)
    point_cloud_colors = empty((point_cloud_point_count, 3), dtype=uint8)

    for point_cloud_point_index, point_cloud_point in enumerate(
        cast(ValuesView[Point3D], best_reconstruction.points3D.values())  # type: ignore
    ):
        point_cloud_positions[point_cloud_point_index] = point_cloud_point.xyz
        point_cloud_colors[point_cloud_point_index] = point_cloud_point.color

    point_cloud_npz_file_path = output_path / "points3D.npz"
    savez_compressed(str(point_cloud_npz_file_path), positions=point_cloud_positions, colors=point_cloud_colors)

    # Write frame poses to disk in NPZ format
    frame_count = len(best_reconstruction.frames)
    frame_positions = empty((frame_count, 3), dtype=float32)
    frame_orientations = empty((frame_count, 4), dtype=float32)

    # Frames are written in capture order (rig, then timestamp) rather than registration order, so
    # consumers that connect consecutive frame positions draw the capture trajectory.
    frame_names: dict[int, str] = {}
    for image in best_reconstruction.images.values():
        frame_names[image.frame_id] = min(frame_names.get(image.frame_id, image.name), image.name)
    frames_in_capture_order = sorted(
        cast(ValuesView[Frame], best_reconstruction.frames.values()),  # type: ignore
        key=lambda frame: _capture_order_key(frame_names.get(frame.frame_id, "")),
    )
    for frame_index, frame in enumerate(frames_in_capture_order):
        # Convert from rig_from_world to world_from_rig
        rig_from_world = cast(Rigid3d, frame.rig_from_world)
        world_from_rig_rotation_matrix = rig_from_world.rotation.matrix().T
        world_from_rig_translation = -world_from_rig_rotation_matrix @ rig_from_world.translation

        frame_positions[frame_index] = world_from_rig_translation
        frame_orientations[frame_index] = Rotation.from_matrix(world_from_rig_rotation_matrix).as_quat()

    frame_poses_npz_file_path = output_path / "frame_poses.npz"
    savez_compressed(str(frame_poses_npz_file_path), positions=frame_positions, orientations=frame_orientations)

    return best_reconstruction


def _chunks(items: list[Any], size: int) -> Iterator[list[Any]]:
    for start in range(0, len(items), size):
        yield items[start : start + size]


def gravity_alignment(camera_down: NDArray[float64]) -> tuple[NDArray[float64], float, float] | None:
    # camera_down: (N, 3) unit y axes of the reference cameras in the world frame. Returns the rotation that takes the
    # robust mean to +y (smallest rotation, so yaw stays), the tilt it removes and the median per-frame tilt, in degrees.
    # Cauchy-weighted mean: frames far off the mean (bad levelling, operator swings) count less.
    gravity = camera_down.mean(axis=0)
    gravity /= norm(gravity)
    for _ in range(10):
        tilt = degrees(arccos(clip(camera_down @ gravity, -1.0, 1.0)))
        scale = max(float(median(tilt)), 0.5)
        weights = 1.0 / (1.0 + (tilt / (2.0 * scale)) ** 2)
        gravity = (weights[:, None] * camera_down).sum(axis=0)
        gravity /= norm(gravity)
    median_tilt = float(median(degrees(arccos(clip(camera_down @ gravity, -1.0, 1.0)))))
    if median_tilt > GRAVITY_ALIGN_MAX_MEDIAN_TILT_DEG:
        return None
    target = array([0.0, 1.0, 0.0])
    axis = cross(gravity, target)
    sine, cosine = float(norm(axis)), float(gravity @ target)
    skew = array([[0.0, -axis[2], axis[1]], [axis[2], 0.0, -axis[0]], [-axis[1], axis[0], 0.0]])
    rotation = eye(3) + skew + (skew @ skew) * ((1.0 - cosine) / sine**2 if sine > 1e-12 else 0.0)
    return rotation, float(degrees(arccos(clip(cosine, -1.0, 1.0)))), median_tilt


def _gravity_align(reconstruction: Reconstruction) -> None:
    camera_down = asarray(
        [cast(Rigid3d, frame.rig_from_world).rotation.matrix()[1] for frame in reconstruction.frames.values()
         if frame.has_pose],
        dtype=float64,
    )
    if len(camera_down) < 3:
        print("[mapper] gravity_align: fewer than 3 posed frames, map not rotated")
        return
    result = gravity_alignment(camera_down)
    if result is None:
        print("[mapper] gravity_align: cameras are not level (median tilt above "
              f"{GRAVITY_ALIGN_MAX_MEDIAN_TILT_DEG} deg), map not rotated")
        return
    rotation, removed_deg, median_tilt_deg = result
    reconstruction.transform(Sim3d(concatenate([rotation, zeros((3, 1))], axis=1)))
    print(f"[mapper] gravity_align: rotated the map by {removed_deg:.2f} deg ({len(camera_down)} frames, "
          f"median frame tilt {median_tilt_deg:.2f} deg)")


@dataclass
class PriorFit:
    scale: float
    rotation: NDArray[float64]  # world_from_map
    translation: NDArray[float64]
    frames: int
    inliers: int
    rms_m: float  # residuals of the inlier frame positions
    p90_m: float


def _weighted_similarity(
    source: NDArray[float64], target: NDArray[float64], weights: NDArray[float64]
) -> tuple[float, NDArray[float64], NDArray[float64]]:
    # Umeyama: the scale, rotation and translation that take source to target with the least weighted squared error.
    w = weights / weights.sum()
    source_mean, target_mean = w @ source, w @ target
    source_c, target_c = source - source_mean, target - target_mean
    u, singular, vt = svd((target_c * w[:, None]).T @ source_c)
    d = array([1.0, 1.0, sign(det(u @ vt))])
    rotation = u @ diag(d) @ vt
    scale = float((singular * d).sum() / (w @ (source_c**2).sum(axis=1)))
    return scale, rotation, target_mean - scale * rotation @ source_mean


def prior_similarity(
    prior_centres: NDArray[float64],
    prior_rotations: NDArray[float64],
    map_centres: NDArray[float64],
    map_rotations: NDArray[float64],
) -> PriorFit:
    # world_from_map from all frames: prior_* are world_from_rig (N x 3, N x 3 x 3), map_* are map_from_rig.
    # Positions decide; each frame's axes add 3 points of small weight, so a straight walk keeps a defined roll.
    n = len(prior_centres)
    if n < 3:
        raise RuntimeError(f"Need >=3 registered frames for the all-frames placement (got {n})")
    keep = ones(n, dtype=bool)
    # The lever in map units needs the scale: first from the positions alone (a straight walk fixes it too).
    scale = _weighted_similarity(map_centres, prior_centres, ones(n))[0]
    for _ in range(4):
        lever = PRIOR_FIT_LEVER_M / scale
        source = concatenate([map_centres[keep]] + [map_centres[keep] + lever * map_rotations[keep][:, :, k]
                                                    for k in range(3)])
        target = concatenate([prior_centres[keep]] + [prior_centres[keep] + PRIOR_FIT_LEVER_M
                                                      * prior_rotations[keep][:, :, k] for k in range(3)])
        weights = concatenate([ones(int(keep.sum()))] + [full(int(keep.sum()), PRIOR_FIT_ROTATION_WEIGHT)] * 3)
        scale, rotation, translation = _weighted_similarity(source, target, weights)
        residuals = norm(scale * map_centres @ rotation.T + translation - prior_centres, axis=1)
        threshold = max(PRIOR_FIT_MIN_THRESHOLD_M, PRIOR_FIT_MEDIAN_FACTOR * float(median(residuals)))
        fitted = keep
        keep = residuals <= threshold
        if keep.sum() < 3 or (keep == fitted).all():
            break
    inlier = residuals[fitted]
    return PriorFit(scale, rotation, translation, n, int(fitted.sum()), float((inlier**2).mean() ** 0.5),
                    float(percentile(inlier, 90)))


def _prior_correspondences(
    rigs: dict[str, Rig], colmap_image_ids: dict[str, int], reconstruction: Reconstruction
) -> tuple[NDArray[float64], NDArray[float64], NDArray[float64], NDArray[float64]]:
    prior_c, prior_r, map_c, map_r = [], [], [], []
    for transform, rig_from_world in _registered_frames(rigs, colmap_image_ids, reconstruction):
        map_from_rig = rig_from_world.rotation.matrix().T
        prior_c.append(transform.translation.astype(float64))
        prior_r.append(transform.rotation.astype(float64))
        map_c.append(-map_from_rig @ rig_from_world.translation)
        map_r.append(map_from_rig)
    return asarray(prior_c), asarray(prior_r), asarray(map_c), asarray(map_r)


def _placement(capture_directory: Path, mapper_config: dict[str, Any]) -> str:
    if (capture_directory / TILE_FILE).exists():
        return PLACEMENT_ALL_FRAMES
    placement = mapper_config.get("placement", PLACEMENT_FIRST_FRAME)
    if placement not in (PLACEMENT_FIRST_FRAME, PLACEMENT_ALL_FRAMES):
        print(f"[mapper] unknown placement {placement!r}: {PLACEMENT_FIRST_FRAME}")
        return PLACEMENT_FIRST_FRAME
    return placement


def auto_mode(prior: pose_prior_rule.Decision) -> str:
    """The mapper of the host mode "auto": the pose prior rule's mapper (task #747, user decision 2026-12-08). Every
    capture with 6-DoF poses (phone AR, a base map's poses, ground truth) or OpenVIO poses gets prior_poses, whatever
    the sigma; only a capture without poses gets the incremental mapper. A capture's MAPPER_REQUEST_FILE (task #446) is
    logged only."""
    return prior.mode


def pose_prior_decision(options: OptionsBuilder, capture_directory: Path, rigs: int) -> pose_prior_rule.Decision:
    """The rule's decision for this build: the capture manifest's pose_source (the phone app writes ARCore or ARKit),
    else the request's use_prior_position (False: the client says that the poses are not a prior)."""
    kind = pose_prior_rule.kind_of_request(options.options.use_prior_position, _manifest_pose_source(capture_directory))
    return pose_prior_rule.decide(kind, rigs=rigs, sigma_m=options.options.pose_prior_position_sigma_m)


def _manifest_pose_source(capture_directory: Path) -> str | None:
    try:
        source = json.loads((capture_directory / "manifest.json").read_text()).get("pose_source")
    except (OSError, ValueError, AttributeError):
        return None
    return source if isinstance(source, str) else None


def _requested_mode(capture_directory: Path) -> str | None:
    path = capture_directory / MAPPER_REQUEST_FILE
    if not path.exists():
        return None
    try:
        mode = json.loads(path.read_text()).get("mode")
    except (ValueError, AttributeError) as e:
        print(f"[mapper] ignoring unreadable {MAPPER_REQUEST_FILE}: {e}")
        return None
    if mode not in REQUESTABLE_MODES:
        print(f"[mapper] ignoring the requested mode {mode!r} ({MAPPER_REQUEST_FILE})")
        return None
    return mode


def _mapper_config() -> dict[str, Any]:
    if not MAPPER_CONFIG_PATH.exists():
        return {}
    try:
        return json.loads(MAPPER_CONFIG_PATH.read_text())
    except ValueError as e:
        print(f"[mapper] ignoring unreadable {MAPPER_CONFIG_PATH}: {e}")
        return {}


def _registered_frames(
    rigs: dict[str, Rig],
    colmap_image_ids: dict[str, int],
    reconstruction: Reconstruction,
) -> Iterator[tuple[Transform, Rigid3d]]:
    # Multi-camera rigs (e.g. ZED stereo) share one Frame per rig+frame, so any registered
    # image of any camera in that frame yields the Frame's rig_from_world.
    for rig_id, rig in rigs.items():
        for frame_id, transform in rig.frame_poses.items():
            for camera_id in rig.cameras.keys():
                # .get: after a merge of only the new recording, a ring frame that the map never placed has no image
                image_id = colmap_image_ids.get(f"{rig_id}/{camera_id}/{frame_id}.jpg")
                if image_id is not None and image_id in reconstruction.images:
                    rig_from_world = cast(Rigid3d, cast(Frame, reconstruction.images[image_id].frame).rig_from_world)  # type: ignore
                    yield transform, rig_from_world
                    break


class _IncrementalMappingProgress:
    # Tracks per-image registration count across COLMAP's multi-model retries.
    # Each new model attempt begins with the seed pair (count = 2); attempt index
    # bumps when initial_image_pair fires after a previous attempt has registered.

    def __init__(self, publisher: ReconstructionPublisher) -> None:
        self._publisher = publisher
        self._registered = 0
        self._attempt = 1

    def on_initial_image_pair(self) -> None:
        if self._registered > 0:
            self._attempt += 1
        self._registered = 2
        self._publisher.on_progress(self._registered, self._attempt)

    def on_next_image(self) -> None:
        self._registered += 1
        self._publisher.on_progress(self._registered, self._attempt)


def _capture_order_key(image_name: str) -> tuple[str, int, str]:
    # Image names are "<rig_id>/<camera_id>/<frame_timestamp>.jpg".
    parts = image_name.split("/")
    stem = parts[-1].rsplit(".", 1)[0] if parts else ""
    return (parts[0] if parts else "", int(stem) if stem.isdigit() else -1, image_name)
