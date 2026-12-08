from __future__ import annotations

from asyncio import Lock, Task, create_task
from logging import getLogger
from time import time
from typing import Any

from httpx import AsyncClient
from jwt import PyJWK, decode, get_unverified_header
from jwt.exceptions import ExpiredSignatureError, InvalidTokenError
from litestar.connection import ASGIConnection
from litestar.exceptions import NotAuthorizedException, PermissionDeniedException
from litestar.middleware import AbstractAuthenticationMiddleware, AuthenticationResult
from litestar.types import ASGIApp, Receive, Scope, Send
from pydantic import BaseModel, ConfigDict

from .device_auth import authenticate_device, is_device_token, release_device_slot
from .settings import get_settings

settings = get_settings()
logger = getLogger(__name__)

ALGORITHM = "RS256"
# The accepted token issuers (AUTH_ISSUER_URL and AUTH_EXTRA_ISSUER_URLS): PyJWT accepts the token if its "iss" is one
# of them.
ISSUERS = settings.accepted_issuers()
# The accepted audiences of user tokens (AUTH_AUDIENCE and AUTH_EXTRA_AUDIENCES): one of them must be in "aud".
AUDIENCES = settings.accepted_audiences()


def dev_site_check(claims: dict[str, Any]) -> None:
    """The dev site (#682, PF_SITE=dev) is for admins only: the realm role DEV_ADMIN_ROLE, or a token of a client in
    DEV_SERVICE_CLIENTS (the agents). Cloudflare Access is in front of the dev host; this is the second guard. Nothing
    on prod."""
    if not settings.is_dev_site():
        return
    realm_access: dict[str, Any] = claims.get("realm_access") or {}
    roles: list[str] = realm_access.get("roles") or []
    clients = {c.strip() for c in settings.dev_service_clients.split(",") if c.strip()}
    if settings.dev_admin_role in roles or claims.get("azp") in clients:
        return
    raise PermissionDeniedException("dev site: admins only")


class JsonWebKey(BaseModel):
    model_config = ConfigDict(extra="allow")
    kid: str
    kty: str
    use: str | None = None


class JsonWebKeySet(BaseModel):
    keys: list[JsonWebKey]


class AuthMiddleware(AbstractAuthenticationMiddleware):
    def __init__(self, app: ASGIApp, exclude: list[str]) -> None:
        super().__init__(app, exclude)

        self._time_to_live = 600
        self._failure_cooldown = 5
        self._expires_at = 0.0
        self._next_retry_at = 0.0
        self._leeway = 60
        self._refresh_lock = Lock()
        self._keys: dict[str, Any] = {}
        self._background_refresh: Task[None] | None = None

    # A device token's request holds its device's localization slot until the answer is sent (device_auth.py).
    async def __call__(self, scope: Scope, receive: Receive, send: Send) -> None:
        try:
            await super().__call__(scope, receive, send)
        finally:
            release_device_slot(scope)

    async def authenticate_request(self, connection: ASGIConnection[Any, Any, Any, Any]) -> AuthenticationResult:
        authorization = connection.headers.get("authorization")
        if not authorization or not authorization.lower().startswith("bearer "):
            raise NotAuthorizedException("Missing bearer token")

        token = authorization.split(" ", 1)[1].strip()

        # A device token (issuer <public_url>/devices) is signed by this API, not by Keycloak.
        if is_device_token(token):
            if settings.is_dev_site():
                raise PermissionDeniedException("dev site: admins only (no device tokens)")
            return await authenticate_device(connection, token)

        try:
            header = get_unverified_header(token)
        except Exception as exception:
            raise NotAuthorizedException(f"Malformed header: {exception}")

        kid = header.get("kid")
        if not isinstance(kid, str):
            raise NotAuthorizedException("Missing key id")

        if header.get("alg") != ALGORITHM:
            raise NotAuthorizedException(f"Unsupported algorithm: {header.get('alg')}")

        public_key = self._keys.get(kid)
        if public_key is None:
            # Nothing cached for this kid — block until we have one.
            await self._refresh()
            public_key = self._keys.get(kid)
            if public_key is None:
                raise NotAuthorizedException("Unknown key id")
        elif time() >= self._expires_at and time() >= self._next_retry_at and self._background_refresh is None:
            # Cached key has aged past the TTL — kick off a refresh and use the cached one for now.
            self._background_refresh = create_task(self._refresh_in_background())

        try:
            claims: dict[str, Any] = decode(
                token,
                public_key,
                algorithms=[ALGORITHM],
                audience=AUDIENCES,
                issuer=ISSUERS,
                leeway=self._leeway,
                options={"require": ["exp", "iat", "sub"]},
            )

        except ExpiredSignatureError as exception:
            raise NotAuthorizedException(f"Token expired: {exception}")

        except InvalidTokenError as exception:
            raise NotAuthorizedException(f"Invalid token: {exception}")

        dev_site_check(claims)
        return AuthenticationResult(user=claims["sub"], auth=claims)

    async def _refresh_in_background(self) -> None:
        try:
            await self._refresh()
        except Exception as exception:
            logger.warning("Background JWKS refresh failed: %s: %s", type(exception).__name__, exception)
        finally:
            self._background_refresh = None

    async def _refresh(self) -> None:
        if time() < self._next_retry_at:
            raise NotAuthorizedException("JWKS unavailable (cooldown after recent failure)")

        async with self._refresh_lock:
            # Cooldown checked twice: pre-lock fast-fails new arrivals, in-lock
            # fast-fails waiters queued before the failure. Otherwise N concurrent
            # cold-cache requests serialize through N×timeout sequential fetches.
            if time() < self._next_retry_at:
                raise NotAuthorizedException("JWKS unavailable (cooldown after recent failure)")
            if time() < self._expires_at:
                return
            try:
                async with AsyncClient() as client:
                    response = await client.get(str(settings.auth_certs_url), timeout=2)
                    response.raise_for_status()
                    json_web_key_set = JsonWebKeySet.model_validate(response.json())
            except Exception as exception:
                self._next_retry_at = time() + self._failure_cooldown
                raise NotAuthorizedException(f"JWKS fetch failed: {type(exception).__name__}: {exception}")

            # Skip encryption keys; we only need signing keys.
            self._keys = {
                key.kid: PyJWK.from_dict(key.model_dump()).key for key in json_web_key_set.keys if key.use != "enc"
            }
            self._expires_at = time() + self._time_to_live
            logger.info("JWKS refreshed: %d keys cached", len(self._keys))
