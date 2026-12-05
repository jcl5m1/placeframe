"""The localizer's 503 map_loading (task #445) reaches the client as 503 map_loading with Retry-After, not as 502."""

import json
from types import SimpleNamespace
from typing import Any

from common.litestar import log_http_exception
import pytest
from src.errors import api_error
from src.routers.localization import _map_loading


def body(code: str) -> str:
    return json.dumps({"status_code": 503, "detail": "Map loading", "extra": {"code": code}})


def test_map_loading_passes_with_its_retry_after():
    e = _map_loading(503, body("map_loading"), {"Retry-After": "7"})
    assert e is not None and e.status_code == 503
    assert e.extra == {"code": "map_loading"} and e.headers == {"Retry-After": "7"}


# The client's answer (#528): the detail says when to try again; it is not masked as "Internal Server Error".
def test_the_client_gets_the_map_loading_detail_code_and_retry_after():
    e = _map_loading(503, body("map_loading"), {"Retry-After": "7"})
    assert e is not None
    answer = log_http_exception(fake_request(), e)
    assert answer.status_code == 503
    assert answer.content == {"detail": "The map is loading; try again in 7 s", "extra": {"code": "map_loading"}}
    assert answer.headers["Retry-After"] == "7"


def test_other_5xx_details_stay_masked():
    answer = log_http_exception(fake_request(), api_error(502, "localizer_unavailable", "localizer at 10.0.0.5 down"))
    assert answer.content == {"detail": "Internal Server Error", "extra": {"code": "localizer_unavailable"}}


@pytest.mark.parametrize(
    ("status", "text", "headers"),
    [(502, body("map_loading"), {}), (503, body("other"), {}), (503, "<html>busy</html>", {}), (500, "", {})],
)
def test_other_errors_are_not_map_loading(status, text, headers):
    assert _map_loading(status, text, headers) is None


def test_a_missing_or_bad_retry_after_becomes_5_s():
    assert _map_loading(503, body("map_loading"), None).headers == {"Retry-After": "5"}  # type: ignore[union-attr]
    assert _map_loading(503, body("map_loading"), {"Retry-After": "soon"}).headers == {"Retry-After": "5"}  # type: ignore[union-attr]


def fake_request() -> Any:
    return SimpleNamespace(method="POST", url=SimpleNamespace(path="/localize/track"))
