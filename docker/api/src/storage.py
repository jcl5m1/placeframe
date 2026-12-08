from functools import lru_cache
from typing import TYPE_CHECKING, Any, BinaryIO


from .stores import create_store_client

if TYPE_CHECKING:
    from mypy_boto3_s3 import S3Client
else:
    S3Client = Any

UPLOAD_EXPIRES = 15 * 60
DOWNLOAD_EXPIRES = 60


class Storage:
    def __init__(self, s3: S3Client) -> None:
        self._s3 = s3

    def upload_fileobj(self, bucket: str, key: str, fileobj: BinaryIO, content_type: str):
        self._s3.upload_fileobj(Fileobj=fileobj, Bucket=bucket, Key=key, ExtraArgs={"ContentType": content_type})

    def get_object(self, bucket: str, key: str):
        return self._s3.get_object(Bucket=bucket, Key=key)

    def object_size(self, bucket: str, key: str) -> int | None:
        try:
            return int(self._s3.head_object(Bucket=bucket, Key=key)["ContentLength"])
        except Exception:
            return None


@lru_cache(maxsize=1)
def _build_storage() -> Storage:
    return Storage(s3=create_store_client())


def get_storage() -> Storage:
    return _build_storage()
