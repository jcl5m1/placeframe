from uuid import UUID, uuid4

import pytest
from src import lease_lanes
from src.lease_lanes import Job, LaneState, is_small, lane_of, pick, queue_info
from src.routers import leases

MB = 1_000_000
LIMIT = 120 * MB


def job(size: int | None, status: str = "queued", current: int | None = None, total: int | None = None) -> Job:
    return Job(id=uuid4(), capture_session_id=uuid4(), status=status, size=size, progress_current=current,
               progress_total=total)


def test_lane_header():
    assert lane_of("small") == "small"
    assert lane_of(" Small ") == "small"
    assert lane_of(None) is None
    assert lane_of("big") is None


def test_unknown_size_is_not_small():
    assert is_small(16 * MB, LIMIT)
    assert is_small(LIMIT, LIMIT)
    assert not is_small(LIMIT + 1, LIMIT)
    assert not is_small(None, LIMIT)


def test_the_small_worker_never_takes_a_big_job():
    big = job(2_175 * MB)
    assert pick([big], "small", small_active=True, limit=LIMIT) is None
    assert pick([job(None)], "small", small_active=True, limit=LIMIT) is None


def test_the_small_worker_takes_the_oldest_small_job_behind_big_ones():
    big, phone, phone2 = job(2_175 * MB), job(16 * MB), job(30 * MB)
    assert pick([big, phone, phone2], "small", small_active=True, limit=LIMIT) == phone


def test_the_default_worker_leaves_small_jobs_to_an_active_small_worker():
    big, phone = job(2_175 * MB), job(16 * MB)
    assert pick([phone, big], None, small_active=True, limit=LIMIT) == big
    assert pick([phone], None, small_active=True, limit=LIMIT) is None


def test_without_a_small_worker_the_default_worker_takes_every_job():
    phone, big = job(16 * MB), job(2_175 * MB)
    assert pick([phone, big], None, small_active=False, limit=LIMIT) == phone


def test_the_small_lane_is_active_for_a_window_after_a_poll():
    now = [100.0]
    state = LaneState(clock=lambda: now[0])
    assert not state.small_active(300)
    state.saw_small()
    now[0] += 299
    assert state.small_active(300)
    now[0] += 2
    assert not state.small_active(300)


def test_a_small_job_behind_a_big_build_without_a_small_worker():
    d10 = job(2_175 * MB, status="reconstructing", current=722, total=16422)
    phone = job(16 * MB)
    info = queue_info(phone, [phone], [d10], small_active=False, limit=LIMIT)
    assert info == {
        "queue_position": 1,
        "waiting_for": "waiting for the reconstruction worker: it builds another build (reconstructing 722/16422)",
    }


def test_a_small_job_with_a_small_worker_does_not_wait_for_the_big_build():
    d10 = job(2_175 * MB, status="reconstructing", current=722, total=16422)
    big_queued, phone = job(1_320 * MB), job(16 * MB)
    info = queue_info(phone, [big_queued, phone], [d10], small_active=True, limit=LIMIT)
    assert info == {"queue_position": 1, "waiting_for": "next for the small-job worker; waiting for it to take the job"}


def test_position_counts_the_jobs_ahead_in_the_same_lane():
    a, b, me = job(10 * MB), job(2_000 * MB), job(20 * MB)
    running = [job(5 * MB, status="matching_features", current=10, total=20)]
    info = queue_info(me, [a, b, me], running, small_active=True, limit=LIMIT)
    assert info["queue_position"] == 2
    assert info["waiting_for"] == (
        "waiting for the small-job worker: it builds another build (matching features 10/20); 1 job ahead"
    )
    assert queue_info(me, [a, b, me], [], small_active=False, limit=LIMIT)["queue_position"] == 3


def test_a_job_that_is_not_queued_has_no_queue_info():
    running = job(16 * MB, status="reconstructing")
    assert queue_info(running, [], [running], small_active=True, limit=LIMIT) == {}


def test_the_default_limit_is_120_mb():
    assert lease_lanes.SMALL_MAX_BYTES == LIMIT


class FakeStorage:
    def __init__(self, sizes: dict[str, int | None]) -> None:
        self.sizes = sizes
        self.calls: list[str] = []

    def object_size(self, bucket: str, key: str) -> int | None:
        self.calls.append(key)
        return self.sizes.get(key)


@pytest.mark.anyio
async def test_capture_size_is_cached_once_known(monkeypatch: pytest.MonkeyPatch):
    known, missing = UUID(int=1), UUID(int=2)
    storage = FakeStorage({f"{known}.tar": 16 * MB})
    monkeypatch.setattr(leases, "get_storage", lambda: storage)
    monkeypatch.setattr(leases, "_capture_sizes", {})
    assert await leases.capture_size(known) == 16 * MB
    assert await leases.capture_size(known) == 16 * MB
    assert await leases.capture_size(missing) is None
    assert await leases.capture_size(missing) is None
    assert storage.calls == [f"{known}.tar", f"{missing}.tar", f"{missing}.tar"]
