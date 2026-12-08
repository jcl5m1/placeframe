# Fuzz test of the capture tar check: damaged and
# crafted capture tars (bytes changed in the tar, odd manifest.json, frames.csv and location.json) get an HTTP refusal
# (HTTPException with a 4xx status) or pass. Any other exception is a 500 for the user and fails this test.
# Standard library mutations, fixed seeds; PF_FUZZ_ITERS sets the number of inputs (default 600 per test).

import io
import json
import os
import hashlib
import tarfile
from collections.abc import Callable, Sequence

import pytest
from litestar.exceptions import HTTPException

from tests.test_capture_tar_safety import capture_sessions  # the settings for the import are made there

# The check under test is module-private; it is taken from the module namespace.
VALIDATE: Callable[[io.BytesIO], None] = vars(capture_sessions)["_validate_capture_session_tar"]
ITERS = int(os.environ.get("PF_FUZZ_ITERS", "600"))
SEED = int(os.environ.get("PF_FUZZ_SEED", "697"))


# A deterministic generator from SHA-256 of the seed and a counter, so that a failing input can be made again.
class Rng:
    def __init__(self, seed: str) -> None:
        self.seed, self.count = seed.encode(), 0

    def bits(self, n: int) -> int:
        self.count += 1
        digest = hashlib.sha256(self.seed + self.count.to_bytes(8, "little")).digest()
        return int.from_bytes(digest, "little") & ((1 << n) - 1)

    def random(self) -> float:
        return self.bits(53) / (1 << 53)

    def randrange(self, n: int) -> int:
        return self.bits(64) % n

    def randint(self, a: int, b: int) -> int:
        return a + self.randrange(b - a + 1)

    def choice[T](self, items: Sequence[T]) -> T:
        return items[self.randrange(len(items))]

    def randbytes(self, n: int) -> bytes:
        return bytes(self.bits(8) for _ in range(n))


CAMERA = {
    "width": 1920,
    "height": 1080,
    "fx": 1400.0,
    "fy": 1400.0,
    "cx": 960.0,
    "cy": 540.0,
    "orientation": "TOP_LEFT",
}
MANIFEST = {
    "axis_convention": "OPENCV",
    "capture_interval_seconds": 0.5,
    "rigs": [
        {
            "id": "rig0",
            "cameras": [
                {
                    "id": "camera0",
                    "ref_sensor": True,
                    "rotation": {"x": 0, "y": 0, "z": 0, "w": 1},
                    "translation": {"x": 0, "y": 0, "z": 0},
                    "camera_config": CAMERA,
                }
            ],
        }
    ],
}
LOCATION = {"latitude": 37.42, "longitude": -122.08, "horizontal_accuracy": 8.5}


def capture(manifest: bytes | None = None, frames: bytes | None = None, location: bytes | None = None) -> bytes:
    stamps = [1765160000000 + 500 * k for k in range(12)]
    rows = "timestamp,tx,ty,tz,qx,qy,qz,qw\n" + "".join(f"{s},0,0,0,0,0,0,1\n" for s in stamps)
    files = {
        "manifest.json": manifest if manifest is not None else json.dumps(MANIFEST).encode(),
        "rig0/frames.csv": frames if frames is not None else rows.encode(),
        "location.json": location if location is not None else json.dumps(LOCATION).encode(),
    } | {f"rig0/camera0/{s}.jpg": b"\xff\xd8\xff\xd9" for s in stamps}
    buf = io.BytesIO()
    with tarfile.open(fileobj=buf, mode="w", format=tarfile.USTAR_FORMAT) as tar:
        for name, data in files.items():
            info = tarfile.TarInfo(name)
            info.size = len(data)
            tar.addfile(info, io.BytesIO(data))
    return buf.getvalue()


def mutate(rng: Rng, data: bytes) -> bytes:
    b = bytearray(data)
    for _ in range(rng.randint(1, 4)):
        if not b:
            break
        i = rng.randrange(len(b))
        op = rng.randrange(6)
        if op == 0:
            b[i] ^= 1 << rng.randrange(8)
        elif op == 1:
            v = rng.choice((0, 0x7F, 0x80, 0xFF, 0xFFFF, 0x7FFFFFFF, 0xFFFFFFFF, 1 << 33))
            w = rng.choice((1, 2, 4, 8))
            b[i : i + w] = (v & ((1 << 8 * w) - 1)).to_bytes(w, rng.choice(("big", "little")))
        elif op == 2:
            b[i:i] = rng.choice((b"..", b"/", b"\0", b"7777777777", b"ustar", rng.randbytes(16)))
        elif op == 3:
            del b[i : i + rng.randint(1, 600)]
        elif op == 4:
            j = rng.randrange(len(b))
            b[i:i] = b[j : j + rng.randint(1, 1024)]
        else:
            del b[i:]
    return bytes(b)


ODD: list[object] = [
    None,
    True,
    -1,
    0,
    0.0,
    1e308,
    -1e308,
    10**400,
    "NaN",
    "",
    "x" * 10_000,
    [],
    {},
    [[[[]]]],
    {"a": {}},
]


def odd_json(rng: Rng, obj: object) -> object:
    if isinstance(obj, dict) and obj and rng.random() < 0.75:
        key = rng.choice(list(obj))
        return obj | {key: odd_json(rng, obj[key])}
    if isinstance(obj, list) and obj and rng.random() < 0.75:
        i = rng.randrange(len(obj))
        return obj[:i] + [odd_json(rng, obj[i])] + obj[i + 1 :]
    return rng.choice(ODD)


def json_text(rng: Rng, obj: object) -> bytes:
    r = rng.random()
    if r < 0.1:
        return b"[" * rng.choice((1000, 100_000))  # deeper than the recursion limit
    if r < 0.15:
        return rng.choice((b'{"latitude": NaN, "longitude": Infinity}', b"\xff\xfe", b"", b"1e999"))
    return json.dumps(odd_json(rng, obj)).encode()


def frames_text(rng: Rng) -> bytes:
    rows = [b"timestamp,tx,ty,tz,qx,qy,qz,qw"]
    for k in range(rng.randint(0, 20)):
        rows.append(
            rng.choice((
                b"1765160000000,0,0,0,0,0,0,1",
                b"x,y",
                b"nan,0",
                b"inf,0",
                b"-inf,0",
                b"1e400,0",
                b"\xff\xfe,0",
                b"\0",
                b'"a\nb",1',
                b"\r",
                b"," * 1000,
                str(k).encode(),
            ))
        )
    return b"\n".join(rows)


def check(data: bytes) -> None:
    status = 200
    try:
        VALIDATE(io.BytesIO(data))
    except HTTPException as e:
        status = e.status_code
    assert 400 <= status < 500 or status == 200


def test_the_sample_passes() -> None:
    VALIDATE(io.BytesIO(capture()))


@pytest.mark.parametrize("seed", [SEED, SEED + 1])
def test_damaged_tars(seed: int) -> None:
    rng = Rng(f"api-tar:{seed}")
    sample = capture()
    for _ in range(ITERS):
        check(mutate(rng, sample))


@pytest.mark.parametrize("seed", [SEED, SEED + 1])
def test_odd_members(seed: int) -> None:
    rng = Rng(f"api-members:{seed}")
    for _ in range(ITERS):
        part = rng.randrange(3)
        if part == 0:
            check(capture(manifest=json_text(rng, MANIFEST)))
        elif part == 1:
            check(capture(frames=frames_text(rng)))
        else:
            check(capture(location=json_text(rng, LOCATION)))
