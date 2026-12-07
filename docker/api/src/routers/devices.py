from __future__ import annotations

from datetime import UTC, datetime, timedelta
from html import escape
from typing import Annotated, Any
from uuid import UUID

from datamodels.public_tables import Device, DevicePairing
from litestar import MediaType, Request, Response, Router, delete, get, patch, post
from litestar.di import Provide
from litestar.enums import RequestEncodingType
from litestar.exceptions import HTTPException
from litestar.params import Body
from litestar.status_codes import (
    HTTP_200_OK,
    HTTP_201_CREATED,
    HTTP_400_BAD_REQUEST,
    HTTP_401_UNAUTHORIZED,
    HTTP_403_FORBIDDEN,
    HTTP_404_NOT_FOUND,
    HTTP_409_CONFLICT,
    HTTP_410_GONE,
)
from pydantic import BaseModel, Field
from sqlalchemy import select, text, update
from sqlalchemy.exc import IntegrityError
from sqlalchemy.ext.asyncio import AsyncSession

from .. import device_auth as da
from ..database import auth_session, get_session
from ..errors import api_error, is_device
from ..settings import get_settings
from .localization_maps import fetch_localization_maps

settings = get_settings()

# Pairing (client API sections 2.3, 3.5): the app (a user token) makes a pairing code and shows it as a QR code; the
# device reads it and redeems it at POST /devices/pair (no token) for its own credential. There is no approval step:
# the scan is the user's consent, and the app's Undo removes the device (DELETE /devices/{id}) at once.
pairings_per_user = da.Window(10, 3600)
redeems_per_ip = da.Window(10, 60)
# All addresses together: a client can send a forged forwarding header, so this bounds the tries of the whole internet.
redeems_all = da.Window(120, 60)
tokens_per_device = da.Window(10, 60)
tokens_per_ip = da.Window(30, 60)


class PairingCreate(BaseModel):
    map_ids: list[UUID] = Field(default_factory=list[UUID], max_length=50)


class PairingCreated(BaseModel):
    id: UUID
    code: str
    qr_text: str
    expires_at: datetime
    expires_in: int


class DeviceRead(BaseModel):
    id: UUID
    name: str
    model: str | None
    hardware_id: str | None
    firmware: str | None
    created_at: datetime
    last_seen_at: datetime | None
    requests_today: int
    map_ids: list[UUID]
    camera_profile_id: UUID | None
    revoked_at: datetime | None


class PairingState(BaseModel):
    id: UUID
    state: str
    expires_at: datetime
    device: DeviceRead | None


class PairRequest(BaseModel):
    code: str = Field(max_length=32)
    name: str = Field(min_length=1, max_length=100)
    model: str | None = Field(None, max_length=100)
    hardware_id: str | None = Field(None, max_length=100)
    firmware: str | None = Field(None, max_length=100)


class Paired(BaseModel):
    device_id: UUID
    device_secret: str
    api_url: str
    token_url: str
    access_token: str
    token_type: str
    expires_in: int
    owner: str | None
    map_ids: list[UUID]


class TokenRequest(BaseModel):
    grant_type: str | None = None
    client_id: str | None = None
    client_secret: str | None = None


class DeviceToken(BaseModel):
    access_token: str
    token_type: str
    expires_in: int


class DeviceUpdate(BaseModel):
    name: str | None = Field(None, min_length=1, max_length=100)
    map_ids: list[UUID] | None = Field(None, max_length=50)


class DeviceSelf(BaseModel):
    device: DeviceRead
    owner: str | None
    limits: dict[str, Any]


@post("/pairings", status_code=HTTP_201_CREATED)
async def create_pairing(request: Request[Any, Any, Any], session: AsyncSession, data: PairingCreate) -> PairingCreated:
    user_id = _user_only(request)
    pairings_per_user.check(user_id)
    da.token_keys().sign({})  # 503 devices_off before a code is shown when this server has no device token key
    if data.map_ids and len(await fetch_localization_maps(session, data.map_ids)) != len(set(data.map_ids)):
        raise api_error(HTTP_404_NOT_FOUND, "map_not_found", "A map id is not one of your maps")
    await session.execute(text("SELECT expire_device_pairings()"))
    await session.execute(
        update(DevicePairing)
        .where(DevicePairing.user_id == user_id, DevicePairing.state == "waiting")
        .values(state="cancelled")
    )
    expires_at = datetime.now(UTC) + timedelta(seconds=da.PAIRING_TTL_S)
    for _ in range(8):  # the 2-character selector of a new code may be in use by another open pairing
        code = da.new_code()
        try:
            async with session.begin_nested():
                row = DevicePairing(
                    user_id=user_id,
                    expires_at=expires_at,
                    code_selector=da.code_selector(code),
                    code_hash=da.secret_hash(code),
                    map_ids=list(dict.fromkeys(data.map_ids)),
                )
                session.add(row)
                await session.flush()
        except IntegrityError:
            continue
        return PairingCreated(
            id=row.id, code=code, qr_text=da.qr_text(code), expires_at=expires_at, expires_in=da.PAIRING_TTL_S
        )
    raise api_error(HTTP_409_CONFLICT, "pairing_busy", "Too many open pairings; try again in a minute")


@get("/pairings/{id:uuid}")
async def get_pairing(request: Request[Any, Any, Any], session: AsyncSession, id: UUID) -> PairingState:
    row = await _pairing(session, _user_only(request), id)
    state = "expired" if row.state == "waiting" and row.expires_at <= datetime.now(UTC) else row.state
    device = await session.get(Device, row.device_id) if row.device_id else None
    return PairingState(id=row.id, state=state, expires_at=row.expires_at, device=_read(device) if device else None)


@delete("/pairings/{id:uuid}")
async def cancel_pairing(request: Request[Any, Any, Any], session: AsyncSession, id: UUID) -> None:
    row = await _pairing(session, _user_only(request), id)
    if row.state == "waiting":
        row.state = "cancelled"


# The page that a phone camera opens when it reads the QR code (GET /pair/<code>, at the root of the API). It does not
# use the code.
@get("/pair/{code:str}", media_type=MediaType.HTML, include_in_schema=False)
async def pair_help(code: str) -> str:
    return (
        "<!doctype html><html lang=en><head><meta charset=utf-8>"
        '<meta name=viewport content="width=device-width,initial-scale=1"><title>Placeframe device pairing</title>'
        "</head><body><h1>Placeframe device pairing</h1><p>This code is for a Placeframe device. Hold it in front "
        f"of the device camera.</p><p>Code: {escape(code[:16])}</p></body></html>"
    )


@post("/pair", status_code=HTTP_201_CREATED)
async def redeem_pairing(request: Request[Any, Any, Any], data: PairRequest) -> Paired:
    redeems_per_ip.check(_ip(request))
    redeems_all.check("all")
    code = da.normalize_code(data.code)
    if code is None:
        raise _pairing_invalid()
    secret = da.new_secret()
    result: Any = None
    async with auth_session() as session, session.begin():
        found = (
            await session.execute(text("SELECT * FROM auth.device_pairing_open(:s)"), {"s": da.code_selector(code)})
        ).first()
        if found is None:
            raise _pairing_invalid()
        if not da.hash_matches(found[1], code):
            await session.execute(text("SELECT auth.device_pairing_failed(:id)"), {"id": found[0]})
            # The failed try is kept (the transaction commits): 5 of them end the pairing.
            return_error = _pairing_invalid()
        else:
            return_error = None
            result = (
                await session.execute(
                    text(
                        "SELECT * FROM auth.device_pairing_redeem(:id, :hash, :name, :model, :hw, :fw, :secret, :ip, :max)"
                    ),
                    {
                        "id": found[0],
                        "hash": found[1],  # the stored form (SHA-384, or SHA-256 before #587): checked above
                        "name": data.name,
                        "model": data.model,
                        "hw": data.hardware_id,
                        "fw": data.firmware,
                        "secret": da.secret_hash(secret),
                        "ip": _ip(request),
                        "max": da.MAX_DEVICES_PER_USER,
                    },
                )
            ).one()
    if return_error is not None or result is None:
        raise return_error or _pairing_invalid()
    outcome, device_id, user_id, tenant_id, map_ids = result
    if outcome == "device_limit":
        raise api_error(
            HTTP_409_CONFLICT, "device_limit", f"The user has {da.MAX_DEVICES_PER_USER} devices; remove one first"
        )
    if outcome != "paired":
        raise _pairing_invalid()
    owner = await _owner(user_id)
    api_url = str(settings.public_url).rstrip("/")
    return Paired(
        device_id=device_id,
        device_secret=secret,
        api_url=api_url,
        token_url=f"{api_url}/devices/token",
        access_token=da.issue_token(device_id, user_id, tenant_id),
        token_type="Bearer",
        expires_in=da.TOKEN_TTL_S,
        owner=owner,
        map_ids=list(map_ids or []),
    )


# OAuth 2.0 client credentials (RFC 6749 section 4.4): client_id is the device id, client_secret the device secret.
@post("/token", status_code=HTTP_200_OK)
async def device_token(
    request: Request[Any, Any, Any], data: Annotated[TokenRequest, Body(media_type=RequestEncodingType.URL_ENCODED)]
) -> Response[Any]:
    tokens_per_ip.check(_ip(request))
    if data.grant_type != "client_credentials":
        return _oauth_error(HTTP_400_BAD_REQUEST, "unsupported_grant_type")
    try:
        device_id = UUID(data.client_id or "")
    except ValueError:
        return _oauth_error(HTTP_401_UNAUTHORIZED, "invalid_client")
    tokens_per_device.check(device_id)
    state = await da.device_state(device_id)
    if (
        state is None
        or state.revoked_at is not None
        or not da.hash_matches(state.secret_hash, data.client_secret or "")
    ):
        return _oauth_error(HTTP_401_UNAUTHORIZED, "invalid_client")
    if state.last_used < datetime.now(UTC) - timedelta(days=da.UNUSED_DAYS):
        await _revoke(device_id)
        return _oauth_error(HTTP_401_UNAUTHORIZED, "invalid_client")
    owner = await da.keycloak_users.user(str(state.user_id))
    if owner is not None and not owner[0]:  # the owner is disabled (or removed) in Keycloak
        return _oauth_error(HTTP_401_UNAUTHORIZED, "invalid_client")
    await da.mark_seen(device_id, _ip(request))
    token = da.issue_token(device_id, state.user_id, state.tenant_id)
    return Response(
        DeviceToken(access_token=token, token_type="Bearer", expires_in=da.TOKEN_TTL_S),
        headers={"Cache-Control": "no-store"},
    )


@get("")
async def get_devices(request: Request[Any, Any, Any], session: AsyncSession) -> list[DeviceRead]:
    user_id = _user_only(request)
    rows = (await session.scalars(select(Device).where(Device.user_id == user_id).order_by(Device.created_at))).all()
    return [_read(r) for r in rows]


@get("/self")
async def get_device_self(request: Request[Any, Any, Any], session: AsyncSession) -> DeviceSelf:
    row = await _device(session, None, _device_only(request))
    return DeviceSelf(
        device=_read(row),
        owner=await _owner(row.user_id),
        limits={
            "requests_per_second": da.DeviceLimits.RATE,
            "burst": da.DeviceLimits.BURST,
            "requests_per_day": da.DeviceLimits.DAILY,
            "max_image_bytes": 512 * 1024,
            "token_lifetime_s": da.TOKEN_TTL_S,
        },
    )


@delete("/self")
async def delete_device_self(request: Request[Any, Any, Any]) -> None:
    await _revoke(_device_only(request))


@patch("/{id:uuid}")
async def update_device(
    request: Request[Any, Any, Any], session: AsyncSession, id: UUID, data: DeviceUpdate
) -> DeviceRead:
    row = await _device(session, _user_only(request), id)
    if data.map_ids is not None:
        if data.map_ids and len(await fetch_localization_maps(session, data.map_ids)) != len(set(data.map_ids)):
            raise api_error(HTTP_404_NOT_FOUND, "map_not_found", "A map id is not one of your maps")
        row.map_ids = list(dict.fromkeys(data.map_ids))
    if data.name is not None:
        row.name = data.name
    await session.flush()
    return _read(row)


# Removes (revokes) the device. Its next request is refused: the API checks the device on every request.
@delete("/{id:uuid}")
async def delete_device(request: Request[Any, Any, Any], session: AsyncSession, id: UUID) -> None:
    row = await _device(session, _user_only(request), id)
    if row.revoked_at is None:
        row.revoked_at = datetime.now(UTC)


router = Router(
    "/devices",
    tags=["Devices"],
    dependencies={"session": Provide(get_session)},
    route_handlers=[
        create_pairing,
        get_pairing,
        cancel_pairing,
        redeem_pairing,
        device_token,
        get_devices,
        get_device_self,
        delete_device_self,
        update_device,
        delete_device,
    ],
)


def _user_only(request: Request[Any, Any, Any]) -> UUID:
    if is_device(request.auth):
        raise api_error(HTTP_403_FORBIDDEN, "device_scope", "A device token cannot call this endpoint")
    return UUID(request.auth["sub"])


def _device_only(request: Request[Any, Any, Any]) -> UUID:
    if not is_device(request.auth):
        raise api_error(HTTP_403_FORBIDDEN, "device_only", "Only a device token can call this endpoint")
    return UUID(request.auth["device_id"])


def _ip(request: Request[Any, Any, Any]) -> str | None:
    return da.client_ip(request.headers, request.client.host if request.client else None)


def _pairing_invalid() -> HTTPException:
    return api_error(HTTP_410_GONE, "pairing_code_invalid", "The pairing code is wrong, expired or used")


async def _pairing(session: AsyncSession, user_id: UUID, id: UUID) -> DevicePairing:
    row = await session.get(DevicePairing, id)
    if row is None or row.user_id != user_id:
        raise api_error(HTTP_404_NOT_FOUND, "pairing_not_found", f"No pairing with id {id}")
    return row


async def _device(session: AsyncSession, user_id: UUID | None, id: UUID) -> Device:
    row = await session.get(Device, id)
    if row is None or (user_id is not None and row.user_id != user_id):
        raise api_error(HTTP_404_NOT_FOUND, "device_not_found", f"No device with id {id}")
    return row


# The owner's email or user name for the device, when Keycloak can tell (the answer does not fail without it).
async def _owner(user_id: UUID) -> str | None:
    try:
        found = await da.keycloak_users.user(str(user_id))
    except HTTPException:
        return None
    return found[1] if found else None


async def _revoke(device_id: UUID) -> None:
    async with auth_session() as session, session.begin():
        await session.execute(text("SELECT auth.device_revoke(:id)"), {"id": device_id})


def _oauth_error(status: int, error: str) -> Response[Any]:
    return Response(
        {"error": error, "detail": error.replace("_", " "), "extra": {"code": error}},
        status_code=status,
        headers={"Cache-Control": "no-store"},
    )


def _read(row: Device) -> DeviceRead:
    return DeviceRead(
        id=row.id,
        name=row.name,
        model=row.model,
        hardware_id=row.hardware_id,
        firmware=row.firmware,
        created_at=row.created_at,
        last_seen_at=row.last_seen_at,
        requests_today=da.limits.requests_today(row.id),
        map_ids=list(row.map_ids),
        camera_profile_id=row.camera_profile_id,
        revoked_at=row.revoked_at,
    )
