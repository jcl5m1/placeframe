"""The loaded maps of one localizer process, with a byte limit (task #295).

Without a limit, each process kept every map that a request had used: on 2026-11-29 the three idle processes held
about 17 GiB of swap. Now the least recently used maps are dropped when the loaded maps are larger than
LOCALIZER_MAP_CACHE_GB (per process), and a map that no request used for LOCALIZER_MAP_IDLE_H hours is dropped too.
The map that a request needs is always kept, also when it alone is larger than the limit.

The size of a map is the growth of the process's resident memory while it loads (after the load's temporary buffers
are freed), not less than the bytes of its numpy arrays. A dropped map is freed when the last request that uses it
ends; then the per-map GPU caches of tracked.py are dropped too (weakref.finalize), and malloc_trim gives the freed
heap back to the system.

Task #445: a request does not wait for a map load. ready() gives the loaded map, or starts the load in a background
thread and gives None (the request answers 503 map_loading, main.py). Loads are one at a time per process. The idle
drop keeps the pinned maps (the warm list of warmup.py), so a map in use every day is not loaded again after each
quiet night.
"""

from __future__ import annotations

import ctypes
import ctypes.util
import gc
import os
import weakref
from collections import OrderedDict
from collections.abc import Callable, Collection
from contextlib import AbstractContextManager, nullcontext
from dataclasses import dataclass
from threading import Lock, Thread
from time import monotonic, sleep
from typing import Generic, TypeVar
from uuid import UUID

GIB = 2**30
CACHE_BYTES = int(float(os.environ.get("LOCALIZER_MAP_CACHE_GB", "6")) * GIB)  # per process; 0: no limit
IDLE_S = float(os.environ.get("LOCALIZER_MAP_IDLE_H", "6")) * 3600  # 0: never drop an unused map
SWEEP_S = 600.0
LOAD_PEAK = 2.0  # a load needs about this many times the map's size while it runs (the map + its read buffers)
HEADROOM_MARGIN = int(float(os.environ.get("LOCALIZER_HEADROOM_GB", "1")) * GIB)
HEADROOM_WAIT_S = 30.0  # a load waits this long for the free memory it needs, then loads anyway (with a warning)
GUARD_LOW = int(float(os.environ.get("LOCALIZER_GUARD_GB", "1.5")) * GIB)  # the memory guard keeps this much free
GUARD_S = 2.0
REQUESTED_S = 60.0
# A map whose load failed with a final error (MapCache's final: its files are missing in the bucket, task #532) gets
# that error again for this long without a new load (a new listing of the bucket); then the next request loads it.
FINAL_S = float(os.environ.get("LOCALIZER_MISSING_S", "60"))
WARM_WAIT_S = 600.0  # a warm load waits this long for a free moment of the load slot, then is given up
_BUSY = object()  # a warm load that found the load slot busy  # a map that a request asked for in this time is dropped last (its request may wait for another map)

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
        pinned: Callable[[], Collection[UUID]] | None = None,
        measure: Callable[[], int] = rss_bytes,
        clock: Callable[[], float] = monotonic,
        estimate: Callable[[UUID], int] | None = None,
        load_slot: Callable[[bool], AbstractContextManager[object]] | None = None,
        headroom: Callable[[], int | None] | None = None,
        final: tuple[type[BaseException], ...] = (),
        final_s: float = FINAL_S,
    ) -> None:
        self.limit_bytes = limit_bytes
        self.idle_s = idle_s
        self.on_free = on_free  # called with id(map) when a dropped map is freed
        self.pinned = pinned  # the maps that the idle drop keeps (the warm list, task #445)
        self._measure = measure
        self._clock = clock
        self._entries: OrderedDict[UUID, _Entry[M]] = OrderedDict()
        self._lock = Lock()
        self._load_lock = Lock()  # one load at a time: the memory growth of a load is measured alone
        self._pending: set[UUID] = set()  # maps that load now, or wait for the load lock
        self._failed: dict[UUID, BaseException] = {}  # the error of the last background load of a map
        # The errors that a load gives again until something outside changes (task #532): kept for final_s with the
        # time they happened, and logged once per map until it loads.
        self.final = final
        self.final_s = final_s
        self._final: dict[UUID, tuple[BaseException, float]] = {}
        self._reported: set[UUID] = set()
        # Memory (task #445, after the OOM of 12-03 20:56): the size of a map before it loads (its size at an earlier
        # load, else estimate()), so room is made before the load and not after it; the maps that a request asked for
        # in the last REQUESTED_S are dropped last; load_slot() is held around each load (a slot shared by the
        # processes of the container, so their load peaks do not coincide).
        self.estimate = estimate
        self.load_slot = load_slot
        # The free memory of the container (its limit minus its anonymous memory; None: unknown). The map cache
        # counts only the maps (about 1.5 GiB a process on 12-03), not the models, CUDA host memory and load
        # buffers (about 3.5 GB a process), so a load also needs this headroom: LOAD_PEAK x its size + HEADROOM_MARGIN.
        self.headroom = headroom
        self._known: dict[UUID, int] = {}
        self._requested: dict[UUID, float] = {}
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

    def _touch(self, map_id: UUID) -> M | None:
        """The loaded map, marked as used now; None when it is not loaded (the lock is held)."""
        entry = self._entries.get(map_id)
        if entry is None:
            return None
        entry.used = self._clock()
        self._entries.move_to_end(map_id)
        return entry.map

    def get(self, map_id: UUID, load: Callable[[], M], optional: bool = False) -> M | None:
        """The map, loaded in this thread when it is not loaded yet (the warm start uses this). optional: load only
        when the map fits in the cache and the container has the memory, without dropping a map; else None."""
        with self._lock:
            m = self._touch(map_id)
            if m is not None:
                return m
            own = map_id not in self._pending
            if own:
                self._pending.add(map_id)
        try:
            return self._load(map_id, load, optional=optional)
        except self.final as e:
            self._record_failure(map_id, e)
            raise
        finally:
            if own:
                with self._lock:
                    self._pending.discard(map_id)

    def ready(self, map_id: UUID, load: Callable[[], M]) -> M | None:
        """The map when it is loaded. Else None, and the map loads in a background thread (task #445): a request
        does not wait for a load, and the requests for the other maps of the process are not blocked. When the
        last background load of the map failed, its error is raised once; the next call loads it again."""
        with self._lock:
            self._requested[map_id] = self._clock()
            m = self._touch(map_id)
            if m is not None:
                return m
            final = self._final.get(map_id)
            if final is not None and map_id not in self._pending:
                if self._clock() - final[1] < self.final_s:
                    raise final[0].with_traceback(None)
                del self._final[map_id]
            if map_id not in self._pending and map_id in self._failed:
                raise self._failed.pop(map_id)
        self._start(map_id, load, replace=False)
        return None

    def loading(self, map_id: UUID) -> bool:
        return map_id in self._pending

    def refresh(self, map_id: UUID, load: Callable[[], M]) -> None:
        """Load the map again in a background thread; the loaded copy is used until the new one replaces it."""
        self._start(map_id, load, replace=True)

    def _start(self, map_id: UUID, load: Callable[[], M], replace: bool) -> None:
        with self._lock:
            if map_id in self._pending or (not replace and map_id in self._entries):
                return
            self._pending.add(map_id)
            self._failed.pop(map_id, None)

        def run() -> None:
            try:
                self._load(map_id, load, replace)
            except BaseException as e:  # given to the next request for the map (ready)
                if replace:
                    print(f"map cache: loading {map_id} again failed ({type(e).__name__}: {e})")
                else:
                    self._record_failure(map_id, e)
            finally:
                with self._lock:
                    self._pending.discard(map_id)

        Thread(target=run, name=f"map-load-{str(map_id)[:8]}", daemon=True).start()

    def _load(self, map_id: UUID, load: Callable[[], M], replace: bool = False, optional: bool = False) -> M | None:
        if not optional:
            with self._load_lock:
                return self._load_locked(map_id, load, replace, optional)
        # A warm load (12-04 offline test: a request waited 78 s because its process's warm load held the process's
        # load lock while it waited for the container's load slot): it takes the load lock only when no other load of
        # this process waits, and the slot only when it is free at once; else it lets go of both and tries again.
        deadline = monotonic() + WARM_WAIT_S
        while True:
            with self._lock:
                others = self._pending - {map_id}
            if not others and self._load_lock.acquire(blocking=False):
                try:
                    m = self._load_locked(map_id, load, replace, optional)
                finally:
                    self._load_lock.release()
                if m is not _BUSY:
                    return m
            if monotonic() > deadline:
                print(f"map cache: warm load of {map_id} given up: the load slot was busy for {WARM_WAIT_S:.0f} s")
                return None
            sleep(0.5)

    def _load_locked(self, map_id: UUID, load: Callable[[], M], replace: bool, optional: bool):
        if True:  # the process's load lock is held
            if not replace:
                with self._lock:  # loaded by another request while this one waited
                    m = self._touch(map_id)
                    if m is not None:
                        return m
            if optional and not self.fits(map_id):
                return None  # a warm load never drops a map
            with self._lock:
                early = self._make_room(map_id, self.expected_bytes(map_id))
            if early:
                trim_heap()
                print(f"map cache: dropped {', '.join(str(d)[:8] for d in early)} to make room for {map_id}")
            with self.load_slot(optional) if self.load_slot is not None else nullcontext() as got:
                if got is False:  # a warm load: the slot is not free now
                    return _BUSY
                if optional and not self.has_headroom(map_id):
                    return None
                self._free_headroom(map_id)
                before = self._measure()
                m = load()
                trim_heap()
                size = max(self._measure() - before, array_bytes(m))
            self._known[map_id] = size
            if self.on_free is not None:
                weakref.finalize(m, self.on_free, id(m))
            with self._lock:
                self._entries[map_id] = _Entry(m, size, self._clock())
                self._entries.move_to_end(map_id)
                self._reported.discard(map_id)
                self._final.pop(map_id, None)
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

    def _record_failure(self, map_id: UUID, e: BaseException) -> None:
        if not isinstance(e, self.final):
            print(f"map cache: loading {map_id} failed ({type(e).__name__}: {e})")
            with self._lock:
                self._failed[map_id] = e
            return
        with self._lock:
            self._final[map_id] = (e, self._clock())
            first = map_id not in self._reported
            self._reported.add(map_id)
        if first:
            print(f"map cache: {e}; answered so for {self.final_s:.0f} s at a time, not logged again until it loads")

    def expected_bytes(self, map_id: UUID) -> int:
        """The size of the map: measured at an earlier load in this process, else the estimate, else 0."""
        if map_id in self._known:
            return self._known[map_id]
        if self.estimate is None:
            return 0
        try:
            return int(self.estimate(map_id))
        except Exception as e:  # no estimate: the limit is kept after the load, as before
            print(f"map cache: no size estimate for {map_id} ({e})")
            return 0

    def fits(self, map_id: UUID) -> bool:
        """True when the map is loaded, or when it fits next to the loaded maps without dropping one."""
        with self._lock:
            if map_id in self._entries:
                return True
            total = self.total_bytes
        return self.limit_bytes <= 0 or total + self.expected_bytes(map_id) <= self.limit_bytes

    def has_headroom(self, map_id: UUID) -> bool:
        """True when the container has the memory for a load of the map (or the free memory is unknown)."""
        free = self.headroom() if self.headroom is not None else None
        return free is None or free >= LOAD_PEAK * self.expected_bytes(map_id) + HEADROOM_MARGIN

    def _free_headroom(self, map_id: UUID) -> None:
        """Before a load: drop this process's maps (not the recently requested ones) until the container has the
        memory for the load; then wait (at most HEADROOM_WAIT_S) for the other processes' memory guards to free
        memory. The other processes wait for the load slot meanwhile."""
        dropped = self.relieve(lambda: self.has_headroom(map_id), keep=map_id, recent_too=False)
        if dropped:
            print(f"map cache: dropped {', '.join(str(d)[:8] for d in dropped)} for the memory of the container")
        end = monotonic() + HEADROOM_WAIT_S
        while not self.has_headroom(map_id) and monotonic() < end:
            sleep(0.5)
        if not self.has_headroom(map_id):
            free = self.headroom() if self.headroom is not None else None
            print(f"map cache: WARNING: loading {map_id} with {(free or 0) / GIB:.1f} GiB free in the container "
                  f"(it needs about {(LOAD_PEAK * self.expected_bytes(map_id) + HEADROOM_MARGIN) / GIB:.1f} GiB)")

    def relieve(self, enough: Callable[[], bool], keep: UUID | None = None, recent_too: bool = True) -> list[UUID]:
        """Drop this process's maps, least recently used first and the recently requested ones last (only when
        recent_too), until enough() is true. A dropped map is freed when the requests that use it end."""
        dropped: list[UUID] = []
        while not enough():
            with self._lock:
                now = self._clock()
                recent = {i for i, t in self._requested.items() if now - t <= REQUESTED_S}
                order = [i for i in self._entries if i not in recent] + ([i for i in self._entries if i in recent] if recent_too else [])
                victim = next((i for i in order if i != keep), None)
                if victim is None:
                    break
                del self._entries[victim]
                self.evictions += 1
            dropped.append(victim)
            trim_heap()
        return dropped

    def start_memory_guard(self, low_bytes: int = GUARD_LOW, every_s: float = GUARD_S) -> None:
        """A thread that drops this process's maps while the container has less than low_bytes free (task #445:
        the processes also grow by their requests, not only by map loads; 12-04 01:28 a replay test process was
        killed at 4.9 GB anon with its maps under the cache limit). Every process runs one, so all give memory back."""
        if self.headroom is None:
            return

        def guard() -> None:
            while True:
                sleep(every_s)
                try:
                    dropped = self.relieve(lambda: (self.headroom() or low_bytes) >= low_bytes)
                except Exception as e:  # the guard goes on
                    print(f"map cache: memory guard error ({e})")
                    continue
                if dropped:
                    print(f"map cache: memory guard dropped {', '.join(str(d)[:8] for d in dropped)} "
                          f"(container free memory under {low_bytes / GIB:.1f} GiB)")

        Thread(target=guard, name="map-cache-guard", daemon=True).start()

    def _make_room(self, keep: UUID, need: int) -> list[UUID]:
        """Drop maps (least recently used first, recently requested ones last) until need fits (the lock is held)."""
        dropped: list[UUID] = []
        if self.limit_bytes <= 0:
            return dropped
        now = self._clock()
        recent = {i for i, t in self._requested.items() if now - t <= REQUESTED_S}
        order = [i for i in self._entries if i not in recent] + [i for i in self._entries if i in recent]
        for other in order:
            if self.total_bytes + need <= self.limit_bytes:
                break
            if other == keep or other in recent:
                continue  # a map that a request waits for is kept; the limit may be passed for it, as before #445
            del self._entries[other]
            dropped.append(other)
        self.evictions += len(dropped)
        for i in [i for i, t in self._requested.items() if now - t > REQUESTED_S]:
            del self._requested[i]
        return dropped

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
        """Drop maps until the rest fit the limit (the lock is held); see _make_room."""
        return self._make_room(keep, 0) if self.total_bytes > self.limit_bytes else []

    def drop_idle(self) -> list[UUID]:
        """Drop the maps that no request used for idle_s; the pinned maps (the warm list) stay loaded."""
        if self.idle_s <= 0:
            return []
        keep: set[UUID] = set()
        if self.pinned is not None:
            try:
                keep = set(self.pinned())
            except Exception as e:  # the idle drop goes on without the pins
                print(f"map cache: pinned maps not read ({e})")
        now = self._clock()
        with self._lock:
            dropped = [i for i, e in self._entries.items() if now - e.used > self.idle_s and i not in keep]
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
