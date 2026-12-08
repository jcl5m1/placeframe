# Query and capture images come from users (task #697): check_query_image refuses large or animated PNG files from
# their chunks before Pillow opens them, and canonicalize_image opens JPEG (also MPO, the multi-picture JPEG of some
# cameras) and PNG only. The sample images are made here and are small.

import struct
import zlib
from io import BytesIO

import pytest
from core.image_preprocess import canonicalize_image
from litestar.exceptions import HTTPException
from PIL import Image, UnidentifiedImageError

from src.main import QUERY_MAX_SIDE, check_query_image


def encoded(image: Image.Image, image_format: str, **options) -> bytes:
    buffer = BytesIO()
    image.save(buffer, format=image_format, **options)
    return buffer.getvalue()


def chunk(kind: bytes, data: bytes) -> bytes:
    return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))


def png_header(width: int, height: int) -> bytes:
    return b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0))


def status(image: bytes) -> int | None:
    try:
        check_query_image(image)
    except HTTPException as e:
        return e.status_code
    return None


def test_still_jpeg_and_png_queries_pass():
    picture = Image.new("RGB", (64, 48), (10, 20, 30))
    assert status(encoded(picture, "JPEG")) is None
    assert status(encoded(picture, "PNG")) is None


def test_animated_png_query_is_refused():
    frames = [Image.new("RGB", (32, 32), (i, 0, 0)) for i in (0, 255)]
    apng = encoded(frames[0], "PNG", save_all=True, append_images=frames[1:])
    assert b"acTL" in apng
    assert status(apng) == 415


def test_png_query_larger_than_the_limit_is_refused_from_its_header():
    assert status(png_header(QUERY_MAX_SIDE + 1, 16) + chunk(b"IEND", b"")) == 413
    assert status(png_header(7000, 7000) + chunk(b"IEND", b"")) == 413


def test_other_formats_are_refused():
    picture = Image.new("RGB", (16, 16))
    assert status(encoded(picture, "GIF")) == 415
    assert status(encoded(picture, "BMP")) == 415
    assert status(b"\x89PNG\r\n\x1a\n") == 415


@pytest.mark.parametrize(
    ("image", "image_format", "options"),
    [
        (Image.new("RGB", (80, 60), (1, 2, 3)), "JPEG", {}),
        (
            Image.new("RGB", (80, 60), (1, 2, 3)),
            "MPO",
            {"save_all": True, "append_images": [Image.new("RGB", (80, 60))]},
        ),
        (Image.new("RGB", (80, 60), (1, 2, 3)), "PNG", {}),
        (Image.new("1", (80, 60), 1), "PNG", {"optimize": True}),  # a person mask (*.mask.png)
        (Image.new("I;16", (80, 60), 40000), "PNG", {}),
    ],
)
def test_canonicalize_image_opens_jpeg_and_png(image: Image.Image, image_format: str, options: dict):
    result = canonicalize_image(encoded(image, image_format, **options), "TOP_LEFT", shorter_side=30)
    assert result.mode == "RGB"
    assert result.size == (40, 30)


@pytest.mark.parametrize("image_format", ["GIF", "BMP", "TIFF", "WEBP"])
def test_canonicalize_image_refuses_other_formats(image_format: str):
    with pytest.raises(UnidentifiedImageError):
        canonicalize_image(encoded(Image.new("RGB", (80, 60)), image_format), "TOP_LEFT")
