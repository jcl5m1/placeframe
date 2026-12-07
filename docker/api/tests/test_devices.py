# Device pairing, device tokens, device scope and limits (src/routers/devices.py, src/device_auth.py), on a scratch
# database (tests/scratch_api.py).

import json
import logging
import uuid
from typing import Any

import psycopg
import pytest
from litestar.exceptions import HTTPException
from litestar.testing import TestClient

from tests import scratch_api
from tests.scratch_api import DB_HOST, bearer
from tests.test_camera_profiles import ODOMETRY, _fake_tracking_localizer, _jpeg, _map_of

client = scratch_api.client
da = scratch_api.device_auth
devices = scratch_api.devices_router
user = scratch_api.user
DEVICE = {"name": "Hall camera", "model": "ESP32-P4 fisheye", "hardware_id": "f4:12:fa:9c:01:22", "firmware": "1.0.0"}


def test_pairing_happy_path(client: TestClient[Any], user: dict[str, str], caplog: pytest.LogCaptureFixture):
    caplog.set_level(logging.DEBUG)
    map_id = _map_of(client, user)
    made = client.post("/devices/pairings", json={"map_ids": [map_id]}, headers=user)
    assert made.status_code == 201, made.text
    pairing = made.json()
    code = pairing["code"]
    assert len(code) == 8 and all(c in da.CODE_ALPHABET for c in code)
    assert pairing["qr_text"] == f"HTTPS://PLACEFRAME.TEST/PAIR/{code}" and pairing["expires_in"] == 300
    assert client.get(f"/devices/pairings/{pairing['id']}", headers=user).json()["state"] == "waiting"
    assert "Hold it in front of the device camera" in client.get(f"/pair/{code}").text

    paired = _pair(client, code.lower(), ip="10.0.0.1")
    assert paired.status_code == 201, paired.text
    body = paired.json()
    assert len(body["device_secret"]) == 43 and body["map_ids"] == [map_id]
    assert body["token_url"].endswith("placeframe.test/devices/token") and body["expires_in"] == 900
    state = client.get(f"/devices/pairings/{pairing['id']}", headers=user).json()
    assert state["state"] == "paired" and state["device"]["id"] == body["device_id"]

    device = bearer(body["access_token"])
    me = client.get("/devices/self", headers=device)
    assert me.status_code == 200, me.text
    assert me.json()["device"]["name"] == "Hall camera" and me.json()["limits"]["requests_per_day"] == 50_000
    assert client.get("/camera-profiles", headers=device).status_code == 200
    listed = client.get("/devices", headers=user).json()
    assert [d["id"] for d in listed] == [body["device_id"]] and listed[0]["last_seen_at"] is not None

    token = _token(client, body["device_id"], body["device_secret"])
    assert token.status_code == 200 and token.json()["token_type"].startswith("Bearer")
    assert client.get("/devices/self", headers=bearer(token.json()["access_token"])).status_code == 200
    with psycopg.connect(_admin()) as db:
        stored = db.execute("SELECT secret_hash FROM devices WHERE id = %s", (body["device_id"],)).fetchone()
        codes = db.execute("SELECT code_hash, code_selector FROM device_pairings WHERE id = %s", (pairing["id"],))
        code_row = codes.fetchone()
    assert stored is not None and stored[0] == da.secret_hash(body["device_secret"])
    assert code_row is not None and code_row[0] == da.secret_hash(code) and code_row[1] == code[:2]
    # The server's log records (not the test client's own request lines; the GET /pair/<code> URL holds the code).
    logged = "\n".join(r.getMessage() for r in caplog.records if not r.name.startswith(("httpx", "httpcore")))
    assert body["device_secret"] not in logged and code not in logged and body["access_token"] not in logged


def test_a_code_works_once(client: TestClient[Any], user: dict[str, str]):
    code = client.post("/devices/pairings", json={}, headers=user).json()["code"]
    assert _pair(client, code, ip="10.0.1.1").status_code == 201
    again = _pair(client, code, ip="10.0.1.1")
    assert again.status_code == 410 and again.json()["extra"]["code"] == "pairing_code_invalid"


def test_an_expired_code_is_refused(client: TestClient[Any], user: dict[str, str]):
    pairing = client.post("/devices/pairings", json={}, headers=user).json()
    with psycopg.connect(_admin()) as db:
        db.execute("UPDATE device_pairings SET expires_at = now() - interval '1 s' WHERE id = %s", (pairing["id"],))
    assert _pair(client, pairing["code"], ip="10.0.2.1").status_code == 410
    assert client.get(f"/devices/pairings/{pairing['id']}", headers=user).json()["state"] == "expired"


def test_five_wrong_tries_end_a_code(client: TestClient[Any], user: dict[str, str]):
    pairing = client.post("/devices/pairings", json={}, headers=user).json()
    code = pairing["code"]
    wrong = [
        code[:2] + "".join(da.CODE_ALPHABET[(da.CODE_ALPHABET.index(c) + i) % 32] for c in code[2:])
        for i in range(1, 6)
    ]
    for i, attempt in enumerate(wrong):
        answer = _pair(client, attempt, ip=f"10.0.3.{i}")
        assert answer.status_code == 410 and answer.json()["extra"]["code"] == "pairing_code_invalid"
    assert _pair(client, code, ip="10.0.3.9").status_code == 410
    assert client.get(f"/devices/pairings/{pairing['id']}", headers=user).json()["state"] == "expired"


def test_a_new_pairing_cancels_the_old_one(client: TestClient[Any], user: dict[str, str]):
    first = client.post("/devices/pairings", json={}, headers=user).json()
    client.post("/devices/pairings", json={}, headers=user)
    assert client.get(f"/devices/pairings/{first['id']}", headers=user).json()["state"] == "cancelled"
    assert _pair(client, first["code"], ip="10.0.4.1").status_code == 410
    other = bearer(scratch_api.user_token(str(uuid.uuid4())))
    assert client.get(f"/devices/pairings/{first['id']}", headers=other).status_code == 404


def test_revoke_takes_effect_on_the_next_request(client: TestClient[Any], user: dict[str, str]):
    body = _paired_device(client, user, "10.0.5.1")
    device = bearer(body["access_token"])
    assert client.get("/devices/self", headers=device).status_code == 200
    assert client.delete(f"/devices/{body['device_id']}", headers=user).status_code == 204  # the app's Undo
    refused = client.get("/devices/self", headers=device)
    assert refused.status_code == 403 and refused.json()["extra"]["code"] == "device_revoked"
    token = _token(client, body["device_id"], body["device_secret"])
    assert token.status_code == 401 and token.json()["error"] == "invalid_client"
    assert client.get("/devices", headers=user).json()[0]["revoked_at"] is not None


def test_the_device_unpairs_itself(client: TestClient[Any], user: dict[str, str]):
    body = _paired_device(client, user, "10.0.6.1")
    device = bearer(body["access_token"])
    assert client.delete("/devices/self", headers=device).status_code == 204
    assert client.get("/devices/self", headers=device).status_code == 403


def test_device_scope(client: TestClient[Any], user: dict[str, str]):
    body = _paired_device(client, user, "10.0.7.1")
    device = bearer(body["access_token"])
    for method, path in [
        ("GET", "/devices"),
        ("POST", "/devices/pairings"),
        ("GET", "/capture_sessions"),
        ("DELETE", f"/devices/{body['device_id']}"),
        ("GET", f"/reconstructions/{uuid.uuid4()}/points"),
    ]:
        answer = client.request(method, path, headers=device, json={} if method == "POST" else None)
        assert answer.status_code == 403, (method, path, answer.text)
        assert answer.json()["extra"]["code"] == "device_scope"


def test_device_rate_limit(client: TestClient[Any], user: dict[str, str]):
    body = _paired_device(client, user, "10.0.8.1")
    device = bearer(body["access_token"])
    answers = [client.get("/devices/self", headers=device) for _ in range(6)]
    assert [a.status_code for a in answers[:4]] == [200] * 4
    limited = answers[-1]
    assert limited.status_code == 429 and limited.json()["extra"]["code"] == "rate_limited"
    assert int(limited.headers["retry-after"]) >= 1


def test_one_localization_at_a_time():
    limits = da.DeviceLimits()
    device = uuid.uuid4()
    limits.admit(device, take_slot=True)
    with pytest.raises(HTTPException) as busy:
        limits.admit(device, take_slot=True)
    assert getattr(busy.value, "extra", {})["code"] == "busy"
    limits.release(device)
    limits.admit(device, take_slot=True)


def test_redeem_rate_limit_per_ip(client: TestClient[Any]):
    answers = [_pair(client, "ZZZZZZZZ", ip="10.0.9.1") for _ in range(11)]
    assert [a.status_code for a in answers[:10]] == [410] * 10
    assert answers[10].status_code == 429 and "retry-after" in answers[10].headers


def test_token_errors(client: TestClient[Any], user: dict[str, str]):
    body = _paired_device(client, user, "10.0.10.1")
    assert _token(client, body["device_id"], "x" * 43).status_code == 401
    assert _token(client, "not-a-uuid", body["device_secret"]).status_code == 401
    bad_grant = client.post(
        "/devices/token",
        data={"grant_type": "password", "client_id": body["device_id"], "client_secret": body["device_secret"]},
    )
    assert bad_grant.status_code == 400 and bad_grant.json()["error"] == "unsupported_grant_type"
    forged = bearer(body["access_token"][:-4] + "AAAA")
    assert client.get("/devices/self", headers=forged).status_code == 401


def test_a_disabled_owner_gets_no_token(client: TestClient[Any], user: dict[str, str], monkeypatch: pytest.MonkeyPatch):
    body = _paired_device(client, user, "10.0.11.1")

    async def disabled(user_id: str) -> tuple[bool, str | None]:
        return False, None

    monkeypatch.setattr(da.keycloak_users, "user", disabled)
    assert _token(client, body["device_id"], body["device_secret"]).status_code == 401


def test_an_unused_device_expires(client: TestClient[Any], user: dict[str, str]):
    body = _paired_device(client, user, "10.0.12.1")
    with psycopg.connect(_admin()) as db:
        db.execute("UPDATE devices SET last_seen_at = now() - interval '181 days' WHERE id = %s", (body["device_id"],))
    assert _token(client, body["device_id"], body["device_secret"]).status_code == 401
    assert client.get("/devices", headers=user).json()[0]["revoked_at"] is not None


def test_at_most_10_pairing_codes_an_hour(client: TestClient[Any], user: dict[str, str]):
    answers = [client.post("/devices/pairings", json={}, headers=user) for _ in range(11)]
    assert [a.status_code for a in answers[:10]] == [201] * 10
    assert answers[10].status_code == 429 and answers[10].json()["extra"]["code"] == "rate_limited"


def test_at_most_10_devices(client: TestClient[Any], user: dict[str, str], monkeypatch: pytest.MonkeyPatch):
    monkeypatch.setattr(devices.pairings_per_user, "limit", 100)
    for i in range(da.MAX_DEVICES_PER_USER):
        _paired_device(client, user, f"10.1.{i}.1")
    code = client.post("/devices/pairings", json={}, headers=user).json()["code"]
    answer = _pair(client, code, ip="10.1.99.1")
    assert answer.status_code == 409 and answer.json()["extra"]["code"] == "device_limit"


def test_rename_and_maps(client: TestClient[Any], user: dict[str, str]):
    body = _paired_device(client, user, "10.0.13.1")
    map_id = _map_of(client, user)
    changed = client.patch(f"/devices/{body['device_id']}", json={"name": "Garage", "map_ids": [map_id]}, headers=user)
    assert changed.status_code == 200 and changed.json()["name"] == "Garage" and changed.json()["map_ids"] == [map_id]
    unknown = client.patch(f"/devices/{body['device_id']}", json={"map_ids": [str(uuid.uuid4())]}, headers=user)
    assert unknown.status_code == 404 and unknown.json()["extra"]["code"] == "map_not_found"


def test_a_device_localizes_with_its_maps_and_profile(
    client: TestClient[Any], user: dict[str, str], monkeypatch: pytest.MonkeyPatch
):
    map_id = _map_of(client, user)
    code = client.post("/devices/pairings", json={"map_ids": [map_id]}, headers=user).json()["code"]
    body = _pair(client, code, ip="10.0.14.1").json()
    device = bearer(body["access_token"])
    profile = client.post("/camera-profiles", json=_profile(), headers=device).json()
    assert profile["created_by_device_id"] == body["device_id"]
    assert client.get("/devices", headers=user).json()[0]["camera_profile_id"] == profile["id"]
    sent = _fake_tracking_localizer(monkeypatch, 200)
    answer = client.post(
        "/localize/track",
        headers=device,
        data={"camera_profile_id": profile["id"], "session_id": "d1", "odometry_from_camera": json.dumps(ODOMETRY)},
        files={"image": ("f.jpg", _jpeg(800, 600), "image/jpeg")},
    )
    assert answer.status_code == 201, answer.text
    assert json.loads(sent["reconstruction_ids"]) and json.loads(sent["camera_config"])["model"] == "OPENCV_FISHEYE"
    big = client.post(
        "/localize/track",
        headers=device,
        data={"camera_profile_id": profile["id"], "session_id": "d1", "odometry_from_camera": json.dumps(ODOMETRY)},
        files={"image": ("f.jpg", b"\xff\xd8" + b"0" * (600 * 1024), "image/jpeg")},
    )
    assert big.status_code == 413 and big.json()["extra"]["code"] == "image_too_large"
    no_maps = client.post(
        "/localize/track",
        headers=user,
        data={"camera_profile_id": profile["id"], "session_id": "u1", "odometry_from_camera": json.dumps(ODOMETRY)},
        files={"image": ("f.jpg", _jpeg(800, 600), "image/jpeg")},
    )
    assert no_maps.status_code == 400 and no_maps.json()["extra"]["code"] == "bad_request"


def _pair(client: TestClient[Any], code: str, ip: str) -> Any:
    return client.post("/devices/pair", json={"code": code, **DEVICE}, headers={"X-Forwarded-For": ip})


def _token(client: TestClient[Any], device_id: str, secret: str) -> Any:
    return client.post(
        "/devices/token",
        data={"grant_type": "client_credentials", "client_id": device_id, "client_secret": secret},
        headers={"X-Forwarded-For": f"10.2.{uuid.uuid4().int % 250}.1"},
    )


def _paired_device(client: TestClient[Any], user: dict[str, str], ip: str) -> dict[str, Any]:
    code = client.post("/devices/pairings", json={}, headers=user).json()["code"]
    answer = _pair(client, code, ip=ip)
    assert answer.status_code == 201, answer.text
    return answer.json()


def _profile() -> dict[str, Any]:
    return {
        "name": "esp32p4-fisheye-v1",
        "model": "OPENCV_FISHEYE",
        "width": 800,
        "height": 600,
        "fx": 284.1,
        "fy": 284.3,
        "cx": 401.7,
        "cy": 297.2,
        "distortion": [0.0213, -0.0049, 0.0011, -0.0002],
    }


def _admin() -> str:
    return f"host={DB_HOST} port=5432 dbname=placeframe user=admin password=admin"
