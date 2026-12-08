# Capture tars from users (src/routers/capture_sessions.py): links, devices, absolute or ".." names, too many members
# and tars that unpack to too many bytes are refused before the tar is stored. The samples are made here and are small.

import io
import os
import tarfile

import pytest
from litestar.exceptions import HTTPException

_ISSUER = "https://placeframe.test/auth/realms/placeframe-dev"
for _k, _v in {  # the settings the module needs at import; no database, storage or Keycloak is used
    "PUBLIC_URL": "https://placeframe.test",
    "AUTH_AUDIENCE": "placeframe-api",
    "AUTH_ISSUER_URL": _ISSUER,
    "AUTH_URL": f"{_ISSUER}/protocol/openid-connect/auth",
    "AUTH_TOKEN_URL": f"{_ISSUER}/protocol/openid-connect/token",
    "AUTH_CERTS_URL": f"{_ISSUER}/protocol/openid-connect/certs",
    "POSTGRES_HOST": "db.invalid",
    "DATABASE_NAME": "placeframe",
    "DATABASE_API_USER": "u",
    "DATABASE_API_USER_PASSWORD": "p",
    "DATABASE_AUTH_USER": "u",
    "DATABASE_AUTH_USER_PASSWORD": "p",
    "DATABASE_ORCHESTRATION_USER": "u",
    "DATABASE_ORCHESTRATION_USER_PASSWORD": "p",
    "LOCALIZER_CONTAINER_URL": "http://localizer.test:8000",
    "LOKI_URL": "http://loki.test:3100",
    "RECONSTRUCTIONS_BUCKET": "test-reconstructions",
}.items():
    os.environ.setdefault(_k, _v)

from src.routers import capture_sessions  # noqa: E402


def member(name: str, kind: bytes = tarfile.REGTYPE, size: int = 0, link: str = "") -> tarfile.TarInfo:
    info = tarfile.TarInfo(name)
    info.type, info.size, info.linkname = kind, size, link
    return info


def tar_of(members: list[tuple[tarfile.TarInfo, bytes | None]], mode: str = "w") -> io.BytesIO:
    buffer = io.BytesIO()
    with tarfile.open(fileobj=buffer, mode=mode) as tar:  # type: ignore[call-overload]
        for info, data in members:
            tar.addfile(info, io.BytesIO(data) if data is not None else None)
    buffer.seek(0)
    return buffer


def test_a_plain_capture_passes() -> None:
    capture = tar_of([(member("rig0", tarfile.DIRTYPE), None), (member("rig0/frames.csv", size=2), b"t\n")])
    with tarfile.open(fileobj=capture, mode="r:*") as tf:
        capture_sessions._refuse_unsafe_members(tf)  # noqa: SLF001


@pytest.mark.parametrize(
    "unsafe",
    [
        member("../../root/.ssh/authorized_keys", size=0),
        member("/etc/cron.d/job", size=0),
        member("rig0/camera0/1.jpg", tarfile.SYMTYPE, link="/run/secrets"),
        member("rig0/camera0/2.jpg", tarfile.LNKTYPE, link="/etc/passwd"),
        member("dev", tarfile.CHRTYPE),
        member("pipe", tarfile.FIFOTYPE),
    ],
)
def test_unsafe_members_are_refused(unsafe: tarfile.TarInfo) -> None:
    capture = tar_of([(member("manifest.json", size=2), b"{}"), (unsafe, b"" if unsafe.isfile() else None)])
    with pytest.raises(HTTPException) as refused:
        capture_sessions._validate_capture_session_tar(  # noqa: SLF001
            capture
        )
    assert refused.value.status_code == 422


def test_a_compressed_tar_bomb_is_refused_by_its_declared_sizes(monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setattr(capture_sessions, "MAX_CAPTURE_BYTES", 32 * 1024**2)
    bomb = tar_of([(member("zeros", size=64 * 1024**2), b"\0" * (64 * 1024**2))], mode="w:gz")
    assert len(bomb.getvalue()) < 1024**2
    with pytest.raises(HTTPException) as refused:
        capture_sessions._validate_capture_session_tar(  # noqa: SLF001
            bomb
        )
    assert refused.value.status_code == 413


def test_too_many_members(monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setattr(capture_sessions, "MAX_CAPTURE_MEMBERS", 10)
    capture = tar_of([(member(f"f{i}"), b"") for i in range(20)])
    with pytest.raises(HTTPException) as refused:
        capture_sessions._validate_capture_session_tar(  # noqa: SLF001
            capture
        )
    assert refused.value.status_code == 413


def test_a_huge_manifest_is_not_read(monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setattr(capture_sessions, "MAX_SMALL_MEMBER_BYTES", 1024)
    capture = tar_of([(member("manifest.json", size=4096), b" " * 4096)])
    with pytest.raises(HTTPException) as refused:
        capture_sessions._validate_capture_session_tar(  # noqa: SLF001
            capture
        )
    assert refused.value.status_code == 413


def test_not_a_tar() -> None:
    with pytest.raises(HTTPException) as refused:
        capture_sessions._validate_capture_session_tar(  # noqa: SLF001
            io.BytesIO(b"PK\x03\x04" + b"\0" * 1000)
        )
    assert refused.value.status_code == 422
