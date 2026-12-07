from __future__ import annotations

import logging
from typing import Any, BinaryIO, Iterator

from botocore.exceptions import BotoCoreError, ClientError
from common.boto_clients import create_s3_client

from .settings import get_settings

# The object store of the API. Writes, listings and deletes go to MINIO_ENDPOINT_URL. With R2_READ_ENDPOINT_URL set,
# object reads (get_object, head_object) try that store first (Cloudflare R2, which holds a copy of the MinIO buckets
# under other names: R2_READ_BUCKETS "minio-bucket=r2-bucket,..."), and the MinIO store when R2 does not have the object
# or fails. When MinIO cannot be reached either, R2's own answer is raised: an object R2 does not have is then missing
# (404 in object_reads), not a server error.
#
# R2_WRITE=true (#125, sub-125g): R2 is the main store (R2FirstStore). Writes and deletes go to R2 first and must
# succeed there; then the same write or delete goes to MinIO as a mirror. An error of the mirror is logged, not raised:
# with 28palomas off, the object is in R2 only. Listings give the objects of both stores (R2 first, a key only once),
# so a delete also removes the copies in MinIO. Reads are as above. Rollback: R2_WRITE=false.

log = logging.getLogger(__name__)


def create_store_client() -> Any:
    settings = get_settings()
    write = create_s3_client(
        minio_endpoint_url=settings.minio_endpoint_url,
        minio_access_key=settings.minio_access_key,
        minio_secret_key=settings.minio_secret_key,
    )
    if not settings.r2_read_endpoint_url:
        return write
    read = create_s3_client(
        minio_endpoint_url=settings.r2_read_endpoint_url,
        minio_access_key=settings.r2_read_access_key,
        minio_secret_key=settings.r2_read_secret_key,
    )
    buckets = bucket_map(settings.r2_read_buckets)
    if settings.r2_write:
        return R2FirstStore(read, write, buckets)
    return ReadThroughStore(read, write, buckets)


class ReadThroughStore:
    def __init__(self, read: Any, write: Any, buckets: dict[str, str]) -> None:
        self._read = read
        self._write = write
        self._buckets = buckets

    def get_object(self, **request: Any) -> Any:
        return self._read_through("get_object", request)

    def head_object(self, **request: Any) -> Any:
        return self._read_through("head_object", request)

    def __getattr__(self, name: str) -> Any:
        return getattr(self._write, name)

    def _read_through(self, method: str, request: dict[str, Any]) -> Any:
        bucket = self._buckets.get(request["Bucket"])
        read_error: Exception | None = None
        if bucket:
            try:
                return getattr(self._read, method)(**(request | {"Bucket": bucket}))
            except ClientError as e:
                if e.response.get("Error", {}).get("Code") == "InvalidRange":
                    raise
                read_error = e
            except BotoCoreError as e:
                read_error = e
        try:
            return getattr(self._write, method)(**request)
        except BotoCoreError:
            if read_error is not None:
                raise read_error from None
            raise


class R2FirstStore(ReadThroughStore):
    # R2 (self._read) is the main store, MinIO (self._write) a mirror; a bucket without an R2 name stays in MinIO only.

    def put_object(self, **request: Any) -> Any:
        bucket = self._buckets.get(request["Bucket"])
        if not bucket:
            return self._write.put_object(**request)
        out = self._read.put_object(**(request | {"Bucket": bucket}))
        body: Any = request.get("Body")
        if hasattr(body, "seek"):
            body.seek(0)
        self._mirror("put_object", request)
        return out

    def upload_fileobj(self, **request: Any) -> None:
        bucket = self._buckets.get(request["Bucket"])
        if not bucket:
            return self._write.upload_fileobj(**request)
        fileobj: BinaryIO = request["Fileobj"]
        start = fileobj.tell()
        self._read.upload_fileobj(**(request | {"Bucket": bucket, "Fileobj": KeepOpen(fileobj)}))
        fileobj.seek(start)
        self._mirror("upload_fileobj", request)
        return None

    def upload_file(self, **request: Any) -> None:
        bucket = self._buckets.get(request["Bucket"])
        if not bucket:
            return self._write.upload_file(**request)
        self._read.upload_file(**(request | {"Bucket": bucket}))
        self._mirror("upload_file", request)
        return None

    def delete_object(self, **request: Any) -> Any:
        return self._both("delete_object", request)

    def delete_objects(self, **request: Any) -> Any:
        return self._both("delete_objects", request)

    def get_paginator(self, name: str) -> Any:
        if name != "list_objects_v2":
            return self._write.get_paginator(name)
        return MergedListing(self._read, self._write, self._buckets)

    def _both(self, method: str, request: dict[str, Any]) -> Any:
        bucket = self._buckets.get(request["Bucket"])
        if not bucket:
            return getattr(self._write, method)(**request)
        out = getattr(self._read, method)(**(request | {"Bucket": bucket}))
        self._mirror(method, request)
        return out

    def _mirror(self, method: str, request: dict[str, Any]) -> None:
        try:
            out: Any = getattr(self._write, method)(**request)
        except (BotoCoreError, ClientError, OSError) as e:
            log.warning(
                "MinIO mirror %s %s/%s failed (the object is in R2): %s",
                method,
                request.get("Bucket"),
                request.get("Key", "*"),
                type(e).__name__,
            )
            return
        errors: list[Any] = [*out.get("Errors", [])] if isinstance(out, dict) else []
        if errors:
            log.warning("MinIO mirror %s %s: %d errors", method, request.get("Bucket"), len(errors))


class MergedListing:
    # list_objects_v2 pages of R2, then of MinIO without the keys R2 gave; MinIO not reachable: R2 pages only.

    def __init__(self, main: Any, mirror: Any, buckets: dict[str, str]) -> None:
        self._main = main
        self._mirror = mirror
        self._buckets = buckets

    def paginate(self, **request: Any) -> Iterator[dict[str, Any]]:
        bucket = self._buckets.get(request["Bucket"])
        seen: set[str] = set()
        if bucket:
            for page in self._main.get_paginator("list_objects_v2").paginate(**(request | {"Bucket": bucket})):
                seen.update(o["Key"] for o in page.get("Contents", []))
                yield page
        try:
            for page in self._mirror.get_paginator("list_objects_v2").paginate(**request):
                rest = [o for o in page.get("Contents", []) if o["Key"] not in seen]
                if rest:
                    yield {**page, "Contents": rest}
        except (BotoCoreError, ClientError) as e:
            if not bucket:
                raise
            log.warning("MinIO listing %s failed (R2 listing only): %s", request["Bucket"], type(e).__name__)


class KeepOpen:
    # boto3's upload_fileobj closes the file it sent; the mirror sends the same file again.

    def __init__(self, fileobj: BinaryIO) -> None:
        self._fileobj = fileobj

    def __getattr__(self, name: str) -> Any:
        return getattr(self._fileobj, name)

    def close(self) -> None:
        return None


def bucket_map(text: str) -> dict[str, str]:
    pairs = [item.split("=", 1) for item in text.split(",") if "=" in item]
    return {a.strip(): b.strip() for a, b in pairs}
