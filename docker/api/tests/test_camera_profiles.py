# Camera profiles (src/routers/camera_profiles.py) and camera_profile_id in /localize and /localize/track
# (src/routers/localization.py), on a scratch database (tests/scratch_api.py).

import base64
import io
import json
import uuid
from typing import Any

import httpx
import psycopg
import pytest
from litestar.testing import TestClient
from PIL import Image

from tests import scratch_api
from tests.scratch_api import DB_HOST, bearer, user_token
from src.routers import camera_profiles, localization

FISHEYE = {
    "name": "esp32p4-fisheye-v1",
    "model": "OPENCV_FISHEYE",
    "width": 800,
    "height": 600,
    "fx": 284.1,
    "fy": 284.3,
    "cx": 401.7,
    "cy": 297.2,
    "distortion": [0.0213, -0.0049, 0.0011, -0.0002],
    "orientation": "TOP_LEFT",
    "rectified_hfov_deg": 100,
}
PHONE_CAMERA = {
    "width": 640,
    "height": 480,
    "orientation": "RIGHT_TOP",
    "fx": 463.0,
    "fy": 463.0,
    "cx": 323.3,
    "cy": 240.8,
}
client = scratch_api.client
user = scratch_api.user
ODOMETRY = {"translation": {"x": 0, "y": 0, "z": 0}, "rotation": {"x": 0, "y": 0, "z": 0, "w": 1}}


def test_register_once_then_the_same_profile(client: TestClient[Any], user: dict[str, str]):
    first = client.post("/camera-profiles", json=FISHEYE, headers=user)
    assert first.status_code == 201, first.text
    again = client.post("/camera-profiles", json={**FISHEYE, "name": "another name"}, headers=user)
    assert again.status_code == 200
    assert again.json()["id"] == first.json()["id"] and again.json()["name"] == FISHEYE["name"]
    other = client.post("/camera-profiles", json={**FISHEYE, "rectified_hfov_deg": 120}, headers=user)
    assert other.status_code == 201 and other.json()["id"] != first.json()["id"]
    listed = client.get("/camera-profiles", headers=user).json()
    assert [p["id"] for p in listed] == [first.json()["id"], other.json()["id"]]
    one = client.get(f"/camera-profiles/{first.json()['id']}", headers=user)
    assert one.status_code == 200 and one.json()["distortion"] == FISHEYE["distortion"]


def test_profiles_belong_to_the_tenant(client: TestClient[Any], user: dict[str, str]):
    profile = client.post("/camera-profiles", json=FISHEYE, headers=user).json()
    stranger = bearer(user_token(str(uuid.uuid4())))
    answer = client.get(f"/camera-profiles/{profile['id']}", headers=stranger)
    assert answer.status_code == 404 and answer.json()["extra"]["code"] == "camera_profile_not_found"
    assert client.get("/camera-profiles", headers=stranger).json() == []
    assert client.post("/camera-profiles", json=FISHEYE, headers=stranger).status_code == 201


@pytest.mark.parametrize(
    ("change", "code"),
    [
        ({"distortion": [0.1, 0.0]}, "camera_params"),
        ({"model": "PINHOLE"}, "camera_params"),
        ({"model": "DOUBLE_SPHERE"}, "camera_params"),
        ({"model": "UNIFIED", "distortion": [1.0, 0.0]}, "camera_params"),
        ({"model": "kb4"}, "camera_model"),
        ({"model": "EUCM"}, "camera_model"),
        ({"rectified_hfov_deg": 140}, "camera_params"),
        ({"fx": 0}, "camera_params"),
        ({"width": -1}, "camera_params"),
        ({"orientation": "UP"}, "camera_params"),
        ({"fx": "wide"}, "bad_request"),
    ],
)
def test_bad_profiles_are_refused(client: TestClient[Any], user: dict[str, str], change: dict[str, Any], code: str):
    answer = client.post("/camera-profiles", json={**FISHEYE, **change}, headers=user)
    assert answer.status_code == 400, answer.text
    assert answer.json()["extra"]["code"] == code


@pytest.mark.parametrize(
    ("model", "distortion"),
    [
        ("PINHOLE", []),
        ("OPENCV", [-0.28, 0.07, 0.0008, -0.0005]),
        ("OPENCV", [-0.28, 0.07, 0.0008, -0.0005, 0.01]),
        ("OPENCV_FISHEYE", [0.0213, -0.0049, 0.0011, -0.0002]),
        ("DOUBLE_SPHERE", [-0.18, 0.59]),
        ("UNIFIED", [1.7, -0.25, 0.08, 0.0005, -0.0003]),
    ],
)
def test_every_model(client: TestClient[Any], user: dict[str, str], model: str, distortion: list[float]):
    answer = client.post("/camera-profiles", json={**FISHEYE, "model": model, "distortion": distortion}, headers=user)
    assert answer.status_code == 201, answer.text
    assert answer.json()["model"] == model and answer.json()["distortion"] == distortion


def test_at_most_50_profiles(client: TestClient[Any], user: dict[str, str]):
    for i in range(camera_profiles.MAX_PROFILES_PER_TENANT):
        assert client.post("/camera-profiles", json={**FISHEYE, "fx": 280.0 + i}, headers=user).status_code == 201
    answer = client.post("/camera-profiles", json={**FISHEYE, "fx": 400.0}, headers=user)
    assert answer.status_code == 409 and answer.json()["extra"]["code"] == "camera_profile_limit"
    assert client.post("/camera-profiles", json={**FISHEYE, "fx": 280.0}, headers=user).status_code == 200


def test_delete(client: TestClient[Any], user: dict[str, str]):
    profile = client.post("/camera-profiles", json=FISHEYE, headers=user).json()
    assert client.delete(f"/camera-profiles/{profile['id']}", headers=user).status_code == 204
    assert client.get(f"/camera-profiles/{profile['id']}", headers=user).status_code == 404
    assert client.delete(f"/camera-profiles/{profile['id']}", headers=user).status_code == 404


def test_track_sends_the_profile_camera_to_the_localizer(
    client: TestClient[Any], user: dict[str, str], monkeypatch: pytest.MonkeyPatch
):
    profile = client.post("/camera-profiles", json=FISHEYE, headers=user).json()
    map_id = _map_of(client, user)
    sent = _fake_tracking_localizer(monkeypatch, 200)
    answer = client.post(
        "/localize/track",
        headers=user,
        data={
            "map_ids": json.dumps([map_id]),
            "camera_profile_id": profile["id"],
            "session_id": "s1",
            "odometry_from_camera": json.dumps(ODOMETRY),
            "captured_at": "2026-11-30T10:15:02.120Z",
        },
        files={"image": ("frame.jpg", _jpeg(800, 600), "image/jpeg")},
    )
    assert answer.status_code == 201, answer.text
    camera = json.loads(sent["camera_config"])
    assert camera["model"] == "OPENCV_FISHEYE" and camera["distortion"] == FISHEYE["distortion"]
    assert camera["rectified_hfov_deg"] == 100 and camera["fx"] == FISHEYE["fx"]


def test_track_with_camera_config_is_unchanged(
    client: TestClient[Any], user: dict[str, str], monkeypatch: pytest.MonkeyPatch
):
    map_id = _map_of(client, user)
    sent = _fake_tracking_localizer(monkeypatch, 200)
    answer = client.post(
        "/localize/track",
        headers=user,
        data={
            "map_ids": json.dumps([map_id]),
            "camera_config": json.dumps(PHONE_CAMERA),
            "session_id": "s1",
            "odometry_from_camera": json.dumps(ODOMETRY),
        },
        files={"image": ("frame.jpg", _jpeg(640, 480), "image/jpeg")},
    )
    assert answer.status_code == 201, answer.text
    assert json.loads(sent["camera_config"]) == PHONE_CAMERA


@pytest.mark.parametrize(
    ("localizer_status", "status", "code"),
    [
        (415, 415, "image_format"),
        (422, 422, "not_localized"),
        (400, 400, "bad_request"),
        (500, 502, "localizer_unavailable"),
    ],
)
def test_track_keeps_the_localizer_client_errors(
    client: TestClient[Any],
    user: dict[str, str],
    monkeypatch: pytest.MonkeyPatch,
    localizer_status: int,
    status: int,
    code: str,
):
    map_id = _map_of(client, user)
    _fake_tracking_localizer(monkeypatch, localizer_status)
    answer = client.post(
        "/localize/track",
        headers=user,
        data={
            "map_ids": json.dumps([map_id]),
            "camera_config": json.dumps(PHONE_CAMERA),
            "session_id": "s1",
            "odometry_from_camera": json.dumps(ODOMETRY),
        },
        files={"image": ("frame.jpg", _jpeg(640, 480), "image/jpeg")},
    )
    assert answer.status_code == status
    assert answer.json()["extra"]["code"] == code


@pytest.mark.parametrize("path", ["/localize", "/localize/track"])
def test_one_camera_exactly(client: TestClient[Any], user: dict[str, str], path: str):
    map_id = _map_of(client, user)
    profile = client.post("/camera-profiles", json=FISHEYE, headers=user).json()
    common = {"map_ids": json.dumps([map_id]), "axis_convention": "OPENCV", "session_id": "s1"}
    common["odometry_from_camera"] = json.dumps(ODOMETRY)
    for camera in ({}, {"camera_config": json.dumps(PHONE_CAMERA), "camera_profile_id": profile["id"]}):
        answer = client.post(
            path, headers=user, data=common | camera, files={"image": ("f.jpg", _jpeg(640, 480), "image/jpeg")}
        )
        assert answer.status_code == 400, answer.text
        assert answer.json()["extra"]["code"] == "bad_request"
    unknown = client.post(
        path,
        headers=user,
        data=common | {"camera_profile_id": str(uuid.uuid4())},
        files={"image": ("f.jpg", _jpeg(640, 480), "image/jpeg")},
    )
    assert unknown.status_code == 404 and unknown.json()["extra"]["code"] == "camera_profile_not_found"


@pytest.mark.parametrize("path", ["/localize", "/localize/track"])
def test_unknown_maps(client: TestClient[Any], user: dict[str, str], path: str):
    answer = client.post(
        path,
        headers=user,
        data={
            "map_ids": json.dumps([str(uuid.uuid4())]),
            "camera_config": json.dumps(PHONE_CAMERA),
            "axis_convention": "OPENCV",
            "session_id": "s1",
            "odometry_from_camera": json.dumps(ODOMETRY),
        },
        files={"image": ("f.jpg", _jpeg(640, 480), "image/jpeg")},
    )
    assert answer.status_code == 404 and answer.json()["extra"]["code"] == "map_not_found"


def _jpeg(width: int, height: int) -> bytes:
    out = io.BytesIO()
    Image.new("RGB", (width, height), (90, 120, 150)).save(out, format="JPEG")
    return out.getvalue()


# A localization map of the user's tenant (a capture session, a succeeded reconstruction and the map row).
def _map_of(client: TestClient[Any], user: dict[str, str]) -> str:
    client.get("/camera-profiles", headers=user)  # the API makes the user and its tenant on the first request
    sub = _subject(user)
    with psycopg.connect(f"host={DB_HOST} port=5432 dbname=placeframe user=admin password=admin") as db:
        tenant = db.execute(
            "SELECT tenant_id FROM auth.memberships WHERE user_id = %s AND is_personal", (sub,)
        ).fetchone()
        assert tenant is not None
        capture = db.execute(
            "INSERT INTO capture_sessions (tenant_id, device_type) VALUES (%s, 'ARFoundation') RETURNING id", tenant
        ).fetchone()
        assert capture is not None
        reconstruction = db.execute(
            "INSERT INTO reconstructions (tenant_id, capture_session_id, status, manifest, manifest_version) "
            "VALUES (%s, %s, 'succeeded', %s, 1) RETURNING id",
            (tenant[0], capture[0], json.dumps({"metrics": {}})),
        ).fetchone()
        assert reconstruction is not None
        row = db.execute(
            "INSERT INTO localization_maps (tenant_id, reconstruction_id, position_x, position_y, position_z, "
            "rotation_x, rotation_y, rotation_z, rotation_w, color) VALUES (%s, %s, 0, 0, 0, 0, 0, 0, 1, 0) RETURNING id",
            (tenant[0], reconstruction[0]),
        ).fetchone()
        assert row is not None
        return str(row[0])


def _subject(headers: dict[str, str]) -> str:
    token = headers["Authorization"].split(" ", 1)[1]
    return json.loads(_b64(token.split(".")[1]))["sub"]


def _b64(part: str) -> bytes:
    return base64.urlsafe_b64decode(part + "=" * (-len(part) % 4))


# The tracking localizer answered by a stub: the form fields it got are returned for the test to check.
def _fake_tracking_localizer(monkeypatch: pytest.MonkeyPatch, status: int) -> dict[str, str]:
    sent: dict[str, str] = {}
    answer = {
        "id": None,
        "probability": 0.0,
        "sigma_m": None,
        "fixes": 0,
        "hypotheses": 0,
        "unknown": 1.0,
        "camera_from_map": None,
        "odometry_from_map": None,
        "frame_candidates": 0,
        "frame_agreed": False,
        "frame_confidence": None,
        "frame_inliers": None,
        "frame_source": None,
    }

    def handle(request: httpx.Request) -> httpx.Response:
        body = request.read()
        boundary = request.headers["content-type"].split("boundary=")[1].encode()
        for part in body.split(b"--" + boundary):
            head, _, value = part.partition(b"\r\n\r\n")
            if b'name="' in head and b"filename=" not in head:
                name = head.split(b'name="')[1].split(b'"')[0].decode()
                sent[name] = value.rstrip(b"\r\n").decode()
        if status >= 400:
            return httpx.Response(status, json={"status_code": status, "detail": "refused by the stub"})
        return httpx.Response(200, json=answer)

    real = httpx.AsyncClient
    monkeypatch.setattr(
        localization.httpx, "AsyncClient", lambda **kw: real(transport=httpx.MockTransport(handle), **kw)
    )
    return sent
