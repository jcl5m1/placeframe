import json
from types import SimpleNamespace
from typing import Any

from common.litestar import log_http_exception
import pytest
from src.routers.localization import _map_files_missing


def body(code: str) -> str:
    return json.dumps({
        "status_code": 404,
        "detail": "The map's files are missing on the server",
        "extra": {"code": code},
    })


def fake_request() -> Any:
    return SimpleNamespace(method="POST", url=SimpleNamespace(path="/localize/track"))


def test_the_client_gets_404_map_files_missing_with_its_detail():
    e = _map_files_missing(404, body("map_files_missing"))
    assert e is not None
    answer = log_http_exception(fake_request(), e)
    assert answer.status_code == 404
    assert answer.content == {
        "detail": "The map's files are missing on the server",
        "extra": {"code": "map_files_missing"},
    }


@pytest.mark.parametrize(
    ("status", "text"),
    [(404, body("other")), (404, "<html>not found</html>"), (503, body("map_files_missing")), (None, "")],
)
def test_other_errors_are_not_map_files_missing(status: int | None, text: str):
    assert _map_files_missing(status, text) is None
