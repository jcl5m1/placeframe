from __future__ import annotations

import json
from collections.abc import Iterable
from typing import Any, cast

from litestar.exceptions import HTTPException
from litestar.types import ASGIApp, Receive, Scope, Send

from .errors import api_error
from .geofence_core import CODE, STATUS, Geofence, Hit, default

# The geo-fence of the API: Placeframe is not offered in the countries and regions of the one policy,
# ops/geofence.json in placeframe-insta360. geofence_core.py, geofence.json and geofence_areas.geojson here are copies
# that "python ops/geofence.py build" makes there; never edit them, a test there fails when they differ. This file
# only connects the check to the API:
#   - every request: the Cloudflare IP headers (CF-IPCountry; CF-Region-Code if the zone sends it) give HTTP 451, also
#     for the paths that do not go through the edge Worker (/capture_sessions*); the policy's allow_paths stay open
#   - GPS: a capture's location.json, a map's place (create, placement change, the maps of a localization request),
#     the client's position_hint, and the position of a map search
# A request with no IP header and no GPS is allowed. The answer is 451 {"detail": message, "extra": {"code":
# "region_not_available"}}; the app shows the detail.


class GeofenceMiddleware:
    # Outermost: before the token check, so that a request from a blocked place gets 451 and not 401.
    def __init__(self, app: ASGIApp) -> None:
        self.app = app

    async def __call__(self, scope: Scope, receive: Receive, send: Send) -> None:
        if scope["type"] == "http":
            gf = geofence()
            headers = {k.decode("latin-1").lower(): v.decode("latin-1") for k, v in scope["headers"]}
            if not gf.allowed_path(scope["path"]) and (hit := gf.ip_blocked(headers)):
                body = json.dumps(gf.body(hit)).encode()
                await send({
                    "type": "http.response.start",
                    "status": STATUS,
                    "headers": [
                        (b"content-type", b"application/json"),
                        (b"cache-control", b"no-store"),
                        (b"content-length", str(len(body)).encode()),
                    ],
                })
                await send({"type": "http.response.body", "body": body, "more_body": False})
                return
        await self.app(scope, receive, send)


# A capture's location.json ({"latitude", "longitude", ...}); anything else is ignored. A research-dataset capture
# (its name) of a caller with a research role is exempt.
def refuse_location_json(raw: bytes, name: str | None = None, roles: Iterable[str] = ()) -> None:
    if geofence().research_exempt(name, roles):
        return
    try:
        location: object = json.loads(raw)
    except (ValueError, RecursionError):
        return
    if isinstance(location, dict):
        fields = cast(dict[str, Any], location)
        refuse_point(fields.get("latitude"), fields.get("longitude"))


# Localization map rows or DTOs: position_x/y/z is the ECEF translation of the map_transform (the map's place). The
# one exemption: a research-dataset map (its name) for a caller with a research role (the policy's research_datasets).
def refuse_maps(maps: Iterable[Any], roles: Iterable[str] = ()) -> None:
    gf = geofence()
    for m in maps:
        if not gf.research_exempt(getattr(m, "name", None), roles):
            refuse_ecef(m.position_x, m.position_y, m.position_z)


# The Keycloak realm roles of the request's token (none for device tokens and for no token).
def caller_roles(auth: Any) -> list[str]:
    if not isinstance(auth, dict):
        return []
    realm = cast(dict[str, Any], auth).get("realm_access")
    roles = cast(dict[str, Any], realm).get("roles") if isinstance(realm, dict) else None
    return [str(r) for r in cast(list[Any], roles)] if isinstance(roles, list) else []


def refuse_point(latitude: Any, longitude: Any) -> None:
    if hit := geofence().blocked_at(latitude, longitude):
        raise _refusal(hit)


def refuse_ecef(x: Any, y: Any, z: Any) -> None:
    if hit := geofence().blocked_at_ecef(x, y, z):
        raise _refusal(hit)


def geofence() -> Geofence:
    return default()


def _refusal(hit: Hit) -> HTTPException:
    return api_error(STATUS, CODE, geofence().refusal_text(hit))
