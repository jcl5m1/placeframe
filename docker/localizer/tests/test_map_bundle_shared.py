"""The shared bundle folder (src/map.py shared_bundle, task #445): the three localizer processes download and
extract a map's bundle once, under a file lock, into a folder that a rename makes visible complete."""

import hashlib
import json
import multiprocessing
import os
import threading
import time
from pathlib import Path
from uuid import uuid4

import pytest
import src.map as map_module
from src.map import BUNDLE_KEY, BUNDLE_MEMBERS, BUNDLE_SCHEMA, MapChanged, load_map, shared_bundle

from .test_map_bundle import bundle


def members(id) -> dict[str, bytes]:
    m = {n: (n * 1000).encode() for n in sorted(BUNDLE_MEMBERS)}
    m["bundle.json"] = json.dumps({"schema": BUNDLE_SCHEMA, "reconstruction_id": str(id)}).encode()
    return m


class FakeS3:
    """Serves one map's bundle; each download is written to a log file (shared by forked processes) and is slow."""

    def __init__(self, id, data: bytes, log: Path, delay: float = 0.3) -> None:
        self.id, self.data, self.log, self.delay = id, data, log, delay

    def get_paginator(self, _operation: str):
        id = self.id

        class Paginator:
            def paginate(self, **_kwargs):
                return [{"Contents": [{"Key": f"{id}/{BUNDLE_KEY}"}]}]

        return Paginator()

    def download_file(self, _bucket: str, key: str, local: str) -> None:
        with open(self.log, "a") as f:
            f.write(f"{os.getpid()} {key}\n")
        time.sleep(self.delay)
        Path(local).write_bytes(self.data)

    def downloads(self) -> int:
        return len(self.log.read_text().splitlines()) if self.log.exists() else 0


@pytest.fixture
def setup(tmp_path: Path, monkeypatch: pytest.MonkeyPatch):
    id = uuid4()
    data = bundle(id, members(id))
    manifests = tmp_path / "manifests"
    (manifests / "derived").mkdir(parents=True)
    (manifests / f"{id}.json").write_text(json.dumps({"objects": {}}))
    sha = hashlib.sha256(data).hexdigest()
    (manifests / "derived" / f"{id}.json").write_text(json.dumps({"objects": {BUNDLE_KEY: {"sha256": sha}}}))
    monkeypatch.setattr(map_module, "MAP_MANIFESTS", manifests)
    monkeypatch.setattr(map_module, "_read_map", lambda folder, *_: folder)
    return id, FakeS3(id, data, tmp_path / "downloads.log"), tmp_path / "reconstructions"


def test_threads_share_one_download_and_extract(setup) -> None:
    id, s3, dir = setup
    out: list = []
    ts = [threading.Thread(target=lambda: out.append(load_map(id, s3, "b", dir, None))) for _ in range(3)]
    for t in ts:
        t.start()
    for t in ts:
        t.join(10)
    assert s3.downloads() == 1
    assert len(set(out)) == 1 and (out[0] / "bundle.json").is_file() and (out[0] / "sfm_model").is_dir()
    assert [p.name for p in (dir / "bundles").iterdir() if p.is_dir()] == [out[0].name]  # no temporary folder left


def _load_in_process(id, s3, dir, q) -> None:
    q.put(str(load_map(id, s3, "b", dir, None)))


def test_three_processes_share_one_download_and_extract(setup) -> None:
    id, s3, dir = setup
    ctx = multiprocessing.get_context("fork")
    q = ctx.Queue()
    ps = [ctx.Process(target=_load_in_process, args=(id, s3, dir, q)) for _ in range(3)]
    for p in ps:
        p.start()
    for p in ps:
        p.join(20)
        assert p.exitcode == 0
    folders = {q.get(timeout=5) for _ in ps}
    assert s3.downloads() == 1 and len(folders) == 1


def test_a_later_load_and_a_restart_use_the_folder_without_a_download(setup) -> None:
    id, s3, dir = setup
    assert shared_bundle(id, s3, "b", dir)[1] == "downloaded"
    assert shared_bundle(id, s3, "b", dir)[1] == "shared"
    assert s3.downloads() == 1


def test_unfinished_work_and_an_older_bundle_are_removed(setup) -> None:
    id, s3, dir = setup
    root = dir / "bundles"
    (root / f"{id}.99999.tmp" / "map").mkdir(parents=True)  # a process stopped during the extract
    (root / f"{id}.0123456789abcdef").mkdir()  # the folder of an older bundle of this map
    other = root / f"{uuid4()}.0123456789abcdef"
    other.mkdir()
    folder, _ = shared_bundle(id, s3, "b", dir)
    assert sorted(p.name for p in root.iterdir() if p.is_dir()) == sorted([folder.name, other.name])


def test_a_bundle_that_differs_from_its_manifest_is_not_kept(setup) -> None:
    id, s3, dir = setup
    s3.data = s3.data + b"x"
    with pytest.raises(MapChanged):
        shared_bundle(id, s3, "b", dir)
    assert not [p for p in (dir / "bundles").iterdir() if p.is_dir()]


def test_a_shared_folder_that_does_not_read_is_extracted_again(setup, monkeypatch: pytest.MonkeyPatch) -> None:
    id, s3, dir = setup
    folder, _ = shared_bundle(id, s3, "b", dir)
    calls = []

    def read(f, *_):
        calls.append(f)
        if len(calls) == 1:
            raise OSError("damaged")
        return f

    monkeypatch.setattr(map_module, "_read_map", read)
    assert load_map(id, s3, "b", dir, None) == folder and s3.downloads() == 2


@pytest.fixture
def removed_dir(tmp_path: Path):
    # A directory removed while still open: as a bind mount whose host directory was moved away, it is still a
    # directory, with link count 0, and creating anything in it fails with ENOENT.
    gone = tmp_path / "moved_away"
    gone.mkdir()
    fd = os.open(gone, os.O_RDONLY)
    gone.rmdir()
    yield Path(f"/proc/self/fd/{fd}")
    os.close(fd)


def test_a_removed_download_dir_loads_into_the_private_dir(
    setup, removed_dir: Path, tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    id, s3, _ = setup
    private = tmp_path / "private"
    monkeypatch.setattr(map_module, "PRIVATE_DOWNLOAD_DIR", private, raising=False)
    assert removed_dir.is_dir() and removed_dir.stat().st_nlink == 0
    folder = load_map(id, s3, "b", removed_dir, None)
    assert folder.parent == private / "bundles" and (folder / "bundle.json").is_file()
    assert load_map(id, s3, "b", removed_dir, None) == folder and s3.downloads() == 1


def test_a_late_failed_read_does_not_remove_the_new_copy_another_thread_reads(
    setup, monkeypatch: pytest.MonkeyPatch
) -> None:
    # Threads A and C both get the same damaged shared folder. A's read fails first: A extracts a new copy and reads
    # it. C's read of the damaged copy fails while A reads the new one; C's cleanup must leave A's copy alone.
    id, s3, dir = setup
    folder, _ = shared_bundle(id, s3, "b", dir)
    (folder / "bundle.json").write_text("damaged")
    c_read_damaged, a_reads_new_copy, c_moved_on = threading.Event(), threading.Event(), threading.Event()
    download = s3.download_file

    def download_file(bucket: str, key: str, local: str) -> None:
        if threading.current_thread().name == "C":
            c_moved_on.set()
        download(bucket, key, local)

    def read(f: Path, *_):
        me = threading.current_thread().name
        if (f / "bundle.json").read_text() == "damaged":
            if me == "C":
                c_read_damaged.set()
                a_reads_new_copy.wait(10)
            else:
                c_read_damaged.wait(10)
            raise OSError("damaged")
        if me == "C":
            c_moved_on.set()
            return f
        a_reads_new_copy.set()
        c_moved_on.wait(10)
        json.loads((f / "bundle.json").read_text())  # A reads on: the copy must still be there
        return f

    monkeypatch.setattr(s3, "download_file", download_file)
    monkeypatch.setattr(map_module, "_read_map", read)
    out: dict[str, object] = {}

    def run(name: str) -> None:
        try:
            out[name] = load_map(id, s3, "b", dir, None)
        except Exception as e:
            out[name] = e

    ts = [threading.Thread(target=run, args=(n,), name=n) for n in ("A", "C")]
    for t in ts:
        t.start()
    for t in ts:
        t.join(20)
    assert out["A"] == folder and out["C"] == folder, out
    assert s3.downloads() == 2  # the first extract and A's; C uses A's copy
