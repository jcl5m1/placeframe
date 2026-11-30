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
    new_matrix = np.array([[pinhole.fx, 0.0, pinhole.cx], [0.0, pinhole.fy, pinhole.cy], [0, 0, 1]])
    if camera.model == "OPENCV_FISHEYE":
        tables = cv2.fisheye.initUndistortRectifyMap(
            camera_matrix, distortion.reshape(4, 1), np.eye(3), new_matrix, (width, height), cv2.CV_16SC2
        )
    else:
        tables = cv2.initUndistortRectifyMap(
            camera_matrix, distortion, np.eye(3), new_matrix, (width, height), cv2.CV_16SC2
        )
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
