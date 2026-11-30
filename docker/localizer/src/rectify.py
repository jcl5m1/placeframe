from __future__ import annotations

from collections import OrderedDict
from io import BytesIO
from math import radians, tan
from threading import Lock

import cv2
import numpy as np
from core.camera_config import CameraConfig, PinholeCameraConfig
from PIL import Image as PILImage

# An image of another size than its camera's calibration is accepted when its aspect ratio is the same within this
# fraction; the intrinsics are then scaled to the image.
ASPECT_TOLERANCE = 0.01
# Remap tables of the most recently used (camera, image size) pairs: 2 x 4 bytes a pixel, about 4 MB for 800 x 600.
REMAP_CACHE_SIZE = 16


remap_cache: OrderedDict[tuple[str, int, int], tuple[np.ndarray, np.ndarray]] = OrderedDict()
_cache_lock = Lock()


class CameraImageMismatch(ValueError):
    pass


# The query image as a pinhole image and its pinhole camera. A PINHOLE camera is passed through (the image stays the
# encoded bytes). A distorted image is remapped to a pinhole image of the same size with the horizontal field of view
# rectified_hfov_deg, its principal point at the image centre and the axes of the real camera (no rotation): a pose
# estimated in the rectified image is the pose of the real camera.
def rectify(camera: CameraConfig, image_buffer: bytes) -> tuple[PinholeCameraConfig, bytes | PILImage.Image]:
    if camera.model == "PINHOLE":
        with PILImage.open(BytesIO(image_buffer)) as header:  # reads the header only
            size = header.size
        return _pinhole(camera, *size), image_buffer
    with PILImage.open(BytesIO(image_buffer)) as decoded:
        rgb = np.asarray(decoded.convert("RGB"))
    height, width = rgb.shape[:2]
    pinhole = rectified_camera(camera, width, height)
    map1, map2 = _remap_tables(camera, width, height, pinhole)
    rectified = cv2.remap(rgb, map1, map2, interpolation=cv2.INTER_LINEAR, borderMode=cv2.BORDER_CONSTANT)
    return pinhole, PILImage.fromarray(rectified)


def rectified_camera(camera: CameraConfig, width: int, height: int) -> PinholeCameraConfig:
    focal = (width / 2) / tan(radians(camera.rectified_hfov_deg) / 2)
    return PinholeCameraConfig(
        width=width,
        height=height,
        orientation=camera.orientation,
        fx=focal,
        fy=focal,
        cx=(width - 1) / 2,
        cy=(height - 1) / 2,
    )


# A pinhole camera for an image of another size with the same aspect ratio is scaled to the image. With another aspect
# ratio it is used as it is, as before camera models existed.
def _pinhole(camera: CameraConfig, width: int, height: int) -> PinholeCameraConfig:
    pinhole = PinholeCameraConfig.model_validate(camera.model_dump(include=set(PinholeCameraConfig.model_fields)))
    if (width, height) == (camera.width, camera.height):
        return pinhole
    try:
        matrix, _ = scaled_intrinsics(camera, width, height)
    except CameraImageMismatch:
        return pinhole
    return pinhole.model_copy(
        update={
            "width": width,
            "height": height,
            "fx": matrix[0, 0],
            "fy": matrix[1, 1],
            "cx": matrix[0, 2],
            "cy": matrix[1, 2],
        }
    )


def _remap_tables(
    camera: CameraConfig, width: int, height: int, pinhole: PinholeCameraConfig
) -> tuple[np.ndarray, np.ndarray]:
    key = (camera.params_hash(), width, height)
    with _cache_lock:
        if (tables := remap_cache.get(key)) is not None:
            remap_cache.move_to_end(key)
            return tables
    camera_matrix, distortion = scaled_intrinsics(camera, width, height)
    # For each pinhole pixel: its ray, projected with the lens model (one function for all models; cv2.omnidir, the
    # unified model, is only in opencv-contrib).
    u, v = np.meshgrid(np.arange(width, dtype=np.float64), np.arange(height, dtype=np.float64))
    rays = np.stack([(u - pinhole.cx) / pinhole.fx, (v - pinhole.cy) / pinhole.fy, np.ones_like(u)], axis=-1)
    map_x, map_y = project(camera.model, camera_matrix, distortion, rays)
    tables = cv2.convertMaps(map_x.astype(np.float32), map_y.astype(np.float32), cv2.CV_16SC2)
    with _cache_lock:
        remap_cache[key] = (tables[0], tables[1])
        while len(remap_cache) > REMAP_CACHE_SIZE:
            remap_cache.popitem(last=False)
    return tables[0], tables[1]


# The camera matrix and distortion coefficients of the camera for an image of width x height pixels.
def scaled_intrinsics(camera: CameraConfig, width: int, height: int) -> tuple[np.ndarray, np.ndarray]:
    scale_x, scale_y = width / camera.width, height / camera.height
    if abs(scale_x - scale_y) > ASPECT_TOLERANCE * max(scale_x, scale_y):
        raise CameraImageMismatch(
            f"The image is {width} x {height}; the camera is calibrated for {camera.width} x {camera.height}, "
            "a different aspect ratio"
        )
    camera_matrix = np.array([
        [camera.fx * scale_x, 0.0, camera.cx * scale_x],
        [0.0, camera.fy * scale_y, camera.cy * scale_y],
        [0, 0, 1],
    ])
    return camera_matrix, np.asarray(camera.distortion, dtype=np.float64)


# Pixel coordinates (pixel centres at integer coordinates, as cv2.remap) of rays [..., 3] in the camera's axes
# (OpenCV: z forward). A ray that the model cannot project gets -1 (a black pixel).
def project(
    model: str, camera_matrix: np.ndarray, distortion: np.ndarray, rays: np.ndarray
) -> tuple[np.ndarray, np.ndarray]:
    x, y, z = rays[..., 0], rays[..., 1], rays[..., 2]
    norm = np.sqrt(x * x + y * y + z * z)
    if model in ("PINHOLE", "OPENCV"):
        valid = z > 1e-9
        a, b = x / np.where(valid, z, 1.0), y / np.where(valid, z, 1.0)
        mx, my = radtan(a, b, distortion) if model == "OPENCV" else (a, b)
    elif model == "OPENCV_FISHEYE":
        k1, k2, k3, k4 = distortion
        r = np.hypot(x, y)
        t = np.arctan2(r, z)
        t2 = t * t
        d = t * (1 + t2 * (k1 + t2 * (k2 + t2 * (k3 + t2 * k4))))
        scale = np.where(r > 1e-12, d / np.where(r > 1e-12, r, 1.0), 1.0 / np.where(z > 0, z, 1.0))
        valid = np.isfinite(d)
        mx, my = x * scale, y * scale
    elif model == "DOUBLE_SPHERE":
        xi, alpha = distortion
        w = xi * norm + z
        d2 = np.sqrt(x * x + y * y + w * w)
        s = alpha * d2 + (1 - alpha) * w
        w1 = alpha / (1 - alpha) if alpha <= 0.5 else (1 - alpha) / alpha
        w2 = (w1 + xi) / np.sqrt(2 * w1 * xi + xi * xi + 1)
        valid = (z > -w2 * norm) & (s > 1e-9)
        mx, my = x / np.where(valid, s, 1.0), y / np.where(valid, s, 1.0)
    elif model == "UNIFIED":
        den = z + distortion[0] * norm
        valid = den > 1e-9
        a, b = x / np.where(valid, den, 1.0), y / np.where(valid, den, 1.0)
        mx, my = radtan(a, b, distortion[1:])
    else:
        raise ValueError(f"No projection function for {model}")
    u = camera_matrix[0, 0] * mx + camera_matrix[0, 2]
    v = camera_matrix[1, 1] * my + camera_matrix[1, 2]
    return np.where(valid, u, -1.0), np.where(valid, v, -1.0)


# The radial-tangential distortion of a point (a, b) on the projection plane: [k1, k2, p1, p2] or [k1, k2, p1, p2, k3].
def radtan(a: np.ndarray, b: np.ndarray, k: np.ndarray) -> tuple[np.ndarray, np.ndarray]:
    k1, k2, p1, p2 = k[:4]
    k3 = k[4] if len(k) > 4 else 0.0
    r2 = a * a + b * b
    g = 1 + r2 * (k1 + r2 * (k2 + r2 * k3))
    return a * g + 2 * p1 * a * b + p2 * (r2 + 2 * a * a), b * g + p1 * (r2 + 2 * b * b) + 2 * p2 * a * b
