from __future__ import annotations

import json
from hashlib import sha256
from typing import Literal

from pydantic import BaseModel, Field, model_validator

# See "Orientation" property here: https://exiv2.org/tags-xmp-tiff.html
ImageOrientation = Literal[
    "TOP_LEFT", "TOP_RIGHT", "BOTTOM_RIGHT", "BOTTOM_LEFT", "LEFT_TOP", "RIGHT_TOP", "RIGHT_BOTTOM", "LEFT_BOTTOM"
]

# PINHOLE: no distortion. OPENCV: radial-tangential k1, k2, p1, p2 (cv::undistort, COLMAP OPENCV). OPENCV_FISHEYE: the
# equidistant Kannala-Brandt model k1, k2, k3, k4 (cv::fisheye, COLMAP OPENCV_FISHEYE, Kalibr pinhole-equi, Basalt kb4).
CameraModel = Literal["PINHOLE", "OPENCV", "OPENCV_FISHEYE"]
DISTORTION_COEFFICIENTS: dict[CameraModel, int] = {"PINHOLE": 0, "OPENCV": 4, "OPENCV_FISHEYE": 4}
RECTIFIED_HFOV_MIN_DEG, RECTIFIED_HFOV_DEFAULT_DEG, RECTIFIED_HFOV_MAX_DEG = 60.0, 100.0, 130.0


class PinholeCameraConfig(BaseModel):
    width: int
    height: int
    orientation: ImageOrientation
    fx: float
    fy: float
    cx: float
    cy: float


# A camera with a lens model. A distorted image is made into a pinhole image with a horizontal field of view of
# rectified_hfov_deg before features are extracted; without the model fields it is the pinhole camera above.
class CameraConfig(PinholeCameraConfig):
    model: CameraModel = "PINHOLE"
    distortion: list[float] = Field(default_factory=list[float])
    rectified_hfov_deg: float = Field(
        default=RECTIFIED_HFOV_DEFAULT_DEG, ge=RECTIFIED_HFOV_MIN_DEG, le=RECTIFIED_HFOV_MAX_DEG
    )

    @model_validator(mode="after")
    def check_distortion(self) -> CameraConfig:
        expected = DISTORTION_COEFFICIENTS[self.model]
        if len(self.distortion) != expected:
            raise ValueError(f"{self.model} has {expected} distortion coefficients, not {len(self.distortion)}")
        return self

    def params_hash(self) -> str:
        return camera_params_hash(self)


# The identity of a camera's geometry: the same values give the same hash (a name is not part of it).
def camera_params_hash(camera: CameraConfig) -> str:
    fields = camera.model_dump(
        include={"model", "width", "height", "fx", "fy", "cx", "cy", "distortion", "orientation", "rectified_hfov_deg"}
    )
    fields["rectified_hfov_deg"] = fields["rectified_hfov_deg"] if camera.model != "PINHOLE" else None
    return sha256(json.dumps(fields, sort_keys=True).encode()).hexdigest()
