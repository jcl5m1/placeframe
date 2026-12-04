"""The byte limit of the loaded maps (src/map_cache.py, task #295)."""

import gc
from uuid import uuid4

import numpy as np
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
    # Task #330: a map whose approved landmark removals changed is dropped and loaded again (main.get_map).
    cache, loader, _, _ = make(5.0)
    a = uuid4()
    old = cache.get(a, loader(1.0))
    assert not cache.discard(a, FakeMap(1.0))  # another copy: kept
    assert cache.discard(a, old) and a not in cache
    assert not cache.discard(a)
    new = cache.get(a, loader(1.0))
    assert new is not old and cache.loads == 2
