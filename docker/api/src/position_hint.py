from typing import Annotated

from common.multipart_requests import multipart_json
from pydantic import BaseModel, BeforeValidator, Field, Json

from . import map_group_plan as mg
from .geo_placement import ecef_from_geodetic


# The client's GPS fix (WGS84). For a tiled place, a frame without a prediction (first frame, lost track) is matched
# against the tiles near this position instead of the tiles near the last one; it is sent to the localizer in the
# place's frame. Altitude: metres above the WGS84 ellipsoid; it barely matters, since tiles are chosen on the floor
# plane.
class PositionHint(BaseModel):
    latitude: float = Field(ge=-90, le=90)
    longitude: float = Field(ge=-180, le=180)
    altitude: float | None = None
    horizontal_accuracy: float = Field(ge=0)


# A multipart form field holding a PositionHint as JSON (or JSON null).
PositionHintField = Annotated[Json[PositionHint | None], BeforeValidator(multipart_json)]


def position_in_map_frame(hint: PositionHint, placement: mg.Placement) -> list[float] | None:
    if not placement.translation.any():  # a map without a place on the globe
        return None
    world = ecef_from_geodetic(hint.latitude, hint.longitude, hint.altitude or 0.0)
    return [round(float(v), 3) for v in placement.from_world(world)[0]]
