"""Task #269: merge only the new recording into a fixed map. A synthetic room: a map of one 2-camera rig (built by the
prior mapper from exact poses), then a second recording with wrong priors (30 cm, 3 degrees) merged with
merge_new_mapping. The new frames must come to their true poses, and no pose and no point of the map may move."""

from __future__ import annotations

import copy
import json
import tempfile
import unittest
from pathlib import Path

import numpy as np
import pycolmap
from pycolmap._core import apply_rig_config, estimate_two_view_geometry  # noqa: PLC2701
from scipy.spatial.transform import Rotation

from reconstructor.merge_new import (
    MERGE_NEW,
    REUSE_FILE,
    merge_new_mapping,
    read_merge_request,
    split_pairs,
)
from reconstructor.prior_mapper import prior_pose_mapping

WIDTH, HEIGHT, FOCAL = 640, 480, 320.0
# camera1 looks 90 degrees to the right of camera0 (the reference camera)
CAM1_FROM_RIG = pycolmap.Rigid3d(pycolmap.Rotation3d(Rotation.from_euler("y", -90, degrees=True).as_matrix()),
                                 np.zeros(3))


def _room(rng: np.random.Generator) -> np.ndarray:
    # points on the 4 walls of a 12 m x 12 m room, 0-3 m high (y down: -3..0)
    n = 1500
    side = rng.integers(0, 4, n)
    u = rng.uniform(-6, 6, n)
    y = rng.uniform(-3, 0, n)
    x = np.where(side == 0, -6, np.where(side == 1, 6, u))
    z = np.where(side == 2, -6, np.where(side == 3, 6, u))
    return np.column_stack([x, y, z])


def _path(count: int, start: np.ndarray, end: np.ndarray, yaw0: float, yaw1: float):
    poses = {}
    for i in range(count):
        s = i / max(1, count - 1)
        centre = start + s * (end - start)
        world_from_rig = Rotation.from_euler("y", yaw0 + s * (yaw1 - yaw0), degrees=True).as_matrix()
        poses[str(1000 * i)] = (world_from_rig, centre)
    return poses


def _project(points: np.ndarray, world_from_cam_r: np.ndarray, centre: np.ndarray, rng: np.random.Generator):
    cam = (points - centre) @ world_from_cam_r  # rows: cam coordinates
    front = cam[:, 2] > 0.3
    uv = np.full((len(points), 2), -1.0)
    uv[front] = FOCAL * cam[front, :2] / cam[front, 2:3] + [WIDTH / 2, HEIGHT / 2]
    inside = front & (uv[:, 0] > 1) & (uv[:, 0] < WIDTH - 1) & (uv[:, 1] > 1) & (uv[:, 1] < HEIGHT - 1)
    ids = np.nonzero(inside)[0]
    rng.shuffle(ids)
    return ids, uv[ids] + rng.normal(0, 0.3, (len(ids), 2))


def _write_database(path: Path, rigs: dict[str, dict], points: np.ndarray, rng: np.random.Generator):
    """rigs: rig -> frame -> (world_from_rig rotation, centre). Every image's keypoints are its visible points; pairs
    of images with at least 30 shared points are matched and verified."""
    database = pycolmap.Database.open(str(path))
    cameras, observed, ids = {}, {}, {}
    configs = []
    for rig, frames in rigs.items():
        for camera_name, cam_from_rig in (("camera0", pycolmap.Rigid3d()), ("camera1", CAM1_FROM_RIG)):
            camera = pycolmap.Camera(model="PINHOLE", width=WIDTH, height=HEIGHT,
                                     params=[FOCAL, FOCAL, WIDTH / 2, HEIGHT / 2])
            camera_id = database.write_camera(camera)
            camera.camera_id = camera_id
            for frame, (rotation, centre) in frames.items():
                name = f"{rig}/{camera_name}/{frame}.jpg"
                world_from_cam = rotation @ cam_from_rig.rotation.matrix().T
                point_ids, uv = _project(points, world_from_cam, centre, rng)
                image_id = database.write_image(pycolmap.Image(name=name, camera_id=camera_id))
                database.write_keypoints(image_id, uv.astype(np.float32))
                cameras[name], observed[name], ids[name] = camera, (point_ids, uv), image_id
        configs.append(pycolmap.RigConfig(cameras=[
            pycolmap.RigConfigCamera(image_prefix=f"{rig}/camera0/", ref_sensor=True, cam_from_rig=pycolmap.Rigid3d()),
            pycolmap.RigConfigCamera(image_prefix=f"{rig}/camera1/", ref_sensor=False, cam_from_rig=CAM1_FROM_RIG),
        ]))
    apply_rig_config(configs, database)
    names = sorted(observed)
    pairs = []
    options = pycolmap.TwoViewGeometryOptions()
    for i, a in enumerate(names):
        index_a = {p: k for k, p in enumerate(observed[a][0])}
        for b in names[i + 1:]:
            shared = [(index_a[p], k) for k, p in enumerate(observed[b][0]) if p in index_a]
            if len(shared) < 30:
                continue
            matches = np.asarray(shared, dtype=np.uint32)
            database.write_matches(ids[a], ids[b], matches)
            geometry = estimate_two_view_geometry(cameras[a], observed[a][1], cameras[b], observed[b][1], matches,
                                                  options)
            database.write_two_view_geometry(ids[a], ids[b], geometry)
            pairs.append((a, b))
    database.close()
    return pairs


def _options() -> pycolmap.IncrementalPipelineOptions:
    options = pycolmap.IncrementalPipelineOptions()
    options.ba_use_gpu = False
    options.num_threads = 2
    return options


def _priors(rigs: dict[str, dict]) -> dict[str, tuple[np.ndarray, np.ndarray]]:
    return {f"{rig}/{frame}": pose for rig, frames in rigs.items() for frame, pose in frames.items()}


def _centres(reconstruction: pycolmap.Reconstruction, rig: str) -> dict[str, np.ndarray]:
    out = {}
    for image in reconstruction.images.values():
        if image.name.startswith(f"{rig}/camera0/") and image.has_pose:
            out[image.name.split("/")[2].rsplit(".", 1)[0]] = image.projection_center()
    return out


class MergeNewTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        rng = np.random.default_rng(0)
        cls.tmp = tempfile.TemporaryDirectory()
        root = Path(cls.tmp.name)
        cls.points = _room(rng)
        cls.map_rigs = {"rig0": _path(14, np.array([-3.0, -1.5, -3.0]), np.array([3.0, -1.5, 3.0]), 0, 180)}
        cls.new_rig = {"rig1": _path(10, np.array([3.0, -1.4, -2.5]), np.array([-2.5, -1.6, 2.5]), 90, 300)}
        # The map: built from its exact poses by the prior mapper, as a merge builds it.
        _write_database(root / "map.db", cls.map_rigs, cls.points, np.random.default_rng(1))
        (root / "images").mkdir()
        cls.base = prior_pose_mapping(root / "map.db", root / "images", root / "map", _priors(cls.map_rigs), _options(),
                                      0.1)[0]
        cls.base_frames = {f: cls.base.frame(f).rig_from_world.matrix().copy() for f in cls.base.reg_frame_ids()}
        cls.base_points = {p: cls.base.point3D(p).xyz.copy() for p in cls.base.point3D_ids()}
        # The merge: the same map images (same keypoints) and the new recording.
        all_rigs = cls.map_rigs | cls.new_rig
        cls.pairs = _write_database(root / "merge.db", all_rigs, cls.points, np.random.default_rng(1))
        noisy = {}
        rng2 = np.random.default_rng(2)
        for frame, (rotation, centre) in cls.new_rig["rig1"].items():
            error = Rotation.from_rotvec(np.radians(3.0) * rng2.normal(size=3) / np.sqrt(3)).as_matrix()
            noisy[f"rig1/{frame}"] = (error @ rotation, centre + rng2.normal(0, 0.3 / np.sqrt(3), 3))
        cls.merged = copy.deepcopy(cls.base)
        cls.result = merge_new_mapping(root / "merge.db", root / "images", root / "out", cls.merged,
                                       frozenset({"rig1"}), noisy, _options(), 0.5, log=print)[0]

    @classmethod
    def tearDownClass(cls) -> None:
        cls.tmp.cleanup()

    def test_new_frames_reach_true_poses(self) -> None:
        got = _centres(self.result, "rig1")
        self.assertGreaterEqual(len(got), 9)
        errors = [np.linalg.norm(got[f] - self.new_rig["rig1"][f][1]) for f in got]
        self.assertLess(max(errors), 0.05, errors)

    def test_map_does_not_move(self) -> None:
        for frame_id, matrix in self.base_frames.items():
            np.testing.assert_array_equal(self.result.frame(frame_id).rig_from_world.matrix(), matrix)
        for point_id, xyz in self.base_points.items():
            self.assertTrue(self.result.exists_point3D(point_id))
            np.testing.assert_array_equal(self.result.point3D(point_id).xyz, xyz)

    def test_new_images_observe_map_points(self) -> None:
        new_ids = {i for i, image in self.result.images.items() if image.name.startswith("rig1/")}
        self.assertEqual(len(new_ids), 20)
        shared = sum(1 for p in self.base_points
                     if any(e.image_id in new_ids for e in self.result.point3D(p).track.elements))
        self.assertGreater(shared, 100)
        self.assertGreater(self.result.num_points3D(), len(self.base_points))
        # every track element points at a keypoint that names this point
        for point_id in list(self.result.point3D_ids())[:2000]:
            for element in self.result.point3D(point_id).track.elements:
                self.assertEqual(self.result.image(element.image_id).point2D(element.point2D_idx).point3D_id, point_id)

    def test_model_round_trip(self) -> None:
        with tempfile.TemporaryDirectory() as out:
            self.result.write_text(out)
            again = pycolmap.Reconstruction(out)
        self.assertEqual(again.num_reg_frames(), self.result.num_reg_frames())
        self.assertEqual(again.num_points3D(), self.result.num_points3D())


class SplitPairsTest(unittest.TestCase):
    def test_only_pairs_with_a_new_image(self) -> None:
        pairs = [("rig0/camera0/1.jpg", "rig0/camera1/2.jpg"), ("rig0/camera0/1.jpg", "rig2/camera0/5.jpg"),
                 ("rig2/camera1/6.jpg", "rig2/camera0/5.jpg"), ("rig1/camera3/9.jpg", "rig0/camera1/2.jpg")]
        kept, ring = split_pairs(pairs, frozenset({"rig2"}))
        self.assertEqual(kept, pairs[1:3])
        self.assertEqual(ring, {("rig0", "1")})


class ExtendCheckpointsTest(unittest.TestCase):
    """This build's checkpoints are the base map's with the new images and pairs added (a later merge needs them)."""

    def test_extend_features_and_matches(self) -> None:
        from unittest import mock

        from reconstructor import checkpoints
        from tests.test_memory_fixes import FileStorage

        with tempfile.TemporaryDirectory() as d, mock.patch.object(checkpoints, "LOCAL_DIR", Path(d) / "local"), \
                mock.patch.object(checkpoints, "KEEP", True):
            storage = FileStorage(Path(d) / "s3")
            rng = np.random.default_rng(0)

            def features(names):
                return ({n: rng.random((20, 2), dtype=np.float32) for n in names},
                        {n: rng.random((20, 8)).astype(np.float16) for n in names},
                        {n: rng.random((2, 4), dtype=np.float32) for n in names}, {n: (480, 640) for n in names})

            old, new = [f"rig0/camera0/{t}.jpg" for t in range(4)], [f"rig1/camera0/{t}.jpg" for t in range(3)]
            base_f, new_f = features(old), features(new)
            checkpoints.save_features(storage, "b", "base", *base_f)
            old_m = {(old[0], old[1]): (np.arange(3), np.arange(3))}
            new_m = {(old[1], new[0]): (np.arange(4), np.arange(4)[::-1].copy())}
            checkpoints.save_matches(storage, "b", "base", old_m)
            checkpoints.extend_features(storage, "b", "base", "merged", *new_f)
            checkpoints.extend_matches(storage, "b", "base", "merged", new_m)
            k, desc, g, sizes = checkpoints.load_features(storage, "b", "merged", reuse=True)
            self.assertEqual(set(k), set(old) | set(new))
            for n in old:
                np.testing.assert_array_equal(k[n], base_f[0][n])
                np.testing.assert_array_equal(desc[n], base_f[1][n])
            for n in new:
                np.testing.assert_array_equal(g[n], new_f[2][n])
            subset = checkpoints.load_features(storage, "b", "merged", reuse=True, names={new[1], old[2]})
            self.assertEqual(set(subset[0]), {new[1], old[2]})
            matches = checkpoints.load_matches(storage, "b", "merged", reuse=True)
            self.assertEqual(set(matches), set(old_m) | set(new_m))
            np.testing.assert_array_equal(matches[(old[1], new[0])][1], new_m[(old[1], new[0])][1])
            only = checkpoints.load_matches(storage, "b", "merged", reuse=True, pairs={(old[0], old[1])})
            self.assertEqual(set(only), set(old_m))


class WorkingRigsTest(unittest.TestCase):
    def test_ring_frames_only(self) -> None:
        from types import SimpleNamespace

        from reconstructor.run_reconstruction import _working_rigs

        rigs = {"rig0": SimpleNamespace(frame_poses={"1": 1, "2": 2, "3": 3}), "rig1": SimpleNamespace(frame_poses={"9": 9}),
                "rig2": SimpleNamespace(frame_poses={"5": 5, "6": 6})}
        out = _working_rigs(rigs, frozenset({"rig2"}), {("rig0", "2")})
        self.assertEqual({r: list(v.frame_poses) for r, v in out.items()}, {"rig0": ["2"], "rig2": ["5", "6"]})
        self.assertEqual(list(rigs["rig0"].frame_poses), ["1", "2", "3"])  # the full rigs are not changed


class MergeRequestTest(unittest.TestCase):
    def test_read(self) -> None:
        with tempfile.TemporaryDirectory() as d:
            self.assertIsNone(read_merge_request(Path(d)))
            (Path(d) / REUSE_FILE).write_text(json.dumps({"base_reconstruction_id": "abc"}))
            self.assertIsNone(read_merge_request(Path(d)))
            (Path(d) / REUSE_FILE).write_text(json.dumps({"base_reconstruction_id": "abc", "mapper_mode": MERGE_NEW,
                                                          "new_rigs": ["rig3"]}))
            request = read_merge_request(Path(d))
            self.assertEqual((request.base_id, request.new_rigs), ("abc", frozenset({"rig3"})))


if __name__ == "__main__":
    unittest.main()
