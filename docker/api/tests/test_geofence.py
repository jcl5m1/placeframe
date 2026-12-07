# The API's geo-fence (src/geofence.py): the IP middleware and the GPS refusals, with the real policy and outlines
# (src/geofence.json and src/geofence_areas.geojson, copies made from placeframe-insta360 ops/geofence.json).

import json
import math
from typing import Any

import pytest
from litestar import Litestar, get
from litestar.exceptions import HTTPException
from litestar.middleware.base import DefineMiddleware
from litestar.testing import TestClient
from src.geo_placement import ecef_from_geodetic
from src.geofence import (
    GeofenceMiddleware,
    caller_roles,
    geofence,
    refuse_ecef,
    refuse_location_json,
    refuse_maps,
    refuse_point,
)
from src.geofence_core import geodetic_from_ecef

CHICAGO = (41.88, -87.63)
BEIJING = (39.9, 116.4)
NEW_YORK = (40.71, -74.0)
ST_LOUIS_ARCH = (38.6247, -90.1848)  # Missouri, 250 m from Illinois: inside the 1 km margin
MESSAGE = "Placeframe is not available in your region."


@get("/{path:path}")
async def echo(path: str) -> str:
    return path


@pytest.fixture
def client() -> Any:
    app = Litestar([echo], middleware=[DefineMiddleware(GeofenceMiddleware)])
    with TestClient(app) as c:
        yield c


def test_ip_headers_blocked_countries_and_regions(client: TestClient[Any]):
    for headers in ({"CF-IPCountry": "CN"}, {"CF-IPCountry": "de"}, {"CF-IPCountry": "US", "CF-Region-Code": "IL"}):
        answer = client.get("/capture_sessions", headers=headers)
        assert answer.status_code == 451, headers
        assert answer.json() == {"detail": MESSAGE, "extra": {"code": "region_not_available"}}


def test_no_header_or_allowed_place_passes(client: TestClient[Any]):
    assert client.get("/capture_sessions").status_code == 200
    assert client.get("/x", headers={"CF-IPCountry": "US", "CF-Region-Code": "CA"}).status_code == 200
    assert client.get("/x", headers={"CF-IPCountry": "UA", "CF-Region-Code": "30"}).status_code == 200


def test_allow_paths_stay_open(client: TestClient[Any]):
    assert client.get("/removal-request", headers={"CF-IPCountry": "CN"}).status_code == 200


def test_gps_refusals_name_the_area():
    for point, name in ((CHICAGO, "Illinois"), (BEIJING, "China"), (ST_LOUIS_ARCH, "Illinois")):
        with pytest.raises(HTTPException) as e:
            refuse_point(*point)
        assert e.value.status_code == 451
        assert e.value.detail == f"{MESSAGE} This place is in or near {name}."
        assert e.value.extra == {"code": "region_not_available"}
    refuse_point(*NEW_YORK)
    refuse_point(None, None)
    refuse_point(0, 0)


def test_map_places_from_ecef():
    with pytest.raises(HTTPException):
        refuse_ecef(*ecef_from_geodetic(*CHICAGO, 180.0))
    refuse_ecef(*ecef_from_geodetic(*NEW_YORK, 10.0))
    refuse_ecef(0.0, 0.0, 0.0)  # a map with no place on the globe

    class Row:
        def __init__(self, xyz: Any) -> None:
            self.position_x, self.position_y, self.position_z = (float(v) for v in xyz)

    refuse_maps([Row(ecef_from_geodetic(*NEW_YORK, 0.0)), Row((0.0, 0.0, 0.0))])
    with pytest.raises(HTTPException):
        refuse_maps([Row(ecef_from_geodetic(*NEW_YORK, 0.0)), Row(ecef_from_geodetic(*BEIJING, 50.0))])


def test_capture_location_json():
    with pytest.raises(HTTPException):
        refuse_location_json(json.dumps({"latitude": CHICAGO[0], "longitude": CHICAGO[1]}).encode())
    refuse_location_json(json.dumps({"latitude": NEW_YORK[0], "longitude": NEW_YORK[1]}).encode())
    refuse_location_json(b"not json")
    refuse_location_json(b"[1, 2]")


def test_ecef_round_trip():
    xyz = ecef_from_geodetic(*CHICAGO, 300.0)
    ll = geodetic_from_ecef(*xyz)
    assert ll is not None
    assert math.isclose(ll[0], CHICAGO[0], abs_tol=1e-6)
    assert math.isclose(ll[1], CHICAGO[1], abs_tol=1e-6)
    hit = geofence().blocked_at_ecef(*xyz)
    assert hit is not None
    assert hit["code"] == "US-IL"


class Map:
    def __init__(self, name: str, lat_lon: tuple[float, float]) -> None:
        self.name = name
        self.position_x, self.position_y, self.position_z = (float(v) for v in ecef_from_geodetic(*lat_lon, 0.0))


def test_research_dataset_maps_only_for_research_roles():
    seven_scenes = Map("7-Scenes stairs (prior-pose mapper)", (52.21, 0.09))  # placed at Cambridge, UK
    admin = caller_roles({"realm_access": {"roles": ["offline_access", "placeframe-admin"]}})
    assert admin == ["offline_access", "placeframe-admin"]
    refuse_maps([seven_scenes], admin)
    refuse_maps([seven_scenes], ["placeframe-developer"])
    for roles in ([], ["offline_access"], caller_roles(None), caller_roles({"device": {}})):
        with pytest.raises(HTTPException):
            refuse_maps([seven_scenes], roles)
    with pytest.raises(HTTPException):  # a user's map with a research-like name is not exempt for a user
        refuse_maps([Map("OM360 my street", CHICAGO)], [])
    with pytest.raises(HTTPException):  # not a research name: no exemption, also for an admin
        refuse_maps([Map("lakehouse", BEIJING)], admin)
    chicago = json.dumps({"latitude": CHICAGO[0], "longitude": CHICAGO[1]}).encode()
    refuse_location_json(chicago, "OTR survey 3", admin)
    with pytest.raises(HTTPException):
        refuse_location_json(chicago, "OTR survey 3", [])
