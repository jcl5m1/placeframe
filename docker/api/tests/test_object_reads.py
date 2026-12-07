import re
from io import BytesIO
from typing import Any, Optional

import pytest
from botocore.exceptions import ClientError
from botocore.response import StreamingBody
from litestar import Request, get
from litestar.exceptions import NotFoundException
from litestar.response import Response, Stream
from litestar.testing import create_test_client
from src.object_reads import bytes_response, object_stream, parse_range, read_object

DATA = bytes(range(256)) * 40  # 10240 bytes


class FakeS3:
    def __init__(self, objects: dict[str, bytes]) -> None:
        self.objects = objects
        self.ranges: list[Optional[str]] = []

    def get_object(self, **request: Any) -> dict[str, Any]:
        key, rng = request["Key"], request.get("Range")
        self.ranges.append(rng)
        if key not in self.objects:
            raise ClientError(
                {"Error": {"Code": "NoSuchKey", "Message": "The specified key does not exist."}}, "GetObject"
            )
        data = self.objects[key]
        if rng is None:
            return {"Body": StreamingBody(BytesIO(data), len(data)), "ContentLength": len(data)}
        m = re.match(r"bytes=(\d*)-(\d*)$", rng)
        assert m
        a, b = m.group(1), m.group(2)
        first, last = (
            (len(data) - int(b), len(data) - 1)
            if a == ""
            else (int(a), min(int(b), len(data) - 1) if b else len(data) - 1)
        )
        if first >= len(data):
            raise ClientError(
                {"Error": {"Code": "InvalidRange", "ActualObjectSize": str(len(data))}, "ResponseMetadata": {}},
                "GetObject",
            )
        part = data[first : last + 1]
        return {
            "Body": StreamingBody(BytesIO(part), len(part)),
            "ContentLength": len(part),
            "ContentRange": f"bytes {first}-{last}/{len(data)}",
        }


S3 = FakeS3({"r/points.npz": DATA, "r/bundle.tar.zst": DATA})


@get("/points/{key:str}", media_type="application/octet-stream")
async def points(request: Request[Any, Any, Any], key: str) -> Response[bytes]:
    return bytes_response(request, read_object(S3, "pf-maps", f"r/{key}", "points"), "application/octet-stream")


@get("/bundle/{key:str}", media_type="application/zstd")
async def bundle(request: Request[Any, Any, Any], key: str) -> Stream:
    return object_stream(request, S3, "pf-maps", f"r/{key}", NotFoundException("no bundle yet"), "application/zstd")


def test_missing_object_is_404_map_files_missing():
    with create_test_client([points, bundle]) as c:
        r = c.get("/points/gone.npz")
        assert r.status_code == 404
        assert r.json()["extra"] == {"code": "map_files_missing"}
        r = c.get("/bundle/gone.tar.zst")
        assert r.status_code == 404
        assert r.json()["detail"] == "no bundle yet"


def test_whole_body_without_range():
    with create_test_client([points, bundle]) as c:
        for path in ("/points/points.npz", "/bundle/bundle.tar.zst"):
            r = c.get(path)
            assert r.status_code == 200
            assert r.content == DATA
            assert r.headers["accept-ranges"] == "bytes"
            assert "content-range" not in r.headers


@pytest.mark.parametrize(
    ("header", "first", "last"),
    [
        ("bytes=0-99", 0, 99),
        ("bytes=100-", 100, len(DATA) - 1),
        ("bytes=-50", len(DATA) - 50, len(DATA) - 1),
        ("bytes=10000-99999", 10000, len(DATA) - 1),
    ],
)
def test_one_range_is_206_with_content_range(header: str, first: int, last: int):
    with create_test_client([points, bundle]) as c:
        for path in ("/points/points.npz", "/bundle/bundle.tar.zst"):
            r = c.get(path, headers={"Range": header})
            assert r.status_code == 206
            assert r.content == DATA[first : last + 1]
            assert r.headers["content-range"] == f"bytes {first}-{last}/{len(DATA)}"
            assert int(r.headers["content-length"]) == last - first + 1


def test_the_store_reads_only_the_range():
    S3.ranges.clear()
    with create_test_client([bundle]) as c:
        c.get("/bundle/bundle.tar.zst", headers={"Range": "bytes=0-99"})
    assert S3.ranges == ["bytes=0-99"]


def test_range_outside_the_body_is_416():
    with create_test_client([points, bundle]) as c:
        for path in ("/points/points.npz", "/bundle/bundle.tar.zst"):
            r = c.get(path, headers={"Range": f"bytes={len(DATA)}-"})
            assert r.status_code == 416
            assert r.headers["content-range"] == f"bytes */{len(DATA)}"


@pytest.mark.parametrize("header", ["bytes=0-1,5-9", "items=0-5", "bytes=-", "", None])
def test_other_range_headers_get_the_whole_body(header: Optional[str]):
    assert parse_range(header, 100) is None


def test_other_store_errors_are_not_hidden():
    class Broken:
        def get_object(self, **_: Any) -> dict[str, Any]:
            raise ClientError({"Error": {"Code": "AccessDenied"}}, "GetObject")

    with pytest.raises(ClientError):
        read_object(Broken(), "pf-maps", "k", "points")
