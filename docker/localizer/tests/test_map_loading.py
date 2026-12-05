"""503 map_loading (src/main.py, task #445): a request for a map that is not loaded gets 503 with Retry-After at once,
the map loads in the background, and the requests for the loaded maps go on."""

import json
import threading
import time
from uuid import uuid4

import pytest
import src.main as main


@pytest.fixture
def maps(monkeypatch: pytest.MonkeyPatch, tmp_path):
    gates: dict = {}
    loads: list = []

    class FakeMap:
        ledger_stamp = None
        keypoints: dict = {}
        pq_codes: dict = {}

    def load(id, _metrics):
        loads.append(id)
        gate = gates.get(id)
        if gate is not None:
            assert gate.wait(5)
        return FakeMap()

    monkeypatch.setattr(main, "checked_load_map", load)
    monkeypatch.setattr(main, "RECONSTRUCTIONS_DIR", tmp_path)
    monkeypatch.setattr(main.warmup, "record_map", lambda *_: None)
    monkeypatch.setattr(main.ledgers, "approved", lambda _id: (None, {}))
    monkeypatch.setattr(main, "_maps", main.MapCache(measure=lambda: 0, pinned=lambda: set()))
    return gates, loads


def wait_until(cond, timeout: float = 5.0) -> None:
    end = time.monotonic() + timeout
    while not cond():
        assert time.monotonic() < end, "timed out"
        time.sleep(0.005)


def test_a_cold_request_gets_503_at_once_and_then_succeeds(maps) -> None:
    gates, loads = maps
    a = uuid4()
    gates[a] = threading.Event()
    t = time.monotonic()
    with pytest.raises(main.MapLoading) as e:
        main.require_maps([a], {a: None})
    assert time.monotonic() - t < 0.5 and e.value.ids == [a]
    with pytest.raises(main.MapLoading):
        main.require_maps([a], {a: None})
    gates[a].set()
    wait_until(lambda: not main._maps.loading(a))
    assert a in main.require_maps([a], {a: None}) and loads == [a]


def test_other_maps_stay_served_during_a_load(maps) -> None:
    gates, _ = maps
    a, b = uuid4(), uuid4()
    main._maps.get(b, lambda: main.checked_load_map(b, None))
    gates[a] = threading.Event()
    with pytest.raises(main.MapLoading):
        main.require_maps([a], {a: None})
    t = time.monotonic()
    assert b in main.require_maps([b], {b: None})
    assert time.monotonic() - t < 0.1
    with pytest.raises(main.MapLoading) as e:  # a request for both maps waits for the cold one
        main.require_maps([a, b], {a: None, b: None})
    assert e.value.ids == [a]
    gates[a].set()


def test_all_cold_maps_of_a_request_start_loading_at_once(maps) -> None:
    gates, loads = maps
    a, b = uuid4(), uuid4()
    gates[a], gates[b] = threading.Event(), threading.Event()
    with pytest.raises(main.MapLoading) as e:
        main.require_maps([a, b], {a: None, b: None})
    assert e.value.ids == [a, b]
    assert main._maps.loading(a) and main._maps.loading(b)
    gates[a].set()
    gates[b].set()
    wait_until(lambda: len(loads) == 2)


def test_the_503_answer() -> None:
    a = uuid4()
    r = main.map_loading_response(None, main.MapLoading([a]))
    assert r.status_code == 503
    assert r.headers["Retry-After"] == str(main.RETRY_AFTER_S)
    body = json.loads(r.render(r.content, "application/json"))
    assert body["extra"] == {"code": "map_loading", "maps": [str(a)]} and body["status_code"] == 503


def test_the_load_slot_is_one_load_at_a_time_across_processes(tmp_path, monkeypatch: pytest.MonkeyPatch) -> None:
    import multiprocessing

    monkeypatch.setattr(main, "RECONSTRUCTIONS_DIR", tmp_path)
    log = tmp_path / "log"

    def hold() -> None:
        with main._load_slot():
            with open(log, "a") as f:
                f.write(f"in {time.monotonic()}\n")
            time.sleep(0.3)
            with open(log, "a") as f:
                f.write(f"out {time.monotonic()}\n")

    ctx = multiprocessing.get_context("fork")
    ps = [ctx.Process(target=hold) for _ in range(3)]
    for p in ps:
        p.start()
    for p in ps:
        p.join(10)
        assert p.exitcode == 0
    events = [line.split()[0] for line in log.read_text().splitlines()]
    assert events == ["in", "out"] * 3  # never two inside at once


def test_warming_skips_a_map_that_does_not_fit(maps, monkeypatch: pytest.MonkeyPatch) -> None:
    _gates, loads = maps
    a, b = uuid4(), uuid4()
    from src.map_cache import GIB

    rss = [0]

    def measure() -> int:
        rss[0] += int(1.5 * GIB)  # called before and after a load: the load measures 1.5 GiB
        return rss[0]

    cache = main.MapCache(2 * GIB, measure=measure, estimate=lambda i: int({a: 1.5, b: 1.0}[i] * GIB))
    monkeypatch.setattr(main, "_maps", cache)
    main.warm_map(a, None)
    main.warm_map(b, None)
    assert loads == [a] and a in cache and b not in cache


def test_a_request_whose_maps_do_not_fit_together_is_answered_from_the_loaded_ones(maps, monkeypatch) -> None:
    gates, _loads = maps
    from src.map_cache import GIB

    a, b = uuid4(), uuid4()
    cache = main.MapCache(1 * GIB, measure=lambda: 0, pinned=lambda: set(), estimate=lambda i: int(1.5 * GIB))
    monkeypatch.setattr(main, "_maps", cache)
    cache.get(a, lambda: main.checked_load_map(a, None))
    gates[b] = threading.Event()
    got = main.require_maps([a, b], {a: None, b: None})  # b alone (1.5 GiB) is over the 1 GiB cache: no 503 loop
    assert list(got) == [a] and cache.loading(b)
    gates[b].set()


def test_a_request_whose_maps_fit_waits_for_all(maps, monkeypatch) -> None:
    gates, _loads = maps
    from src.map_cache import GIB

    a, b = uuid4(), uuid4()
    cache = main.MapCache(4 * GIB, measure=lambda: 0, pinned=lambda: set(), estimate=lambda i: int(1.5 * GIB))
    monkeypatch.setattr(main, "_maps", cache)
    cache.get(a, lambda: main.checked_load_map(a, None))
    gates[b] = threading.Event()
    with pytest.raises(main.MapLoading) as e:
        main.require_maps([a, b], {a: None, b: None})
    assert e.value.ids == [b]
    gates[b].set()


def test_a_warm_load_gets_no_slot_while_it_is_busy_or_wanted(tmp_path, monkeypatch) -> None:
    monkeypatch.setattr(main, "RECONSTRUCTIONS_DIR", tmp_path)
    got: list = []

    def warm_try() -> None:
        with main._load_slot(low=True) as ok:
            got.append(ok)

    with main._load_slot() as held:  # a request load holds the slot
        assert held is True
        t = threading.Thread(target=warm_try)
        t.start()
        t.join(5)
    assert got == [False]  # busy: no wait, the warm load tries again later
    (tmp_path / "load.wanted").touch()  # a request load waits for a slot
    warm_try()
    assert got[-1] is False
    import os

    os.utime(tmp_path / "load.wanted", (time.time() - 10, time.time() - 10))
    warm_try()
    assert got[-1] is True

def test_a_request_waits_briefly_and_gets_its_map_without_503(maps, monkeypatch) -> None:
    import asyncio

    gates, _ = maps
    a = uuid4()
    gates[a] = threading.Event()
    monkeypatch.setattr(main, "LOAD_WAIT_S", 3.0)
    threading.Timer(0.5, gates[a].set).start()
    t = time.monotonic()
    got = asyncio.run(main.await_maps(lambda: main.require_maps([a], {a: None})))
    assert a in got and time.monotonic() - t < 3.0


def test_a_long_load_still_gets_503_after_the_wait(maps, monkeypatch) -> None:
    import asyncio

    gates, _ = maps
    a = uuid4()
    gates[a] = threading.Event()
    monkeypatch.setattr(main, "LOAD_WAIT_S", 0.5)
    t = time.monotonic()
    with pytest.raises(main.MapLoading):
        asyncio.run(main.await_maps(lambda: main.require_maps([a], {a: None})))
    assert 0.5 <= time.monotonic() - t < 2.0
    gates[a].set()


def test_the_headroom_is_the_smaller_of_the_container_and_the_host(tmp_path, monkeypatch) -> None:
    cg = tmp_path / "cg"
    cg.mkdir()
    (cg / "memory.max").write_text(str(14 * 2**30))
    (cg / "memory.stat").write_text(f"anon {10 * 2**30}\nshmem 0\nfile 123\n")
    mi = tmp_path / "meminfo"
    mi.write_text(f"MemTotal: {30 * 2**20} kB\nMemAvailable: {3 * 2**20} kB\n")  # the host has 3 GiB available
    monkeypatch.setattr(main, "HOST_FLOOR", int(1.5 * 2**30))
    assert main._container_headroom(cg, mi) == int(1.5 * 2**30)  # host: 3 - 1.5 < container: 14 - 10
    mi.write_text(f"MemAvailable: {20 * 2**20} kB\n")
    assert main._container_headroom(cg, mi) == 4 * 2**30
    (cg / "memory.max").write_text("max")
    assert main._container_headroom(cg, mi) == int(18.5 * 2**30)
    assert main._container_headroom(tmp_path / "none", tmp_path / "none") is None


def test_a_build_hold_is_seen_and_stops_warm_loads(tmp_path, monkeypatch, maps) -> None:
    import fcntl
    import multiprocessing

    _gates, loads = maps
    heavy = tmp_path / "heavy"
    heavy.mkdir()
    (heavy / "hold.0.lock").write_text('{"name": "hold: big reconstruction"}')
    monkeypatch.setattr(main, "HEAVY_DIR", heavy)
    assert not main.build_hold_active()  # the file alone is no hold
    ready, done = multiprocessing.get_context("fork").Event(), multiprocessing.get_context("fork").Event()

    def hold() -> None:  # another process (the map updater) holds the slot
        with open(heavy / "hold.0.lock", "a") as f:
            fcntl.flock(f, fcntl.LOCK_EX)
            ready.set()
            done.wait(10)

    p = multiprocessing.get_context("fork").Process(target=hold)
    p.start()
    assert ready.wait(5)
    try:
        assert main.build_hold_active()
        a = uuid4()
        main.warm_map(a, None)
        assert loads == [] and a not in main._maps
        with pytest.raises(main.MapLoading):  # a request load still starts
            main.require_maps([a], {a: None})
        wait_until(lambda: a in main._maps)
    finally:
        done.set()
        p.join(5)
    assert not main.build_hold_active()
