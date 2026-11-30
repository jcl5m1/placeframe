"""The landmark record of a localized frame (task #352): reconstruction, PnP inlier point3D ids, gate results
(src/landmarks.py; single-frame in src/localize.py, tracked in src/tracked.py and src/main.py)."""

import json
from types import SimpleNamespace
from uuid import uuid4

import numpy as np
import pytest
from pycolmap import AbsolutePoseEstimationOptions, Camera, Rigid3d, Rotation3d, estimate_and_refine_absolute_pose

from src.landmarks import FrameLandmarks, frame_landmarks, gate_result, unique_inlier_ids
from src.pose_gate import DEFAULT_RULE, PoseGate
from src.schemas import Localization, TrackedLocalization
from src.tracker import Candidate, FrameResult

W, H, F = 640, 480, 500.0


def _record(**kw) -> FrameLandmarks:
    base = {
        "inlier_point3d_ids": [3, 7],
        "n_matches": 50,
        "n_correspondences": 40,
        "n_inliers": 30,
        "confidence": 0.6,
        "pose_gate": "pass",
        "pose_accepted": False,
        "source": "retrieval",
    }
    return FrameLandmarks(**{**base, **kw})


class TestUniqueInlierIds:
    def test_sorted_unique_inliers_only(self):
        ids = [42, 7, 42, 9, 7, 100]
        mask = [True, True, True, False, True, False]
        assert unique_inlier_ids(ids, mask) == [7, 42]

    def test_numpy_mask_and_empty(self):
        assert unique_inlier_ids(np.array([5, 6]), np.array([[False], [False]])) == []
        assert unique_inlier_ids([], []) == []

    def test_plain_ints(self):
        out = unique_inlier_ids(np.array([2**40, 1], dtype=np.int64), [True, True])
        assert out == [1, 2**40]
        assert all(type(i) is int for i in out)
        assert json.dumps(out) == "[1, 1099511627776]"

    def test_length_mismatch_raises(self):
        with pytest.raises(ValueError, match="2 point ids but 3"):
            unique_inlier_ids([1, 2], [True, True, False])


class TestGateResult:
    def test_values(self):
        assert gate_result(PoseGate(), []) == "off"
        assert gate_result(DEFAULT_RULE, []) == "pass"
        assert gate_result(DEFAULT_RULE, ["inliers cover 1.0% of the image (min 3%)"]) == "refused"


class TestPnpInliers:
    def test_outliers_are_not_in_the_ids(self):
        """The ids from pycolmap's inlier_mask are the 3D points that fit the pose; wrong matches are left out."""
        rng = np.random.default_rng(0)
        xyz = np.column_stack([rng.uniform(-3, 3, 120), rng.uniform(-2, 2, 120), rng.uniform(4, 10, 120)])
        ids = np.arange(1000, 1120)
        cam = Rigid3d(Rotation3d(np.eye(3)), np.zeros(3))
        c = (cam.rotation.matrix() @ xyz.T).T + cam.translation
        uv = np.stack([F * c[:, 0] / c[:, 2] + W / 2, F * c[:, 1] / c[:, 2] + H / 2], 1)
        wrong = np.arange(0, 120, 6)  # 20 wrong 2D-3D matches
        uv[wrong] = rng.uniform([0, 0], [W, H], (len(wrong), 2))
        result = estimate_and_refine_absolute_pose(
            uv,
            xyz,
            Camera(width=W, height=H, model="PINHOLE", params=[F, F, W / 2, H / 2]),
            AbsolutePoseEstimationOptions(),
        )
        assert result is not None
        got = unique_inlier_ids(ids, result["inlier_mask"])
        assert set(got) == set(ids) - set(ids[wrong])


def _candidate(confidence: float, landmarks: FrameLandmarks | None) -> Candidate:
    return Candidate(np.eye(4), confidence, 100, "retrieval", landmarks)


class TestTrackedFrame:
    def test_agreeing_candidate_with_ids(self):
        rid = uuid4()
        chosen = _candidate(0.3, _record(reconstruction_id=rid, inlier_point3d_ids=[1, 2]))
        other = _candidate(0.9, _record(inlier_point3d_ids=[5]))
        out = frame_landmarks(FrameResult(True, chosen), [other, chosen])
        assert out is not None
        assert out.pose_accepted and out.inlier_point3d_ids == [1, 2] and out.reconstruction_id == rid
        assert chosen.landmarks is not None and not chosen.landmarks.pose_accepted  # the candidate is not changed

    def test_not_agreed_gives_the_most_confident_without_ids(self):
        weak = _candidate(0.2, _record(n_matches=10))
        strong = _candidate(0.8, _record(n_matches=99, inlier_point3d_ids=[4, 8]))
        out = frame_landmarks(FrameResult(False, None), [weak, strong])
        assert out is not None
        assert not out.pose_accepted and out.inlier_point3d_ids == [] and out.n_matches == 99
        assert strong.landmarks is not None and strong.landmarks.inlier_point3d_ids == [4, 8]

    def test_no_candidate(self):
        assert frame_landmarks(FrameResult(False, None), []) is None
        assert frame_landmarks(FrameResult(False, None), [_candidate(0.5, None)]) is None

    def test_candidate_without_record_still_works(self):
        assert Candidate(np.eye(4), 0.5, 10, "prior").landmarks is None


class TestTrackedCandidateGate:
    def _call(self, monkeypatch: pytest.MonkeyPatch, gate: PoseGate, coverage: float):
        from src import localize, tracked

        monkeypatch.setattr(localize, "POSE_GATE", gate)
        centres = np.array([[0.0, 0, 0], [1.0, 0, 0]])
        images = {
            i: SimpleNamespace(projection_center=lambda c=c: c, viewing_direction=lambda: np.array([0.0, 0, 1]))
            for i, c in enumerate(centres)
        }
        fake_map = SimpleNamespace(images=images, ordered_image_ids=[0, 1])
        metrics = SimpleNamespace(
            num_inliers=60, num_correspondences=80, inlier_coverage=coverage, confidence_loose=0.4
        )
        try:
            return tracked.candidate_landmarks(
                fake_map,  # type: ignore[arg-type]
                metrics,
                Rigid3d(Rotation3d(np.eye(3)), np.zeros(3)),
                [9, 9, 3, 5],
                np.array([True, True, False, True]),
                120,
                "prior",
                [0, 1],
            )
        finally:
            tracked.forget_map(id(fake_map))

    def test_gate_off(self, monkeypatch: pytest.MonkeyPatch):
        out = self._call(monkeypatch, PoseGate(), 0.001)
        assert out.pose_gate == "off"
        assert out.inlier_point3d_ids == [5, 9]
        assert (out.n_matches, out.n_correspondences, out.n_inliers, out.confidence) == (120, 4, 60, 0.4)
        assert out.source == "prior" and not out.pose_accepted and out.reconstruction_id is None

    def test_gate_pass_and_refused(self, monkeypatch: pytest.MonkeyPatch):
        assert self._call(monkeypatch, DEFAULT_RULE, 0.2).pose_gate == "pass"
        assert self._call(monkeypatch, DEFAULT_RULE, 0.01).pose_gate == "refused"


class TestSchemas:
    def test_answers_carry_the_record(self):
        rid = uuid4()
        rec = _record(reconstruction_id=rid, tile_id=rid, tile_group="g1")
        tracked = TrackedLocalization(
            id=rid,
            probability=0.5,
            sigma_m=0.2,
            fixes=1,
            hypotheses=1,
            unknown=0.5,
            camera_from_map=None,
            odometry_from_map=None,
            frame_candidates=1,
            frame_agreed=True,
            frame_confidence=0.6,
            frame_inliers=30,
            frame_source="retrieval",
            landmarks=rec,
        )
        d = json.loads(tracked.model_dump_json())
        assert d["landmarks"]["reconstruction_id"] == str(rid)
        assert d["landmarks"]["tile_group"] == "g1"
        assert d["landmarks"]["inlier_point3d_ids"] == [3, 7]

    def test_record_is_optional(self):
        assert "landmarks" in Localization.model_fields
        assert Localization.model_fields["landmarks"].default is None
        assert TrackedLocalization.model_fields["landmarks"].default is None


class TestNotLocalized:
    def test_422_keeps_the_records_with_the_app_handlers(self):
        """common.litestar's HTTPException handler drops "extra"; the route's own handler keeps the records."""
        from common.litestar import create_litestar_app
        from litestar import post
        from litestar.openapi.config import OpenAPIConfig
        from litestar.testing import TestClient

        from src.landmarks import NotLocalized, not_localized_response

        rec = _record(reconstruction_id=uuid4(), inlier_point3d_ids=[], pose_gate="refused").model_dump(mode="json")

        @post("/localization", exception_handlers={NotLocalized: not_localized_response})
        async def failing() -> list[int]:
            raise NotLocalized("Reconstruction x: Pose not plausible", [rec])

        @post("/other")
        async def other() -> list[int]:
            raise NotLocalized("plain", [rec])

        app = create_litestar_app([failing, other], OpenAPIConfig("t", "0"))
        with TestClient(app) as client:
            r = client.post("/localization")
            assert r.status_code == 422
            assert r.json() == {"detail": "Reconstruction x: Pose not plausible", "extra": {"landmarks": [rec]}}
            r = client.post("/other")  # without the route handler: the detail only
            assert r.status_code == 422 and "extra" not in r.json()
