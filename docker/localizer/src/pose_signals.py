"""What the localizer knows about a single-frame pose, for the plausibility gate (pose_gate.py) and for studies of it
(task #468 of the placeframe-insta360 worklog; report research/pose_gate_false_accepts.md there).

The functions here use numpy only, so the tests need no GPU, no map and no pycolmap. localize.py collects the inputs.

Signals (one flat dict of numbers, PoseSignals.values):

  n_matches, n_correspondences, n_inliers, inlier_ratio, reprojection_px, coverage, confidence
                        the numbers the answer already has
  grid_cells            cells of a GRID x GRID grid on the image that hold GRID_MIN_INLIERS or more inliers
  spread_x, spread_y    standard deviation of the inlier positions / image width, height
  inlier_images         retrieved map images that give IMAGE_MIN_INLIERS or more inliers
  top_image_share       largest part of the inliers that comes from one map image
  inlier_points         distinct 3D points among the inliers (one 3D point can match through several map images)
  retrieval_top1, retrieval_last, retrieval_next
                        similarity of the best retrieved image, of the last one used, of the first one not used
  retrieval_places      places (groups within PLACE_RADIUS_M) among the retrieved images
  retrieved_near_pose   retrieved images within NEAR_POSE_M of the pose's camera centre
  top_near_pose         1 if the best retrieved image is within NEAR_POSE_M of the pose, else 0
  nearest_retrieved_m   distance from the pose to the nearest retrieved image
  nearest_map_m         distance from the pose to the nearest map image
  height_m              the pose's height above the map images near it (median of the NEAR_IMAGES nearest), along the
                        map's up direction. The map cameras and a phone in a hand are at about the same height.
  roll_deg, pitch_deg   the camera's roll about its view direction and its pitch, against the map's up direction (the
                        query image is upright after the orientation of the camera config)
  depth_m               median distance from the camera to the inlier 3D points
  second_inliers, second_ratio, second_distance_m, second_angle_deg
                        a second pose from the correspondences that are not inliers of the first: its inliers, its
                        inliers / the first pose's inliers, and how far it is from the first pose. A place that looks
                        like another place gives a strong second pose somewhere else.
"""

from __future__ import annotations

from collections.abc import Callable
from dataclasses import dataclass, field

import numpy as np

GRID = 4
GRID_MIN_INLIERS = 3
IMAGE_MIN_INLIERS = 10
PLACE_RADIUS_M = 4.0  # as tracked.PLACE_RADIUS_M
NEAR_POSE_M = 10.0
NEAR_IMAGES = 10
SECOND_MIN_CORRESPONDENCES = 12

# (R, t) of camera_from_world, inlier mask; None when no pose was found
SecondPose = Callable[[np.ndarray, np.ndarray], "tuple[np.ndarray, np.ndarray, np.ndarray] | None"]


@dataclass
class PoseSignals:
    values: dict[str, float] = field(default_factory=dict)

    def get(self, name: str, default: float = float("nan")) -> float:
        return self.values.get(name, default)


@dataclass(frozen=True)
class MapGeometry:
    centres: np.ndarray  # (N, 3) camera centres of the map images
    up: np.ndarray  # (3,) unit vector, opposite to the mean "down" (+y) axis of the map cameras


def map_geometry(rotations: np.ndarray, centres: np.ndarray) -> MapGeometry:
    """rotations: (N, 3, 3) camera_from_world of the map images. The cameras' image-down axes (+y) average to the
    direction of gravity when the images are upright on average (a walked recording, a 360 rig)."""
    down = np.asarray(rotations)[:, 1, :].sum(axis=0)
    n = float(np.linalg.norm(down))
    up = -down / n if n > 0 else np.array([0.0, -1.0, 0.0])
    return MapGeometry(np.asarray(centres, dtype=float), up)


def places(centres: np.ndarray, radius: float = PLACE_RADIUS_M) -> int:
    """Number of groups among the retrieved images: each group starts at the first ungrouped image (most similar
    first) and takes the images within `radius` of it (the rule of tracked._places)."""
    left: list[int] = list(range(len(centres)))
    n = 0
    while left:
        seed = centres[left[0]]
        left = [i for i in left if np.linalg.norm(centres[i] - seed) > radius]
        n += 1
    return n


def spread_signals(points2d_inliers: np.ndarray, width: int, height: int) -> dict[str, float]:
    if len(points2d_inliers) == 0:
        return {"grid_cells": 0.0, "spread_x": 0.0, "spread_y": 0.0}
    x = np.clip(points2d_inliers[:, 0] / width, 0, 1 - 1e-9)
    y = np.clip(points2d_inliers[:, 1] / height, 0, 1 - 1e-9)
    cells = np.bincount((x * GRID).astype(int) * GRID + (y * GRID).astype(int), minlength=GRID * GRID)
    return {
        "grid_cells": float(np.sum(cells >= GRID_MIN_INLIERS)),
        "spread_x": float(np.std(x)),
        "spread_y": float(np.std(y)),
    }


def attitude(rotation_cam_from_world: np.ndarray, up: np.ndarray) -> tuple[float, float]:
    """(roll, pitch) in degrees. Roll: the turn about the view direction that brings the image's down axis to the
    direction of gravity (0 for an upright image; not defined when the camera looks straight up or down, then 0).
    Pitch: the view direction above (+) or below (-) the horizon."""
    g = rotation_cam_from_world @ (-np.asarray(up))  # gravity in the camera frame (x right, y down, z forward)
    pitch = float(np.degrees(np.arcsin(np.clip(-g[2], -1, 1))))
    if np.hypot(g[0], g[1]) < 1e-6:
        return 0.0, pitch
    return float(np.degrees(np.arctan2(-g[0], g[1]))), pitch


def pose_signals(
    *,
    points2d: np.ndarray,  # (M, 2) query keypoints of the correspondences
    points3d: np.ndarray,  # (M, 3)
    point_ids: np.ndarray,  # (M,) 3D point ids
    source_images: np.ndarray,  # (M,) index into the retrieved images, of the map image that gave the correspondence
    inlier_mask: np.ndarray,  # (M,) bool
    rotation: np.ndarray,  # (3, 3) camera_from_world
    translation: np.ndarray,  # (3,)
    width: int,
    height: int,
    retrieved_centres: np.ndarray,  # (k, 3), most similar first
    similarity: np.ndarray,  # similarity of every map image, sorted, highest first
    geometry: MapGeometry,
    second_pose: SecondPose | None = None,
) -> PoseSignals:
    mask = np.asarray(inlier_mask, dtype=bool).reshape(-1)
    n_inliers = int(mask.sum())
    centre = -rotation.T @ translation
    k = len(retrieved_centres)
    v: dict[str, float] = {}
    v.update(spread_signals(points2d[mask], width, height))

    per_image = np.bincount(np.asarray(source_images)[mask], minlength=k)
    v["inlier_images"] = float(np.sum(per_image >= IMAGE_MIN_INLIERS))
    v["top_image_share"] = float(per_image.max() / n_inliers) if n_inliers else 0.0
    v["inlier_points"] = float(len(np.unique(np.asarray(point_ids)[mask])))

    v["retrieval_top1"] = float(similarity[0]) if len(similarity) else 0.0
    v["retrieval_last"] = float(similarity[k - 1]) if len(similarity) >= k > 0 else 0.0
    v["retrieval_next"] = float(similarity[k]) if len(similarity) > k else 0.0
    to_retrieved = np.linalg.norm(retrieved_centres - centre, axis=1) if k else np.array([np.inf])
    v["retrieval_places"] = float(places(retrieved_centres)) if k else 0.0
    v["retrieved_near_pose"] = float(np.sum(to_retrieved <= NEAR_POSE_M))
    v["top_near_pose"] = float(to_retrieved[0] <= NEAR_POSE_M)
    v["nearest_retrieved_m"] = float(to_retrieved.min())

    to_map = np.linalg.norm(geometry.centres - centre, axis=1)
    near = np.argsort(to_map)[:NEAR_IMAGES]
    v["nearest_map_m"] = float(to_map[near[0]])
    v["height_m"] = float(np.median((centre - geometry.centres[near]) @ geometry.up))
    v["roll_deg"], v["pitch_deg"] = attitude(rotation, geometry.up)
    in_camera = (rotation @ points3d[mask].T).T + translation
    v["depth_m"] = float(np.median(np.linalg.norm(in_camera, axis=1))) if n_inliers else 0.0

    if second_pose is not None:
        v.update(second_pose_signals(points2d, points3d, mask, rotation, translation, second_pose))
    return PoseSignals(v)


def second_pose_signals(
    points2d: np.ndarray,
    points3d: np.ndarray,
    inlier_mask: np.ndarray,
    rotation: np.ndarray,
    translation: np.ndarray,
    second_pose: SecondPose,
) -> dict[str, float]:
    """The second pose, from the correspondences whose query keypoint is not an inlier keypoint of the first pose."""
    none = {"second_inliers": 0.0, "second_ratio": 0.0, "second_distance_m": 0.0, "second_angle_deg": 0.0}
    n_first = int(inlier_mask.sum())
    rest = ~inlier_mask
    if n_first == 0 or int(rest.sum()) < SECOND_MIN_CORRESPONDENCES:
        return none
    result = second_pose(points2d[rest], points3d[rest])
    if result is None:
        return none
    r2, t2, mask2 = result
    n_second = int(np.asarray(mask2, dtype=bool).sum())
    cos = (np.trace(r2 @ rotation.T) - 1) / 2
    return {
        "second_inliers": float(n_second),
        "second_ratio": n_second / n_first,
        "second_distance_m": float(np.linalg.norm(-r2.T @ t2 + rotation.T @ translation)),
        "second_angle_deg": float(np.degrees(np.arccos(np.clip(cos, -1, 1)))),
    }
