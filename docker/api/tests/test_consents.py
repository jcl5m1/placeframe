# Consent records (src/routers/consents.py, database/52_consent_records.sql) on a scratch database
# (tests/scratch_api.py): add, the same record again, the user's own list, the Terms age rule, device tokens refused.

import uuid
from typing import Any

import psycopg
from litestar.testing import TestClient

from tests import scratch_api
from tests.scratch_api import DB_HOST, bearer
from tests.test_devices import DEVICE

client = scratch_api.client
user = scratch_api.user


def _record(kind: str = "navigation_safety", **more: Any) -> dict[str, Any]:
    return {
        "id": str(uuid.uuid4()),
        "kind": kind,
        "terms_version": "2026-12-07",
        "text_version": "2026-12-07",
        "accepted_at": "2026-12-07T17:30:00.000Z",
        "local_day": "2026-12-07",
        "app_version": "1.0.0+1 (abcdef12)",
    } | more


def test_a_record_is_kept_with_the_user_and_the_server_time(client: TestClient[Any], user: dict[str, str]):
    sent = _record("upload", contribute=True, wifi_only=True)
    made = client.post("/consents", json=sent, headers=user)
    assert made.status_code == 201, made.text
    body = made.json()
    assert body["id"] == sent["id"] and body["kind"] == "upload" and body["source"] == "app"
    assert body["contribute"] is True and body["wifi_only"] is True and body["age_confirmed"] is None
    assert body["local_day"] == "2026-12-07" and body["recorded_at"]
    with psycopg.connect(_admin()) as db:
        row = db.execute(
            "SELECT user_id, kind, app_version FROM consent_records WHERE client_record_id = %s", (sent["id"],)
        ).fetchone()
    assert row is not None and row[1] == "upload" and row[2] == "1.0.0+1 (abcdef12)"


def test_the_same_record_again_is_kept_one_time(client: TestClient[Any], user: dict[str, str]):
    sent = _record()
    assert client.post("/consents", json=sent, headers=user).status_code == 201
    again = client.post("/consents", json=sent, headers=user)
    assert again.status_code == 200 and again.json()["id"] == sent["id"]
    assert len(client.get("/consents", headers=user).json()) == 1


def test_the_list_is_the_users_own_newest_first(client: TestClient[Any], user: dict[str, str]):
    first = _record("navigation_safety", accepted_at="2026-12-06T08:00:00+01:00", local_day="2026-12-06")
    second = _record("navigation_safety_always")
    third = _record("navigation_safety_always_off", accepted_at="2026-12-08T08:00:00Z", local_day="2026-12-08")
    for r in (first, second, third):
        assert client.post("/consents", json=r, headers=user).status_code == 201
    listed = client.get("/consents", headers=user).json()
    assert [r["kind"] for r in listed] == [
        "navigation_safety_always_off",
        "navigation_safety_always",
        "navigation_safety",
    ]
    only = client.get("/consents", params={"kind": "navigation_safety_always"}, headers=user).json()
    assert [r["id"] for r in only] == [second["id"]]
    other = bearer(scratch_api.user_token(str(uuid.uuid4())))
    assert client.get("/consents", headers=other).json() == []


def test_the_insta360_sdk_agreement_is_kept_and_listed_by_kind(client: TestClient[Any], user: dict[str, str]):
    sent = _record("insta360_sdk")
    made = client.post("/consents", json=sent, headers=user)
    assert made.status_code == 201, made.text
    assert made.json()["kind"] == "insta360_sdk" and made.json()["age_confirmed"] is None
    assert client.post("/consents", json=_record("upload"), headers=user).status_code == 201
    only = client.get("/consents", params={"kind": "insta360_sdk"}, headers=user).json()
    assert [r["id"] for r in only] == [sent["id"]]
    with psycopg.connect(_admin()) as db:
        row = db.execute("SELECT kind FROM consent_records WHERE client_record_id = %s", (sent["id"],)).fetchone()
    assert row is not None and row[0] == "insta360_sdk"


def test_the_insta360_sdk_withdrawal_is_kept_after_the_agreement(client: TestClient[Any], user: dict[str, str]):
    agreed = _record("insta360_sdk")
    withdrawn = _record("insta360_sdk_off")
    assert client.post("/consents", json=agreed, headers=user).status_code == 201
    made = client.post("/consents", json=withdrawn, headers=user)
    assert made.status_code == 201, made.text
    assert made.json()["kind"] == "insta360_sdk_off"
    only = client.get("/consents", params={"kind": "insta360_sdk_off"}, headers=user).json()
    assert [r["id"] for r in only] == [withdrawn["id"]]


def test_the_same_record_id_from_another_user_is_a_new_record(client: TestClient[Any], user: dict[str, str]):
    sent = _record()
    other = bearer(scratch_api.user_token(str(uuid.uuid4())))
    assert client.post("/consents", json=sent, headers=user).status_code == 201
    assert client.post("/consents", json=sent, headers=other).status_code == 201


def test_terms_need_the_age_confirmation(client: TestClient[Any], user: dict[str, str]):
    refused = client.post("/consents", json=_record("terms"), headers=user)
    assert refused.status_code == 400 and refused.json()["extra"]["code"] == "consent_age"
    refused = client.post("/consents", json=_record("terms", age_confirmed=False), headers=user)
    assert refused.status_code == 400
    made = client.post("/consents", json=_record("terms", age_confirmed=True), headers=user)
    assert made.status_code == 201 and made.json()["age_confirmed"] is True


def test_bad_records_are_refused(client: TestClient[Any], user: dict[str, str]):
    assert client.post("/consents", json=_record("anything"), headers=user).status_code == 400
    assert client.post("/consents", json=_record(accepted_at="2026-12-07T17:30:00"), headers=user).status_code == 400
    assert client.post("/consents", json=_record(terms_version="x" * 41), headers=user).status_code == 400
    assert client.post("/consents", json=_record(source="phone"), headers=user).status_code == 400
    assert client.post("/consents", json=_record()).status_code == 401


def test_a_device_token_cannot_record_or_read(client: TestClient[Any], user: dict[str, str]):
    device = bearer(_device_token(client, user))
    refused = client.post("/consents", json=_record(), headers=device)
    assert refused.status_code == 403 and refused.json()["extra"]["code"] == "device_scope"
    assert client.get("/consents", headers=device).status_code == 403


def _device_token(client: TestClient[Any], user: dict[str, str]) -> str:
    code = client.post("/devices/pairings", json={}, headers=user).json()["code"]
    paired = client.post("/devices/pair", json={"code": code, **DEVICE}, headers={"X-Forwarded-For": "10.0.61.1"})
    assert paired.status_code == 201, paired.text
    return paired.json()["access_token"]


def _admin() -> str:
    return f"host={DB_HOST} port=5432 dbname=placeframe user=placeframe_owner password=password"
