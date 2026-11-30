# The API app on a scratch Postgres with the schema of this tree, for tests of endpoints that use the database.
#
# Set PLACEFRAME_TEST_DB_HOST to the host of a scratch database named "placeframe" (port 5432) whose roles have the
# password "password" (for example a postgis container with the database-manager and the migrator run on it); without
# it the tests that use this module are skipped. Never point it at a database with real data: the tests write rows.
# Tokens are signed with a test RSA key that the app's AuthMiddleware is given in place of the Keycloak keys.

from __future__ import annotations

import importlib
import json
import os
import time
import uuid
from collections.abc import Iterator
from typing import Any

import httpx
import jwt
import pytest
from cryptography.hazmat.primitives.asymmetric import rsa
from jwt.algorithms import RSAAlgorithm
from litestar.testing import TestClient

DB_HOST = os.environ.get("PLACEFRAME_TEST_DB_HOST")
if not DB_HOST:
    pytest.skip("PLACEFRAME_TEST_DB_HOST is not set (a scratch database)", allow_module_level=True)

ISSUER = "https://placeframe.test/auth/realms/placeframe-dev"
AUDIENCE = "placeframe-api"
KID = "test-key"
_ENV = {
    "PUBLIC_URL": "https://placeframe.test",
    "AUTH_AUDIENCE": AUDIENCE,
    "AUTH_ISSUER_URL": ISSUER,
    "AUTH_URL": f"{ISSUER}/protocol/openid-connect/auth",
    "AUTH_TOKEN_URL": f"{ISSUER}/protocol/openid-connect/token",
    "AUTH_CERTS_URL": f"{ISSUER}/protocol/openid-connect/certs",
    "POSTGRES_HOST": DB_HOST,
    "DATABASE_NAME": "placeframe",
    "DATABASE_API_USER": "placeframe_api_user",
    "DATABASE_API_USER_PASSWORD": "password",
    "DATABASE_AUTH_USER": "placeframe_auth_user",
    "DATABASE_AUTH_USER_PASSWORD": "password",
    "DATABASE_ORCHESTRATION_USER": "placeframe_orchestration_user",
    "DATABASE_ORCHESTRATION_USER_PASSWORD": "password",
    "LOCALIZER_CONTAINER_URL": "http://localizer.test:8000",
    "LOKI_URL": "http://loki.test:3100",
    "RECONSTRUCTIONS_BUCKET": "test-reconstructions",
    "DEVICE_TOKEN_SECRET": "test-device-key:" + "k" * 48,
}
for key, value in _ENV.items():
    os.environ.setdefault(key, value)
os.environ.pop("LOCALIZATION_RECORD_DIR", None)

PRIVATE_KEY = rsa.generate_private_key(public_exponent=65537, key_size=2048)
_JWKS = {"keys": [{**json.loads(RSAAlgorithm.to_jwk(PRIVATE_KEY.public_key())), "kid": KID, "use": "sig"}]}
_RealAsyncClient = httpx.AsyncClient


# The HTTP client of the auth module fetches only the Keycloak key set (AUTH_CERTS_URL): it gets the test key.
def _client_with_test_keys(*args: Any, **kwargs: Any) -> httpx.AsyncClient:
    def answer(request: httpx.Request) -> httpx.Response:
        return httpx.Response(200, json=_JWKS)

    return _RealAsyncClient(*args, transport=httpx.MockTransport(answer), **kwargs)


auth_module = importlib.import_module("src.auth")
auth_module.AsyncClient = _client_with_test_keys
app = importlib.import_module("src.main").app
device_auth = importlib.import_module("src.device_auth")
devices_router = importlib.import_module("src.routers.devices")


def user_token(sub: str, **claims: Any) -> str:
    now = int(time.time())
    payload = {"sub": sub, "iss": ISSUER, "aud": AUDIENCE, "iat": now, "exp": now + 600, "azp": "placeframe-mobile"}
    return jwt.encode(payload | claims, PRIVATE_KEY, algorithm="RS256", headers={"kid": KID})


def bearer(token: str) -> dict[str, str]:
    return {"Authorization": f"Bearer {token}"}


@pytest.fixture(scope="module")
def client() -> Iterator[TestClient[Any]]:
    with TestClient(app=app) as test_client:
        yield test_client


@pytest.fixture
def user() -> dict[str, str]:
    return bearer(user_token(str(uuid.uuid4())))
