import importlib
import json
import os
from datetime import UTC, datetime
from pathlib import Path
from typing import Any

import pytest

_ENV = {
    "PUBLIC_URL": "https://placeframe.test",
    "AUTH_AUDIENCE": "placeframe-api",
    "AUTH_ISSUER_URL": "https://placeframe.test/auth/realms/placeframe-dev",
    "AUTH_URL": "https://placeframe.test/auth",
    "AUTH_TOKEN_URL": "https://placeframe.test/token",
    "AUTH_CERTS_URL": "https://placeframe.test/certs",
    "POSTGRES_HOST": "postgres.test",
    "DATABASE_NAME": "placeframe",
    "DATABASE_API_USER": "api",
    "DATABASE_API_USER_PASSWORD": "password",
    "DATABASE_AUTH_USER": "auth",
    "DATABASE_AUTH_USER_PASSWORD": "password",
    "DATABASE_ORCHESTRATION_USER": "orchestration",
    "DATABASE_ORCHESTRATION_USER_PASSWORD": "password",
    "LOCALIZER_CONTAINER_URL": "http://localizer.test:8000",
    "LOKI_URL": "http://loki.test:3100",
    "RECONSTRUCTIONS_BUCKET": "test-reconstructions",
}
for key, value in _ENV.items():
    os.environ.setdefault(key, value)
localization = importlib.import_module("src.routers.localization")

RECEIVED_AT = datetime(2026, 12, 4, 3, 30, 0, 123456, tzinfo=UTC)
STEM = RECEIVED_AT.strftime("%H%M%S_%f")


def test_day_folder_and_files_get_the_owner_of_the_recordings_folder(tmp_path: Path, monkeypatch: pytest.MonkeyPatch):
    # The API runs as root in its container: every new path is owned by another user than the recordings folder.
    root_owner = (os.getuid() + 1, os.getgid() + 1)
    real_stat = Path.stat

    def stat(path: Path, **kwargs: Any) -> os.stat_result:
        st = real_stat(path, **kwargs)
        if path == tmp_path:
            return os.stat_result((st.st_mode, st.st_ino, st.st_dev, st.st_nlink, *root_owner, *tuple(st)[6:]))
        return st

    chowned: list[tuple[Path, int, int]] = []

    def chown(path: Path, uid: int, gid: int) -> None:
        chowned.append((path, uid, gid))

    monkeypatch.setattr(Path, "stat", stat)
    monkeypatch.setattr(localization.os, "chown", chown)

    day = tmp_path / RECEIVED_AT.strftime("%Y-%m-%d")
    localization.write_record(day, STEM, b"jpeg", {"status": 201})

    assert (day / f"{STEM}.jpg").read_bytes() == b"jpeg"
    assert json.loads((day / "requests.jsonl").read_text()) == {"status": 201}
    assert chowned == [(p, *root_owner) for p in (day, day / f"{STEM}.jpg", day / "requests.jsonl")]


def test_no_chown_when_the_owner_already_matches(tmp_path: Path, monkeypatch: pytest.MonkeyPatch):
    chowned: list[Path] = []

    def chown(path: Path, uid: int, gid: int) -> None:
        chowned.append(path)

    monkeypatch.setattr(localization.os, "chown", chown)
    day = tmp_path / RECEIVED_AT.strftime("%Y-%m-%d")

    localization.write_record(day, STEM, b"jpeg", {"status": 201})
    localization.write_record(day, "033001_000000", b"jpeg2", {"status": 422})

    root = tmp_path.stat()
    assert all((p.stat().st_uid, p.stat().st_gid) == (root.st_uid, root.st_gid) for p in day.iterdir())
    assert len((day / "requests.jsonl").read_text().splitlines()) == 2
    assert chowned == []
