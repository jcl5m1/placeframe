"""The map file downloads of the text model (src/map.py, task #376): the localizer's processes share the download
directory, and a file already downloaded by another process is kept when its sha256 is the manifest's."""

import hashlib
import json
import re
from pathlib import Path
from uuid import UUID, uuid4

import pytest
import src.map as map_module
from src.map import load_map

FILES = {
    "features.h5": b"features",
    "global_descriptors.h5": b"global",
    "opq_matrix.tf": b"opq",
    "pq_quantizer.pq": b"quantizer",
    "sfm_model/cameras.txt": b"cameras",
    "sfm_model/images.txt": b"images",
    "sfm_model/points3D.txt": b"points",
    "sfm_model/points3D.npz": b"points-npz",
    "sfm_model/rigs.txt": b"rigs",
    "sfm_model/frames.txt": b"frames",
    "sfm_model/frame_poses.npz": b"poses",
}


class FakeS3:
    """An S3 client that serves the keys of one map and counts the downloads."""

    def __init__(self, files: dict[str, bytes]) -> None:
        self.files = files  # object name under <id>/ -> content
        self.downloads: list[str] = []

    def get_paginator(self, _operation: str):
        files = self.files

        class Paginator:
            def paginate(self, **kwargs):
                return [{"Contents": [{"Key": f"{kwargs['Prefix']}{rel}"} for rel in files]}]

        return Paginator()

    def download_file(self, _bucket: str, key: str, local: str) -> None:
        self.downloads.append(key)
        Path(local).write_bytes(self.files[key.split("/", 1)[1]])


@pytest.fixture
def setup(tmp_path: Path, monkeypatch: pytest.MonkeyPatch):
    id = uuid4()
    manifests = tmp_path / "manifests"
    manifests.mkdir()
    objects = {rel: {"sha256": hashlib.sha256(data).hexdigest()} for rel, data in FILES.items()}
    (manifests / f"{id}.json").write_text(json.dumps({"objects": objects}))
    monkeypatch.setattr(map_module, "MAP_MANIFESTS", manifests)
    monkeypatch.setattr(map_module, "_read_map", lambda *_: "map")
    return id, FakeS3(FILES), tmp_path / "reconstructions"


def load(setup: tuple[UUID, FakeS3, Path]):
    id, client, dir = setup
    return load_map(id, client, "bucket", dir, None)


def test_a_second_process_keeps_the_files_of_an_earlier_download(setup) -> None:
    assert load(setup) == "map"
    _id, client, _ = setup
    assert len(client.downloads) == len(FILES)
    client.downloads.clear()
    assert load(setup) == "map"
    assert client.downloads == []


def test_only_a_changed_file_is_downloaded_again(setup) -> None:
    id, client, dir = setup
    assert load(setup) == "map"
    client.downloads.clear()
    changed = dir / str(id) / "sfm_model" / "images.txt"
    changed.write_bytes(b"changed")
    assert load(setup) == "map"
    assert client.downloads == [f"{id}/sfm_model/images.txt"]
    assert changed.read_bytes() == FILES["sfm_model/images.txt"]


def test_a_map_without_a_manifest_is_downloaded_every_time(setup) -> None:
    id, client, dir = setup
    (dir.parent / "manifests" / f"{id}.json").unlink()
    assert load(setup) == "map"
    client.downloads.clear()
    assert load(setup) == "map"
    assert len(client.downloads) == len(FILES)


def test_a_map_without_objects_is_missing(setup) -> None:
    id, client, dir = setup
    client.files = {}
    with pytest.raises(map_module.MapFilesMissing, match=re.escape(f"no object under {id}/")):
        load_map(id, client, "bucket", dir, None)
    assert client.downloads == []


def test_a_map_without_its_model_files_is_missing(setup) -> None:
    id, client, dir = setup
    client.files = {"features.h5": b"features", "global_descriptors.h5": b"global"}
    with pytest.raises(map_module.MapFilesMissing, match=re.escape("no sfm_model/, opq_matrix.tf, pq_quantizer.pq")):
        load_map(id, client, "bucket", dir, None)
    assert client.downloads == []
