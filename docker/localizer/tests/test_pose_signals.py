import numpy as np
import pytest
from src.pose_signals import attitude, map_geometry, places, pose_signals, second_pose_signals, spread_signals

UP = np.array([0.0, -1.0, 0.0])  # the map's y axis points down, as for upright OpenCV cameras


def _upright_rotations(n: int = 8) -> np.ndarray:
    out = []
    for yaw in np.linspace(0, 2 * np.pi, n, endpoint=False):
        c, s = np.cos(yaw), np.sin(yaw)
        out.append([[c, 0, -s], [0, 1, 0], [s, 0, c]])
    return np.array(out)


class TestMapGeometry:
    def test_up_is_opposite_to_the_mean_image_down_axis(self):
        g = map_geometry(_upright_rotations(), np.zeros((8, 3)))
        assert g.up == pytest.approx(UP)

    def test_no_images_down_axis_gives_the_default(self):
        g = map_geometry(np.zeros((2, 3, 3)), np.zeros((2, 3)))
        assert g.up == pytest.approx(UP)


class TestAttitude:
    def test_upright_camera(self):
        roll, pitch = attitude(np.eye(3), UP)
        assert roll == pytest.approx(0)
        assert pitch == pytest.approx(0)

    def test_rolled_camera(self):
        a = np.radians(30)
        about_z = np.array([[np.cos(a), -np.sin(a), 0], [np.sin(a), np.cos(a), 0], [0, 0, 1]])
        roll, pitch = attitude(about_z, UP)
        assert abs(roll) == pytest.approx(30)
        assert pitch == pytest.approx(0)

    def test_upside_down_camera(self):
        roll, _ = attitude(np.diag([-1.0, -1.0, 1.0]), UP)
        assert abs(roll) == pytest.approx(180)

    def test_camera_looking_up(self):
        a = np.radians(40)  # turn about x: the view direction goes up
        about_x = np.array([[1, 0, 0], [0, np.cos(a), -np.sin(a)], [0, np.sin(a), np.cos(a)]])
        roll, pitch = attitude(about_x, UP)
        assert roll == pytest.approx(0)
        assert abs(pitch) == pytest.approx(40)

    def test_straight_down_has_no_roll(self):
        down = np.array([[1.0, 0, 0], [0, 0, -1], [0, 1, 0]])
        roll, pitch = attitude(down, UP)
        assert roll == 0
        assert abs(pitch) == pytest.approx(90)


class TestPlaces:
    def test_groups_by_distance_from_the_first_image(self):
        centres = np.array([[0.0, 0, 0], [1, 0, 0], [30, 0, 0], [31, 0, 0], [0, 0, 3]])
        assert places(centres) == 2
        assert places(centres, radius=0.5) == 5

    def test_empty(self):
        assert places(np.zeros((0, 3))) == 0


class TestSpread:
    def test_inliers_in_one_corner(self):
        points = np.random.default_rng(0).uniform(0, 100, (50, 2))
        s = spread_signals(points, 640, 480)
        assert s["grid_cells"] == 1
        assert s["spread_x"] < 0.1

    def test_inliers_on_the_whole_image(self):
        rng = np.random.default_rng(0)
        points = np.c_[rng.uniform(0, 640, 800), rng.uniform(0, 480, 800)]
        s = spread_signals(points, 640, 480)
        assert s["grid_cells"] == 16
        assert s["spread_x"] == pytest.approx(0.289, abs=0.03)

    def test_no_inliers(self):
        assert spread_signals(np.zeros((0, 2)), 640, 480) == {"grid_cells": 0.0, "spread_x": 0.0, "spread_y": 0.0}


def _signals(second=None, mask=None):
    rng = np.random.default_rng(1)
    n = 200
    points2d = np.c_[rng.uniform(0, 640, n), rng.uniform(0, 480, n)]
    points3d = np.c_[rng.uniform(-5, 5, n), rng.uniform(-2, 2, n), rng.uniform(4, 12, n)]
    mask = np.arange(n) < 120 if mask is None else mask
    return pose_signals(
        points2d=points2d,
        points3d=points3d,
        point_ids=np.arange(n) // 2,
        source_images=np.arange(n) % 3,
        inlier_mask=mask,
        rotation=np.eye(3),
        translation=np.array([0.0, 0.3, 0.0]),  # camera centre (0, -0.3, 0): 0.3 m above the map cameras
        width=640,
        height=480,
        retrieved_centres=np.array([[1.0, 0, 0], [0, 0, 2], [40, 0, 0], [41, 0, 0]]),
        similarity=np.array([0.9, 0.8, 0.7, 0.6, 0.5, 0.4]),
        geometry=map_geometry(_upright_rotations(), np.array([[x, 0.0, 0.0] for x in range(8)])),
        second_pose=second,
    ).values


class TestPoseSignals:
    def test_values(self):
        v = _signals()
        assert v["inlier_images"] == 3
        assert v["top_image_share"] == pytest.approx(1 / 3)
        assert v["inlier_points"] == 60
        assert (v["retrieval_top1"], v["retrieval_last"], v["retrieval_next"]) == (0.9, 0.6, 0.5)
        assert v["retrieval_places"] == 2
        assert v["retrieved_near_pose"] == 2
        assert v["top_near_pose"] == 1
        assert v["nearest_retrieved_m"] == pytest.approx(np.hypot(1, 0.3))
        assert v["nearest_map_m"] == pytest.approx(0.3)
        assert v["height_m"] == pytest.approx(0.3)
        assert v["roll_deg"] == pytest.approx(0)
        assert 4 < v["depth_m"] < 13
        assert "second_inliers" not in v

    def test_no_inliers(self):
        v = _signals(mask=np.zeros(200, dtype=bool))
        assert v["top_image_share"] == 0
        assert v["depth_m"] == 0
        assert v["grid_cells"] == 0


class TestSecondPose:
    def test_second_pose_somewhere_else(self):
        def second(points2d: np.ndarray, points3d: np.ndarray):
            assert len(points2d) == 80  # only the correspondences that are not inliers of the first pose
            mask = np.zeros(len(points2d), dtype=bool)
            mask[:60] = True
            return np.diag([-1.0, 1.0, -1.0]), np.array([0.0, 0.3, 10.0]), mask

        v = _signals(second)
        assert v["second_inliers"] == 60
        assert v["second_ratio"] == pytest.approx(0.5)
        assert v["second_distance_m"] == pytest.approx(10)
        assert v["second_angle_deg"] == pytest.approx(180)

    def test_no_second_pose(self):
        v = _signals(lambda *_: None)
        assert v["second_inliers"] == 0
        assert v["second_ratio"] == 0

    def test_few_correspondences_left(self):
        mask = np.ones(20, dtype=bool)
        mask[:5] = False
        called = []
        v = second_pose_signals(
            np.zeros((20, 2)), np.zeros((20, 3)), mask, np.eye(3), np.zeros(3), lambda *_: called.append(1)
        )
        assert v["second_inliers"] == 0
        assert not called
