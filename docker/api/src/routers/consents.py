from __future__ import annotations

from datetime import date, datetime
from typing import Any, Literal
from uuid import UUID

from datamodels.public_tables import ConsentRecord
from litestar import Request, Response, Router, get, post
from litestar.di import Provide
from litestar.status_codes import HTTP_200_OK, HTTP_201_CREATED, HTTP_400_BAD_REQUEST, HTTP_403_FORBIDDEN
from pydantic import AwareDatetime, BaseModel, Field
from sqlalchemy import select
from sqlalchemy.dialects.postgresql import insert
from sqlalchemy.ext.asyncio import AsyncSession

from ..database import get_session
from ..errors import api_error, is_device

ConsentKind = Literal[
    "terms",
    "navigation_safety",
    "navigation_safety_always",
    "navigation_safety_always_off",
    "upload",
    "upload_always",
    "upload_always_off",
    "cloud_voice_notice",
    "insta360_sdk",
    "insta360_sdk_off",
]
MAX_LIST = 500


# The app gives each record its own id (id): a record sent again after a lost answer is kept one time.
class ConsentCreate(BaseModel):
    id: UUID
    kind: ConsentKind
    terms_version: str = Field(min_length=1, max_length=40)
    text_version: str = Field(min_length=1, max_length=40)
    accepted_at: AwareDatetime
    local_day: date
    app_version: str = Field("", max_length=80)
    source: Literal["app", "web"] = "app"
    age_confirmed: bool | None = None
    contribute: bool | None = None
    wifi_only: bool | None = None


class ConsentRead(BaseModel):
    id: UUID
    kind: str
    terms_version: str
    text_version: str
    accepted_at: datetime
    local_day: date
    app_version: str
    source: str
    age_confirmed: bool | None
    contribute: bool | None
    wifi_only: bool | None
    recorded_at: datetime


@post("", status_code=HTTP_201_CREATED)
async def create_consent(
    request: Request[Any, Any, Any], session: AsyncSession, data: ConsentCreate
) -> Response[ConsentRead]:
    user_id = _user_only(request)
    if data.kind == "terms" and data.age_confirmed is not True:
        raise api_error(HTTP_400_BAD_REQUEST, "consent_age", "A Terms acceptance needs age_confirmed true")
    row = await session.scalar(
        insert(ConsentRecord)
        .values(
            user_id=user_id,
            client_record_id=data.id,
            kind=data.kind,
            terms_version=data.terms_version,
            text_version=data.text_version,
            accepted_at=data.accepted_at,
            local_day=data.local_day,
            app_version=data.app_version,
            source=data.source,
            age_confirmed=data.age_confirmed,
            contribute=data.contribute,
            wifi_only=data.wifi_only,
        )
        .on_conflict_do_nothing(constraint="consent_records_client_key")
        .returning(ConsentRecord)
    )
    if row is not None:
        return Response(_read(row), status_code=HTTP_201_CREATED)
    existing = await session.scalar(
        select(ConsentRecord).where(ConsentRecord.user_id == user_id, ConsentRecord.client_record_id == data.id)
    )
    assert existing is not None
    return Response(_read(existing), status_code=HTTP_200_OK)


# The user's own records, newest first: the app and the upload page read the state of another device from it.
@get("")
async def get_consents(
    request: Request[Any, Any, Any], session: AsyncSession, kind: ConsentKind | None = None, limit: int = 100
) -> list[ConsentRead]:
    user_id = _user_only(request)
    query = select(ConsentRecord).where(ConsentRecord.user_id == user_id)
    if kind is not None:
        query = query.where(ConsentRecord.kind == kind)
    query = query.order_by(ConsentRecord.accepted_at.desc(), ConsentRecord.recorded_at.desc())
    rows = (await session.scalars(query.limit(max(1, min(limit, MAX_LIST))))).all()
    return [_read(r) for r in rows]


router = Router(
    "/consents",
    tags=["Consents"],
    dependencies={"session": Provide(get_session)},
    route_handlers=[create_consent, get_consents],
)


def _user_only(request: Request[Any, Any, Any]) -> UUID:
    if is_device(request.auth):
        raise api_error(HTTP_403_FORBIDDEN, "device_scope", "A device token cannot call this endpoint")
    return UUID(request.auth["sub"])


def _read(row: ConsentRecord) -> ConsentRead:
    return ConsentRead(
        id=row.client_record_id,
        kind=row.kind,
        terms_version=row.terms_version,
        text_version=row.text_version,
        accepted_at=row.accepted_at,
        local_day=row.local_day,
        app_version=row.app_version,
        source=row.source,
        age_confirmed=row.age_confirmed,
        contribute=row.contribute,
        wifi_only=row.wifi_only,
        recorded_at=row.recorded_at,
    )
