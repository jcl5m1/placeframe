# Device tokens and stored hashes use the NSA CNSA 2.0 hashes (#587): HS512 tokens, SHA-384 hashes; tokens and rows
# from before (HS256, SHA-256) are still accepted. No database needed.
from __future__ import annotations

import hashlib
import os
import time
import uuid

import jwt
import pytest
from litestar.exceptions import HTTPException

_ISSUER = "https://placeframe.test/auth/realms/placeframe-dev"
for _k, _v in {  # the settings the module needs at import; no database or Keycloak is used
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

from src import device_auth as da  # noqa: E402
from src.errors import DEVICE_AZP  # noqa: E402
from src.settings import get_settings  # noqa: E402

SECRET_1, SECRET_2 = "a" * 64, "b" * 64


def claims() -> dict[str, object]:
    now = int(time.time())
    return {
        "iss": da.device_issuer(),
        "aud": get_settings().auth_audience,
        "sub": str(uuid.uuid4()),
        "azp": DEVICE_AZP,
        "device_id": str(uuid.uuid4()),
        "scope": da.SCOPE,
        "placeframe_tenant": str(uuid.uuid4()),
        "iat": now,
        "exp": now + 60,
    }


def test_tokens_are_hs512_and_verify():
    keys = da.TokenKeys.parse(f"2:{SECRET_2},1:{SECRET_1}")
    token = keys.sign(claims())
    header = jwt.get_unverified_header(token)
    assert header["alg"] == "HS512" and header["kid"] == "2"
    assert keys.verify(token)["scope"] == da.SCOPE


def test_hs256_tokens_from_before_still_verify():
    keys = da.TokenKeys.parse(f"1:{SECRET_1}")
    old = jwt.encode(claims(), SECRET_1.encode(), algorithm="HS256", headers={"kid": "1"})
    assert keys.verify(old)["azp"] == DEVICE_AZP


@pytest.mark.parametrize("alg", ["none", "HS384"])
def test_other_algorithms_are_refused(alg: str):
    keys = da.TokenKeys.parse(f"1:{SECRET_1}")
    key = None if alg == "none" else SECRET_1.encode()
    token = jwt.encode(claims(), key, algorithm=alg, headers={"kid": "1"})
    with pytest.raises(HTTPException):
        keys.verify(token)


def test_a_token_signed_with_another_key_is_refused():
    token = da.TokenKeys.parse(f"1:{SECRET_2}").sign(claims())
    with pytest.raises(HTTPException):
        da.TokenKeys.parse(f"1:{SECRET_1}").verify(token)


def test_stored_hashes_are_sha384_and_old_sha256_rows_match():
    secret = da.new_secret()
    stored = da.secret_hash(secret)
    assert stored == hashlib.sha384(secret.encode()).hexdigest() and len(stored) == 96
    assert da.hash_matches(stored, secret)
    assert not da.hash_matches(stored, secret + "x")
    old = hashlib.sha256(secret.encode()).hexdigest()  # a row from before #587
    assert da.hash_matches(old, secret)
    assert not da.hash_matches(old, "other")


def test_hs256_and_sha256_are_refused_after_the_transition(monkeypatch: pytest.MonkeyPatch):
    keys = da.TokenKeys.parse(f"1:{SECRET_1}")
    old = jwt.encode(claims(), SECRET_1.encode(), algorithm="HS256", headers={"kid": "1"})
    secret = da.new_secret()
    old_row = hashlib.sha256(secret.encode()).hexdigest()
    assert da.legacy_sha256_ok(da.LEGACY_SHA256_UNTIL.replace(day=6))
    assert not da.legacy_sha256_ok(da.LEGACY_SHA256_UNTIL)
    monkeypatch.setattr(da, "legacy_sha256_ok", lambda now=None: False)
    with pytest.raises(HTTPException):
        keys.verify(old)
    assert not da.hash_matches(old_row, secret)
    assert da.hash_matches(da.secret_hash(secret), secret)  # SHA-384 rows and HS512 tokens still work
    assert keys.verify(keys.sign(claims()))["scope"] == da.SCOPE
