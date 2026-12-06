import json
import time
from pathlib import Path
from types import SimpleNamespace
from uuid import uuid4

import pytest
from src import main
import src.map as map_module

from .test_map_download import FILES, FakeS3


class FakeMap:
    def __init__(self) -> None:
        self.ledger_stamp = None
        self.keypoints: dict[int, object] = {}
        self.pq_codes: dict[int, object] = {}


class BucketS3(FakeS3):
    def get_paginator(self, _operation: str):
        files = self.files

        class Paginator:
            def paginate(self, **kwargs: str):
                return [{"Contents": [{"Key": k} for k in files if k.startswith(kwargs["Prefix"])]}]

        return Paginator()

    def download_file(self, _bucket: str, key: str, local: str) -> None:
        Path(local).write_bytes(self.files[key])


@pytest.fixture
def setup(monkeypatch: pytest.MonkeyPatch, tmp_path: Path):
    client, clock = FakeS3({}), [0.0]
    reads: list[Path] = []

    def read(path: Path, *_args: object) -> FakeMap:
        reads.append(path)
        return FakeMap()

    monkeypatch.setattr(main, "s3_client", client)
    monkeypatch.setattr(main, "settings", SimpleNamespace(reconstructions_bucket="bucket"))
    monkeypatch.setattr(main, "RECONSTRUCTIONS_DIR", tmp_path / "reconstructions")
    monkeypatch.setattr(main.warmup, "record_map", lambda *_: None)
    monkeypatch.setattr(main.ledgers, "approved", lambda _id: (None, {}))
    monkeypatch.setattr(map_module, "MAP_MANIFESTS", tmp_path / "manifests")
    monkeypatch.setattr(map_module, "_read_map", read)
    cache = main.MapCache(measure=lambda: 0, pinned=set, clock=lambda: clock[0], final=(map_module.MapFilesMissing,))
    monkeypatch.setattr(main, "_maps", cache)
    return client, clock, reads, cache


def settle(cache, id) -> None:
    end = time.monotonic() + 5
    while cache.loading(id):
        assert time.monotonic() < end, "timed out"
        time.sleep(0.005)


def test_a_map_without_files_answers_404_and_is_logged_once(setup, capsys: pytest.CaptureFixture[str]) -> None:
    client, clock, _, cache = setup
    a = uuid4()
    listings: list[int] = []
    paginator = client.get_paginator

    def counted(operation: str):
        listings.append(1)
        return paginator(operation)

    client.get_paginator = counted
    with pytest.raises(main.MapLoading):  # the load starts in the background
        main.require_maps([a], {a: None})
    settle(cache, a)
    for _ in range(10):
        with pytest.raises(main.MissingMapFiles) as e:
            main.require_maps([a], {a: None})
        assert e.value.ids == [a]
        clock[0] += 5.0
    assert len(listings) == 1
    assert capsys.readouterr().out.count("its files are missing") == 1


def test_the_map_loads_when_its_files_appear_after_the_cache_time(setup) -> None:
    client, clock, reads, cache = setup
    a = uuid4()
    with pytest.raises(main.MapLoading):
        main.require_maps([a], {a: None})
    settle(cache, a)
    client.files = dict(FILES)
    clock[0] = 30.0
    with pytest.raises(main.MissingMapFiles):  # still in the cache time: the bucket is not listed again
        main.require_maps([a], {a: None})
    clock[0] = 61.0
    with pytest.raises(main.MapLoading):
        main.require_maps([a], {a: None})
    settle(cache, a)
    assert a in main.require_maps([a], {a: None}) and len(reads) == 1


def test_a_request_goes_on_with_the_maps_that_are_not_missing(setup, monkeypatch: pytest.MonkeyPatch) -> None:
    _, _, _, cache = setup
    a, b = uuid4(), uuid4()
    monkeypatch.setattr(main, "s3_client", BucketS3({f"{b}/{rel}": data for rel, data in FILES.items()}))
    with pytest.raises(main.MapLoading):
        main.require_maps([a, b], {a: None, b: None})
    settle(cache, a)
    settle(cache, b)
    assert list(main.require_maps([a, b], {a: None, b: None})) == [b]


def test_a_damaged_model_stays_a_load_error(setup, monkeypatch: pytest.MonkeyPatch) -> None:
    client, _, _, cache = setup
    a = uuid4()
    client.files = dict(FILES)

    def damaged(*_args: object):
        raise ValueError("sfm_model: bad file")

    monkeypatch.setattr(map_module, "_read_map", damaged)
    with pytest.raises(main.MapLoading):
        main.require_maps([a], {a: None})
    settle(cache, a)
    with pytest.raises(ValueError, match="bad file"):
        main.require_maps([a], {a: None})


def test_the_answer_is_404_with_its_code() -> None:
    a = uuid4()
    answer = main.map_files_missing_response(None, main.MissingMapFiles([a]))
    assert answer.status_code == 404
    assert json.loads(answer.render(answer.content, "application/json")) == {
        "status_code": 404,
        "detail": "The map's files are missing on the server",
        "extra": {"code": "map_files_missing", "maps": [str(a)]},
    }
