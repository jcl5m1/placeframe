"""The loaded maps of one localizer process, with a byte limit (task #295).

Without a limit, each process kept every map that a request had used: on 2026-11-29 the three idle processes held
about 17 GiB of swap. Now the least recently used maps are dropped when the loaded maps are larger than
LOCALIZER_MAP_CACHE_GB (per process), and a map that no request used for LOCALIZER_MAP_IDLE_H hours is dropped too.
The map that a request needs is always kept, also when it alone is larger than the limit.

The size of a map is the growth of the process's resident memory while it loads (after the load's temporary buffers
are freed), not less than the bytes of its numpy arrays. A dropped map is freed when the last request that uses it
ends; then the per-map GPU caches of tracked.py are dropped too (weakref.finalize), and malloc_trim gives the freed
heap back to the system.
"""

from __future__ import annotations

import ctypes
import ctypes.util
import gc
import os
import weakref
from collections import OrderedDict
from collections.abc import Callable
from dataclasses import dataclass
from threading import Lock, Thread
from time import monotonic, sleep
from typing import Generic, TypeVar
from uuid import UUID

GIB = 2**30
CACHE_BYTES = int(float(os.environ.get("LOCALIZER_MAP_CACHE_GB", "6")) * GIB)  # per process; 0: no limit
IDLE_S = float(os.environ.get("LOCALIZER_MAP_IDLE_H", "6")) * 3600  # 0: never drop an unused map
SWEEP_S = 600.0

M = TypeVar("M")


def rss_bytes() -> int:
    """Resident memory of this process, plus its swapped-out memory (a swapped map is still loaded)."""
    fields = {}
    try:
        with open("/proc/self/status") as f:
            for line in f:
                key, _, value = line.partition(":")
                if key in ("VmRSS", "VmSwap"):
                    fields[key] = int(value.split()[0]) * 1024
    except OSError:
        return 0
    return fields.get("VmRSS", 0) + fields.get("VmSwap", 0)


_libc = None


def trim_heap() -> None:
    """Python's gc, then glibc malloc_trim: freed small allocations go back to the system."""
    global _libc
    gc.collect()
    try:
        if _libc is None:
            _libc = ctypes.CDLL(ctypes.util.find_library("c") or "libc.so.6")
        _libc.malloc_trim(0)
    except (OSError, AttributeError):
        pass


def array_bytes(m: object) -> int:
    """Bytes of a Map's numpy arrays (keypoints, PQ codes, retrieval descriptors): the lower bound of its size."""
    total = 0
    for name in ("keypoints", "pq_codes"):
        total += sum(int(a.nbytes) for a in getattr(m, name, {}).values())
    d = getattr(m, "tile_descriptors", None)
    return total + int(getattr(d, "nbytes", 0))


@dataclass
class _Entry(Generic[M]):
    map: M
    bytes: int
    used: float


class MapCache(Generic[M]):
    def __init__(
        self,
        limit_bytes: int = CACHE_BYTES,
        idle_s: float = IDLE_S,
        on_free: Callable[[int], None] | None = None,
        measure: Callable[[], int] = rss_bytes,
        clock: Callable[[], float] = monotonic,
    ) -> None:
        self.limit_bytes = limit_bytes
        self.idle_s = idle_s
        self.on_free = on_free  # called with id(map) when a dropped map is freed
        self._measure = measure
        self._clock = clock
        self._entries: OrderedDict[UUID, _Entry[M]] = OrderedDict()
        self._lock = Lock()
        self._load_lock = Lock()  # one load at a time: the memory growth of a load is measured alone
        self.loads = 0
        self.evictions = 0

    def __contains__(self, id: UUID) -> bool:
        return id in self._entries

    def __len__(self) -> int:
        return len(self._entries)

    @property
    def total_bytes(self) -> int:
        return sum(e.bytes for e in self._entries.values())

    def sizes(self) -> dict[UUID, int]:
        return {i: e.bytes for i, e in self._entries.items()}

    def get(self, map_id: UUID, load: Callable[[], M]) -> M:
        with self._lock:
            entry = self._entries.get(map_id)
            if entry is not None:
                entry.used = self._clock()
                self._entries.move_to_end(map_id)
                return entry.map
        with self._load_lock:
            with self._lock:  # loaded by another request while this one waited
                entry = self._entries.get(map_id)
                if entry is not None:
                    entry.used = self._clock()
                    self._entries.move_to_end(map_id)
                    return entry.map
            before = self._measure()
            m = load()
            trim_heap()
            size = max(self._measure() - before, array_bytes(m))
            if self.on_free is not None:
                weakref.finalize(m, self.on_free, id(m))
            with self._lock:
                self._entries[map_id] = _Entry(m, size, self._clock())
                self.loads += 1
                dropped = self._evict(keep=map_id)
            print(
                f"map cache: loaded {map_id} ({size / GIB:.2f} GiB); {len(self._entries)} maps, "
                f"{self.total_bytes / GIB:.2f} GiB of {self.limit_bytes / GIB:.1f} GiB"
                + (f"; dropped {', '.join(str(d)[:8] for d in dropped)}" if dropped else "")
            )
        if dropped:
            trim_heap()  # frees the dropped maps that no running request uses
        return m

    def discard(self, map_id: UUID, m: M | None = None) -> bool:
        """Drop a loaded map (when m is given: only that copy); the next get loads it again."""
        with self._lock:
            entry = self._entries.get(map_id)
            if entry is None or (m is not None and entry.map is not m):
                return False
            del self._entries[map_id]
            self.evictions += 1
        trim_heap()
        return True

    def _evict(self, keep: UUID | None) -> list[UUID]:
        """Drop the least recently used maps until the rest fit the limit (the lock is held)."""
        dropped: list[UUID] = []
        if self.limit_bytes <= 0:
            return dropped
        for other in list(self._entries):
            if self.total_bytes <= self.limit_bytes:
                break
            if other == keep:
                continue
            del self._entries[other]
            dropped.append(other)
        self.evictions += len(dropped)
        return dropped

    def drop_idle(self) -> list[UUID]:
        if self.idle_s <= 0:
            return []
        now = self._clock()
        with self._lock:
            dropped = [i for i, e in self._entries.items() if now - e.used > self.idle_s]
            for i in dropped:
                del self._entries[i]
            self.evictions += len(dropped)
        if dropped:
            trim_heap()
            print(f"map cache: dropped {len(dropped)} maps unused for {self.idle_s / 3600:.1f} h: "
                  + ", ".join(str(d)[:8] for d in dropped))
        return dropped

    def start_idle_sweep(self, every_s: float = SWEEP_S) -> None:
        if self.idle_s <= 0:
            return

        def sweep() -> None:
            while True:
                sleep(every_s)
                self.drop_idle()

        Thread(target=sweep, name="map-cache-idle", daemon=True).start()
