from __future__ import annotations

import io
from pathlib import Path
from typing import Any

import pytest
from botocore.exceptions import ClientError, EndpointConnectionError
from reconstructor.object_store import R2FirstStore, bucket_map

BUCKETS = bucket_map("dev-reconstructions=pf-maps, dev-captures=pf-captures")


class Store:
    def __init__(self, objects: dict[tuple[str, str], bytes] | None = None, down: bool = False) -> None:
        self.objects = objects if objects is not None else {}
        self.down = down
        self.calls: list[tuple[str, str, str]] = []

    def check(self, method: str, bucket: str, key: str) -> None:
        self.calls.append((method, bucket, key))
        if self.down:
            raise EndpointConnectionError(endpoint_url="http://minio:9000")

    def get_object(self, **request: Any) -> dict[str, Any]:
        self.check("get", request["Bucket"], request["Key"])
        if (request["Bucket"], request["Key"]) not in self.objects:
            raise ClientError({"Error": {"Code": "NoSuchKey"}}, "GetObject")
        return {"Body": io.BytesIO(self.objects[(request["Bucket"], request["Key"])])}

    def download_file(self, bucket: str, key: str, filename: str) -> None:
        self.check("download", bucket, key)
        if (bucket, key) not in self.objects:
            raise ClientError({"Error": {"Code": "404"}}, "HeadObject")
        Path(filename).write_bytes(self.objects[(bucket, key)])

    def put_object(self, **request: Any) -> dict[str, Any]:
        self.check("put", request["Bucket"], request["Key"])
        self.objects[(request["Bucket"], request["Key"])] = request["Body"]
        return {}

    def upload_file(self, filename: str, bucket: str, key: str) -> None:
        self.check("upload", bucket, key)
        self.objects[(bucket, key)] = Path(filename).read_bytes()


def test_capture_from_r2_then_minio(tmp_path: Path):
    r2, minio = Store({("pf-captures", "a.tar"): b"r2"}), Store({("dev-captures", "b.tar"): b"minio"})
    store = R2FirstStore(r2, minio, BUCKETS)
    store.download_file("dev-captures", "a.tar", str(tmp_path / "a"))
    store.download_file("dev-captures", "b.tar", str(tmp_path / "b"))
    assert (tmp_path / "a").read_bytes() == b"r2"
    assert (tmp_path / "b").read_bytes() == b"minio"
    assert store.get_object(Bucket="dev-captures", Key="b.tar")["Body"].read() == b"minio"


def test_outputs_to_r2_then_minio(tmp_path: Path):
    r2, minio = Store(), Store()
    store = R2FirstStore(r2, minio, BUCKETS)
    (tmp_path / "m").write_bytes(b"model")
    store.upload_file(str(tmp_path / "m"), "dev-reconstructions", "r/sfm_model/points3D.txt")
    store.put_object(Bucket="dev-reconstructions", Key="r/manifest.json", Body=b"{}")
    assert r2.objects == {("pf-maps", "r/sfm_model/points3D.txt"): b"model", ("pf-maps", "r/manifest.json"): b"{}"}
    assert minio.objects == {
        ("dev-reconstructions", "r/sfm_model/points3D.txt"): b"model",
        ("dev-reconstructions", "r/manifest.json"): b"{}",
    }


def test_minio_down_outputs_in_r2(tmp_path: Path):
    r2 = Store()
    store = R2FirstStore(r2, Store(down=True), BUCKETS)
    (tmp_path / "m").write_bytes(b"model")
    store.upload_file(str(tmp_path / "m"), "dev-reconstructions", "r/x")
    assert r2.objects == {("pf-maps", "r/x"): b"model"}


def test_r2_down_write_fails():
    with pytest.raises(EndpointConnectionError):
        R2FirstStore(Store(down=True), Store(), BUCKETS).put_object(Bucket="dev-reconstructions", Key="r/x", Body=b"")


class CopyStore(Store):
    def copy(self, source: dict[str, str], bucket: str, key: str) -> None:
        self.check("copy", bucket, key)
        if (source["Bucket"], source["Key"]) not in self.objects:
            raise ClientError({"Error": {"Code": "404"}}, "HeadObject")
        self.objects[(bucket, key)] = self.objects[(source["Bucket"], source["Key"])]


def test_copy_in_r2_then_minio():
    r2 = CopyStore({("pf-maps", "a/checkpoints/features.npz"): b"f"})
    minio = CopyStore({("dev-reconstructions", "a/checkpoints/features.npz"): b"f"})
    store = R2FirstStore(r2, minio, BUCKETS)
    store.copy({"Bucket": "dev-reconstructions", "Key": "a/checkpoints/features.npz"}, "dev-reconstructions",
               "b/checkpoints/features.npz")
    assert r2.objects[("pf-maps", "b/checkpoints/features.npz")] == b"f"
    assert minio.objects[("dev-reconstructions", "b/checkpoints/features.npz")] == b"f"


def test_copy_missing_in_r2_raises_and_minio_mirror_error_is_logged():
    r2, minio = CopyStore(), CopyStore()
    store = R2FirstStore(r2, minio, BUCKETS)
    with pytest.raises(ClientError):
        store.copy({"Bucket": "dev-reconstructions", "Key": "a/x"}, "dev-reconstructions", "b/x")
    r2.objects[("pf-maps", "a/x")] = b"x"
    store.copy({"Bucket": "dev-reconstructions", "Key": "a/x"}, "dev-reconstructions", "b/x")
    assert ("pf-maps", "b/x") in r2.objects
    assert ("dev-reconstructions", "b/x") not in minio.objects


def test_copy_minio_only():
    minio = CopyStore({("dev-reconstructions", "a/x"): b"x"})
    R2FirstStore(CopyStore(), minio, {}).copy({"Bucket": "dev-reconstructions", "Key": "a/x"}, "dev-reconstructions",
                                              "b/x")
    assert minio.objects[("dev-reconstructions", "b/x")] == b"x"
