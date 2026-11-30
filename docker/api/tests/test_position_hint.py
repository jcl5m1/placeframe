import json
from types import SimpleNamespace
from typing import Any

import numpy as np
import pytest
from pydantic import TypeAdapter, ValidationError
from src import map_group_plan as mg
from src.geo_placement import placement_from_location
from src.position_hint import PositionHint, PositionHintField, position_in_map_frame

LAKEHOUSE = {"latitude": 37.4219, "longitude": -122.0841, "altitude": 10.0}
FIELD = TypeAdapter[PositionHint | None](PositionHintField)


def _plan(group: str, source: str, tile_maps: list[str | None]) -> dict[str, Any]:
    return {
        "group": group,
        "source": {"map_id": source},
        "tiles": [{"name": f"tile_{k:02d}", "map_id": m} for k, m in enumerate(tile_maps)],
    }


def test_position_hint_parses_from_a_multipart_json_field():
    hint = FIELD.validate_python(json.dumps({**LAKEHOUSE, "horizontal_accuracy": 8.0}))
    assert hint == PositionHint(**LAKEHOUSE, horizontal_accuracy=8.0)
    assert FIELD.validate_python([json.dumps({"latitude": 1, "longitude": 2, "horizontal_accuracy": 3})]) is not None
    assert FIELD.validate_python("null") is None


@pytest.mark.parametrize(
    "bad",
    [
        "[1.0, 2.0, 3.0]",
        json.dumps({"latitude": 37.0, "longitude": -122.0}),
        json.dumps({"latitude": 91.0, "longitude": 0.0, "horizontal_accuracy": 5.0}),
        json.dumps({"latitude": 0.0, "longitude": 181.0, "horizontal_accuracy": 5.0}),
        json.dumps({"latitude": 0.0, "longitude": 0.0, "horizontal_accuracy": -1.0}),
        "not json",
    ],
)
def test_position_hint_shape_is_checked(bad: str):
    with pytest.raises(ValidationError):
        FIELD.validate_python(bad)


def test_hint_at_the_capture_location_lands_on_the_map_centroid():
    rng = np.random.default_rng(0)
    # A walk-through in OPENCV axes: spread on x, z; y (vertical) nearly constant.
    cameras = np.stack([rng.uniform(-20, 20, 200), rng.normal(-1.5, 0.05, 200), rng.uniform(-10, 30, 200)], axis=1)
    placed = placement_from_location({**LAKEHOUSE, "map_up_axis": "-y"}, cameras)
    assert placed is not None
    translation, quat = placed
    row = SimpleNamespace(
        position_x=translation[0],
        position_y=translation[1],
        position_z=translation[2],
        rotation_x=quat[0],
        rotation_y=quat[1],
        rotation_z=quat[2],
        rotation_w=quat[3],
    )
    position = position_in_map_frame(PositionHint(**LAKEHOUSE, horizontal_accuracy=5.0), mg.Placement.from_row(row))
    assert position is not None
    assert np.allclose(position, cameras.mean(axis=0), atol=0.01)


def test_no_hint_for_a_map_without_a_place():
    row = SimpleNamespace(
        position_x=0.0, position_y=0.0, position_z=0.0, rotation_x=0.0, rotation_y=0.0, rotation_z=0.0, rotation_w=1.0
    )
    assert position_in_map_frame(PositionHint(**LAKEHOUSE, horizontal_accuracy=5.0), mg.Placement.from_row(row)) is None


def test_group_frame_only_when_the_requested_tiles_are_of_one_group():
    plans = [_plan("a", "src-a", ["a0", "a1", None]), _plan("b", "src-b", ["b0"])]
    assert mg.tiled_source_map_id(plans, {"a0"}) == "src-a"
    assert mg.tiled_source_map_id(plans, {"a0", "a1", "other"}) == "src-a"
    assert mg.tiled_source_map_id(plans, {"a0", "b0"}) is None  # one position, two frames
    assert mg.tiled_source_map_id(plans, {"src-a"}) is None  # the source map alone is not routed by tiles
    assert mg.tiled_source_map_id(plans, {"other"}) is None
    assert mg.tiled_source_map_id([], {"a0"}) is None
