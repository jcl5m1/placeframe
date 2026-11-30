from math import cos, sin

import numpy as np
from src.tracker import MAX_HYPOTHESES, Candidate, Matrix4, Tracker

TRUTH = np.array([[cos(0.7), 0, sin(0.7), 3], [0, 1, 0, 0.2], [-sin(0.7), 0, cos(0.7), -5], [0, 0, 0, 1]])


def test_consistent_localizations_win_and_stray_matches_are_suppressed() -> None:
    rng = np.random.default_rng(1)
    tracker = Tracker()
    stray_agreed = 0
    for i in range(40):
        odom = _odom(i)
        candidates = [_correct(odom, rng, 0.6)]
        if i % 4 == 3:
            candidates = [_wrong(rng, 0.7)]  # a stronger match somewhere else
        result = tracker.update(odom, candidates)
        if i % 4 == 3 and i > 3:
            stray_agreed += result.agreed
    best = tracker.best
    assert best is not None
    assert best.probability > 0.9
    assert _error(best.odom_from_map, _odom(39)) < 0.1
    assert stray_agreed == 0


def test_weak_candidate_that_fits_the_trajectory_is_selected_over_a_stronger_one_elsewhere() -> None:
    rng = np.random.default_rng(2)
    tracker = Tracker()
    for i in range(6):
        tracker.update(_odom(i), [_correct(_odom(i), rng, 0.7)])
    odom = _odom(6)
    weak = _correct(odom, rng, 0.08)
    result = tracker.update(odom, [_wrong(rng, 0.6), weak])
    assert result.agreed
    assert result.selected is weak


def test_a_wrong_first_match_is_replaced_after_a_few_consistent_ones() -> None:
    rng = np.random.default_rng(3)
    tracker = Tracker()
    tracker.update(_odom(0), [_wrong(rng, 0.9)])
    first = tracker.best
    for i in range(1, 4):
        tracker.update(_odom(i), [_correct(_odom(i), rng, 0.6)])
    best = tracker.best
    assert best is not None and best is not first
    assert best.probability > 0.8
    assert _error(best.odom_from_map, _odom(3)) < 0.15


def test_an_odometry_jump_is_followed_by_the_next_good_localization() -> None:
    rng = np.random.default_rng(5)
    tracker = Tracker()
    for i in range(8):
        tracker.update(_odom(i), [_correct(_odom(i), rng, 0.7)], now=float(i))
    # The client's odometry re-anchors: from frame 8 on, its world frame is shifted 5 m and turned 40°.
    shift = np.array([[cos(0.7), 0, sin(0.7), 5], [0, 1, 0, 0], [-sin(0.7), 0, cos(0.7), 1], [0, 0, 0, 1.0]])
    for i in range(8, 11):
        odom = shift @ _odom(i)
        truth_candidate = Candidate(np.linalg.inv(TRUTH) @ _odom(i), 0.7, 100, "retrieval")
        result = tracker.update(odom, [truth_candidate], now=float(i))
        assert result.agreed
    best = tracker.best
    assert best is not None and best.probability > 0.9
    assert tracker.jumps == 1
    estimated = np.linalg.inv(best.odom_from_map) @ (shift @ _odom(10))
    assert np.linalg.norm(estimated[:3, 3] - (np.linalg.inv(TRUTH) @ _odom(10))[:3, 3]) < 0.1


def test_one_localization_alone_is_not_confident() -> None:
    tracker = Tracker()
    tracker.update(_odom(0), [_correct(_odom(0), np.random.default_rng(4), 0.95)])
    best = tracker.best
    assert best is not None and best.probability <= 0.75


# Task #325: a view that looks like another place gives the same wrong pose in consecutive frames (on 11-29: 2.9-3.5 m
# off, 10-110 inliers). The shown alignment must not follow such a short burst.
OTHER = np.array([[cos(0.75), 0, sin(0.75), 5.5], [0, 1, 0, 0.2], [-sin(0.75), 0, cos(0.75), -4], [0, 0, 0, 1]])


def _established(rng: np.random.Generator, frames: int = 20) -> Tracker:
    tracker = Tracker()
    for i in range(frames):
        tracker.update(_odom(i), [_correct(_odom(i), rng, 0.6)], now=float(i))
    assert tracker.best is not None and tracker.best.probability > 0.95
    return tracker


def test_a_short_burst_of_consistent_wrong_matches_keeps_the_shown_alignment() -> None:
    rng = np.random.default_rng(6)
    tracker = _established(rng)
    for i in range(20, 22):  # two strong matches in a row at the same wrong alignment, none at the right one
        result = tracker.update(_odom(i), [_at(OTHER, _odom(i), 0.55)], now=float(i))
        assert not result.agreed
        best = tracker.best
        assert best is not None and _error(best.odom_from_map, _odom(i)) < 0.15
    for i in range(22, 26):  # the right alignment is seen again
        assert tracker.update(_odom(i), [_correct(_odom(i), rng, 0.6)], now=float(i)).agreed
    best = tracker.best
    assert best is not None and best.probability > 0.9 and _error(best.odom_from_map, _odom(25)) < 0.15
    assert tracker.switches == 0


def test_the_shown_alignment_changes_after_switch_frames_without_support() -> None:
    rng = np.random.default_rng(7)
    tracker = _established(rng)
    for i in range(20, 26):  # the old alignment was wrong: from now on only the other one is seen
        tracker.update(_odom(i), [_at(OTHER, _odom(i), 0.55)], now=float(i))
    best = tracker.best
    assert best is not None and best.probability > 0.9
    assert _error(best.odom_from_map, _odom(25), OTHER) < 0.15
    assert tracker.switches == 1


def test_a_fix_of_the_shown_alignment_restarts_the_count_of_the_other_one() -> None:
    rng = np.random.default_rng(8)
    tracker = _established(rng)
    for i in range(20, 32):  # two frames at the other alignment, then one weak fix of the shown one, and again
        candidates = [_correct(_odom(i), rng, 0.1)] if i % 3 == 2 else [_at(OTHER, _odom(i), 0.55)]
        tracker.update(_odom(i), candidates, now=float(i))
        best = tracker.best
        assert best is not None and _error(best.odom_from_map, _odom(i)) < 0.2
    assert tracker.switches == 0


# Task #345: after an app restart the camera pointed at the floor for 2 minutes (11-29 22:23Z). Weak wrong matches
# filled the hypothesis list and "unknown" fell to its floor; later strong matches were cut at once and gave no fix.
def test_strong_matches_after_many_weak_wrong_ones_give_a_fix() -> None:
    rng = np.random.default_rng(9)
    tracker = Tracker()
    for i in range(60):  # the floor: weak wrong matches (4-7 inliers)
        tracker.update(_odom(0), [_wrong(rng, 0.03), _wrong(rng, 0.03)], now=float(i))
    for i in range(60, 64):  # the phone is raised: first some moderate wrong matches (26-86 inliers)
        tracker.update(_odom(0), [_wrong(rng, 0.3)], now=float(i))
    assert len(tracker.hypotheses) == MAX_HYPOTHESES
    for i in range(64, 67):  # then strong correct ones
        tracker.update(_odom(i - 64), [_correct(_odom(i - 64), rng, 0.75)], now=float(i))
    best = tracker.best
    assert best is not None and best.probability > 0.9
    assert _error(best.odom_from_map, _odom(2)) < 0.15


# Task #347: in a gap between bursts the phone's odometry can turn its world frame about the phone (session e32f09f7
# on 11-29: 1-3 m wrong for 3.5 minutes; the correct frames after the gap had 62 and 63 inliers).
def _turned_about(odom: Matrix4, angle: float) -> Matrix4:
    """odometry-new-from-odometry-old: a turn of `angle` about the vertical axis through the phone at `odom`."""
    turn = np.array([[cos(angle), 0, sin(angle), 0], [0, 1, 0, 0], [-sin(angle), 0, cos(angle), 0], [0, 0, 0, 1.0]])
    to_phone = np.eye(4)
    to_phone[:3, 3] = odom[:3, 3]
    return to_phone @ turn @ np.linalg.inv(to_phone)


def test_after_a_frame_gap_two_moderate_fixes_of_a_turned_odometry_give_the_new_alignment() -> None:
    rng = np.random.default_rng(10)
    tracker = _established(rng)
    assert tracker.confident
    reanchor = _turned_about(_odom(19), 1.9)  # 110 deg, as in e32f09f7 21:08:07-21:08:37Z
    new_truth = reanchor @ TRUTH
    tracker.update(reanchor @ _odom(20), [_wrong(rng, 0.04)], now=50.0)  # first frame after a 30 s gap: no fix
    assert not tracker.confident  # stale: the next request retrieves the full set of images
    best = tracker.best
    assert best is not None and _error(best.odom_from_map, reanchor @ _odom(20)) < 0.3  # not changed by the gap alone
    for i in (21, 22):  # 62 and 63 inliers
        tracker.update(reanchor @ _odom(i), [_at(new_truth, reanchor @ _odom(i), 0.37)], now=50.0 + i - 20)
    best = tracker.best
    assert best is not None and best.probability > 0.8
    assert _error(best.odom_from_map, reanchor @ _odom(22), new_truth) < 0.15
    assert tracker.switches == 1


def test_after_a_frame_gap_and_a_fix_of_the_shown_alignment_a_short_wrong_burst_is_held() -> None:
    rng = np.random.default_rng(11)
    tracker = _established(rng)
    tracker.update(_odom(20), [_correct(_odom(20), rng, 0.6)], now=50.0)  # after the gap the shown one has a fix
    assert tracker.confident
    for i in (21, 22):  # then the same moderate wrong pose twice
        tracker.update(_odom(i), [_at(OTHER, _odom(i), 0.37)], now=50.0 + i - 20)
        best = tracker.best
        assert best is not None and _error(best.odom_from_map, _odom(i)) < 0.15
    assert tracker.switches == 0


def test_after_a_frame_gap_two_weak_wrong_matches_do_not_take_the_shown_alignment() -> None:
    rng = np.random.default_rng(12)
    tracker = _established(rng)
    for i in (20, 21):  # after the gap no fix, the same weak wrong pose (about 35 inliers) twice
        tracker.update(_odom(i), [_at(OTHER, _odom(i), 0.2)], now=30.0 + i)
        best = tracker.best
        assert best is not None and _error(best.odom_from_map, _odom(i)) < 0.15
    assert tracker.switches == 0


# Task #376: on 11-30 (#363 device test, map 57de7224) frames of 5-6 inliers turned the alignment by 85-173 deg at
# p 0.99: after an odometry jump a re-anchoring hypothesis had no heading gate and a gain of 1. A candidate of fewer
# than MIN_INLIERS inliers must not agree, and after a jump a turn of more than GATE_ANGLE_RAD must take a candidate of
# REANCHOR_TURN_CONFIDENCE.
def test_a_weak_candidate_does_not_agree_even_when_it_fits_the_trajectory() -> None:
    rng = np.random.default_rng(13)
    tracker = _established(rng)
    best = tracker.best
    assert best is not None
    fixes = best.fixes
    result = tracker.update(_odom(20), [_correct(_odom(20), rng, 0.05, inliers=6)], now=20.0)
    assert not result.agreed and result.selected is None
    assert best.fixes == fixes and _error(best.odom_from_map, _odom(20)) < 0.15


def test_a_seed_from_a_weak_candidate_starts_without_a_fix() -> None:
    tracker = Tracker()
    result = tracker.update(_odom(0), [_correct(_odom(0), np.random.default_rng(14), 0.05, inliers=6)], now=0.0)
    assert not result.agreed and result.selected is None
    best = tracker.best
    assert best is not None and best.fixes == 0 and best.last_fix is None and best.strongest == 0.0
    assert not tracker.confident


def test_after_an_odometry_jump_a_weak_candidate_does_not_take_the_alignment() -> None:
    rng = np.random.default_rng(15)
    tracker = Tracker()
    for i in range(8):
        tracker.update(_odom(i), [_correct(_odom(i), rng, 0.7)], now=float(i))
    # The odometry re-anchors (shifted 5 m, turned 40°); a weak match somewhere else must not replace the alignment.
    shift = np.array([[cos(0.7), 0, sin(0.7), 5], [0, 1, 0, 0], [-sin(0.7), 0, cos(0.7), 1], [0, 0, 0, 1.0]])
    for i in range(8, 11):
        result = tracker.update(shift @ _odom(i), [_wrong(rng, 0.04, inliers=6)], now=float(i))
        assert not result.agreed
        best = tracker.best
        assert best is not None and _error(best.odom_from_map, _odom(i)) < 0.3
    assert tracker.jumps == 1


def test_after_an_odometry_jump_a_moderate_candidate_does_not_turn_the_alignment() -> None:
    rng = np.random.default_rng(16)
    tracker = Tracker()
    for i in range(8):
        tracker.update(_odom(i), [_correct(_odom(i), rng, 0.7)], now=float(i))
    shift = np.array([[cos(0.7), 0, sin(0.7), 5], [0, 1, 0, 0], [-sin(0.7), 0, cos(0.7), 1], [0, 0, 0, 1.0]])
    # A candidate at the new alignment (turned 40°) with confidence below REANCHOR_TURN_CONFIDENCE must not take the
    # re-anchoring hypothesis at once (before the fix it did, with a gain of 1); the shown alignment stays.
    for i in range(8, 11):
        candidate = Candidate(np.linalg.inv(TRUTH) @ _odom(i), 0.3, 60, "retrieval")
        result = tracker.update(shift @ _odom(i), [candidate], now=float(i))
        assert not result.agreed
        best = tracker.best
        assert best is not None and _error(best.odom_from_map, _odom(i)) < 0.3


def _at(odom_from_map: Matrix4, odom: Matrix4, confidence: float) -> Candidate:
    return Candidate(np.linalg.inv(odom_from_map) @ odom, confidence, 110, "prior")


def _odom(i: int) -> Matrix4:
    a = i * 0.1
    return np.array([[cos(a), 0, sin(a), i * 0.3], [0, 1, 0, 1.4], [-sin(a), 0, cos(a), i * 0.1], [0, 0, 0, 1]])


def _correct(odom: Matrix4, rng: np.random.Generator, confidence: float, inliers: int = 100) -> Candidate:
    m = np.linalg.inv(TRUTH) @ odom
    m[:3, 3] += rng.uniform(-0.05, 0.05, 3)
    return Candidate(m, confidence, inliers, "retrieval")


def _wrong(rng: np.random.Generator, confidence: float, inliers: int = 100) -> Candidate:
    a = rng.uniform(0, 6)
    m = np.array([[cos(a), 0, sin(a), 0], [0, 1, 0, 0], [-sin(a), 0, cos(a), 0], [0, 0, 0, 1.0]])
    m[:3, 3] = [rng.uniform(0, 20), 0, rng.uniform(0, 20)]
    return Candidate(m, confidence, inliers, "retrieval")


def _error(odom_from_map: Matrix4, odom: Matrix4, truth_from_map: Matrix4 = TRUTH) -> float:
    estimated = np.linalg.inv(odom_from_map) @ odom
    truth = np.linalg.inv(truth_from_map) @ odom
    return float(np.linalg.norm(estimated[:3, 3] - truth[:3, 3]))
