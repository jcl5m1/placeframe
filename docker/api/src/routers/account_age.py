from __future__ import annotations

from datetime import datetime
from typing import Any, cast

from litestar import Request, Router, get, put
from litestar.status_codes import HTTP_403_FORBIDDEN
from pydantic import BaseModel

from .. import age_gate
from ..age_gate import AgeCategory, PlatformSource
from ..errors import api_error


# What the app read from the phone platform (Google Play Age Signals, Apple Declared Age Range), as one category:
# 'adult' (18 or more), 'minor' (under 18) or 'unknown' (not shared, not available, or an error).
class AgeSignalReport(BaseModel):
    category: AgeCategory
    source: PlatformSource


class AgeSignalRead(BaseModel):
    category: AgeCategory
    source: str | None
    recorded_at: datetime | None


@get("/age-signal")
async def get_age_signal(request: Request[Any, Any, Any]) -> AgeSignalRead:
    category, source, recorded_at = await age_gate.stored(_user_id(request))
    return AgeSignalRead(category=category, source=source, recorded_at=recorded_at)


@put("/age-signal")
async def put_age_signal(request: Request[Any, Any, Any], data: AgeSignalReport) -> AgeSignalRead:
    user_id = _user_id(request)
    await age_gate.report(user_id, data.category, data.source)
    category, source, recorded_at = await age_gate.stored(user_id)
    return AgeSignalRead(category=category, source=source, recorded_at=recorded_at)


# Only a person's own token: not the worker client (device tokens cannot reach these routes, device_auth.py).
def _user_id(request: Request[Any, Any, Any]) -> str:
    claims = cast(dict[str, Any], request.auth or {})
    sub = claims.get("sub")
    if claims.get("azp") == age_gate.WORKER_AZP or not isinstance(sub, str):
        raise api_error(HTTP_403_FORBIDDEN, "user_only", "Only a person's own sign-in can use this endpoint")
    return sub


router = Router("/account", tags=["Account"], route_handlers=[get_age_signal, put_age_signal])
