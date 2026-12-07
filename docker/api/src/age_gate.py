from __future__ import annotations

from time import monotonic
from typing import Any, Literal, cast
from uuid import UUID

from datamodels.auth_tables import User, UserAgeSignal
from litestar.connection import ASGIConnection
from litestar.handlers.base import BaseRouteHandler
from litestar.status_codes import HTTP_403_FORBIDDEN
from sqlalchemy import select, text
from sqlalchemy.dialects.postgresql import insert

from .database import auth_session
from .errors import api_error

AgeCategory = Literal["adult", "minor", "unknown"]
PlatformSource = Literal["google_play_age_signals", "apple_declared_age_range"]

MINOR_DETAIL = (
    "This account belongs to a person under 18 (Google or Apple says so). Placeframe is only for adults: uploads and "
    "localization are not available."
)
WORKER_AZP = "placeframe-worker"
# The guard runs on every localization frame: a category is read from the database at most once a minute per user.
CACHE_SECONDS = 60.0
_cache: dict[str, tuple[float, AgeCategory]] = {}

# A report of 'unknown' keeps a stored 'adult' or 'minor' (the person did not share this time). A platform 'adult' or
# 'minor' replaces the stored category, except a category that an operator set (source 'admin').
_UPSERT = text(
    """
    INSERT INTO auth.user_age_signals (user_id, category, source, recorded_at)
    VALUES (:user_id, :category, :source, now())
    ON CONFLICT (user_id) DO UPDATE
      SET category = EXCLUDED.category, source = EXCLUDED.source, recorded_at = EXCLUDED.recorded_at
      WHERE auth.user_age_signals.source <> 'admin'
        AND (EXCLUDED.category <> 'unknown' OR auth.user_age_signals.category = 'unknown')
    """
)


# Litestar guard of the upload and localization routes: 403 account_minor for a user whose category is 'minor'.
async def refuse_minor(connection: ASGIConnection[Any, Any, Any, Any], _: BaseRouteHandler) -> None:
    claims = connection.auth
    if not isinstance(claims, dict):
        return
    claims = cast(dict[str, Any], claims)
    sub = claims.get("sub")
    if claims.get("azp") == WORKER_AZP or not isinstance(sub, str):
        return
    if await cached_category(sub) == "minor":
        raise api_error(HTTP_403_FORBIDDEN, "account_minor", MINOR_DETAIL)


async def cached_category(user_id: str) -> AgeCategory:
    hit = _cache.get(user_id)
    if hit and monotonic() - hit[0] < CACHE_SECONDS:
        return hit[1]
    category = (await stored(user_id))[0]
    _cache[user_id] = (monotonic(), category)
    return category


# The stored category, source and time of a user; no row: 'unknown' without source.
async def stored(user_id: str) -> tuple[AgeCategory, str | None, Any]:
    async with auth_session() as session:
        row = (await session.execute(select(UserAgeSignal).where(UserAgeSignal.user_id == UUID(user_id)))).scalar()
    if row is None:
        return "unknown", None, None
    return cast(AgeCategory, row.category), row.source, row.recorded_at


async def report(user_id: str, category: AgeCategory, source: PlatformSource) -> None:
    async with auth_session() as session, session.begin():
        await session.execute(insert(User).values(id=user_id).on_conflict_do_nothing())
        await session.execute(_UPSERT, {"user_id": user_id, "category": category, "source": source})
    _cache.pop(user_id, None)
