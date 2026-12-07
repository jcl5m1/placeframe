from __future__ import annotations

import hashlib
import hmac
import re
import secrets
import time
from collections import OrderedDict, deque
from dataclasses import dataclass, field
from datetime import UTC, datetime, timedelta
from logging import getLogger
from math import ceil
from typing import Any, cast
from uuid import UUID

import httpx
import jwt
from litestar.connection import ASGIConnection
from litestar.datastructures import Headers
from litestar.exceptions import HTTPException
from litestar.middleware import AuthenticationResult
from litestar.status_codes import (
    HTTP_401_UNAUTHORIZED,
    HTTP_403_FORBIDDEN,
    HTTP_429_TOO_MANY_REQUESTS,
    HTTP_503_SERVICE_UNAVAILABLE,
)
from sqlalchemy import text

from .database import auth_session
from .errors import DEVICE_AZP, api_error
from .settings import get_settings

# Device credentials and tokens. A paired device has a device id and a secret (only its SHA-384 is stored); with them
# it gets access tokens (POST /devices/token) that this API signs (HS512, DEVICE_TOKEN_SECRET) and that act as the
# device's owner: sub is the owner's Keycloak id and placeframe_tenant the owner's tenant, so row-level security works
# as for the owner. Each request with a device token checks the device row (a removed device is refused at once), the
# route allow-list and the per-device limits. The limits are kept in memory: the API runs as one process.

settings = get_settings()
logger = getLogger(__name__)

TOKEN_TTL_S = 900
SCOPE = "localize"
PAIRING_TTL_S = 300
CODE_ALPHABET = "0123456789ABCDEFGHJKMNPQRSTVWXYZ"  # Crockford base 32: no I, L, O, U
CODE_LENGTH, SELECTOR_LENGTH = 8, 2
MAX_DEVICES_PER_USER = 10
UNUSED_DAYS = 180
SEEN_INTERVAL_S = 60
KEYCLOAK_CACHE_S = 600

# The endpoints a device token can call (client API section 2.3); any other gives 403 device_scope.
_UUID = r"[0-9a-fA-F-]{36}"
ALLOWED_ROUTES = [
    (method, re.compile(pattern))
    for method, pattern in [
        ("POST", r"^/localize/?$"),
        ("POST", r"^/localize/track/?$"),
        ("GET", r"^/localize/version/?$"),
        ("GET", r"^/localization-maps/?$"),
        ("GET", rf"^/localization-maps/{_UUID}/?$"),
        ("GET", r"^/map-groups/?$"),
        ("GET", r"^/map-groups/[^/]+/?$"),
        ("GET", r"^/map-groups/[^/]+/cells/near/?$"),
        ("GET", r"^/camera-profiles/?$"),
        ("GET", rf"^/camera-profiles/{_UUID}/?$"),
        ("POST", r"^/camera-profiles/?$"),
        ("GET", r"^/devices/self/?$"),
        ("DELETE", r"^/devices/self/?$"),
    ]
]
# The localization requests: one at a time for each device.
ONE_AT_A_TIME = re.compile(r"^/localize(/track)?/?$")
BUSY_SCOPE_KEY = "placeframe_device_busy"


def device_issuer() -> str:
    return f"{str(settings.public_url).rstrip('/')}/devices"


def is_device_token(token: str) -> bool:
    try:
        claims = jwt.decode(token, options={"verify_signature": False})
    except jwt.InvalidTokenError:
        return False
    return isinstance(claims, dict) and cast(dict[str, Any], claims).get("iss") == device_issuer()


@dataclass(frozen=True)
class DeviceState:
    device_id: UUID
    secret_hash: str
    user_id: UUID
    tenant_id: UUID
    revoked_at: datetime | None
    last_used: datetime
    map_ids: list[UUID]
    camera_profile_id: UUID | None
    name: str


# A device token of a request: verified, the device active, the route allowed and the limits kept.
async def authenticate_device(connection: ASGIConnection[Any, Any, Any, Any], token: str) -> AuthenticationResult:
    claims = token_keys().verify(token)
    device_id = UUID(claims["device_id"])
    state = await device_state(device_id)
    if state is None or state.revoked_at is not None or str(state.user_id) != claims["sub"]:
        raise api_error(HTTP_403_FORBIDDEN, "device_revoked", "This device was removed; pair it again")
    scope = cast(dict[str, Any], connection.scope)
    method, path = str(scope.get("method", "")), str(scope.get("path", ""))
    if not any(m == method and p.match(path) for m, p in ALLOWED_ROUTES):
        raise api_error(HTTP_403_FORBIDDEN, "device_scope", "A device token cannot call this endpoint")
    limits.admit(device_id, take_slot=method == "POST" and bool(ONE_AT_A_TIME.match(path)))
    if ONE_AT_A_TIME.match(path) and method == "POST":
        scope[BUSY_SCOPE_KEY] = device_id
    await mark_seen(device_id, client_ip(connection.headers, connection.client.host if connection.client else None))
    claims["device"] = {
        "id": str(device_id),
        "name": state.name,
        "map_ids": [str(m) for m in state.map_ids],
        "camera_profile_id": str(state.camera_profile_id) if state.camera_profile_id else None,
    }
    return AuthenticationResult(user=claims["sub"], auth=claims)


def release_device_slot(scope: Any) -> None:
    device_id = cast(dict[str, Any], scope).get(BUSY_SCOPE_KEY) if isinstance(scope, dict) else None
    if isinstance(device_id, UUID):
        limits.release(device_id)


async def device_state(device_id: UUID) -> DeviceState | None:
    async with auth_session() as session:
        row = (await session.execute(text("SELECT * FROM auth.device_state(:id)"), {"id": device_id})).first()
    if row is None:
        return None
    return DeviceState(device_id, row[0], row[1], row[2], row[3], row[4], list(row[5] or []), row[6], row[7])


_seen: dict[UUID, float] = {}


# last_seen_at and last_ip, at most once a minute for each device.
async def mark_seen(device_id: UUID, ip: str | None) -> None:
    now = time.monotonic()
    if now - _seen.get(device_id, -SEEN_INTERVAL_S) < SEEN_INTERVAL_S:
        return
    _seen[device_id] = now
    async with auth_session() as session, session.begin():
        await session.execute(text("SELECT auth.device_seen(:id, :ip)"), {"id": device_id, "ip": ip})


# The client address: the gateway's Cf-Connecting-IP or the first X-Forwarded-For address, else the peer.
def client_ip(headers: Headers, peer: str | None) -> str | None:
    if forwarded := headers.get("cf-connecting-ip"):
        return forwarded.strip()[:64]
    if forwarded := headers.get("x-forwarded-for"):
        return forwarded.split(",")[0].strip()[:64]
    return peer


def new_code() -> str:
    return "".join(secrets.choice(CODE_ALPHABET) for _ in range(CODE_LENGTH))


# A code as a person or a QR reader may give it: lower case, hyphens and spaces, O for 0 and I or L for 1.
def normalize_code(code: str) -> str | None:
    cleaned = code.strip().upper().replace("-", "").replace(" ", "").translate(str.maketrans("OIL", "011"))
    return cleaned if len(cleaned) == CODE_LENGTH and all(c in CODE_ALPHABET for c in cleaned) else None


def code_selector(code: str) -> str:
    return code[:SELECTOR_LENGTH]


# Hashes and token signatures use SHA-384/512, the hashes of NSA CNSA 2.0 (#587). Rows and tokens made before #587
# use SHA-256: they are still accepted (a stored hash of 64 hex characters; a token with alg HS256, 15 min at most)
# until LEGACY_SHA256_UNTIL, then refused. On 12-07 the production API had no active device and device tokens off.
SIGNING_ALG = "HS512"
LEGACY_SHA256_UNTIL = datetime(2027, 1, 7, tzinfo=UTC)


def legacy_sha256_ok(now: datetime | None = None) -> bool:
    """HS256 tokens and SHA-256 rows from before #587 are accepted until LEGACY_SHA256_UNTIL (the transition)."""
    return (now or datetime.now(UTC)) < LEGACY_SHA256_UNTIL


def accepted_algs() -> list[str]:
    return ["HS512", "HS256"] if legacy_sha256_ok() else ["HS512"]


def secret_hash(value: str) -> str:
    """SHA-384 hex (96 characters) of a device secret or a pairing code: the form that is stored."""
    return hashlib.sha384(value.encode()).hexdigest()


def hash_matches(stored: str, value: str) -> bool:
    """value hashes to stored: SHA-384, or SHA-256 for a hash of 64 hex characters (stored before #587; only until
    LEGACY_SHA256_UNTIL)."""
    if len(stored) == 64 and not legacy_sha256_ok():
        return False
    digest = hashlib.sha256 if len(stored) == 64 else hashlib.sha384
    return same_hash(stored, digest(value.encode()).hexdigest())


def same_hash(a: str, b: str) -> bool:
    return hmac.compare_digest(a.encode(), b.encode())


def new_secret() -> str:
    return secrets.token_urlsafe(32)  # 32 random bytes, 43 characters of base64url


def qr_text(code: str) -> str:
    return f"{str(settings.public_url).rstrip('/').upper()}/PAIR/{code}"


def issue_token(device_id: UUID, user_id: UUID, tenant_id: UUID) -> str:
    now = int(time.time())
    claims = {
        "iss": device_issuer(),
        "aud": settings.auth_audience,
        "sub": str(user_id),
        "azp": DEVICE_AZP,
        "device_id": str(device_id),
        "scope": SCOPE,
        "placeframe_tenant": str(tenant_id),
        "iat": now,
        "exp": now + TOKEN_TTL_S,
    }
    return token_keys().sign(claims)


@dataclass
class TokenKeys:
    keys: dict[str, bytes]
    signing_kid: str | None

    @classmethod
    def parse(cls, text: str | None) -> TokenKeys:
        keys: dict[str, bytes] = {}
        signing: str | None = None
        for part in (p.strip() for p in (text or "").replace("\n", ",").split(",")):
            if not part:
                continue
            kid, _, secret = part.partition(":") if ":" in part else ("1", "", part)
            if len(secret) < 32:
                raise ValueError(f"device token key {kid!r}: at least 32 characters")
            keys[kid] = secret.encode()
            signing = signing or kid
        return cls(keys, signing)

    def sign(self, claims: dict[str, Any]) -> str:
        if self.signing_kid is None:
            raise api_error(HTTP_503_SERVICE_UNAVAILABLE, "devices_off", "Device tokens are not set up on this server")
        return jwt.encode(claims, self.keys[self.signing_kid], algorithm=SIGNING_ALG, headers={"kid": self.signing_kid})

    def verify(self, token: str) -> dict[str, Any]:
        def refuse(why: str) -> HTTPException:
            return api_error(HTTP_401_UNAUTHORIZED, "token_invalid", f"Invalid device token: {why}")

        try:
            kid = jwt.get_unverified_header(token).get("kid")
        except jwt.InvalidTokenError as e:
            raise refuse("malformed") from e
        key = self.keys.get(kid) if isinstance(kid, str) else None
        if key is None:
            raise refuse("unknown key id")
        try:
            claims: dict[str, Any] = jwt.decode(
                token,
                key,
                algorithms=accepted_algs(),
                audience=settings.auth_audience,
                issuer=device_issuer(),
                options={"require": ["exp", "iat", "sub", "device_id"]},
            )
        except jwt.ExpiredSignatureError as e:
            raise refuse("expired") from e
        except jwt.InvalidTokenError as e:
            raise refuse(type(e).__name__) from e
        if claims.get("azp") != DEVICE_AZP or claims.get("scope") != SCOPE:
            raise refuse("not a device token")
        return claims


_keys: TokenKeys | None = None


def token_keys() -> TokenKeys:
    global _keys
    if _keys is None:
        text_value = settings.device_token_secret
        if text_value is None and settings.device_token_secret_file is not None:
            text_value = settings.device_token_secret_file.read_text()
        _keys = TokenKeys.parse(text_value)
        if _keys.signing_kid is None:
            logger.warning("No device token key (DEVICE_TOKEN_SECRET): device pairing and device tokens are off")
    return _keys


# Requests in a window of time for each key (a user, an IP address, a device).
@dataclass
class Window:
    limit: int
    seconds: float
    hits: OrderedDict[Any, deque[float]] = field(default_factory=OrderedDict[Any, deque[float]])

    def check(self, key: Any, code: str = "rate_limited") -> None:
        now = time.monotonic()
        hits = self.hits.pop(key, None) or deque[float]()
        while hits and hits[0] <= now - self.seconds:
            hits.popleft()
        if len(hits) >= self.limit:
            self.hits[key] = hits
            retry = max(1, ceil(hits[0] + self.seconds - now))
            raise too_many(code, f"At most {self.limit} requests in {self.seconds:.0f} s", retry)
        hits.append(now)
        self.hits[key] = hits
        while len(self.hits) > 10_000:
            self.hits.popitem(last=False)


def too_many(code: str, detail: str, retry_after: int) -> HTTPException:
    return api_error(HTTP_429_TOO_MANY_REQUESTS, code, detail, headers={"Retry-After": str(retry_after)})


# The per-device limits of the requests with a device token: a token bucket (2 a second, burst 4), one localization
# request at a time, and 50,000 requests a UTC day.
class DeviceLimits:
    RATE, BURST, DAILY = 2.0, 4.0, 50_000

    def __init__(self) -> None:
        self.buckets: dict[UUID, tuple[float, float]] = {}
        self.busy: set[UUID] = set()
        self.days: dict[UUID, tuple[str, int]] = {}

    def admit(self, device_id: UUID, take_slot: bool) -> None:
        now = time.monotonic()
        tokens, at = self.buckets.get(device_id, (self.BURST, now))
        tokens = min(self.BURST, tokens + (now - at) * self.RATE)
        if tokens < 1:
            self.buckets[device_id] = (tokens, now)
            raise too_many("rate_limited", "At most 2 requests a second (burst 4)", ceil((1 - tokens) / self.RATE))
        if take_slot and device_id in self.busy:
            raise too_many("busy", "A request of this device is still running", 1)
        day = datetime.now(UTC).strftime("%Y-%m-%d")
        today, count = self.days.get(device_id, (day, 0))
        count = count if today == day else 0
        if count >= self.DAILY:
            tomorrow = datetime.now(UTC).replace(hour=0, minute=0, second=0, microsecond=0) + timedelta(days=1)
            raise too_many(
                "rate_limited",
                f"At most {self.DAILY} requests a day",
                ceil((tomorrow - datetime.now(UTC)).total_seconds()),
            )
        self.buckets[device_id] = (tokens - 1, now)
        self.days[device_id] = (day, count + 1)
        if take_slot:
            self.busy.add(device_id)

    def release(self, device_id: UUID) -> None:
        self.busy.discard(device_id)

    def requests_today(self, device_id: UUID) -> int:
        day, count = self.days.get(device_id, ("", 0))
        return count if day == datetime.now(UTC).strftime("%Y-%m-%d") else 0


limits = DeviceLimits()


# Whether a Keycloak user is enabled, and its email or user name, from a read-only service account (realm-management
# view-users), kept for 10 minutes. None for the state when the check is off (no KEYCLOAK_USERS_CLIENT_FILE).
class KeycloakUsers:
    def __init__(self) -> None:
        self.cache: dict[str, tuple[float, bool, str | None]] = {}
        self.token: tuple[float, str] | None = None

    def configured(self) -> bool:
        return settings.keycloak_users_client_file is not None and settings.keycloak_users_client_file.exists()

    async def user(self, user_id: str) -> tuple[bool, str | None] | None:
        if not self.configured():
            return None
        if (hit := self.cache.get(user_id)) and time.monotonic() - hit[0] < KEYCLOAK_CACHE_S:
            return hit[1], hit[2]
        base, realm = _keycloak_base()
        try:
            async with httpx.AsyncClient(timeout=5) as client:
                response = await client.get(
                    f"{base}/admin/realms/{realm}/users/{user_id}",
                    headers={"Authorization": f"Bearer {await self._token(client, base, realm)}"},
                )
        except httpx.HTTPError as e:
            raise api_error(HTTP_503_SERVICE_UNAVAILABLE, "auth_unavailable", "Keycloak cannot be reached") from e
        if response.status_code == 404:
            enabled, name = False, None
        elif response.status_code == 200:
            body = response.json()
            enabled, name = bool(body.get("enabled")), body.get("email") or body.get("username")
        else:
            raise api_error(HTTP_503_SERVICE_UNAVAILABLE, "auth_unavailable", f"Keycloak: {response.status_code}")
        self.cache[user_id] = (time.monotonic(), enabled, name)
        return enabled, name

    async def _token(self, client: httpx.AsyncClient, base: str, realm: str) -> str:
        if self.token is not None and time.monotonic() < self.token[0]:
            return self.token[1]
        assert settings.keycloak_users_client_file is not None
        values = dict(
            line.split("=", 1)
            for line in settings.keycloak_users_client_file.read_text().splitlines()
            if "=" in line and not line.startswith("#")
        )
        response = await client.post(
            f"{base}/realms/{realm}/protocol/openid-connect/token",
            data={
                "grant_type": "client_credentials",
                "client_id": values.get("PLACEFRAME_CLIENT_ID", "").strip(),
                "client_secret": values.get("PLACEFRAME_CLIENT_SECRET", "").strip(),
            },
        )
        if response.status_code != 200:
            raise api_error(HTTP_503_SERVICE_UNAVAILABLE, "auth_unavailable", "Keycloak refused the service account")
        body = response.json()
        self.token = (time.monotonic() + max(30, int(body.get("expires_in", 60)) - 30), body["access_token"])
        return self.token[1]


keycloak_users = KeycloakUsers()


# The Keycloak server and realm, from AUTH_CERTS_URL (http://keycloak:8080/realms/<realm>/protocol/...).
def _keycloak_base() -> tuple[str, str]:
    certs = str(settings.auth_certs_url)
    base, _, rest = certs.partition("/realms/")
    return base, rest.split("/", 1)[0]
