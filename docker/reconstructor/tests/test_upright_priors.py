"""Task #798: a phone capture held in portrait (camera_config orientation RIGHT_TOP) holds the sensor images and the AR
poses of the sensor camera; the reconstructor turns the images upright. A synthetic room: the phone walks a 5 m loop,
its frames.csv has the sensor poses (2 cm, 1 degree AR noise), the database has the upright images' keypoints. With the
frame poses turned upright (turn_priors_upright) the prior-pose mapper gives a metric map: scale within 2 % of the AR
poses, rotations those of the upright camera. Without the turn the priors are 90 degrees off in roll."""

from __future__ import annotations

import tempfile
import unittest
from pathlib import Path

import numpy as np
import pycolmap
from PIL import Image
from core.axis_convention import AxisConvention
from core.camera_config import PinholeCameraConfig
from core.capture_session_manifest import RigCameraConfig, RigConfig
from core.image_preprocess import _orient, canonicalize_intrinsics  # noqa: PLC2701
from core.transform import Float3, Float4
from pycolmap._core import apply_rig_config, estimate_two_view_geometry  # noqa: PLC2701
from scipy.spatial.transform import Rotation
from tests.test_merge_new import _options, _room

from reconstructor.prior_mapper import prior_pose_mapping
from reconstructor.rig import Rig
from reconstructor.run_reconstruction import UPRIGHT_FROM_SENSOR, turn_priors_upright

# The sensor image is landscape 640 x 480; turned upright (RIGHT_TOP) it is portrait 480 x 640.
SENSOR_W, SENSOR_H, FOCAL = 640, 480, 320.0
PHONE_SIGMA_M = 2.0  # the pose prior rule's sigma for phone AR poses


def _camera(orientation: str) -> PinholeCameraConfig:
    return PinholeCameraConfig(width=SENSOR_W, height=SENSOR_H, orientation=orientation, fx=FOCAL, fy=FOCAL,
                               cx=SENSOR_W / 2, cy=SENSOR_H / 2)


def _rig_config(orientation: str) -> RigConfig:
    return RigConfig(id="rig0", cameras=[RigCameraConfig(
        id="camera0", ref_sensor=True, rotation=Float4(w=1.0, x=0.0, y=0.0, z=0.0),
        translation=Float3(x=0.0, y=0.0, z=0.0), camera_config=_camera(orientation))])


def _upright_loop(count: int) -> dict[str, tuple[np.ndarray, np.ndarray]]:
    # world_from_upright camera (y down, looking out of a 5 m x 4.6 m loop, as the 28 Palomas capture), frame -> pose
    poses = {}
    for i in range(count):
        a = 2 * np.pi * i / count
        centre = np.array([2.5 * np.cos(a), -1.4, 2.3 * np.sin(a)])
        yaw = np.degrees(-a) + 90.0  # looking outwards, along the radius
        poses[str(1000 * (i + 1))] = (Rotation.from_euler("y", yaw, degrees=True).as_matrix(), centre)
    return poses


def _frames_csv(sensor_poses: dict[str, tuple[np.ndarray, np.ndarray]]) -> str:
    rows = ["timestamp,tx,ty,tz,qx,qy,qz,qw"]
    for frame, (rotation, centre) in sensor_poses.items():
        q = Rotation.from_matrix(rotation).as_quat()
        rows.append(f"{frame},{centre[0]},{centre[1]},{centre[2]},{q[0]},{q[1]},{q[2]},{q[3]}")
    return "\n".join(rows)


def _write_database(path: Path, camera: pycolmap.Camera, upright: dict, points: np.ndarray,
                    rng: np.random.Generator) -> None:
    # Keypoints of the upright images (the reconstructor extracts features from the turned images).
    database = pycolmap.Database.open(str(path))
    camera_id = database.write_camera(camera)
    camera.camera_id = camera_id
    observed, ids = {}, {}
    for frame, (rotation, centre) in upright.items():
        cam = (points - centre) @ rotation
        front = cam[:, 2] > 0.3
        uv = np.full((len(points), 2), -1.0)
        fx, fy, cx, cy = camera.params
        uv[front] = cam[front, :2] / cam[front, 2:3] * [fx, fy] + [cx, cy]
        inside = front & (uv[:, 0] > 1) & (uv[:, 0] < camera.width - 1) & (uv[:, 1] > 1) & (uv[:, 1] < camera.height - 1)
        point_ids = np.nonzero(inside)[0]
        keypoints = uv[point_ids] + rng.normal(0, 0.3, (len(point_ids), 2))
        name = f"rig0/camera0/{frame}.jpg"
        image_id = database.write_image(pycolmap.Image(name=name, camera_id=camera_id))
        database.write_keypoints(image_id, keypoints.astype(np.float32))
        observed[name], ids[name] = (point_ids, keypoints), image_id
    apply_rig_config([pycolmap.RigConfig(cameras=[pycolmap.RigConfigCamera(
        image_prefix="rig0/camera0/", ref_sensor=True, cam_from_rig=pycolmap.Rigid3d())])], database)
    names = sorted(observed)
    for i, a in enumerate(names):
        index_a = {p: k for k, p in enumerate(observed[a][0])}
        for b in names[i + 1:]:
            shared = [(index_a[p], k) for k, p in enumerate(observed[b][0]) if p in index_a]
            if len(shared) < 30:
                continue
            matches = np.asarray(shared, dtype=np.uint32)
            database.write_matches(ids[a], ids[b], matches)
            database.write_two_view_geometry(ids[a], ids[b], estimate_two_view_geometry(
                camera, observed[a][1], camera, observed[b][1], matches, pycolmap.TwoViewGeometryOptions()))
    database.close()


def _similarity_scale(source: np.ndarray, target: np.ndarray) -> tuple[float, float]:
    # Umeyama scale target/source and the median residual (m) of the fit
    ms, mt = source.mean(0), target.mean(0)
    s0, t0 = source - ms, target - mt
    u, singular, vt = np.linalg.svd(t0.T @ s0)
    d = np.array([1.0, 1.0, np.sign(np.linalg.det(u @ vt))])
    rotation = u @ np.diag(d) @ vt
    scale = float((singular * d).sum() / (s0**2).sum())
    residuals = np.linalg.norm(scale * s0 @ rotation.T - t0, axis=1)
    return scale, float(np.median(residuals))


class TurnTest(unittest.TestCase):
    def test_portrait_poses_turn_to_the_upright_camera(self) -> None:
        upright = _upright_loop(4)
        turn = UPRIGHT_FROM_SENSOR["RIGHT_TOP"]
        sensor = {f: (r @ turn, c) for f, (r, c) in upright.items()}
        rig = Rig(_rig_config("RIGHT_TOP"), AxisConvention.OPENCV, _frames_csv(sensor))
        self.assertIn("turned upright", turn_priors_upright(rig) or "")
        for frame, (rotation, centre) in upright.items():
            np.testing.assert_allclose(rig.frame_poses[frame].rotation, rotation, atol=1e-9)
            np.testing.assert_allclose(rig.frame_poses[frame].translation, centre, atol=1e-9)

    def test_upright_and_mirror_orientations_are_not_turned(self) -> None:
        poses = _upright_loop(3)
        for orientation in ("TOP_LEFT", "TOP_RIGHT"):
            rig = Rig(_rig_config(orientation), AxisConvention.OPENCV, _frames_csv(poses))
            self.assertIsNone(turn_priors_upright(rig))
            for frame, (rotation, _) in poses.items():
                np.testing.assert_allclose(rig.frame_poses[frame].rotation, rotation, atol=1e-9)

    def test_turn_matches_the_turned_image(self) -> None:
        # A point seen by the sensor camera at pixel (u, v) is at the upright pixel the image turn puts it at.
        for orientation, turn in UPRIGHT_FROM_SENSOR.items():
            width, height, fx, fy, cx, cy = canonicalize_intrinsics(_camera(orientation), shorter_side=SENSOR_H)
            point_sensor = np.array([0.7, -0.4, 2.0])
            u, v = FOCAL * point_sensor[:2] / point_sensor[2] + [SENSOR_W / 2, SENSOR_H / 2]
            point_upright = turn @ point_sensor
            u2, v2 = fx * point_upright[0] / point_upright[2] + cx, fy * point_upright[1] / point_upright[2] + cy
            image = Image.new("L", (SENSOR_W, SENSOR_H))
            image.putpixel((int(u), int(v)), 255)
            turned = np.asarray(_orient(image, orientation))
            self.assertEqual(turned.shape, (height, width))
            row, col = np.argwhere(turned == 255)[0]
            self.assertLessEqual(abs(col - u2), 1.0, orientation)
            self.assertLessEqual(abs(row - v2), 1.0, orientation)


class PhoneMapScaleTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        rng = np.random.default_rng(0)
        cls.tmp = tempfile.TemporaryDirectory()
        root = Path(cls.tmp.name)
        points = _room(rng)
        cls.upright = _upright_loop(40)
        turn = UPRIGHT_FROM_SENSOR["RIGHT_TOP"]
        noise = np.random.default_rng(3)
        # frames.csv: the AR poses of the sensor camera, with AR odometry noise
        cls.sensor = {
            f: (Rotation.from_rotvec(np.radians(1.0) * noise.normal(size=3) / np.sqrt(3)).as_matrix() @ r @ turn,
                c + noise.normal(0, 0.02, 3))
            for f, (r, c) in cls.upright.items()
        }
        csv = _frames_csv(cls.sensor)
        cls.rig = Rig(_rig_config("RIGHT_TOP"), AxisConvention.OPENCV, csv)
        camera = cls.rig.cameras["camera0"][1]
        cls.assert_portrait = (camera.width, camera.height)
        _write_database(root / "map.db", camera, cls.upright, points, np.random.default_rng(1))
        (root / "images").mkdir()
        turn_priors_upright(cls.rig)
        priors = {f"rig0/{f}": (t.rotation, t.translation) for f, t in cls.rig.frame_poses.items()}
        cls.result = prior_pose_mapping(root / "map.db", root / "images", root / "map", priors, _options(),
                                        PHONE_SIGMA_M)[0]

    @classmethod
    def tearDownClass(cls) -> None:
        cls.tmp.cleanup()

    def test_images_are_portrait(self) -> None:
        width, height = self.assert_portrait
        self.assertAlmostEqual(height / width, SENSOR_W / SENSOR_H, places=2)

    def test_map_scale_matches_the_ar_poses(self) -> None:
        solved, ar = [], []
        for image in self.result.images.values():
            if image.has_pose:
                frame = image.name.split("/")[2].rsplit(".", 1)[0]
                solved.append(image.projection_center())
                ar.append(self.sensor[frame][1])
        self.assertGreaterEqual(len(solved), 36)
        scale, residual = _similarity_scale(np.array(ar), np.array(solved))
        self.assertLess(abs(scale - 1.0), 0.02, f"map scale {scale:.4f} of the AR poses")
        self.assertLess(residual, 0.05, f"median residual {residual:.3f} m")

    def test_cameras_are_upright(self) -> None:
        errors = []
        for image in self.result.images.values():
            if image.has_pose:
                frame = image.name.split("/")[2].rsplit(".", 1)[0]
                world_from_cam = image.cam_from_world().inverse().rotation.matrix()
                errors.append(np.degrees(Rotation.from_matrix(world_from_cam @ self.upright[frame][0].T).magnitude()))
        self.assertLess(float(np.median(errors)), 2.0)


if __name__ == "__main__":
    unittest.main()
