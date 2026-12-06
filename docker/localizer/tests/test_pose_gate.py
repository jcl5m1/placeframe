import numpy as np
import pytest
from src.pose_gate import DEFAULT_RULE, PoseGate

RETRIEVED = np.array([[0.0, 0, 0], [40.0, 0, 0], [0, 0, 35.0]])
NEAR = np.array([20.0, 0, 30])  # 15.8 m from the nearest retrieved image
FAR = np.array([20.0, 0, 70])  # 40.3 m from the nearest retrieved image


def _refusals(
    gate: PoseGate, inliers: int = 100, corr: int = 200, coverage: float = 0.3, centre: np.ndarray = NEAR
) -> list[str]:
    return gate.refusals(
        num_inliers=inliers,
        num_correspondences=corr,
        coverage=coverage,
        camera_centre=centre,
        retrieved_centres=RETRIEVED,
    )


class TestParse:
    @pytest.mark.parametrize("text", [None, "", "  ", "off"])
    def test_unset_is_the_old_behaviour(self, text: str | None):
        gate = PoseGate.parse(text)
        assert gate == PoseGate()
        assert not gate.active

    def test_default(self):
        assert PoseGate.parse("default") == DEFAULT_RULE
        assert PoseGate(min_coverage=0.03, far_distance_m=25, far_min_inlier_ratio=0.5) == DEFAULT_RULE
        assert DEFAULT_RULE.active

    def test_values(self):
        gate = PoseGate.parse("min_coverage=0.03, far_distance_m=25,far_min_inlier_ratio=0.5")
        assert gate == DEFAULT_RULE

    def test_far_rule_needs_both_values(self):
        assert not PoseGate.parse("far_distance_m=25").active
        assert PoseGate.parse("far_distance_m=25,far_min_inlier_ratio=0.5").active

    @pytest.mark.parametrize("text", ["min_ratio=0.3", "min_coverage", "min_coverage=x"])
    def test_bad_setting_raises(self, text: str):
        with pytest.raises(ValueError, match="LOCALIZER_POSE_GATE"):
            PoseGate.parse(text)

    def test_from_environment(self, monkeypatch: pytest.MonkeyPatch):
        monkeypatch.setenv("LOCALIZER_POSE_GATE", "default")
        assert PoseGate.from_environment() == DEFAULT_RULE
        monkeypatch.delenv("LOCALIZER_POSE_GATE")
        assert not PoseGate.from_environment().active


class TestRefusals:
    def test_inactive_gate_refuses_nothing(self):
        assert _refusals(PoseGate(), inliers=40, corr=4000, coverage=0.0, centre=FAR) == []

    def test_right_pose_passes(self):
        assert _refusals(DEFAULT_RULE) == []

    def test_low_coverage(self):
        # 5bb3848a photo 8_0024: 74 inliers on 1% of the image, 22 m off
        out = _refusals(DEFAULT_RULE, inliers=74, corr=382, coverage=0.01)
        assert out == ["inliers cover 1.0% of the image (min 3%)"]

    def test_far_pose_with_low_inlier_ratio(self):
        # 5bb3848a photo 8_0063: 433 of 1136 correspondences, 5% coverage, 40 m from every retrieved image, 110 m off
        out = _refusals(DEFAULT_RULE, inliers=433, corr=1136, coverage=0.05, centre=FAR)
        assert len(out) == 1 and out[0].startswith("40 m from the nearest retrieved image")

    def test_far_pose_with_high_inlier_ratio_passes(self):
        # right poses of phone photos taken away from the mapping walk have most correspondences as inliers
        assert _refusals(DEFAULT_RULE, inliers=150, corr=200, coverage=0.1, centre=FAR) == []

    def test_near_pose_with_low_inlier_ratio_passes(self):
        assert _refusals(DEFAULT_RULE, inliers=40, corr=400, coverage=0.1, centre=NEAR) == []

    def test_min_inlier_ratio(self):
        out = _refusals(PoseGate(min_inlier_ratio=0.3), inliers=100, corr=500)
        assert out == ["inlier ratio 0.20 (min 0.3)"]

    def test_no_correspondences(self):
        out = _refusals(PoseGate(min_inlier_ratio=0.1), inliers=0, corr=0)
        assert out == ["inlier ratio 0.00 (min 0.1)"]
