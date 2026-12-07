import io
from typing import Any

import pytest
from botocore.exceptions import ClientError, EndpointConnectionError
from litestar.exceptions import NotFoundException
from src.object_reads import read_object
from src.stores import R2FirstStore, ReadThroughStore, bucket_map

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


class WriteStore:
    def __init__(self, keys: list[str] | None = None, down: bool = False) -> None:
        self.keys = dict.fromkeys(keys or [], b"")
        self.down = down
        self.calls: list[tuple[str, str, str]] = []

    def check(self, method: str, bucket: str, key: str) -> None:
        self.calls.append((method, bucket, key))
        if self.down:
            raise EndpointConnectionError(endpoint_url="http://172.17.0.1:19000")

    def put_object(self, **request: Any) -> dict[str, Any]:
        self.check("put", request["Bucket"], request["Key"])
        self.keys[request["Key"]] = request["Body"]
        return {"ETag": "x"}

    def upload_fileobj(self, **request: Any) -> None:
        self.check("upload", request["Bucket"], request["Key"])
        self.keys[request["Key"]] = request["Fileobj"].read()
        request["Fileobj"].close()

    def delete_objects(self, **request: Any) -> dict[str, Any]:
        self.check("delete", request["Bucket"], ",".join(o["Key"] for o in request["Delete"]["Objects"]))
        for o in request["Delete"]["Objects"]:
            self.keys.pop(o["Key"], None)
        return {"Deleted": request["Delete"]["Objects"]}

    def get_paginator(self, name: str) -> Any:
        store = self

        class Pages:
            def paginate(self, **request: Any) -> Any:
                store.check("list", request["Bucket"], request.get("Prefix", ""))
                return iter([{"Contents": [{"Key": k} for k in sorted(store.keys) if k.startswith(request["Prefix"])]}])

        return Pages()


def test_r2_write_first_then_minio_mirror():
    r2, minio = WriteStore(), WriteStore()
    store = R2FirstStore(r2, minio, BUCKETS)
    store.upload_fileobj(Fileobj=io.BytesIO(b"tar"), Bucket="dev-captures", Key="c.tar", ExtraArgs={})
    store.put_object(Bucket="dev-reconstructions", Key="r/a", Body=b"m")
    assert r2.calls == [("upload", "pf-captures", "c.tar"), ("put", "pf-maps", "r/a")]
    assert minio.calls == [("upload", "dev-captures", "c.tar"), ("put", "dev-reconstructions", "r/a")]
    assert r2.keys["c.tar"] == minio.keys["c.tar"] == b"tar"


def test_minio_down_write_is_in_r2_only():
    r2, minio = WriteStore(), WriteStore(down=True)
    R2FirstStore(r2, minio, BUCKETS).put_object(Bucket="dev-reconstructions", Key="r/a", Body=b"m")
    assert r2.keys == {"r/a": b"m"}


def test_r2_down_write_fails():
    with pytest.raises(EndpointConnectionError):
        R2FirstStore(WriteStore(down=True), WriteStore(), BUCKETS).put_object(
            Bucket="dev-reconstructions", Key="r/a", Body=b"m"
        )


def test_bucket_without_r2_name_stays_in_minio():
    r2, minio = WriteStore(), WriteStore()
    R2FirstStore(r2, minio, BUCKETS).put_object(Bucket="loki", Key="x", Body=b"m")
    assert r2.calls == []
    assert minio.keys == {"x": b"m"}


def test_listing_merges_and_delete_reaches_both():
    r2, minio = WriteStore(["r/a", "r/b"]), WriteStore(["r/b", "r/old", "s/x"])
    store = R2FirstStore(r2, minio, BUCKETS)
    pages = list(store.get_paginator("list_objects_v2").paginate(Bucket="dev-reconstructions", Prefix="r/"))
    keys = [o["Key"] for p in pages for o in p["Contents"]]
    assert keys == ["r/a", "r/b", "r/old"]
    for p in pages:
        store.delete_objects(
            Bucket="dev-reconstructions", Delete={"Objects": [{"Key": o["Key"]} for o in p["Contents"]]}
        )
    assert r2.keys == {}
    assert minio.keys == {"s/x": b""}


def test_listing_with_minio_down_is_r2_only():
    r2 = WriteStore(["r/a"])
    store = R2FirstStore(r2, WriteStore(down=True), BUCKETS)
    pages = list(store.get_paginator("list_objects_v2").paginate(Bucket="dev-reconstructions", Prefix="r/"))
    assert [o["Key"] for p in pages for o in p["Contents"]] == ["r/a"]
