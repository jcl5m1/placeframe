from __future__ import annotations

from io import BytesIO
from math import ceil
from typing import NewType

from PIL import Image as PILImage
from PIL.Image import Resampling, Transpose

from .camera_config import ImageOrientation, PinholeCameraConfig

IMAGE_FORMATS = ("JPEG", "PNG")

NumImages = NewType("NumImages", int)
MaxTiles = NewType("MaxTiles", int)
NumQueryTiles = NewType("NumQueryTiles", int)

# Standardizes per-pixel scale across cameras with different resolutions, so the feature extractor's
# fixed-pixel receptive field sees comparable structure regardless of source camera.
LOCAL_FEATURE_RESIZE_SHORTER_SIDE = 1024

# Tiling produces multiple framings per image so cross-aspect query/database pairs can still find a
# comparable match. CNN-backbone retrieval models also expect square inputs near their training shape.
RETRIEVAL_TILE_OVERLAP_FRACTION = 0.5


# The image is the encoded file, or an image decoded already (a query rectified from a distorted camera).
def canonicalize_image(
    image_buffer: bytes | PILImage.Image,
    orientation: ImageOrientation,
    shorter_side: int = LOCAL_FEATURE_RESIZE_SHORTER_SIDE,
) -> PILImage.Image:
    # Capture and query images come from users: only the JPEG and PNG decoders may read them (Pillow's other format
    # plugins, PSD for example, had memory-corruption bugs; a file named .jpg is opened by its content).
    image = (
        PILImage.open(BytesIO(image_buffer), formats=IMAGE_FORMATS) if isinstance(image_buffer, bytes) else image_buffer
    )
    image = _orient(image, orientation)
    new_width, new_height = _resized_dimensions(image.width, image.height, shorter_side)
    if (new_width, new_height) != (image.width, image.height):
        image = image.resize((new_width, new_height), Resampling.LANCZOS)
    return image.convert("RGB")


def canonicalize_intrinsics(camera: PinholeCameraConfig, shorter_side: int = LOCAL_FEATURE_RESIZE_SHORTER_SIDE):
    width, height, fx, fy, cx, cy = _oriented_intrinsics(camera)
    new_width, new_height = _resized_dimensions(width, height, shorter_side)
    scale_x = new_width / width
    scale_y = new_height / height
    return new_width, new_height, fx * scale_x, fy * scale_y, cx * scale_x, cy * scale_y


def tile_image(image: PILImage.Image, side: int = LOCAL_FEATURE_RESIZE_SHORTER_SIDE) -> list[PILImage.Image]:
    width, height = image.width, image.height
    long_axis = max(width, height)
    if long_axis <= side:
        return [image]

    stride_target = max(1, round(side * (1.0 - RETRIEVAL_TILE_OVERLAP_FRACTION)))
    num_tiles = max(2, ceil((long_axis - side) / stride_target) + 1)
    step = (long_axis - side) / (num_tiles - 1)

    tiles: list[PILImage.Image] = []
    for tile_index in range(num_tiles):
        offset = round(tile_index * step)
        box = (offset, 0, offset + side, side) if width >= height else (0, offset, side, offset + side)
        tiles.append(image.crop(box))
    return tiles


def _resized_dimensions(width: int, height: int, shorter_side: int) -> tuple[int, int]:
    scale = shorter_side / min(width, height)
    return round(width * scale), round(height * scale)


def _orient(image: PILImage.Image, orientation: ImageOrientation) -> PILImage.Image:
    match orientation:
        case "TOP_LEFT":
            return image
        case "TOP_RIGHT":
            return image.transpose(Transpose.FLIP_LEFT_RIGHT)
        case "BOTTOM_RIGHT":
            return image.transpose(Transpose.ROTATE_180)
        case "BOTTOM_LEFT":
            return image.transpose(Transpose.FLIP_TOP_BOTTOM)
        case "LEFT_TOP":
            return image.transpose(Transpose.TRANSPOSE)
        case "RIGHT_TOP":
            return image.transpose(Transpose.ROTATE_270)
        case "RIGHT_BOTTOM":
            return image.transpose(Transpose.TRANSVERSE)
        case "LEFT_BOTTOM":
            return image.transpose(Transpose.ROTATE_90)


def _oriented_intrinsics(camera: PinholeCameraConfig) -> tuple[int, int, float, float, float, float]:
    width = camera.width
    height = camera.height

    if camera.orientation == "TOP_LEFT":
        return camera.width, camera.height, camera.fx, camera.fy, camera.cx, camera.cy

    if camera.orientation == "TOP_RIGHT":
        return camera.width, camera.height, camera.fx, camera.fy, (width - camera.cx), camera.cy

    if camera.orientation == "BOTTOM_RIGHT":
        return camera.width, camera.height, camera.fx, camera.fy, (width - camera.cx), (height - camera.cy)

    if camera.orientation == "BOTTOM_LEFT":
        return camera.width, camera.height, camera.fx, camera.fy, camera.cx, (height - camera.cy)

    new_width = camera.height
    new_height = camera.width

    if camera.orientation == "LEFT_TOP":
        return new_width, new_height, camera.fy, camera.fx, camera.cy, camera.cx

    if camera.orientation == "RIGHT_TOP":
        return new_width, new_height, camera.fy, camera.fx, (height - camera.cy), camera.cx

    if camera.orientation == "RIGHT_BOTTOM":
        return new_width, new_height, camera.fy, camera.fx, (height - camera.cy), (width - camera.cx)

    if camera.orientation == "LEFT_BOTTOM":
        return new_width, new_height, camera.fy, camera.fx, camera.cy, (width - camera.cx)

    raise ValueError(f"Unknown orientation: {camera.orientation!r}")
