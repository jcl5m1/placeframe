# The account age category (src/age_gate.py, src/routers/account_age.py) and the refusal of uploads and
# localization for minors, on a scratch database (tests/scratch_api.py).

import importlib
import uuid
from typing import Any

import psycopg
import pytest
from litestar.testing import TestClient

from tests import scratch_api
from tests.scratch_api import DB_HOST, bearer, user_token

client = scratch_api.client
age_gate = importlib.import_module("src.age_gate")
PLAY = "google_play_age_signals"
APPLE = "apple_declared_age_range"


def test_no_report_is_unknown(client: TestClient[Any]):
    answer = client.get("/account/age-signal", headers=_person())
    assert answer.status_code == 200, answer.text
    assert answer.json() == {"category": "unknown", "source": None, "recorded_at": None}


def test_a_report_is_stored_as_a_category_only(client: TestClient[Any]):
    sub = str(uuid.uuid4())
    answer = client.put("/account/age-signal", json={"category": "adult", "source": PLAY}, headers=_person(sub))
    assert answer.status_code == 200, answer.text
    assert answer.json()["category"] == "adult" and answer.json()["source"] == PLAY
    with psycopg.connect(_admin()) as db:
        cursor = db.execute("SELECT * FROM auth.user_age_signals WHERE user_id = %s", (sub,))
        columns = [c.name for c in cursor.description or []]
    assert sorted(columns) == ["category", "recorded_at", "source", "user_id"]


def test_unknown_keeps_a_known_category_and_a_platform_category_replaces_it(client: TestClient[Any]):
    person = _person()
    assert _report(client, person, "minor", APPLE)["category"] == "minor"
    assert _report(client, person, "unknown", APPLE)["category"] == "minor"
    assert _report(client, person, "adult", PLAY) == {**_report(client, person, "unknown", PLAY), "category": "adult"}


def test_a_platform_report_does_not_change_an_admin_category(client: TestClient[Any]):
    sub = str(uuid.uuid4())
    _report(client, _person(sub), "unknown", PLAY)
    with psycopg.connect(_admin()) as db:
        db.execute("UPDATE auth.user_age_signals SET category = 'minor', source = 'admin' WHERE user_id = %s", (sub,))
    assert _report(client, _person(sub), "adult", PLAY)["category"] == "minor"


def test_the_client_cannot_send_source_admin_or_other_categories(client: TestClient[Any]):
    person = _person()
    for body in (
        {"category": "adult", "source": "admin"},
        {"category": "child", "source": PLAY},
        {"category": "adult"},
    ):
        assert client.put("/account/age-signal", json=body, headers=person).status_code == 400


def test_the_worker_client_cannot_report(client: TestClient[Any]):
    worker = bearer(user_token(str(uuid.uuid4()), azp="placeframe-worker"))
    answer = client.put("/account/age-signal", json={"category": "adult", "source": PLAY}, headers=worker)
    assert answer.status_code == 403 and answer.json()["extra"]["code"] == "user_only"


@pytest.mark.parametrize(
    ("method", "path", "kwargs"),
    [
        ("POST", "/capture_sessions/bulk", {"json": []}),
        ("POST", "/capture_sessions", {"files": {"data": ("c.tar", b"x", "application/x-tar")}}),
        ("POST", "/localize/", {"files": {"image": ("f.jpg", b"x", "image/jpeg")}}),
        ("POST", "/localize/track", {"files": {"image": ("f.jpg", b"x", "image/jpeg")}}),
    ],
)
def test_a_minor_cannot_upload_or_localize(client: TestClient[Any], method: str, path: str, kwargs: dict[str, Any]):
    minor = _person()
    _report(client, minor, "minor", PLAY)
    answer = client.request(method, path, headers=minor, **kwargs)
    assert answer.status_code == 403, answer.text
    assert answer.json() == {"detail": age_gate.MINOR_DETAIL, "extra": {"code": "account_minor"}}


@pytest.mark.parametrize("category", ["adult", "unknown"])
def test_adults_and_unknown_ages_can_upload(client: TestClient[Any], category: str):
    person = _person()
    _report(client, person, category, APPLE)
    assert client.post("/capture_sessions/bulk", json=[], headers=person).status_code == 201


def test_a_new_minor_category_takes_effect_at_once_for_this_process(client: TestClient[Any]):
    person = _person()
    assert client.post("/capture_sessions/bulk", json=[], headers=person).status_code == 201
    _report(client, person, "minor", APPLE)
    assert client.post("/capture_sessions/bulk", json=[], headers=person).status_code == 403


def _person(sub: str | None = None) -> dict[str, str]:
    return bearer(user_token(sub or str(uuid.uuid4())))


def _report(client: TestClient[Any], person: dict[str, str], category: str, source: str) -> dict[str, Any]:
    answer = client.put("/account/age-signal", json={"category": category, "source": source}, headers=person)
    assert answer.status_code == 200, answer.text
    return answer.json()


def _admin() -> str:
    return f"host={DB_HOST} dbname=placeframe user=placeframe_owner password=password"
