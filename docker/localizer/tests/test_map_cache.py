"""The byte limit of the loaded maps (src/map_cache.py, task #295)."""

import gc
import threading
import time
from uuid import uuid4

import numpy as np
import pytest
from src.map_cache import GIB, MapCache, array_bytes


class FakeMap:
    def __init__(self, gib: float) -> None:
        self.keypoints = {1: np.zeros(int(gib * GIB / 4 / 1000), np.float32)}  # small: no real memory is used
        self.pq_codes: dict = {}
        self.tile_descriptors = np.zeros(1, np.float32)
        self.gib = gib


class Memory:
    """A fake process memory: a load adds the map's size."""

    def __init__(self) -> None:
        self.bytes = 0

    def __call__(self) -> int:
        return self.bytes


def make(limit_gib: float, idle_s: float = 0.0):
    memory, clock, freed = Memory(), [0.0], []
    cache = MapCache(int(limit_gib * GIB), idle_s, on_free=freed.append, measure=memory, clock=lambda: clock[0])

    def loader(gib: float):
        def load():
            memory.bytes += int(gib * GIB)
            return FakeMap(gib)

        return load

    return cache, loader, clock, freed


def test_least_recently_used_maps_are_dropped_above_the_limit() -> None:
    cache, loader, clock, freed = make(5.0)
    a, b, c = uuid4(), uuid4(), uuid4()
    cache.get(a, loader(2.0))
    cache.get(b, loader(2.0))
    clock[0] = 1
    cache.get(a, loader(2.0))  # used again: b is now the oldest
    assert cache.loads == 2
    cache.get(c, loader(2.0))
    gc.collect()
    assert a in cache and c in cache and b not in cache
    assert cache.evictions == 1 and len(freed) == 1
    assert abs(cache.total_bytes - 4 * GIB) < 1e6


def test_a_map_larger_than_the_limit_is_kept_alone() -> None:
    cache, loader, _, _ = make(3.0)
    a, big = uuid4(), uuid4()
    cache.get(a, loader(1.0))
    m = cache.get(big, loader(4.0))
    assert m.gib == 4.0 and big in cache and a not in cache and len(cache) == 1


def test_size_is_at_least_the_array_bytes() -> None:
    cache, _, _, _ = make(10.0)
    a = uuid4()
    m = cache.get(a, lambda: FakeMap(0.5))  # the fake memory does not grow
    assert cache.sizes()[a] == array_bytes(m) > 0


def test_unused_maps_are_dropped_after_the_idle_time() -> None:
    cache, loader, clock, freed = make(10.0, idle_s=3600)
    a, b = uuid4(), uuid4()
    cache.get(a, loader(1.0))
    clock[0] = 3000
    cache.get(b, loader(1.0))
    clock[0] = 3700
    assert cache.drop_idle() == [a]
    gc.collect()
    assert b in cache and len(freed) == 1


def test_no_limit() -> None:
    cache, loader, _, _ = make(0.0)
    for _ in range(5):
        cache.get(uuid4(), loader(3.0))
    assert len(cache) == 5


def test_discard_loads_the_map_again() -> None:
    # Task #330: a map whose approved landmark removals changed is dropped and loaded again (main.ready_map refreshes it).
    cache, loader, _, _ = make(5.0)
    a = uuid4()
    old = cache.get(a, loader(1.0))
    assert not cache.discard(a, FakeMap(1.0))  # another copy: kept
    assert cache.discard(a, old) and a not in cache
    assert not cache.discard(a)
    new = cache.get(a, loader(1.0))
    assert new is not old and cache.loads == 2


# Task #445: background loads. A request never waits for a load; it gets None (503 map_loading) until the map is in.


def wait_until(cond, timeout: float = 5.0) -> None:
    end = time.monotonic() + timeout
    while not cond():
        assert time.monotonic() < end, "timed out"
        time.sleep(0.005)


def gated(loader, gib: float):
    """A load that waits until the test opens the gate."""
    gate, started = threading.Event(), threading.Event()
    inner = loader(gib)

    def load():
        started.set()
        assert gate.wait(5)
        return inner()

    return load, gate, started


def test_a_cold_map_loads_in_the_background_and_the_request_does_not_wait() -> None:
    cache, loader, _, _ = make(5.0)
    a = uuid4()
    load, gate, started = gated(loader, 1.0)
    t = time.monotonic()
    assert cache.ready(a, load) is None
    assert time.monotonic() - t < 0.5 and started.wait(5) and cache.loading(a)
    assert cache.ready(a, load) is None  # a second request: still loading, no second load
    gate.set()
    wait_until(lambda: a in cache and not cache.loading(a))
    assert cache.ready(a, load) is not None and cache.loads == 1


def test_a_loaded_map_is_served_while_another_map_loads() -> None:
    cache, loader, _, _ = make(5.0)
    a, b = uuid4(), uuid4()
    m_b = cache.get(b, loader(1.0))
    load, gate, started = gated(loader, 1.0)
    assert cache.ready(a, load) is None and started.wait(5)
    t = time.monotonic()
    assert cache.ready(b, loader(1.0)) is m_b
    assert time.monotonic() - t < 0.1
    gate.set()
    wait_until(lambda: a in cache)


def test_a_failed_background_load_is_raised_once_and_then_tried_again() -> None:
    cache, loader, _, _ = make(5.0)
    a = uuid4()

    def fail():
        raise RuntimeError("map changed")

    assert cache.ready(a, fail) is None
    wait_until(lambda: not cache.loading(a))
    with pytest.raises(RuntimeError, match="map changed"):
        cache.ready(a, fail)
    assert cache.ready(a, loader(1.0)) is None  # loads again
    wait_until(lambda: a in cache)


def test_refresh_serves_the_old_copy_until_the_new_one_is_loaded() -> None:
    cache, loader, _, _ = make(5.0)
    a = uuid4()
    old = cache.get(a, loader(1.0))
    load, gate, started = gated(loader, 1.0)
    cache.refresh(a, load)
    assert started.wait(5)
    assert cache.ready(a, loader(1.0)) is old
    gate.set()
    wait_until(lambda: not cache.loading(a))
    new = cache.ready(a, loader(1.0))
    assert new is not None and new is not old and len(cache) == 1


def test_a_request_during_a_blocking_warm_load_does_not_start_a_second_load() -> None:
    cache, loader, _, _ = make(5.0)
    a = uuid4()
    load, gate, started = gated(loader, 1.0)
    warm = threading.Thread(target=cache.get, args=(a, load))
    warm.start()
    assert started.wait(5)
    assert cache.ready(a, loader(1.0)) is None
    gate.set()
    warm.join(5)
    assert cache.loads == 1 and cache.ready(a, loader(1.0)) is not None


def test_the_idle_drop_keeps_the_pinned_maps() -> None:
    memory, clock = Memory(), [0.0]
    a, b = uuid4(), uuid4()
    cache = MapCache(5 * GIB, 3600.0, pinned=lambda: {a}, measure=memory, clock=lambda: clock[0])
    cache.get(a, lambda: FakeMap(1.0))
    cache.get(b, lambda: FakeMap(1.0))
    clock[0] = 7200.0
    assert cache.drop_idle() == [b]
    assert a in cache and b not in cache


# After the OOM of 12-03 20:56 (task #445): room is made before a load, a requested map is dropped last, a warm load
# only takes free room, and the load slot keeps the loads of several processes apart.
def sized(gib_by_id: dict):
    return lambda map_id: int(gib_by_id.get(map_id, 0) * GIB)


def test_room_is_made_before_the_load() -> None:
    memory, clock = Memory(), [0.0]
    a, b, c = uuid4(), uuid4(), uuid4()
    cache = MapCache(2 * GIB, 0.0, measure=memory, clock=lambda: clock[0], estimate=sized({c: 1.0}))
    seen = []

    def load(gib):
        def f():
            seen.append(set(cache.sizes()))
            memory.bytes += int(gib * GIB)
            return FakeMap(gib)

        return f

    cache.get(a, load(1.0))
    cache.get(b, load(0.8))
    cache.get(c, load(1.0))
    assert seen[-1] == {b}  # a (least recently used) was dropped before c loaded, not after
    assert set(cache.sizes()) == {b, c}


def test_a_measured_size_is_used_for_the_next_load_of_the_map() -> None:
    cache, loader, _, _ = make(2.0)
    a = uuid4()
    cache.get(a, loader(1.5))
    assert cache.discard(a)
    assert cache.expected_bytes(a) == int(1.5 * GIB)


def test_a_recently_requested_map_is_dropped_last() -> None:
    memory, clock = Memory(), [0.0]
    a, b, c = uuid4(), uuid4(), uuid4()
    cache = MapCache(2 * GIB, 0.0, measure=memory, clock=lambda: clock[0], estimate=sized({c: 1.0}))

    def load(gib):
        def f():
            memory.bytes += int(gib * GIB)
            return FakeMap(gib)

        return f

    cache.get(a, load(1.0))
    cache.get(b, load(0.8))
    assert cache.ready(a, load(1.0)) is not None  # a request uses a: it becomes the most recently requested
    cache.get(c, load(1.0))
    assert set(cache.sizes()) == {a, c}
    clock[0] = 1000.0  # long after the request
    d = uuid4()
    cache.get(d, load(1.0))
    assert a not in cache


def test_a_map_fits_only_in_free_room() -> None:
    a, b = uuid4(), uuid4()
    memory = Memory()
    cache = MapCache(2 * GIB, 0.0, measure=memory, estimate=sized({a: 1.5, b: 1.0}))
    assert cache.fits(a)

    def load():
        memory.bytes += int(1.5 * GIB)
        return FakeMap(1.5)

    cache.get(a, load)
    assert cache.fits(a) and not cache.fits(b)


def test_the_load_slot_keeps_loads_of_two_caches_apart() -> None:
    slot = threading.Lock()
    running, peak = [0], [0]
    guard = threading.Lock()

    def load():
        with guard:
            running[0] += 1
            peak[0] = max(peak[0], running[0])
        time.sleep(0.05)
        with guard:
            running[0] -= 1
        return FakeMap(0.1)

    caches = [MapCache(5 * GIB, 0.0, measure=Memory(), load_slot=lambda low=False: slot) for _ in range(3)]
    ids = [uuid4() for _ in range(3)]
    for c in caches:
        for i in ids:
            assert c.ready(i, load) is None
    for c in caches:
        wait_until(lambda c=c: all(i in c for i in ids))
    assert peak[0] == 1


def test_a_load_drops_maps_of_this_process_until_the_container_has_the_memory() -> None:
    memory = Memory()
    free = [10 * GIB]
    a, b, c = uuid4(), uuid4(), uuid4()
    cache = MapCache(10 * GIB, 0.0, measure=memory, estimate=sized({c: 1.0}), headroom=lambda: free[0])

    def load(gib):
        def f():
            memory.bytes += int(gib * GIB)
            free[0] -= int(gib * GIB)
            return FakeMap(gib)

        return f

    cache.get(a, load(1.0))
    cache.get(b, load(1.0))
    free[0] = int(2.5 * GIB)  # other processes use the rest; c needs 2 x 1 GiB + 1 GiB margin
    real_trim = cache_trim = []

    def dropped_frees() -> None:  # a dropped map gives its memory back
        free[0] += GIB
        cache_trim.append(1)

    import src.map_cache as mc

    old = mc.trim_heap
    mc.trim_heap = dropped_frees
    try:
        cache.get(c, load(1.0))
    finally:
        mc.trim_heap = old
    assert a not in cache and b in cache and c in cache and real_trim


def test_a_warm_load_is_skipped_without_memory_or_room() -> None:
    a, b = uuid4(), uuid4()
    free = [1 * GIB]
    cache = MapCache(2 * GIB, 0.0, measure=Memory(), estimate=sized({a: 0.5, b: 0.5}), headroom=lambda: free[0])
    assert cache.get(a, lambda: FakeMap(0.5), optional=True) is None and a not in cache
    free[0] = 10 * GIB
    assert cache.get(a, lambda: FakeMap(0.5), optional=True) is not None


def test_the_memory_guard_drops_maps_until_the_container_has_free_memory() -> None:
    memory, free = Memory(), [5 * GIB]
    a, b, c = uuid4(), uuid4(), uuid4()
    cache = MapCache(10 * GIB, 0.0, measure=memory, headroom=lambda: free[0])
    for i in (a, b, c):
        cache.get(i, lambda: FakeMap(0.5))
    assert cache.ready(c, lambda: FakeMap(0.5)) is not None  # c: requested just now, dropped last
    import src.map_cache as mc

    old = mc.trim_heap

    def freed() -> None:
        free[0] += GIB

    mc.trim_heap = freed
    try:
        free[0] = int(0.2 * GIB)
        dropped = cache.relieve(lambda: free[0] >= int(1.5 * GIB))
    finally:
        mc.trim_heap = old
    assert dropped == [a, b] and c in cache


def test_a_warm_load_waiting_for_the_slot_does_not_block_a_request_load_of_its_process() -> None:
    # 12-04 offline test: a request waited 78 s behind its process's warm load, which held the process's load lock
    # while it waited for the container's load slot.
    import src.map_cache as mc

    slot = threading.Lock()
    other_process = threading.Event()

    class Slot:
        def __init__(self, low: bool) -> None:
            self.low, self.got = low, False

        def __enter__(self):
            self.got = slot.acquire(blocking=not self.low)
            return self.got

        def __exit__(self, *exc):
            if self.got:
                slot.release()

    order: list = []
    cache = MapCache(5 * GIB, 0.0, measure=Memory(), load_slot=lambda low=False: Slot(low))
    a, b = uuid4(), uuid4()
    slot.acquire()  # another process loads a big map
    old_sleep = mc.sleep
    mc.sleep = lambda s: time.sleep(min(s, 0.05))
    try:
        warm = threading.Thread(target=lambda: cache.get(a, lambda: (order.append("warm"), FakeMap(0.1))[1], optional=True))
        warm.start()
        time.sleep(0.2)
        assert cache.ready(b, lambda: (order.append("request"), FakeMap(0.1))[1]) is None
        time.sleep(0.2)
        slot.release()  # the other process's load ends
        wait_until(lambda: b in cache)
        warm.join(5)
    finally:
        mc.sleep = old_sleep
    assert order[0] == "request" and a in cache


class Missing(Exception):
    pass


def test_a_final_error_is_kept_for_its_time_and_logged_once(capsys: pytest.CaptureFixture[str]) -> None:
    clock = [0.0]
    cache = MapCache(int(5 * GIB), measure=Memory(), clock=lambda: clock[0], final=(Missing,), final_s=60.0)
    a, tries = uuid4(), []

    def missing():
        tries.append(1)
        raise Missing(f"map {a}: its files are missing")

    assert cache.ready(a, missing) is None
    wait_until(lambda: not cache.loading(a))
    for _ in range(5):
        with pytest.raises(Missing):
            cache.ready(a, missing)
    assert len(tries) == 1
    clock[0] = 61.0  # the time is over: the next request loads again, still missing, not logged again
    assert cache.ready(a, missing) is None
    wait_until(lambda: not cache.loading(a))
    with pytest.raises(Missing):
        cache.ready(a, missing)
    assert len(tries) == 2
    assert capsys.readouterr().out.count("its files are missing") == 1
    clock[0] = 122.0  # the files are back
    assert cache.ready(a, lambda: FakeMap(1.0)) is None
    wait_until(lambda: a in cache)
    assert cache.ready(a, missing) is not None
