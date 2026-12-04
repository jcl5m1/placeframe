"""The localizer's 503 map_loading (task #445) reaches the client as 503 map_loading with Retry-After, not as 502."""

import json

import pytest
from src.routers.localization import _map_loading


def body(code: str) -> str:
    return json.dumps({"status_code": 503, "detail": "Map loading", "extra": {"code": code}})


def test_map_loading_passes_with_its_retry_after():
    e = _map_loading(503, body("map_loading"), {"Retry-After": "7"})
    assert e is not None and e.status_code == 503
    assert e.extra == {"code": "map_loading"} and e.headers == {"Retry-After": "7"}


@pytest.mark.parametrize(
    ("status", "text", "headers"),
    [(502, body("map_loading"), {}), (503, body("other"), {}), (503, "<html>busy</html>", {}), (500, "", {})],
)
def test_other_errors_are_not_map_loading(status, text, headers):
    assert _map_loading(status, text, headers) is None


def test_a_missing_or_bad_retry_after_becomes_5_s():
    assert _map_loading(503, body("map_loading"), None).headers == {"Retry-After": "5"}  # type: ignore[union-attr]
    assert _map_loading(503, body("map_loading"), {"Retry-After": "soon"}).headers == {"Retry-After": "5"}  # type: ignore[union-attr]
