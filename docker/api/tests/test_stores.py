from typing import Any

import pytest
from botocore.exceptions import ClientError, EndpointConnectionError
from litestar.exceptions import NotFoundException
from src.object_reads import read_object
from src.stores import ReadThroughStore, bucket_map

BUCKETS = bucket_map("dev-reconstructions=pf-maps, dev-captures=pf-captures")


class Store:
    def __init__(self, objects: dict[tuple[str, str], bytes], down: bool = False) -> None:
        self.objects = objects
        self.down = down
        self.calls: list[tuple[str, str]] = []

    def get_object(self, **request: Any) -> dict[str, Any]:
        self.calls.append((request["Bucket"], request["Key"]))
        if self.down:
            raise EndpointConnectionError(endpoint_url="http://172.17.0.1:19000")
        if (request["Bucket"], request["Key"]) not in self.objects:
            raise ClientError({"Error": {"Code": "NoSuchKey"}}, "GetObject")
        return {"Body": Body(self.objects[(request["Bucket"], request["Key"])])}

    def delete_objects(self, **request: Any) -> str:
        return "deleted in " + request["Bucket"]


class Body:
    def __init__(self, data: bytes) -> None:
        self.data = data

    def read(self) -> bytes:
        return self.data


def test_r2_first_with_its_bucket_name():
    r2, minio = Store({("pf-maps", "a"): b"r2"}), Store({("dev-reconstructions", "a"): b"minio"})
    assert read_object(ReadThroughStore(r2, minio, BUCKETS), "dev-reconstructions", "a", "x") == b"r2"
    assert minio.calls == []


def test_minio_for_an_object_r2_does_not_have():
    r2, minio = Store({}), Store({("dev-reconstructions", "a"): b"minio"})
    assert read_object(ReadThroughStore(r2, minio, BUCKETS), "dev-reconstructions", "a", "x") == b"minio"
    assert r2.calls == [("pf-maps", "a")]


def test_minio_when_r2_fails():
    r2, minio = Store({}, down=True), Store({("dev-reconstructions", "a"): b"minio"})
    assert read_object(ReadThroughStore(r2, minio, BUCKETS), "dev-reconstructions", "a", "x") == b"minio"


def test_missing_in_r2_and_minio_down_is_404():
    store = ReadThroughStore(Store({}), Store({}, down=True), BUCKETS)
    with pytest.raises(NotFoundException) as e:
        read_object(store, "dev-reconstructions", "a", "points")
    assert e.value.extra == {"code": "map_files_missing"}


def test_both_down_is_an_error():
    with pytest.raises(EndpointConnectionError):
        ReadThroughStore(Store({}, down=True), Store({}, down=True), BUCKETS).get_object(
            Bucket="dev-reconstructions", Key="a"
        )


def test_invalid_range_in_r2_is_not_retried():
    class BadRange(Store):
        def get_object(self, **request: Any) -> dict[str, Any]:
            raise ClientError({"Error": {"Code": "InvalidRange"}}, "GetObject")

    minio = Store({("dev-reconstructions", "a"): b"minio"})
    with pytest.raises(ClientError):
        ReadThroughStore(BadRange({}), minio, BUCKETS).get_object(
            Bucket="dev-reconstructions", Key="a", Range="bytes=9-"
        )
    assert minio.calls == []


def test_unmapped_bucket_and_writes_go_to_minio():
    r2, minio = Store({}), Store({("other", "a"): b"minio"})
    store = ReadThroughStore(r2, minio, BUCKETS)
    assert read_object(store, "other", "a", "x") == b"minio"
    assert r2.calls == []
    assert store.delete_objects(Bucket="dev-reconstructions") == "deleted in dev-reconstructions"
