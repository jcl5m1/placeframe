"""The landmarks of a localized frame (task #352 of the placeframe-insta360 worklog), for landmark scoring (#331).

For each frame, the localizer gives the reconstruction it localized against and the point3D ids of the final PnP
inliers. The ids are the ids of that reconstruction's points3D, the keys of placeframe-insta360 landmark_ledger.py.
The API's query recorder writes the record next to the answer in requests.jsonl ("landmarks"); the phone does not get
it. The ids are sorted and unique (one 3D point can match through several map images), as a plain int list.

pose_gate is the result of the #160 plausibility gate (pose_gate.py): "pass", "refused", "off" (LOCALIZER_POSE_GATE
not set) or "not_run" (the frame failed before the gate). pose_accepted: single-frame, the pose passed every gate and
is in the answer; tracked, the frame's candidate agreed with the most probable place (frame_agreed). The tracked
localizer does not refuse a candidate with the gate: pose_gate there tells what the gate would do.
"""

from __future__ import annotations

from collections.abc import Sequence
from typing import TYPE_CHECKING
from uuid import UUID

import numpy as np
from litestar import Request, Response
from litestar.exceptions import HTTPException
from litestar.status_codes import HTTP_422_UNPROCESSABLE_ENTITY
from pydantic import BaseModel

from .pose_gate import PoseGate

if TYPE_CHECKING:
    from .tracker import Candidate, FrameResult


class FrameLandmarks(BaseModel):
    # The reconstruction whose points3D the ids are (for a tiled place: the tile). Set by main.py, which knows it.
    reconstruction_id: UUID | None = None
    tile_id: UUID | None = None  # a tiled place (tiles.py): the tile, the same as reconstruction_id
    tile_group: str | None = None  # a tiled place: its map group
    inlier_point3d_ids: list[int]  # empty when the pose is not accepted
    n_matches: int  # 2D-2D LightGlue matches of the frame (for the candidate's images when tracked)
    n_correspondences: int  # 2D-3D correspondences given to RANSAC
    n_inliers: int  # PnP inliers (correspondences, before removing repeated 3D points)
    confidence: float | None  # the pose's localization confidence (confidence_loose); None without a pose
    pose_gate: str  # "pass", "refused", "off", "not_run"
    pose_accepted: bool
    source: str | None = None  # tracked: "retrieval" or "prior"


def unique_inlier_ids(point3d_ids: Sequence[int] | np.ndarray, inlier_mask: Sequence[bool] | np.ndarray) -> list[int]:
    """The sorted unique point3D ids of the inlier correspondences."""
    ids = np.asarray(point3d_ids, dtype=np.int64)
    mask = np.asarray(inlier_mask, dtype=bool).reshape(-1)
    if ids.shape[0] != mask.shape[0]:
        raise ValueError(f"{ids.shape[0]} point ids but {mask.shape[0]} inlier flags")
    return np.unique(ids[mask]).tolist()


def gate_result(gate: PoseGate, refusals: list[str]) -> str:
    if not gate.active:
        return "off"
    return "refused" if refusals else "pass"


def frame_landmarks(frame: FrameResult, candidates: list[Candidate]) -> FrameLandmarks | None:
    """The landmark record of a tracked frame (task #352): the agreeing candidate's, with its inlier ids; else the
    most confident candidate's, without ids; None when the frame gave no candidate."""
    if frame.agreed and frame.selected is not None and frame.selected.landmarks is not None:
        return frame.selected.landmarks.model_copy(update={"pose_accepted": True})
    with_record = [c for c in candidates if c.landmarks is not None]
    if not with_record:
        return None
    top = max(with_record, key=lambda c: c.confidence)
    return top.landmarks.model_copy(update={"pose_accepted": False, "inlier_point3d_ids": []})


class NotLocalized(HTTPException):
    """422 with the landmark records of the maps tried (task #352), in "extra" for the API's query recorder; the
    API gives only the detail to the client. The app's handler of HTTPException (common.litestar) drops "extra"."""

    def __init__(self, detail: str, landmarks: list[dict]):
        super().__init__(status_code=HTTP_422_UNPROCESSABLE_ENTITY, detail=detail)
        self.landmarks = landmarks


def not_localized_response(request: Request, exception: NotLocalized) -> Response[dict]:
    print(f"HTTPException 422 on {request.method} {request.url.path}: {exception.detail!r}")
    return Response(
        content={"detail": exception.detail, "extra": {"landmarks": exception.landmarks}},
        status_code=HTTP_422_UNPROCESSABLE_ENTITY,
    )
