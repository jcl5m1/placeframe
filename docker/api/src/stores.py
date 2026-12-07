from __future__ import annotations

from typing import Any

from botocore.exceptions import BotoCoreError, ClientError
from common.boto_clients import create_s3_client

from .settings import get_settings

# The object store of the API. Writes, listings and deletes go to MINIO_ENDPOINT_URL. With R2_READ_ENDPOINT_URL set,
# object reads (get_object, head_object) try that store first (Cloudflare R2, which holds a copy of the MinIO buckets
# under other names: R2_READ_BUCKETS "minio-bucket=r2-bucket,..."), and the MinIO store when R2 does not have the object
# or fails. When MinIO cannot be reached either, R2's own answer is raised: an object R2 does not have is then missing
# (404 in object_reads), not a server error.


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
    return ReadThroughStore(read, write, bucket_map(settings.r2_read_buckets))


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


def bucket_map(text: str) -> dict[str, str]:
    pairs = [item.split("=", 1) for item in text.split(",") if "=" in item]
    return {a.strip(): b.strip() for a, b in pairs}
