import numpy as np
import pytest
from src.pose_gate import DEFAULT_RULE, STRICT_RULE, TIGHT_RULE, PoseGate

RETRIEVED = np.array([[0.0, 0, 0], [40.0, 0, 0], [0, 0, 35.0]])
NEAR = np.array([20.0, 0, 30])  # 15.8 m from the nearest retrieved image
FAR = np.array([20.0, 0, 70])  # 40.3 m from the nearest retrieved image


def _refusals(
    gate: PoseGate,
    inliers: int = 100,
    corr: int = 200,
    coverage: float = 0.3,
    centre: np.ndarray = NEAR,
    grid_cells: float | None = None,
) -> list[str]:
    return gate.refusals(
        num_inliers=inliers,
        num_correspondences=corr,
        coverage=coverage,
        camera_centre=centre,
        retrieved_centres=RETRIEVED,
        grid_cells=grid_cells,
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


class TestNamedRules:
    def test_names(self):
        assert PoseGate.parse("tight") == TIGHT_RULE
        assert PoseGate.parse("strict") == STRICT_RULE
        assert TIGHT_RULE.active and TIGHT_RULE.needs_second_pose
        assert not DEFAULT_RULE.needs_second_pose and not DEFAULT_RULE.weak

    def test_tight_keeps_the_default_rules(self):
        assert TIGHT_RULE.far_distance_m == DEFAULT_RULE.far_distance_m
        assert TIGHT_RULE.far_min_inlier_ratio == DEFAULT_RULE.far_min_inlier_ratio
        assert TIGHT_RULE.min_coverage >= DEFAULT_RULE.min_coverage
        assert _refusals(TIGHT_RULE, inliers=829, corr=1900, centre=FAR, grid_cells=9)

    def test_values_of_the_new_rules(self):
        gate = PoseGate.parse("min_grid_cells=3,second_max_ratio=0.5,second_min_distance_m=2")
        assert gate.min_grid_cells == 3
        assert gate.needs_second_pose

    def test_a_rule_alone_makes_the_gate_active(self):
        assert PoseGate(min_grid_cells=3).active
        assert PoseGate(second_max_ratio=0.5).active
        assert PoseGate(weak_inliers=300, weak_min_coverage=0.1).active
        assert not PoseGate(weak_inliers=300).active
        assert not PoseGate(weak_min_coverage=0.1).active


class TestGridCells:
    def test_inliers_in_few_cells_are_refused(self):
        reasons = _refusals(TIGHT_RULE, grid_cells=2)
        assert len(reasons) == 1
        assert "2 of 16 image cells" in reasons[0]

    def test_at_the_limit_passes(self):
        assert _refusals(TIGHT_RULE, grid_cells=3) == []

    def test_without_the_signal_the_rule_is_not_applied(self):
        assert _refusals(TIGHT_RULE, grid_cells=None) == []


class TestCoverageOfTheTightRule:
    def test_coverage_between_the_two_limits(self):
        assert _refusals(DEFAULT_RULE, coverage=0.04) == []
        assert _refusals(TIGHT_RULE, coverage=0.04, grid_cells=5)


class TestWeakEvidence:
    def test_weak_pose_with_low_coverage_is_refused(self):
        reasons = _refusals(STRICT_RULE, inliers=120, corr=300, coverage=0.08, grid_cells=5)
        assert len(reasons) == 1
        assert "weak evidence, 120 inliers" in reasons[0]
        assert "coverage 8.0%" in reasons[0]

    def test_strong_pose_with_the_same_coverage_passes(self):
        assert _refusals(STRICT_RULE, inliers=300, corr=600, coverage=0.08, grid_cells=5) == []

    def test_weak_pose_with_enough_coverage_passes(self):
        assert _refusals(STRICT_RULE, inliers=120, corr=300, coverage=0.1, grid_cells=5) == []

    def test_every_weak_limit(self):
        gate = PoseGate(weak_inliers=200, weak_min_inlier_ratio=0.2, weak_min_coverage=0.1, weak_min_grid_cells=4)
        reasons = _refusals(gate, inliers=50, corr=500, coverage=0.05, grid_cells=3)
        assert len(reasons) == 1
        assert "inlier ratio 0.10" in reasons[0] and "coverage 5.0%" in reasons[0] and "3 image cells" in reasons[0]
        assert _refusals(gate, inliers=50, corr=200, coverage=0.2, grid_cells=None) == []


class TestSecondPose:
    def test_strong_second_pose_far_away_is_refused(self):
        reasons = TIGHT_RULE.second_pose_refusals(second_ratio=0.8, second_distance_m=12.6)
        assert len(reasons) == 1
        assert "two places" in reasons[0] and "13 m away" in reasons[0]

    def test_strong_second_pose_at_the_same_place_passes(self):
        assert TIGHT_RULE.second_pose_refusals(second_ratio=0.8, second_distance_m=0.4) == []

    def test_weak_second_pose_far_away_passes(self):
        assert TIGHT_RULE.second_pose_refusals(second_ratio=0.2, second_distance_m=40) == []

    def test_at_the_limits_passes(self):
        assert TIGHT_RULE.second_pose_refusals(second_ratio=0.5, second_distance_m=40) == []
        assert TIGHT_RULE.second_pose_refusals(second_ratio=0.9, second_distance_m=2.0) == []

    def test_rule_off(self):
        assert DEFAULT_RULE.second_pose_refusals(second_ratio=0.99, second_distance_m=100) == []
