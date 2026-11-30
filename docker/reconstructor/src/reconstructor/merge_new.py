"""Merge only the new recording into a fixed map (task #269).

A full merge builds the whole map again: every image of the map goes into the COLMAP database, and every frame and
point goes into the bundle adjustment. Its RAM and time grow with the map. This mode keeps the map as it is:

1. The pairs are only the pairs that have an image of the new recording ("new_rigs" in reuse.json). The working set
   is the new recording's frames and the map frames that have an image in one of these pairs (the ring of
   neighbours). Only the working set goes into the database: its features come from the map's features checkpoint,
   and only the new pairs are matched.
2. The working reconstruction holds the working set. Each ring frame has its solved pose from the map, and each ring
   camera and rig has the map's (refined) intrinsics and sensor poses. The map's points that the ring images observe
   are added with their map positions. The new frames start at their priors (registered to the map frame).
3. Each round triangulates (the new images continue the map's tracks and make new points), puts the map's points back
   at their map positions, and runs a local bundle adjustment with pose priors: the new frames and new points change;
   the ring poses, the map's points, the ring intrinsics and the ring sensor poses are constant.
4. The result is the map's model with the new frames, the new points, and the new observations of the map's points
   added. No pose and no point of the map moves.

RAM and time then depend on the new recording and its ring, and on the size of the map's model (it is loaded once,
for the result). The localizer files (features.h5, global_descriptors.h5) and the checkpoints are the map's files
with the new images added; the OPQ matrix and the PQ quantizer are the map's.
"""

from __future__ import annotations

import copy
import json
from collections import Counter
from collections.abc import Callable, Iterable
from dataclasses import dataclass
from pathlib import Path
from time import perf_counter
from typing import Any, cast

from numpy import array, asarray, diag, eye, float64, full, int64, ndarray, sign
from numpy.linalg import det, norm, svd
from pycolmap import (
    BundleAdjustmentConfig,
    BundleAdjustmentOptions,
    Database,
    Frame,
    Image,
    IncrementalPipelineOptions,
    PosePrior,
    PosePriorBundleAdjustmentOptions,
    PosePriorCoordinateSystem,
    Reconstruction,
    Rig,
    Rigid3d,
    Rotation3d,
    SensorType,
    Sim3d,
    Track,
    TrackElement,
    create_pose_prior_bundle_adjuster,
    data_t,
    pair_id_to_image_pair,
    sensor_t,
)

from .prior_mapper import (
    BUNDLE_ADJUSTMENT_MAX_ITERATIONS,
    GPU_SPARSE_SOLVER_MAX_IMAGES,
    MIN_FRAME_OBSERVATIONS,
    ROUND_TOLERANCES,
    _filter,
    _frame_key,
    _set_tolerances,
    _tolerances,
    _triangulate,
)

MERGE_NEW = "merge_new"
REUSE_FILE = "reuse.json"
BASE_MODEL_FILES = ("cameras.txt", "images.txt", "points3D.txt", "rigs.txt", "frames.txt")


@dataclass(frozen=True)
class MergeRequest:
    base_id: str
    new_rigs: frozenset[str]


def read_merge_request(capture_directory: Path) -> MergeRequest | None:
    """The merge-only-new request of a merged capture: reuse.json with "mapper_mode": "merge_new" and the ids of the
    new recording's rigs ("new_rigs"). None for any other capture (the full rebuild stays the default)."""
    path = capture_directory / REUSE_FILE
    if not path.exists():
        return None
    reuse = json.loads(path.read_text())
    if reuse.get("mapper_mode") != MERGE_NEW:
        return None
    new_rigs = frozenset(str(r) for r in reuse.get("new_rigs") or [])
    if not new_rigs:
        raise RuntimeError(f"{REUSE_FILE}: mapper_mode {MERGE_NEW} needs new_rigs")
    return MergeRequest(str(reuse["base_reconstruction_id"]), new_rigs)


def image_rig(name: str) -> str:
    return name.split("/", 1)[0]


def image_frame(name: str) -> tuple[str, str]:
    # "<rig>/<camera>/<frame>.jpg" -> (rig, frame)
    rig, _, file_name = name.split("/")
    return rig, file_name.rsplit(".", 1)[0]


def split_pairs(
    pairs: Iterable[tuple[str, str]], new_rigs: frozenset[str]
) -> tuple[list[tuple[str, str]], set[tuple[str, str]]]:
    """(the pairs with an image of a new rig, the map frames (rig, frame) of the other image of these pairs)."""
    kept: list[tuple[str, str]] = []
    ring: set[tuple[str, str]] = set()
    for a, b in pairs:
        new_a, new_b = image_rig(a) in new_rigs, image_rig(b) in new_rigs
        if not (new_a or new_b):
            continue
        kept.append((a, b))
        if not new_a:
            ring.add(image_frame(a))
        if not new_b:
            ring.add(image_frame(b))
    return kept, ring


def merge_new_mapping(
    database_path: Path,
    image_path: Path,
    output_path: Path,
    base: Reconstruction,
    new_rigs: frozenset[str],
    world_from_frame: dict[str, tuple[ndarray, ndarray]],
    pipeline_options: IncrementalPipelineOptions,
    prior_position_sigma_m: float,
    log: Callable[[str], None] = print,
    progress: Callable[[float], None] | None = None,
    stage: Callable[[str], None] = lambda _: None,
) -> dict[int, Reconstruction]:
    """Add the new rigs' frames to the fixed map `base` (its model in the map frame; changed in place and returned).
    world_from_frame: the priors ("<rig>/<frame>" -> rotation 3x3, translation 3) of the new frames, in the map
    frame."""
    t0 = perf_counter()
    work = _WorkingSet(database_path, base, new_rigs, world_from_frame, prior_position_sigma_m,
                       int(pipeline_options.min_num_matches))
    log(
        f"[merge-new] working set: {len(work.new_frames)} new frames, {len(work.ring_frames)} ring frames "
        f"({work.ring_unplaced} ring frames not in the map, {work.keypoint_mismatch} ring images with other keypoints "
        f"than the map's, {work.unmatched_frames} frames without verified matches left out), "
        f"{work.base_points_added} map points seen by the ring ({perf_counter() - t0:.0f}s)"
    )
    sub = work.reconstruction
    out = output_path / "merge_new"
    out.mkdir(parents=True, exist_ok=True)
    strict = _tolerances(pipeline_options)
    rounds = len(ROUND_TOLERANCES)
    for round_index, (max_reprojection_px, max_angle_deg) in enumerate(ROUND_TOLERANCES, start=1):
        last = round_index == rounds
        _set_tolerances(pipeline_options, strict if last else (max_reprojection_px, max_angle_deg))
        t = perf_counter()
        stage(f"mapper_triangulate_{round_index}")
        if round_index > 1:
            # As the full prior mapper (clear_points): the new points of a looser round are made again from the
            # corrected poses. The map's points go back with their ring observations only.
            work.reset_points()
        sub = work.reconstruction = _triangulate(sub, database_path, image_path, out, False, pipeline_options)
        owned = work.pin_map_points()
        log(
            f"[merge-new] round {round_index}: {sub.num_points3D()} points ({len(owned)} of the map) at "
            f"{max_reprojection_px:.0f}px/{max_angle_deg:.0f}deg ({perf_counter() - t:.0f}s)"
        )
        t = perf_counter()
        stage(f"mapper_ba_{round_index}")
        solve = work.local_bundle_adjustment(owned, pipeline_options)
        removed = _filter(sub, max_reprojection_px)
        dropped = work.drop_unsupported_new_frames() if last else 0
        if progress is not None:
            progress(round_index / (rounds + 2))
        log(
            f"[merge-new] round {round_index}: bundle adjusted ({solve}), filtered {removed} observations, dropped "
            f"{dropped} unsupported new frames ({perf_counter() - t:.0f}s)"
        )
    t = perf_counter()
    stage("mapper_track_completion")
    sub = work.reconstruction = _triangulate(sub, database_path, image_path, out, False, pipeline_options)
    work.pin_map_points()
    _set_tolerances(pipeline_options, strict)
    log(f"[merge-new] tracks completed: {sub.num_points3D()} points ({perf_counter() - t:.0f}s)")
    if progress is not None:
        progress((rounds + 1) / (rounds + 2))

    stage("mapper_merge_into_map")
    t = perf_counter()
    added = work.merge_into_base()
    log(
        f"[merge-new] done: {added['frames']}/{len(work.new_frames)} new frames, {added['images']} images, "
        f"{added['new_points']} new points, {added['map_observations']} new observations of map points; map now "
        f"{base.num_reg_frames()} frames, {base.num_points3D()} points ({perf_counter() - t:.0f}s, total "
        f"{perf_counter() - t0:.0f}s)"
    )
    return {0: base}


class _WorkingSet:
    def __init__(
        self,
        database_path: Path,
        base: Reconstruction,
        new_rigs: frozenset[str],
        world_from_frame: dict[str, tuple[ndarray, ndarray]],
        prior_position_sigma_m: float,
        min_num_matches: int = 15,
    ) -> None:
        self.base = base
        self.base_image_ids = {image.name: image_id for image_id, image in base.images.items()}
        database = Database.open(str(database_path))
        sub = Reconstruction()
        cameras = {camera.camera_id: camera for camera in database.read_all_cameras()}
        rigs = {rig.rig_id: rig for rig in database.read_all_rigs()}
        images = {image.image_id: image for image in database.read_all_images()}
        frames = database.read_all_frames()
        keypoints = {image_id: database.read_keypoints(image_id) for image_id in images}
        # The ring keypoints that a new image matches (verified): only the map points seen at these keypoints can get
        # a new observation, so only they go into the working reconstruction.
        new_image_ids = {i for i, image in images.items() if image_rig(image.name) in new_rigs}
        matched: dict[int, set[int]] = {}
        # COLMAP's database cache (triangulation) leaves out the frames whose images have no pair with at least
        # min_num_matches verified matches; a registered frame that it does not have stops the triangulation (in
        # IncrementalMapper::BeginReconstruction: a crash, or a hang, in the house test of task #269). Such frames
        # are left out here too.
        connected: set[int] = set()
        pair_ids, geometries = database.read_two_view_geometries()
        for pair_id, geometry in zip(pair_ids, geometries):
            a, b = pair_id_to_image_pair(pair_id)
            inliers = geometry.inlier_matches
            if len(inliers) >= min_num_matches:
                connected.update((a, b))
            if len(inliers) == 0 or (a in new_image_ids) == (b in new_image_ids):
                continue
            ring_image, column = (b, 1) if a in new_image_ids else (a, 0)
            matched.setdefault(ring_image, set()).update(int(k) for k in inliers[:, column])
        del pair_ids, geometries
        database.close()

        # Ring cameras and rigs take the map's refined intrinsics and sensor poses: the map's poses and points were
        # solved with them.
        self.ring_cameras: set[int] = set()
        self.ring_sensors: list[Any] = []
        base_camera_of: dict[int, int] = {}
        for image in images.values():
            base_id = self.base_image_ids.get(image.name)
            if image_rig(image.name) not in new_rigs and base_id is not None:
                base_camera_of[image.camera_id] = base.image(base_id).camera_id
        for camera_id, camera in cameras.items():
            if camera_id in base_camera_of:
                base_camera = base.camera(base_camera_of[camera_id])
                if (base_camera.width, base_camera.height) == (camera.width, camera.height):
                    camera.model = base_camera.model
                    camera.params = base_camera.params
                self.ring_cameras.add(camera_id)
            sub.add_camera(camera)
        for rig in rigs.values():
            ref = rig.ref_sensor_id
            if ref.id in base_camera_of:
                base_rig = _rig_of_camera(base, base_camera_of[ref.id])
                for sensor in rig.non_ref_sensors:
                    base_sensor = sensor_t(type=SensorType.CAMERA, id=base_camera_of.get(sensor.id, -1))
                    if base_rig is not None and base_sensor.id >= 0 and base_rig.has_sensor(base_sensor):
                        rig.set_sensor_from_rig(sensor, base_rig.sensor_from_rig(base_sensor))
                    self.ring_sensors.append(sensor)
            sub.add_rig(rig)

        covariance = (prior_position_sigma_m**2) * eye(3, dtype=float64)
        self.pose_priors: dict[int, PosePrior] = {}
        self.new_frames: set[int] = set()
        self.ring_frames: set[int] = set()
        self.ring_poses: dict[int, Rigid3d] = {}
        self.ring_unplaced = 0
        self.keypoint_mismatch = 0
        self.unmatched_frames = 0
        self.new_image_ids: set[int] = set()
        # Ring image (working id) -> map image id, and per keypoint the map point id (-1: none).
        self.ring_base_image: dict[int, int] = {}
        self.owner: dict[int, ndarray] = {}
        posed: list[int] = []
        for frame in frames:
            frame_images = [images[data_id.id] for data_id in frame.data_ids if data_id.id in images]
            key = _frame_key(frame_images)
            if key is None:
                continue
            if not any(image.image_id in connected for image in frame_images):
                self.unmatched_frames += 1
                continue
            new = image_rig(frame_images[0].name) in new_rigs
            if new:
                prior = world_from_frame.get(key)
                if prior is not None:
                    frame.rig_from_world = Rigid3d(Rotation3d(prior[0]), prior[1]).inverse()
                    posed.append(frame.frame_id)
                self.new_frames.add(frame.frame_id)
            else:
                base_frame = _base_frame(base, self.base_image_ids, frame_images)
                if base_frame is not None and base_frame.has_pose:
                    frame.rig_from_world = base_frame.rig_from_world
                    self.ring_poses[frame.frame_id] = base_frame.rig_from_world
                    posed.append(frame.frame_id)
                    self.ring_frames.add(frame.frame_id)
                else:
                    self.ring_unplaced += 1
            sub.add_frame(frame)
            ref_camera = rigs[frame.rig_id].ref_sensor_id.id
            for image in frame_images:
                xy = keypoints[image.image_id][:, :2].astype(float64)
                working = Image(name=image.name, keypoints=xy, camera_id=image.camera_id, image_id=image.image_id)
                working.frame_id = frame.frame_id
                sub.add_image(working)
                if new:
                    self.new_image_ids.add(image.image_id)
                    if prior is not None and image.camera_id == ref_camera:
                        self.pose_priors[image.image_id] = PosePrior(
                            position=prior[1].reshape(3, 1),
                            position_covariance=covariance,
                            coordinate_system=PosePriorCoordinateSystem.CARTESIAN,
                        )
                elif frame.frame_id in self.ring_frames and image.name in self.base_image_ids:
                    base_image = base.image(self.base_image_ids[image.name])
                    if base_image.num_points2D() != len(xy):
                        self.keypoint_mismatch += 1
                        continue  # other keypoints than the map's: no map observations for this image
                    self.ring_base_image[image.image_id] = base_image.image_id
                    owner = full(len(xy), -1, dtype=int64)
                    for index in base_image.get_observation_point2D_idxs():
                        owner[index] = base_image.point2D(index).point3D_id
                    self.owner[image.image_id] = owner
        for frame_id in posed:
            sub.register_frame(frame_id)
        self.reconstruction = sub
        # The map points to add: those seen at a matched ring keypoint, with all their ring observations.
        self.candidates: set[int] = set()
        for image_id, owner in self.owner.items():
            for index in matched.get(image_id, ()):
                if index < len(owner) and owner[index] >= 0:
                    self.candidates.add(int(owner[index]))
        self.base_points_added = self._add_map_points()

    def _add_map_points(self) -> int:
        tracks: dict[int, list[Any]] = {}
        for image_id, owner in self.owner.items():
            for index in (owner >= 0).nonzero()[0]:
                point3D_id = int(owner[index])
                if point3D_id in self.candidates:
                    tracks.setdefault(point3D_id, []).append(TrackElement(image_id, int(index)))
        # A point with one ring observation is left out: COLMAP's bundle adjustment refuses tracks of length 1.
        tracks = {point3D_id: elements for point3D_id, elements in tracks.items() if len(elements) > 1}
        for point3D_id, elements in tracks.items():
            point = self.base.point3D(point3D_id)
            self.reconstruction.add_point3D(point.xyz, Track(elements), point.color)
        return len(tracks)

    def reset_points(self) -> None:
        sub = self.reconstruction
        for point3D_id in list(sub.point3D_ids()):
            sub.delete_point3D(point3D_id)
        self._add_map_points()

    def _owners(self, point: Any) -> Counter[int]:
        owners: Counter[int] = Counter()
        for element in point.track.elements:
            owner = self.owner.get(element.image_id)
            if owner is not None and owner[element.point2D_idx] >= 0:
                owners[int(owner[element.point2D_idx])] += 1
        return owners

    def pin_map_points(self) -> set[int]:
        """Working points that hold a ring observation of a map point: back to that map point's position (the
        triangulation's own point-only adjustment moved them). Returns their ids (constant in the adjustment)."""
        owned: set[int] = set()
        self.pinned: dict[int, ndarray] = {}
        sub = self.reconstruction
        for point3D_id in sub.point3D_ids():
            owners = self._owners(sub.point3D(point3D_id))
            if owners:
                xyz = self.base.point3D(owners.most_common(1)[0][0]).xyz
                sub.point3D(point3D_id).xyz = xyz
                self.pinned[point3D_id] = xyz
                owned.add(point3D_id)
        return owned

    def local_bundle_adjustment(self, owned: set[int], pipeline_options: IncrementalPipelineOptions) -> str:
        sub = self.reconstruction
        options = cast(BundleAdjustmentOptions, pipeline_options.get_global_bundle_adjustment())
        options.solver_options.max_num_iterations = BUNDLE_ADJUSTMENT_MAX_ITERATIONS
        options.max_num_images_direct_sparse_gpu_solver = GPU_SPARSE_SOLVER_MAX_IMAGES
        # Only the new images are in the problem. The points that they observe come with all their observations: a
        # ring observation has the ring frame's pose, camera and sensor pose constant (COLMAP: images not in the
        # config). Map points are constant; new points change. Ring observations of map points that no new image
        # sees are not in the problem, so its size follows the new recording, not the ring.
        config = BundleAdjustmentConfig()
        new_images = [i for i in sub.reg_image_ids() if i in self.new_image_ids]
        observed: set[int] = set()
        for image_id in new_images:
            config.add_image(image_id)
            for point2D in sub.image(image_id).points2D:
                if point2D.has_point3D():
                    observed.add(point2D.point3D_id)
        for point3D_id in observed:
            if point3D_id in owned:
                config.add_constant_point(point3D_id)
            else:
                config.add_variable_point(point3D_id)
        priors = {i: p for i, p in self.pose_priors.items() if sub.exists_image(i) and sub.image(i).has_pose}
        summary = create_pose_prior_bundle_adjuster(
            options, PosePriorBundleAdjustmentOptions(), config, priors, sub
        ).solve()
        moved = self._restore_map_frame(owned)
        return (
            f"map frame restored after {moved:.3f} m, "
            f"{summary.num_successful_steps + summary.num_unsuccessful_steps} iterations, "
            f"{summary.termination_type.name.lower()}, solver {summary.total_time_in_seconds:.0f}s, gpu {options.use_gpu}"
        )

    def _restore_map_frame(self, owned: set[int]) -> float:
        """The pose-prior adjustment first moves the whole reconstruction onto the priors (a similarity fit; COLMAP's
        PosePriorBundleAdjuster), and only then holds the constant poses and points. Here only the new frames have
        priors, so that fit moves the map frame. Move it back: the similarity that takes the ring frames and the map
        points to their map positions; then the exact map values. Returns the largest ring frame shift (m)."""
        sub = self.reconstruction
        ring = [f for f in self.ring_frames if sub.exists_frame(f) and sub.frame(f).has_pose]
        source = [_centre(sub.frame(f).rig_from_world) for f in ring]
        target = [_centre(self.ring_poses[f]) for f in ring]
        for point3D_id in owned:
            if sub.exists_point3D(point3D_id):
                source.append(sub.point3D(point3D_id).xyz)
                target.append(self.pinned[point3D_id])
        if len(source) < 3:
            return 0.0
        src, dst = asarray(source, dtype=float64), asarray(target, dtype=float64)
        moved = float(norm(src[: len(ring)] - dst[: len(ring)], axis=1).max()) if ring else 0.0
        scale, rotation, translation = _similarity(src, dst)
        sub.transform(Sim3d(scale, Rotation3d(rotation), translation))
        for frame_id in ring:
            sub.frame(frame_id).rig_from_world = self.ring_poses[frame_id]
        for point3D_id in owned:
            if sub.exists_point3D(point3D_id):
                sub.point3D(point3D_id).xyz = self.pinned[point3D_id]
        return moved

    def drop_unsupported_new_frames(self) -> int:
        sub = self.reconstruction
        dropped = 0
        for frame_id in list(sub.reg_frame_ids()):
            if frame_id not in self.new_frames:
                continue
            frame = sub.frame(frame_id)
            observations = sum(sub.image(data_id.id).num_points3D for data_id in frame.image_ids)
            if observations < MIN_FRAME_OBSERVATIONS:
                sub.deregister_frame(frame_id)
                dropped += 1
        return dropped

    def merge_into_base(self) -> dict[str, int]:
        sub, base = self.reconstruction, self.base
        camera_ids: dict[int, int] = {}
        rig_ids: dict[int, int] = {}
        image_ids: dict[int, int] = {}
        next_camera = max(base.cameras, default=0) + 1
        next_rig = max(base.rigs, default=0) + 1
        next_frame = max(base.frames, default=0) + 1
        next_image = max(base.images, default=0) + 1
        frames = 0
        for frame_id in sorted(self.new_frames):
            if not (sub.exists_frame(frame_id) and sub.frame(frame_id).has_pose):
                continue
            frame = sub.frame(frame_id)
            rig = sub.rig(frame.rig_id)
            if frame.rig_id not in rig_ids:
                for sensor in [rig.ref_sensor_id, *rig.non_ref_sensors]:
                    camera = copy.copy(sub.camera(sensor.id))
                    camera.camera_id = next_camera
                    base.add_camera(camera)
                    camera_ids[sensor.id] = next_camera
                    next_camera += 1
                out_rig = Rig()
                out_rig.rig_id = next_rig
                out_rig.add_ref_sensor(sensor_t(type=SensorType.CAMERA, id=camera_ids[rig.ref_sensor_id.id]))
                for sensor in rig.non_ref_sensors:
                    out_rig.add_sensor(
                        sensor_t(type=SensorType.CAMERA, id=camera_ids[sensor.id]), rig.sensor_from_rig(sensor)
                    )
                base.add_rig(out_rig)
                rig_ids[frame.rig_id] = next_rig
                next_rig += 1
            out_frame = Frame()
            out_frame.frame_id = next_frame
            out_frame.rig_id = rig_ids[frame.rig_id]
            images = [sub.image(data_id.id) for data_id in frame.image_ids]
            for image in images:
                image_ids[image.image_id] = next_image
                out_frame.add_data_id(
                    data_t(sensor_id=sensor_t(type=SensorType.CAMERA, id=camera_ids[image.camera_id]), id=next_image)
                )
                next_image += 1
            out_frame.rig_from_world = frame.rig_from_world
            base.add_frame(out_frame)
            for image in images:
                xy = [point2D.xy for point2D in image.points2D]
                out_image = Image(
                    name=image.name,
                    keypoints=_as_array(xy),
                    camera_id=camera_ids[image.camera_id],
                    image_id=image_ids[image.image_id],
                )
                out_image.frame_id = next_frame
                base.add_image(out_image)
            base.register_frame(next_frame)
            next_frame += 1
            frames += 1

        new_points = map_observations = 0
        for point in sub.points3D.values():
            fresh: list[Any] = []
            free_ring: list[Any] = []
            owners: Counter[int] = Counter()
            for element in point.track.elements:
                if element.image_id in image_ids:
                    fresh.append(TrackElement(image_ids[element.image_id], element.point2D_idx))
                    continue
                owner = self.owner.get(element.image_id)
                if owner is None:
                    continue
                if owner[element.point2D_idx] >= 0:
                    owners[int(owner[element.point2D_idx])] += 1
                else:
                    free_ring.append(TrackElement(self.ring_base_image[element.image_id], element.point2D_idx))
            if not fresh:
                continue  # only map observations: the map keeps its own track
            # A ring keypoint that this loop already gave to another point keeps that point.
            free_ring = [e for e in free_ring if not base.image(e.image_id).point2D(e.point2D_idx).has_point3D()]
            if owners:
                target = owners.most_common(1)[0][0]
                for element in fresh + free_ring:
                    base.add_observation(target, element)
                map_observations += len(fresh)
            elif len(fresh) + len(free_ring) >= 2:
                base.add_point3D(point.xyz, Track(fresh + free_ring), point.color)
                new_points += 1
        base.update_point_3d_errors()
        return {"frames": frames, "images": len(image_ids), "new_points": new_points,
                "map_observations": map_observations}


def _centre(rig_from_world: Any) -> ndarray:
    return -rig_from_world.rotation.matrix().T @ rig_from_world.translation


def _similarity(source: ndarray, target: ndarray) -> tuple[float, ndarray, ndarray]:
    # Umeyama: scale, rotation, translation with target = scale * rotation @ source + translation (least squares).
    source_mean, target_mean = source.mean(axis=0), target.mean(axis=0)
    source_c, target_c = source - source_mean, target - target_mean
    u, singular, vt = svd(target_c.T @ source_c / len(source))
    d = array([1.0, 1.0, sign(det(u @ vt))])
    rotation = u @ diag(d) @ vt
    scale = float((singular * d).sum() / ((source_c**2).sum() / len(source)))
    return scale, rotation, target_mean - scale * rotation @ source_mean


def _as_array(xy: list[Any]) -> ndarray:
    from numpy import asarray, zeros  # noqa: PLC0415

    return asarray(xy, dtype=float64).reshape(-1, 2) if xy else zeros((0, 2), dtype=float64)


def _base_frame(base: Reconstruction, base_image_ids: dict[str, int], frame_images: list[Any]) -> Any:
    for image in frame_images:
        base_id = base_image_ids.get(image.name)
        if base_id is not None:
            return base.frame(base.image(base_id).frame_id)
    return None


def _rig_of_camera(base: Reconstruction, camera_id: int) -> Any:
    sensor = sensor_t(type=SensorType.CAMERA, id=camera_id)
    for rig in base.rigs.values():
        if rig.has_sensor(sensor):
            return rig
    return None
