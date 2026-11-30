from __future__ import annotations

from typing import Any, cast

from litestar.exceptions import HTTPException

# Device token claims (#360): the API signs these tokens itself; a Keycloak token never has this azp.
DEVICE_AZP = "placeframe-device"


# An error answer with a stable code for programs in extra.code, beside the text for a person in detail.
def api_error(status_code: int, code: str, detail: str, headers: dict[str, str] | None = None) -> HTTPException:
    return HTTPException(status_code=status_code, detail=detail, extra={"code": code}, headers=headers)


def is_device(claims: Any) -> bool:
    return isinstance(claims, dict) and cast(dict[str, Any], claims).get("azp") == DEVICE_AZP
