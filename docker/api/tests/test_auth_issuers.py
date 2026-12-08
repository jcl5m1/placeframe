# Accepted token issuers (src/auth.py, src/settings.py): AUTH_ISSUER_URL plus AUTH_EXTRA_ISSUER_URLS, for a move of the
# Keycloak host name (#125 step 7). No database: the middleware is called with a stub connection.

import asyncio
import importlib
import json
import os
import time
from typing import Any

import httpx
import jwt
import pytest
from cryptography.hazmat.primitives.asymmetric import rsa
from jwt.algorithms import RSAAlgorithm
from litestar.exceptions import NotAuthorizedException

NEW = "https://placeframe.test/auth/realms/placeframe-dev"
OLD = "https://old-host.test/auth/realms/placeframe-dev"
AUDIENCE = "placeframe-api"
KID = "issuer-test-key"
_ENV = {
    "PUBLIC_URL": "https://placeframe.test",
    "AUTH_AUDIENCE": AUDIENCE,
    "AUTH_ISSUER_URL": NEW,
    "AUTH_URL": f"{NEW}/protocol/openid-connect/auth",
    "AUTH_TOKEN_URL": f"{NEW}/protocol/openid-connect/token",
    "AUTH_CERTS_URL": f"{NEW}/protocol/openid-connect/certs",
    "POSTGRES_HOST": "db.test",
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
}
PRIVATE_KEY = rsa.generate_private_key(public_exponent=65537, key_size=2048)
JWKS = {"keys": [{**json.loads(RSAAlgorithm.to_jwk(PRIVATE_KEY.public_key())), "kid": KID, "use": "sig"}]}


def _settings(extra: str):
    settings_module = importlib.import_module("src.settings")
    env = _ENV | {"AUTH_EXTRA_ISSUER_URLS": extra}
    old = {k: os.environ.get(k) for k in env}
    os.environ.update(env)
    try:
        return settings_module.Settings.model_validate({})
    finally:
        for k, v in old.items():
            if v is None:
                os.environ.pop(k, None)
            else:
                os.environ[k] = v


def test_accepted_issuers_default_is_the_one_issuer():
    assert _settings("").accepted_issuers() == [NEW]


def test_accepted_issuers_list_trims_and_drops_duplicates():
    s = _settings(f" {OLD}/ , {NEW},,")
    assert s.accepted_issuers() == [NEW, OLD]


class _Connection:
    def __init__(self, token: str):
        self.headers = {"authorization": f"Bearer {token}"}


def _token(iss: str, **claims: Any) -> str:
    now = int(time.time())
    payload = {"sub": "user-1", "iss": iss, "aud": AUDIENCE, "iat": now, "exp": now + 600} | claims
    return jwt.encode(payload, PRIVATE_KEY, algorithm="RS256", headers={"kid": KID})


@pytest.fixture
def middleware(monkeypatch: pytest.MonkeyPatch):
    for k, v in _ENV.items():
        monkeypatch.setenv(k, v)
    settings_module = importlib.import_module("src.settings")
    settings_module.get_settings.cache_clear()
    auth = importlib.import_module("src.auth")
    real = httpx.AsyncClient

    def client(*args: Any, **kwargs: Any) -> httpx.AsyncClient:
        return real(*args, transport=httpx.MockTransport(lambda _r: httpx.Response(200, json=JWKS)), **kwargs)

    monkeypatch.setattr(auth, "AsyncClient", client)
    monkeypatch.setattr(auth, "ISSUERS", _settings(OLD).accepted_issuers())

    async def app(scope: Any, receive: Any, send: Any) -> None:  # pragma: no cover - never called
        return None

    return auth.AuthMiddleware(app, exclude=["^/__no_route__$"])


def _authenticate(middleware: Any, token: str):
    return asyncio.run(middleware.authenticate_request(_Connection(token)))


def test_new_and_old_issuer_both_pass(middleware: Any):
    assert _authenticate(middleware, _token(NEW)).user == "user-1"
    assert _authenticate(middleware, _token(OLD)).auth["iss"] == OLD


def test_other_issuer_fails(middleware: Any):
    with pytest.raises(NotAuthorizedException, match="Invalid token"):
        _authenticate(middleware, _token("https://evil.test/auth/realms/placeframe-dev"))


def test_issuer_prefix_or_substring_fails(middleware: Any):
    # PyJWT 2.10.0 compared a string issuer with "in"; a list must still be an exact match.
    for iss in ("https://placeframe.test/auth/realms/placeframe", f"{NEW}x", "placeframe.test"):
        with pytest.raises(NotAuthorizedException):
            _authenticate(middleware, _token(iss))


def test_audience_still_checked_for_old_issuer(middleware: Any):
    with pytest.raises(NotAuthorizedException):
        _authenticate(middleware, _token(OLD, aud="other-client"))


# Accepted audiences (AUTH_EXTRA_AUDIENCES) and the dev site's admin check (PF_SITE=dev, #682).
def _settings_env(**env: str):
    settings_module = importlib.import_module("src.settings")
    full = _ENV | env
    old = {k: os.environ.get(k) for k in full}
    os.environ.update(full)
    try:
        return settings_module.Settings.model_validate({})
    finally:
        for k, v in old.items():
            if v is None:
                os.environ.pop(k, None)
            else:
                os.environ[k] = v


def test_accepted_audiences_default_is_the_one_audience():
    assert _settings_env(AUTH_EXTRA_AUDIENCES="").accepted_audiences() == [AUDIENCE]


def test_accepted_audiences_list():
    s = _settings_env(AUTH_EXTRA_AUDIENCES=" placeframe-api-dev ,placeframe-api,,")
    assert s.accepted_audiences() == [AUDIENCE, "placeframe-api-dev"]


def test_site_default_prod_and_bad_value_refused():
    assert not _settings_env().is_dev_site()
    assert _settings_env(PF_SITE="dev").is_dev_site()
    with pytest.raises(ValueError, match="PF_SITE"):
        _settings_env(PF_SITE="staging")


def test_other_audience_fails_without_extra(middleware: Any):
    with pytest.raises(NotAuthorizedException):
        _authenticate(middleware, _token(NEW, aud="placeframe-api-dev"))


def test_extra_audience_passes(middleware: Any, monkeypatch: pytest.MonkeyPatch):
    auth = importlib.import_module("src.auth")
    monkeypatch.setattr(auth, "AUDIENCES", [AUDIENCE, "placeframe-api-dev"])
    assert _authenticate(middleware, _token(NEW, aud="placeframe-api-dev")).user == "user-1"
    assert _authenticate(middleware, _token(NEW, aud=["account", "placeframe-api-dev"])).user == "user-1"
    with pytest.raises(NotAuthorizedException):
        _authenticate(middleware, _token(NEW, aud="other-client"))


def test_prod_site_needs_no_admin_role(middleware: Any):
    assert _authenticate(middleware, _token(NEW, realm_access={"roles": ["user"]})).user == "user-1"


def test_dev_site_admins_and_agents_only(middleware: Any, monkeypatch: pytest.MonkeyPatch):
    from litestar.exceptions import PermissionDeniedException

    auth = importlib.import_module("src.auth")
    monkeypatch.setattr(auth, "settings", _settings_env(PF_SITE="dev"))
    admin = _token(NEW, realm_access={"roles": ["placeframe-admin", "user"]}, azp="placeframe-web-dev")
    assert _authenticate(middleware, admin).user == "user-1"
    assert _authenticate(middleware, _token(NEW, azp="placeframe-agents")).user == "user-1"
    for token in (
        _token(NEW, realm_access={"roles": ["user"]}, azp="placeframe-web-dev"),
        _token(NEW),
        _token(NEW, azp="placeframe-web", realm_access={"roles": ["placeframe-developer"]}),
    ):
        with pytest.raises(PermissionDeniedException, match="admins only"):
            _authenticate(middleware, token)


def test_dev_site_refuses_device_tokens(middleware: Any, monkeypatch: pytest.MonkeyPatch):
    from litestar.exceptions import PermissionDeniedException

    auth = importlib.import_module("src.auth")
    monkeypatch.setattr(auth, "settings", _settings_env(PF_SITE="dev"))

    def always(_t: str) -> bool:
        return True

    monkeypatch.setattr(auth, "is_device_token", always)
    with pytest.raises(PermissionDeniedException, match="device"):
        _authenticate(middleware, _token(NEW))
