from __future__ import annotations

from dataclasses import dataclass, field
from math import exp, pi, sqrt
from threading import Lock
from time import monotonic
from typing import Any

import numpy as np
from scipy.spatial.transform import Rotation

# Tracking a moving client from noisy, sometimes wrong localizations (a similar-looking view elsewhere in the map).
#
# The client sends the pose of each frame in its own odometry frame (ARCore/ARKit world, metres). The estimated
# quantity is the alignment odometry-from-map: it stays fixed while the device moves (up to slow odometry drift),
# so every correct localization measures the same alignment and a wrong one measures a different one.
#
# Each hypothesis is one candidate alignment with an isotropic Kalman variance (metres², at the device) and a
# probability. A frame's candidate poses update every hypothesis they agree with (the best-fitting candidate is
# fused, the hypothesis' probability rises); hypotheses with no agreeing candidate treat the frame's matches as
# false. "Unknown" is the probability that the device is somewhere no hypothesis covers (uniform over the map): it
# seeds a new hypothesis from each candidate, so consistent localizations elsewhere take over after two or three
# frames while a single stray match never does, and weak candidates that agree with the predicted trajectory still
# count.
#
# The shown hypothesis (task #325): false matches are not independent from frame to frame. A view that looks like
# another place gives the same wrong pose in two or three frames in a row. One agreeing frame changes the odds by a
# factor of about 1,000 (term / clutter), so two or three such frames took the track from an alignment held for
# minutes (short wrong jumps on 11-29: 2.3-3.5 m, 10-110 inliers; later strong fixes returned to the old alignment).
# Thus the tracker shows (returns, and predicts with) one hypothesis and keeps it while another one is more probable,
# until one of these:
#   - the other one agreed with SWITCH_FRAMES frames in which the shown one agreed with none;
#   - the shown one has no fix in the last HOLD_S seconds and the other one has a strong fix (STRONG_CONFIDENCE). The
#     app sends frames in bursts about 30 s apart, and the phone's odometry can re-anchor in a gap without a step that
#     _predict sees; then the first strong fix after the gap is a correct relocalization;
#   - the shown one is not established: fewer than ESTABLISHED_FIXES fixes, or 2 fixes and none of
#     ESTABLISHED_CONFIDENCE (the first lock follows the most probable hypothesis at once);
#   - the shown one is stale (no fix since the last frame gap, GAP_S) and the other one agreed with
#     STALE_SWITCH_FRAMES frames and has a fix of STALE_CONFIDENCE.
#
# After a frame gap (task #347): in the gaps between bursts, the phone's odometry often turns its world frame (on
# 11-29: 9 of 24 pairs of strong fixes on the two sides of a gap differ by more than 15 deg, 7 by more than 1 m; in a
# burst 8 of 109, most of them false matches). The turn is about the phone, so the old alignment is near the truth
# at first and goes wrong as the phone moves. In session e32f09f7 the shown alignment was 1-3 m wrong for 3.5 minutes
# (21:08:48-21:12:12Z): the phone was still at a place with few matches; the only correct frames (62 and 63 inliers)
# were too weak for the rules above, a seed started at MIN_UNKNOWN, and the confident request retrieved only 6
# images near the wrong prediction (the 62-inlier image was not in them). Thus a stale shown hypothesis (no fix
# since the last gap) is not confident, seeds from candidates of STALE_CONFIDENCE start at STALE_UNKNOWN, and
# the switch rule above applies. A gap is not a re-anchor: the shown one stays until a fix shows the new alignment.
# The shown hypothesis is not dropped while it is shown, and its own probability is returned (it falls while the
# other one gets support, so the client sees the doubt).

Vector3 = np.ndarray[tuple[int], np.dtype[np.float64]]
Matrix4 = np.ndarray[tuple[int, int], np.dtype[np.float64]]

MAP_VOLUME_M3 = 2000.0  # spread of a false match: uniform over a house-sized map
MAX_CORRECT_PROBABILITY = 0.75  # one localization alone never makes a hypothesis confident
MIN_CORRECT_PROBABILITY = 0.02
MIN_UNKNOWN = 0.01  # always allow for being somewhere else
DRIFT_M2_PER_M = 0.002  # alignment variance added per metre moved (≈ 4.5 cm after 1 m)
GATE_SIGMAS = 3.0
GATE_ANGLE_RAD = 15 * pi / 180
MERGE_DISTANCE_M = 0.5
MERGE_ANGLE_RAD = 10 * pi / 180
MAX_HYPOTHESES = 8
MIN_HYPOTHESIS_PROBABILITY = 1e-4
SESSION_TTL_S = 15 * 60
CONFIDENT_PROBABILITY = 0.95
# Faster than anyone walks: the client's odometry re-anchored itself (ARCore/ARKit correct their world frame after
# relocalizing; seen as a 5 m step in one second), so every alignment is off by about the jump.
JUMP_SPEED_M_S = 3.0
JUMP_MIN_M = 1.0
# The switch rule of the shown hypothesis (above). On the 39 tracked sessions of 11-29 (1,612 frames, offline replay,
# research/tracker_jumps in placeframe-insta360): SWITCH_FRAMES 3 kept 2 wrong jumps, 4 and 5 none (5 showed fewer
# frames as localized); HOLD_S 5 kept 1 wrong jump, 10-15 none, 20 delayed a relocalization by one burst (30 s).
SWITCH_FRAMES = 4  # 0 or 1: off (the most probable hypothesis is shown)
HOLD_S = 10.0
STRONG_CONFIDENCE = 0.5  # about 100 inliers
ESTABLISHED_FIXES = 3
ESTABLISHED_CONFIDENCE = 0.9  # about 600 inliers
# After a frame gap (task #347, the rule at the top of this file). On the 39 tracked sessions of 11-29 (offline replay):
# GAP_S 5 gave 2 wrong jumps (frames 5 s apart in one burst), 10-15 none, 20 one relocalization less. STALE_UNKNOWN
# 0.05-0.2 gave the same result. Without one of the three changes (STALE_UNKNOWN 0.01, STALE_SWITCH_FRAMES 0 or 3,
# STALE_CONFIDENCE 0.4) the fix in e32f09f7 does not come; STALE_CONFIDENCE 0.2 delayed one relocalization by 3.6 s.
GAP_S = 10.0  # no frame for this time: a gap, the odometry can re-anchor in it
STALE_UNKNOWN = 0.1  # the start probability of a seed from a candidate of STALE_CONFIDENCE while the shown one is stale
STALE_SWITCH_FRAMES = 2  # 0: off
STALE_CONFIDENCE = 0.3  # about 50 inliers
# Weak candidates (task #376). On 11-30 (#363 device test, map 57de7224) frames of 5-6 inliers turned the alignment by
# 85-173 deg at p 0.99: after an odometry jump (the test sent 3 s of walking each second, so the odometry moved faster
# than JUMP_SPEED_M_S), a re-anchoring hypothesis had no heading gate and a gain of 1, and a 3 m gate (the jump added to
# its variance). The first candidate in the gate replaced the alignment, and its variance became the candidate's.
# On the 39 tracked sessions of 11-29, against the reference alignment of each frame (research/tracker376 in
# placeframe-insta360): of the candidates with fewer than 12 inliers, 0-7 % were right, and almost all wrong ones were
# turned by more than 15 deg; 12-14 inliers: 21 % right; 15-19: 32 %.
# Thus a candidate with fewer than MIN_INLIERS inliers does not agree and does not update a hypothesis. A seed from one
# starts without a fix (fixes=0, last_fix=None, strongest=0): it keeps the place for a later candidate of MIN_INLIERS
# to confirm, but alone it cannot agree, become established or confident, or turn the shown alignment.
# After an odometry jump, only a candidate of REANCHOR_TURN_CONFIDENCE can turn an alignment by more than
# GATE_ANGLE_RAD.
MIN_INLIERS = 12
REANCHOR_TURN_CONFIDENCE = STRONG_CONFIDENCE


@dataclass
class Candidate:
    map_from_camera: Matrix4
    confidence: float
    num_inliers: int
    source: str  # "retrieval" or "prior" (images near the predicted pose)
    landmarks: Any = None  # landmarks.FrameLandmarks of the candidate (task #352); the tracker does not use it


@dataclass
class Hypothesis:
    odom_from_map: Matrix4
    variance: float
    probability: float
    fixes: int = 1
    reanchoring: bool = False  # after an odometry jump: a turn takes a strong candidate (REANCHOR_TURN_CONFIDENCE)
    streak: int = 1  # frames that agreed with this hypothesis since the shown one last agreed
    last_fix: float | None = None  # time of the last frame that agreed with it
    strongest: float = 0.0  # highest confidence of the candidates that agreed with it


@dataclass
class FrameResult:
    agreed: bool  # a candidate of this frame agreed with the shown hypothesis
    selected: Candidate | None  # that candidate


@dataclass
class Tracker:
    hypotheses: list[Hypothesis] = field(default_factory=list)
    unknown: float = 1.0
    last_odom_position: Vector3 | None = None
    last_time: float | None = None
    jumps: int = 0
    last_seen: float = field(default_factory=monotonic)
    agreed: int = 0
    disagreed: int = 0
    tile: str | None = None  # a tiled place: the tile that the last frame was matched against (main.py, tiles.py)
    shown: Hypothesis | None = None
    switches: int = 0  # changes of the shown hypothesis after the first lock
    held: int = 0  # frames in which a more probable hypothesis was not shown
    gap_end: float | None = None  # time of the first frame after the last frame gap (GAP_S)

    def stale(self, h: Hypothesis | None) -> bool:
        """True if `h` has no fix since the last frame gap: the odometry can have re-anchored, so `h` can be wrong."""
        return h is not None and self.gap_end is not None and (h.last_fix is None or h.last_fix < self.gap_end)

    @property
    def best(self) -> Hypothesis | None:
        """The shown hypothesis: the one the client gets and the prediction uses."""
        if self.shown is not None and any(h is self.shown for h in self.hypotheses):
            return self.shown
        return self.most_probable

    @property
    def most_probable(self) -> Hypothesis | None:
        return max(self.hypotheses, key=lambda h: h.probability, default=None)

    @property
    def confident(self) -> bool:
        best = self.best
        # A stale track is not confident: the localizer then retrieves the full RETRIEVAL_TOP_K images (tracked.py), not
        # only the images near a prediction that can be wrong after a re-anchor.
        return (
            best is not None and best.probability >= CONFIDENT_PROBABILITY and best.fixes >= 3 and not self.stale(best)
        )

    def predicted_map_from_camera(self, odom_from_camera: Matrix4, min_probability: float = 0.5) -> Matrix4 | None:
        best = self.best
        if best is None or best.probability < min_probability:
            return None
        return np.linalg.inv(best.odom_from_map) @ odom_from_camera

    def update(self, odom_from_camera: Matrix4, candidates: list[Candidate], now: float | None = None) -> FrameResult:
        self.last_seen = monotonic()
        self._predict(odom_from_camera[:3, 3], self.last_seen if now is None else now)
        clutter = 1 / MAP_VOLUME_M3
        stale = self.stale(self.best)
        selected: dict[int, Candidate] = {}
        likelihoods: list[float] = []
        for h in self.hypotheses:
            best_term, best_candidate, best_gain_input = 0.0, None, None
            for c in candidates:
                if c.num_inliers < MIN_INLIERS:  # a weak candidate does not agree (task #376)
                    continue
                p = _correct_probability(c.confidence)
                noise = _measurement_variance(c.confidence)
                predicted = h.odom_from_map @ c.map_from_camera  # where h puts the device for this candidate
                s = h.variance + noise
                d2 = float(np.sum((predicted[:3, 3] - odom_from_camera[:3, 3]) ** 2))
                turned = _angle(predicted, odom_from_camera) > GATE_ANGLE_RAD
                # After an odometry jump, a turn needs a strong candidate (task #376).
                angle_gated = turned and (not h.reanchoring or c.confidence < REANCHOR_TURN_CONFIDENCE)
                if d2 > GATE_SIGMAS**2 * s or angle_gated:
                    continue
                term = p * exp(-0.5 * d2 / s) / (2 * pi * s) ** 1.5
                if term > best_term:
                    best_term, best_candidate, best_gain_input = term, c, (predicted, s)
            if best_candidate is None or best_gain_input is None:
                likelihoods.append(clutter)  # under h every candidate of this frame is a false match
                continue
            p = _correct_probability(best_candidate.confidence)
            likelihoods.append((1 - p) * clutter + best_term)
            predicted, s = best_gain_input
            gain = 1.0 if h.reanchoring else h.variance / s  # Kalman gain; a re-anchoring takes the new alignment
            h.odom_from_map = _nudge(predicted, odom_from_camera, gain) @ h.odom_from_map
            h.variance = _measurement_variance(best_candidate.confidence) if h.reanchoring else h.variance * (1 - gain)
            h.reanchoring = False
            h.fixes += 1
            h.last_fix = self.last_time
            h.strongest = max(h.strongest, best_candidate.confidence)
            selected[id(h)] = best_candidate
        shown = self.best
        shown_agreed = shown is not None and id(shown) in selected
        for h, likelihood in zip(self.hypotheses, likelihoods):
            h.probability *= likelihood
            h.streak = 0 if shown_agreed and h is not shown else h.streak + (id(h) in selected)
        # Under "unknown", each candidate is correct (a new place, density 1/volume) or false (also 1/volume).
        probabilities = [_correct_probability(c.confidence) for c in candidates]
        scale = 1 / max(1.0, sum(probabilities))
        seeds = [
            (
                Hypothesis(
                    odom_from_camera @ np.linalg.inv(c.map_from_camera),
                    _measurement_variance(c.confidence),
                    (max(self.unknown, STALE_UNKNOWN) if stale and c.confidence >= STALE_CONFIDENCE else self.unknown)
                    * clutter
                    * p
                    * scale,  # after a gap, a good candidate starts from more than MIN_UNKNOWN
                    fixes=0 if c.num_inliers < MIN_INLIERS else 1,
                    last_fix=None if c.num_inliers < MIN_INLIERS else self.last_time,
                    strongest=c.confidence if c.num_inliers >= MIN_INLIERS else 0.0,
                ),
                c,
            )
            for c, p in zip(candidates, probabilities)
        ]
        self.hypotheses += [h for h, _ in seeds]
        self.unknown *= clutter * (1 - sum(probabilities) * scale)
        self._normalize()
        merged_into = self._merge(odom_from_camera[:3, 3])
        best = self._choose_shown(merged_into.get(id(shown), shown) if shown is not None else None)
        chosen = selected.get(id(best)) if best is not None else None
        if best is not None and chosen is None:
            chosen = next(
                (c for h, c in seeds if merged_into.get(id(h), h) is best and c.num_inliers >= MIN_INLIERS), None
            )
        agreed = chosen is not None
        if candidates:
            self.agreed += agreed
            self.disagreed += not agreed
        return FrameResult(agreed, chosen)

    # The shown hypothesis after a frame (the rule at the top of this file): `previous`, after the merge, or the most
    # probable one.
    def _choose_shown(self, previous: Hypothesis | None) -> Hypothesis | None:
        top = self.most_probable
        kept = previous if previous is not None and any(h is previous for h in self.hypotheses) else None
        recent = (
            kept is not None
            and kept.last_fix is not None
            and self.last_time is not None
            and self.last_time - kept.last_fix <= HOLD_S
        )
        established = kept is not None and (
            kept.fixes >= ESTABLISHED_FIXES or (kept.fixes >= 2 and kept.strongest >= ESTABLISHED_CONFIDENCE)
        )
        if kept is None or top is None or top is kept or not established:
            self.shown = top
        elif (
            top.streak >= SWITCH_FRAMES
            or (not recent and top.strongest >= STRONG_CONFIDENCE)
            or self._stale_switch(kept, top)
        ):
            self.shown = top
            self.switches += 1
        else:
            self.shown = kept
            self.held += 1
        return self.shown

    # The shown one is stale and the other one has STALE_SWITCH_FRAMES agreeing frames and a fix of STALE_CONFIDENCE.
    def _stale_switch(self, kept: Hypothesis, top: Hypothesis) -> bool:
        return self.stale(kept) and 0 < STALE_SWITCH_FRAMES <= top.streak and top.strongest >= STALE_CONFIDENCE

    def _predict(self, position: Vector3, now: float) -> None:
        if self.last_odom_position is not None and self.last_time is not None:
            moved = float(np.linalg.norm(position - self.last_odom_position))
            speed = moved / max(now - self.last_time, 0.05)
            jumped = moved > JUMP_MIN_M and speed > JUMP_SPEED_M_S
            self.jumps += jumped
            if now - self.last_time > GAP_S:
                self.gap_end = now
            for h in self.hypotheses:
                h.variance += moved**2 if jumped else DRIFT_M2_PER_M * moved
                h.reanchoring = h.reanchoring or jumped
        self.last_odom_position = position.copy()
        self.last_time = now

    def _normalize(self) -> None:
        total = self.unknown + sum(h.probability for h in self.hypotheses)
        if total <= 0:
            self.hypotheses.clear()
            self.unknown = 1.0
            return
        self.unknown /= total
        for h in self.hypotheses:
            h.probability /= total
        if self.unknown < MIN_UNKNOWN:
            scale = (1 - MIN_UNKNOWN) / (1 - self.unknown)
            for h in self.hypotheses:
                h.probability *= scale
            self.unknown = MIN_UNKNOWN

    # Hypotheses describing the same alignment (compared at the device) become one; unlikely ones are dropped.
    # Returns which hypothesis each merged one went into.
    def _merge(self, at: Vector3) -> dict[int, Hypothesis]:
        self.hypotheses.sort(key=lambda h: -h.probability)
        kept: list[Hypothesis] = []
        merged_into: dict[int, Hypothesis] = {}
        for h in self.hypotheses:
            same = next((k for k in kept if _same_alignment(k.odom_from_map, h.odom_from_map, at)), None)
            if same is None:
                kept.append(h)
                continue
            same.probability += h.probability
            same.fixes = max(same.fixes, h.fixes)
            same.streak = max(same.streak, h.streak)
            same.strongest = max(same.strongest, h.strongest)
            same.last_fix = max((t for t in (same.last_fix, h.last_fix) if t is not None), default=None)
            merged_into[id(h)] = same
        kept = [h for h in kept if h.probability >= MIN_HYPOTHESIS_PROBABILITY or h is self.shown]
        # A hypothesis with a strong fix goes before the ones with only weak fixes (task #345). Before, the list was cut
        # by probability alone. On 11-29 22:23Z the camera pointed at the floor for 2 minutes after an app restart: 8
        # hypotheses of 4-7 inliers filled the list, "unknown" fell to MIN_UNKNOWN, and a new seed (at most
        # MIN_UNKNOWN × 0.75) was less probable than all 8, so 10 later frames of 140-676 inliers in the kitchen were
        # cut at once and gave no fix in 3 minutes of walking. Weak candidates are not changed: they do not take a
        # place from a hypothesis that is more probable.
        kept.sort(key=lambda h: h.strongest < STRONG_CONFIDENCE)  # stable: by probability in each group
        if any(h is self.shown for h in kept[MAX_HYPOTHESES:]):
            kept = [h for h in kept if h is not self.shown][: MAX_HYPOTHESES - 1] + [self.shown]
        self.hypotheses = kept[:MAX_HYPOTHESES]
        return merged_into


class Sessions:
    def __init__(self) -> None:
        self._trackers: dict[tuple[str, str], Tracker] = {}
        self._lock = Lock()  # requests for different sessions run on several threads

    def get(self, session_id: str, reconstruction_id: str) -> Tracker:
        now = monotonic()
        with self._lock:
            for key in [k for k, t in self._trackers.items() if now - t.last_seen > SESSION_TTL_S]:
                del self._trackers[key]
            return self._trackers.setdefault((session_id, reconstruction_id), Tracker())


def _correct_probability(confidence: float) -> float:
    return min(MAX_CORRECT_PROBABILITY, max(MIN_CORRECT_PROBABILITY, confidence))


def _measurement_variance(confidence: float) -> float:
    return (0.1 + 0.3 * (1 - min(1.0, max(0.0, confidence)))) ** 2


def _angle(a: Matrix4, b: Matrix4) -> float:
    return float(Rotation.from_matrix(a[:3, :3].T @ b[:3, :3]).magnitude())


# The rigid motion that moves `source` the fraction `gain` of the way to `target`, rotating about source's position.
def _nudge(source: Matrix4, target: Matrix4, gain: float) -> Matrix4:
    rotation = Rotation.from_rotvec(Rotation.from_matrix(target[:3, :3] @ source[:3, :3].T).as_rotvec() * gain)
    motion = np.eye(4)
    motion[:3, :3] = rotation.as_matrix()
    position = source[:3, 3]
    motion[:3, 3] = position + gain * (target[:3, 3] - position) - motion[:3, :3] @ position
    return motion


def _same_alignment(a: Matrix4, b: Matrix4, at: Vector3) -> bool:
    difference = a @ np.linalg.inv(b)  # identity when the alignments agree
    moved = difference[:3, :3] @ at + difference[:3, 3] - at
    return float(np.linalg.norm(moved)) <= MERGE_DISTANCE_M and _angle(difference, np.eye(4)) <= MERGE_ANGLE_RAD


def pose_from_quaternion(translation: list[float], quaternion_xyzw: list[float]) -> Matrix4:
    m = np.eye(4)
    m[:3, :3] = Rotation.from_quat(quaternion_xyzw).as_matrix()
    m[:3, 3] = translation
    return m


def sigma(h: Hypothesis) -> float:
    return sqrt(h.variance)
