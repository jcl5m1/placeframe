from __future__ import annotations

import re
from typing import Any, Optional

from botocore.exceptions import ClientError
from litestar import Request
from litestar.exceptions import HTTPException, NotFoundException
from litestar.response import Response, Stream

# Map files read from the object store (MinIO or Cloudflare R2, both through the S3 API).
# A missing object is 404 "map_files_missing" (the code the localizer uses for the same case), not a 500.
# HTTP Range with one range (RFC 9110 section 14) is honoured with 206 and Content-Range: raw objects pass the range
# to the store, so only those bytes are read; computed answers (points, frame poses) slice their bytes. A header with
# several ranges gets the whole body (200), which the RFC allows.

MISSING_CODES = {"NoSuchKey", "NoSuchBucket", "404", "NotFound"}
CHUNK = 1024 * 1024
_RANGE = re.compile(r"^bytes=(\d*)-(\d*)$")


def read_object(s3: Any, bucket: str, key: str, what: str) -> bytes:
    try:
        return s3.get_object(Bucket=bucket, Key=key)["Body"].read()
    except ClientError as e:
        if is_missing(e):
            raise missing(what) from e
        raise


def bytes_response(
    request: Request[Any, Any, Any], data: bytes, media_type: str, headers: Optional[dict[str, str]] = None
) -> Response[bytes]:
    head = {"Accept-Ranges": "bytes", **(headers or {})}
    r = parse_range(request.headers.get("range"), len(data))
    if r is None:
        return Response(content=data, media_type=media_type, headers=head)
    first, last = r
    return Response(
        content=data[first : last + 1],
        status_code=206,
        media_type=media_type,
        headers=head | {"Content-Range": f"bytes {first}-{last}/{len(data)}"},
    )


def object_stream(
    request: Request[Any, Any, Any],
    s3: Any,
    bucket: str,
    key: str,
    on_missing: NotFoundException,
    media_type: str,
    headers: Optional[dict[str, str]] = None,
) -> Stream:
    rng = (request.headers.get("range") or "").strip()
    single = bool(_RANGE.match(rng)) and rng != "bytes=-"
    try:
        obj = s3.get_object(Bucket=bucket, Key=key, **({"Range": rng} if single else {}))
    except ClientError as e:
        if is_missing(e):
            raise on_missing from e
        if e.response.get("Error", {}).get("Code") == "InvalidRange":
            raise unsatisfiable(e.response.get("Error", {}).get("ActualObjectSize") or "*") from e
        raise
    partial = single and bool(obj.get("ContentRange"))
    head = {"Accept-Ranges": "bytes", "Content-Length": str(obj["ContentLength"]), **(headers or {})}
    return Stream(
        obj["Body"].iter_chunks(chunk_size=CHUNK),
        media_type=media_type,
        headers=head | ({"Content-Range": obj["ContentRange"]} if partial else {}),
        status_code=206 if partial else 200,
    )


def is_missing(e: ClientError) -> bool:
    return str(e.response.get("Error", {}).get("Code")) in MISSING_CODES


def missing(what: str) -> NotFoundException:
    return NotFoundException(f"The map's files are missing on the server ({what})", extra={"code": "map_files_missing"})


def parse_range(header: Optional[str], size: int) -> Optional[tuple[int, int]]:
    # (first, last) inclusive, or None for the whole body; 416 when the one range lies outside the body.
    m = _RANGE.match((header or "").strip())
    if not m or m.group(1) == m.group(2) == "":
        return None
    first, last = m.group(1), m.group(2)
    if first == "":
        if int(last) == 0:
            raise unsatisfiable(size)
        return max(0, size - int(last)), size - 1
    if int(first) >= size or (last and int(last) < int(first)):
        raise unsatisfiable(size)
    return int(first), min(int(last), size - 1) if last else size - 1


def unsatisfiable(size: int | str) -> HTTPException:
    return HTTPException(status_code=416, detail="Range not satisfiable", headers={"Content-Range": f"bytes */{size}"})
