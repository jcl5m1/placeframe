"""The warm list of recently loaded maps and the restart warming (src/warmup.py, task #378)."""

import json
from pathlib import Path
from uuid import UUID, uuid4

import pytest
from core.reconstruction_metrics import ReconstructionMetrics

from src import warmup
from src.warmup import WARM_FILE, read_warm_maps, record_map, warm_maps


def metrics(images: int = 100) -> ReconstructionMetrics:
    return ReconstructionMetrics(total_images=images, registered_images=images, num_3d_points=1000)


def test_a_recorded_map_is_read_back_most_recent_first(tmp_path: Path) -> None:
    a, b = uuid4(), uuid4()
    record_map(tmp_path, a, metrics())
    record_map(tmp_path, b, metrics(200))
    entries = read_warm_maps(tmp_path)
    assert [id for id, _ in entries] == [b, a]
    assert entries[0][1].total_images == 200


def test_recording_a_map_again_moves_it_to_the_front(tmp_path: Path) -> None:
    a, b = uuid4(), uuid4()
    record_map(tmp_path, a, metrics())
    record_map(tmp_path, b, metrics())
    record_map(tmp_path, a, metrics(300))
    entries = read_warm_maps(tmp_path)
    assert [id for id, _ in entries] == [a, b]  # one entry per map


def test_the_list_keeps_only_the_most_recent_maps(tmp_path: Path) -> None:
    ids = [uuid4() for _ in range(warmup.MAX_MAPS + 3)]
    for id in ids:
        record_map(tmp_path, id, metrics())
    entries = read_warm_maps(tmp_path)
    assert [id for id, _ in entries] == ids[::-1][: warmup.MAX_MAPS]


def test_a_missing_or_corrupt_warm_file_reads_as_empty(tmp_path: Path) -> None:
    assert read_warm_maps(tmp_path) == []
    (tmp_path / WARM_FILE).write_text("not json")
    assert read_warm_maps(tmp_path) == []
    (tmp_path / WARM_FILE).write_text(json.dumps({"id": "x"}))
    assert read_warm_maps(tmp_path) == []


def test_an_entry_that_does_not_parse_is_skipped(tmp_path: Path) -> None:
    a = uuid4()
    (tmp_path / WARM_FILE).write_text(json.dumps([{"id": "not-a-uuid"}, {"id": str(a), "metrics": {}}]))
    assert [id for id, _ in read_warm_maps(tmp_path)] == [a]


def test_warm_maps_loads_every_entry_and_skips_the_failures(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    import src.warmup as w

    monkeypatch.setattr(w, "WARM_MAPS", 8)
    a, b, c = uuid4(), uuid4(), uuid4()
    record_map(tmp_path, a, metrics())
    record_map(tmp_path, b, metrics())
    record_map(tmp_path, c, metrics())
    loaded: dict[UUID, ReconstructionMetrics] = {}

    def load(id: UUID, m: ReconstructionMetrics) -> None:
        if id == b:
            raise RuntimeError("the map is gone")
        loaded[id] = m

    warmed = warm_maps(tmp_path, load)
    assert warmed == [c, a]  # most recent first; b failed and did not stop the rest
    assert set(loaded) == {a, c}
    assert isinstance(loaded[a], ReconstructionMetrics)


def test_warm_maps_without_a_warm_file_loads_nothing(tmp_path: Path) -> None:
    assert warm_maps(tmp_path, lambda _id, _m: None) == []


def test_warming_disabled_records_nothing(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setattr(warmup, "ENABLED", False)
    record_map(tmp_path, uuid4(), metrics())
    assert not (tmp_path / WARM_FILE).exists()
    assert warmup.start(tmp_path, lambda _id, _m: None) is None


def test_a_process_warms_only_the_most_recent_maps(tmp_path: Path) -> None:
    # Task #445: LOCALIZER_WARM_MAPS (2) per process; the others load on first use.
    ids = [uuid4() for _ in range(5)]
    for i in ids:
        record_map(tmp_path, i, metrics())
    loaded: list[UUID] = []
    assert warm_maps(tmp_path, lambda id, m: loaded.append(id)) == ids[::-1][:2]
