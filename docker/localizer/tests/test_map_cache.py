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
