# Distorted query cameras (src/rectify.py): a fisheye or OPENCV image is made into a pinhole image with the real
# camera's axes, so the pose found in it is the real camera's pose.

from io import BytesIO

import cv2
import numpy as np
import pytest
from core.camera_config import CameraConfig
from PIL import Image
from pycolmap import AbsolutePoseEstimationOptions, Camera, RANSACOptions, estimate_and_refine_absolute_pose
from pydantic import ValidationError
from scipy.spatial.transform import Rotation

import src.rectify as rectify_module
from src.rectify import CameraImageMismatch, rectified_camera, rectify, scaled_intrinsics

W, H = 800, 600
# An ESP32-P4 class fisheye: equidistant model, about 160 degrees across the image width.
FISHEYE = CameraConfig(
    width=W,
    height=H,
    orientation="TOP_LEFT",
    fx=284.1,
    fy=284.3,
    cx=401.7,
    cy=297.2,
    model="OPENCV_FISHEYE",
    distortion=[0.0213, -0.0049, 0.0011, -0.0002],
)
RADTAN = CameraConfig(
    width=W,
    height=H,
    orientation="TOP_LEFT",
    fx=420.0,
    fy=421.0,
    cx=398.0,
    cy=303.0,
    model="OPENCV",
    distortion=[-0.28, 0.07, 0.0008, -0.0005],
)


def test_pinhole_passes_through_unchanged():
    camera = CameraConfig(width=640, height=480, orientation="RIGHT_TOP", fx=463.0, fy=463.0, cx=323.3, cy=240.8)
    image = _jpeg(np.zeros((480, 640, 3), np.uint8))
    pinhole, query = rectify(camera, image)
    assert query is image
    assert pinhole.model_dump() == {
        "width": 640,
        "height": 480,
        "orientation": "RIGHT_TOP",
        "fx": 463.0,
        "fy": 463.0,
        "cx": 323.3,
        "cy": 240.8,
    }


def test_pinhole_scaled_to_an_image_of_the_same_aspect_ratio():
    camera = CameraConfig(width=1280, height=960, orientation="TOP_LEFT", fx=926.0, fy=926.0, cx=646.6, cy=481.6)
    pinhole, _ = rectify(camera, _jpeg(np.zeros((480, 640, 3), np.uint8)))
    assert (pinhole.width, pinhole.height, pinhole.fx, pinhole.cx, pinhole.cy) == (640, 480, 463.0, 323.3, 240.8)


def test_pinhole_of_another_aspect_ratio_is_used_as_sent():
    camera = CameraConfig(width=640, height=640, orientation="TOP_LEFT", fx=463.0, fy=463.0, cx=320.0, cy=320.0)
    pinhole, _ = rectify(camera, _jpeg(np.zeros((480, 640, 3), np.uint8)))
    assert (pinhole.width, pinhole.height) == (640, 640)


def test_distorted_image_of_another_aspect_ratio_is_refused():
    with pytest.raises(CameraImageMismatch):
        rectify(FISHEYE, _jpeg(np.zeros((480, 800, 3), np.uint8)))


def test_intrinsics_scale_with_the_image():
    matrix, distortion = scaled_intrinsics(FISHEYE, 400, 300)
    assert matrix[0, 0] == pytest.approx(FISHEYE.fx / 2) and matrix[1, 2] == pytest.approx(FISHEYE.cy / 2)
    assert list(distortion) == FISHEYE.distortion  # equidistant coefficients have no unit


@pytest.mark.parametrize(
    ("model", "coefficients", "ok"),
    [
        ("PINHOLE", [], True),
        ("PINHOLE", [0.1], False),
        ("OPENCV", [0.1, 0.0, 0.0, 0.0], True),
        ("OPENCV", [0.1, 0.0], False),
        ("OPENCV_FISHEYE", [0.0, 0.0, 0.0, 0.0], True),
        ("OPENCV_FISHEYE", [0.0, 0.0, 0.0, 0.0, 0.0], False),
    ],
)
def test_coefficient_count_per_model(model: str, coefficients: list[float], ok: bool):
    fields = {"width": W, "height": H, "orientation": "TOP_LEFT", "fx": 300.0, "fy": 300.0, "cx": 400.0, "cy": 300.0}
    if ok:
        CameraConfig.model_validate({**fields, "model": model, "distortion": coefficients})
    else:
        with pytest.raises(ValidationError):
            CameraConfig.model_validate({**fields, "model": model, "distortion": coefficients})


def test_rectified_field_of_view_limits():
    for hfov in (59.0, 131.0):
        with pytest.raises(ValidationError):
            CameraConfig.model_validate({**FISHEYE.model_dump(), "rectified_hfov_deg": hfov})


def test_params_hash_is_the_geometry():
    same = CameraConfig.model_validate(FISHEYE.model_dump())
    assert same.params_hash() == FISHEYE.params_hash()
    other = CameraConfig.model_validate({**FISHEYE.model_dump(), "rectified_hfov_deg": 120.0})
    assert other.params_hash() != FISHEYE.params_hash()


def test_rectified_camera_has_the_field_of_view_and_a_centred_axis():
    pinhole = rectified_camera(FISHEYE, W, H)
    assert 2 * np.degrees(np.arctan((W / 2) / pinhole.fx)) == pytest.approx(100.0)
    assert (pinhole.cx, pinhole.cy) == ((W - 1) / 2, (H - 1) / 2)


def test_rectified_fisheye_image_is_the_pinhole_image_of_the_scene():
    # A textured plane seen by the fisheye camera; its rectified image is compared with a direct pinhole rendering of
    # the same plane with the rectified camera.
    fisheye_image = _render_plane(_fisheye_rays(FISHEYE))
    pinhole, rectified = rectify(FISHEYE, _png(fisheye_image))
    assert isinstance(rectified, Image.Image)
    k = np.array([[pinhole.fx, 0, pinhole.cx], [0, pinhole.fy, pinhole.cy], [0, 0, 1]])
    expected = _render_plane(_pinhole_rays(k, W, H))
    got = np.asarray(rectified).astype(float)
    inside = (expected.sum(axis=2) > 0) & (got.sum(axis=2) > 0)
    assert inside.mean() > 0.9
    assert np.abs(got - expected)[inside].mean() < 4.0  # of 255: interpolation only


@pytest.mark.parametrize("camera", [FISHEYE, RADTAN], ids=["OPENCV_FISHEYE", "OPENCV"])
@pytest.mark.parametrize("hfov", [90.0, 100.0, 120.0])
def test_pose_in_the_rectified_image_is_the_real_camera_pose(camera: CameraConfig, hfov: float):
    camera = CameraConfig.model_validate({**camera.model_dump(), "rectified_hfov_deg": hfov})
    rng = np.random.default_rng(7)
    camera_from_world = Rotation.from_euler("xyz", [8.0, -25.0, 4.0], degrees=True)
    translation = np.array([0.3, -0.2, 1.1])
    # Small spheres in front of the camera, inside a cone of 40 degrees around the optical axis.
    directions = rng.normal(size=(60, 3)) * [0.35, 0.3, 0.0] + [0, 0, 1]
    in_camera = directions / np.linalg.norm(directions, axis=1, keepdims=True) * rng.uniform(2.0, 6.0, (60, 1))
    centres = camera_from_world.inv().apply(in_camera - translation)
    image = _render_spheres(camera, in_camera, radius=0.025)
    pinhole, rectified = rectify(camera, _png(image))
    k = np.array([[pinhole.fx, 0, pinhole.cx], [0, pinhole.fy, pinhole.cy], [0, 0, 1]])
    points2d, points3d = _blob_correspondences(np.asarray(rectified), k, in_camera, centres)
    assert len(points2d) >= 30
    colmap_camera = Camera(
        width=pinhole.width,
        height=pinhole.height,
        model="PINHOLE",
        params=[pinhole.fx, pinhole.fy, pinhole.cx, pinhole.cy],
    )
    options = AbsolutePoseEstimationOptions()
    options.ransac = RANSACOptions()
    options.ransac.max_error = 2.0
    result = estimate_and_refine_absolute_pose(points2d, points3d, colmap_camera, options)
    assert result is not None
    pose = result["cam_from_world"]
    rotation_error = Rotation.from_matrix(pose.rotation.matrix() @ camera_from_world.as_matrix().T).magnitude()
    assert np.degrees(rotation_error) < 0.3
    assert np.linalg.norm(np.asarray(pose.translation) - translation) < 0.02


def test_remap_tables_are_cached():
    image = _png(np.zeros((H, W, 3), np.uint8))
    rectify(FISHEYE, image)
    assert (FISHEYE.params_hash(), W, H) in rectify_module.remap_cache


def _jpeg(rgb: np.ndarray) -> bytes:
    out = BytesIO()
    Image.fromarray(rgb).save(out, format="JPEG", quality=95)
    return out.getvalue()


def _png(rgb: np.ndarray) -> bytes:
    out = BytesIO()
    Image.fromarray(rgb).save(out, format="PNG")
    return out.getvalue()


def _fisheye_rays(camera: CameraConfig) -> np.ndarray:
    k = np.array([[camera.fx, 0, camera.cx], [0, camera.fy, camera.cy], [0, 0, 1]])
    pixels = np.stack(np.meshgrid(np.arange(camera.width), np.arange(camera.height)), axis=-1).reshape(-1, 1, 2)
    normalized = cv2.fisheye.undistortPoints(pixels.astype(np.float64), k, np.asarray(camera.distortion)).reshape(-1, 2)
    rays = np.concatenate([normalized, np.ones((len(normalized), 1))], axis=1)
    return rays.reshape(camera.height, camera.width, 3)


def _pinhole_rays(k: np.ndarray, width: int, height: int) -> np.ndarray:
    pixels = np.stack(np.meshgrid(np.arange(width), np.arange(height)), axis=-1).astype(float)
    homogeneous = np.concatenate([pixels, np.ones((height, width, 1))], axis=-1)
    return homogeneous @ np.linalg.inv(k).T


# A plane 2 m in front of the camera with a smooth colour texture; rays that miss it are black.
def _render_plane(rays: np.ndarray) -> np.ndarray:
    depth = 2.0
    with np.errstate(divide="ignore", invalid="ignore"):
        scale = depth / rays[..., 2]
    hit = np.isfinite(scale) & (scale > 0) & (rays[..., 2] > 0.05)
    x, y = rays[..., 0] * scale, rays[..., 1] * scale
    texture = np.stack(
        [
            128 + 100 * np.sin(1.3 * x) * np.cos(1.1 * y),
            128 + 100 * np.sin(0.9 * x + 1.7 * y),
            128 + 100 * np.cos(1.6 * x - 0.6 * y),
        ],
        axis=-1,
    )
    inside = hit & (np.abs(x) < 6) & (np.abs(y) < 6)
    return np.where(inside[..., None], texture, 0).clip(0, 255).astype(np.uint8)


# White spheres on black, seen by the distorted camera (ray-sphere intersection for each pixel).
def _render_spheres(camera: CameraConfig, centres: np.ndarray, radius: float) -> np.ndarray:
    k = np.array([[camera.fx, 0, camera.cx], [0, camera.fy, camera.cy], [0, 0, 1]])
    pixels = np.stack(np.meshgrid(np.arange(camera.width), np.arange(camera.height)), axis=-1).reshape(-1, 1, 2)
    pixels = pixels.astype(np.float64)
    if camera.model == "OPENCV_FISHEYE":
        normalized = cv2.fisheye.undistortPoints(pixels, k, np.asarray(camera.distortion))
    else:
        criteria = (cv2.TERM_CRITERIA_COUNT | cv2.TERM_CRITERIA_EPS, 40, 1e-9)
        normalized = cv2.undistortPointsIter(pixels, k, np.asarray(camera.distortion), None, None, criteria)
    rays = np.concatenate([normalized.reshape(-1, 2), np.ones((pixels.shape[0], 1))], axis=1)
    rays /= np.linalg.norm(rays, axis=1, keepdims=True)
    lit = np.zeros(len(rays), bool)
    for centre in centres:
        along = rays @ centre
        lit |= (along > 0) & (np.sum(centre**2) - along**2 < radius**2)
    image = (lit.reshape(camera.height, camera.width) * 255).astype(np.uint8)
    return np.repeat(image[..., None], 3, axis=2)


# The centroid of each bright blob, paired with the sphere whose centre projects nearest to it.
def _blob_correspondences(
    rectified: np.ndarray, k: np.ndarray, in_camera: np.ndarray, centres: np.ndarray
) -> tuple[np.ndarray, np.ndarray]:
    gray = cv2.cvtColor(rectified, cv2.COLOR_RGB2GRAY)
    count, _, stats, centroids = cv2.connectedComponentsWithStats((gray > 127).astype(np.uint8))
    projected = (in_camera @ k.T)[:, :2] / in_camera[:, 2:3]
    points2d, points3d = [], []
    for label in range(1, count):
        if stats[label, cv2.CC_STAT_AREA] < 4:
            continue
        distances = np.linalg.norm(projected - centroids[label], axis=1)
        nearest = int(np.argmin(distances))
        if distances[nearest] < 3.0 and np.sort(distances)[1] > 10.0:
            points2d.append(centroids[label])
            points3d.append(centres[nearest])
    return np.asarray(points2d, dtype=np.float64), np.asarray(points3d, dtype=np.float64)
