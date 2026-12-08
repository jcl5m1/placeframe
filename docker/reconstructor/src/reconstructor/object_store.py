from __future__ import annotations

import logging
from typing import Any

from botocore.exceptions import BotoCoreError, ClientError
from common.boto_clients import create_s3_client

from .settings import Settings

# With R2_ENDPOINT_URL set, Cloudflare R2 is the main object store of the reconstructor (R2_BUCKETS maps each MinIO
# bucket name to its R2 bucket). Reads try R2 first and then MinIO (objects that R2 does not have yet). Writes go to R2
# first and must succeed there; then the same write goes to MinIO as a mirror, and an error of the mirror is only
# logged: a finished map is in R2 even when MinIO cannot be reached. Without R2_ENDPOINT_URL: MinIO only.

log = logging.getLogger(__name__)


def create_object_store(settings: Settings) -> Any:
    minio = create_s3_client(
        minio_endpoint_url=settings.minio_endpoint_url,
        minio_access_key=settings.minio_access_key,
        minio_secret_key=settings.minio_secret_key,
    )
    if not settings.r2_endpoint_url:
        return minio
    r2 = create_s3_client(
        minio_endpoint_url=settings.r2_endpoint_url,
        minio_access_key=settings.r2_access_key,
        minio_secret_key=settings.r2_secret_key,
    )
    return R2FirstStore(r2, minio, bucket_map(settings.r2_buckets))


class R2FirstStore:
    def __init__(self, r2: Any, minio: Any, buckets: dict[str, str]) -> None:
        self._r2 = r2
        self._minio = minio
        self._buckets = buckets

    def get_object(self, **request: Any) -> Any:
        bucket = self._buckets.get(request["Bucket"])
        if bucket:
            try:
                return self._r2.get_object(**(request | {"Bucket": bucket}))
            except (BotoCoreError, ClientError) as e:
                log.info("R2 get %s/%s: %s; MinIO", bucket, request["Key"], type(e).__name__)
        return self._minio.get_object(**request)

    def download_file(self, bucket: str, key: str, filename: str) -> None:
        r2_bucket = self._buckets.get(bucket)
        if r2_bucket:
            try:
                self._r2.download_file(r2_bucket, key, filename)
                return
            except (BotoCoreError, ClientError) as e:
                log.info("R2 download %s/%s: %s; MinIO", r2_bucket, key, type(e).__name__)
        self._minio.download_file(bucket, key, filename)

    def put_object(self, **request: Any) -> Any:
        bucket = self._buckets.get(request["Bucket"])
        if not bucket:
            return self._minio.put_object(**request)
        out = self._r2.put_object(**(request | {"Bucket": bucket}))
        body: Any = request.get("Body")
        if hasattr(body, "seek"):
            body.seek(0)
        self._mirror("put_object", request["Bucket"], request["Key"], lambda: self._minio.put_object(**request))
        return out

    def upload_file(self, filename: str, bucket: str, key: str) -> None:
        r2_bucket = self._buckets.get(bucket)
        if not r2_bucket:
            self._minio.upload_file(filename, bucket, key)
            return
        self._r2.upload_file(filename, r2_bucket, key)
        self._mirror("upload_file", bucket, key, lambda: self._minio.upload_file(filename, bucket, key))

    def copy(self, source: dict[str, str], bucket: str, key: str) -> None:
        r2_bucket = self._buckets.get(bucket)
        if not r2_bucket:
            self._minio.copy(source, bucket, key)
            return
        r2_source = source | {"Bucket": self._buckets.get(source["Bucket"], source["Bucket"])}
        self._r2.copy(r2_source, r2_bucket, key)
        self._mirror("copy", bucket, key, lambda: self._minio.copy(source, bucket, key))

    def _mirror(self, method: str, bucket: str, key: str, call: Any) -> None:
        try:
            call()
        except (BotoCoreError, ClientError, OSError) as e:
            log.warning("MinIO mirror %s %s/%s failed (the object is in R2): %s", method, bucket, key, type(e).__name__)


def bucket_map(text: str) -> dict[str, str]:
    pairs = [item.split("=", 1) for item in text.split(",") if "=" in item]
    return {a.strip(): b.strip() for a, b in pairs}
