"""Plausibility gate of a single-frame pose, after the confidence gate (task #160 of the placeframe-insta360 worklog).

The placeholder confidence is a function of the PnP inlier count alone (38 inliers pass). On the OverMaps360 phone
photos (50 scenes, 2,000 photos), 87 poses 2-150 m from the right place passed it. Most of them have their inliers on a
small part of the image: a sign, a window, a patch of a facade that looks the same at another place. Some (scene
5bb3848a) see a distant facade that the map has at two places 110 m apart; their pose is 33-40 m from every retrieved
map image and only a small part of the correspondences agree with it.

Two rules, offline on the same photos: (1) the inliers' convex hull covers at least 3% of the image; (2) a pose more
than 25 m from every retrieved image needs an inlier ratio of at least 0.5. They refuse 72 of the 87 wrong poses and
13 of 1,381 right ones (0.9%).

Task #468 (report research/pose_gate_false_accepts.md in placeframe-insta360): on 2,040 views of a 360 recording of
Union Station (Washington) against two maps of a part of it, the #160 rule accepted 9% of the queries from places
that the map does not have, and more than 1 in 4 accepted poses on the map was at a wrong place. Most wrong poses have strong
evidence: the hall has two equal ends and a row of equal bays, and the image fits a second place. Three more rules
(TIGHT_RULE): a coverage of 5%; inliers in 3 or more cells of a 4 x 4 grid on the image; and a pose is refused when
the correspondences that are not its inliers give a second pose, more than 2 m away, with more than half as many
inliers (the image fits two places). STRICT_RULE also asks a coverage of 10% from a pose with fewer than 300 inliers.

The gate is set with one environment variable, LOCALIZER_POSE_GATE: a named rule ("default": DEFAULT_RULE, "tight":
TIGHT_RULE, "strict": STRICT_RULE), or comma-separated name=value pairs, for example
"min_coverage=0.03,far_distance_m=25,far_min_inlier_ratio=0.5". Empty, unset or "off": no gate, the behaviour
before #160.
"""

from __future__ import annotations

from dataclasses import dataclass, fields
from os import environ

import numpy as np

from .pose_signals import GRID

ENV = "LOCALIZER_POSE_GATE"


@dataclass(frozen=True)
class PoseGate:
    min_coverage: float = 0.0  # convex hull of the inliers in the image / image area
    min_inlier_ratio: float = 0.0  # inliers / 2D-3D correspondences, for every pose
    # A pose farther than far_distance_m (map units: metres in a metric map) from the camera centre of every
    # retrieved image needs an inlier ratio of at least far_min_inlier_ratio. 0: no such rule.
    far_distance_m: float = 0.0
    far_min_inlier_ratio: float = 0.0
    # Cells of the pose_signals.GRID x GRID grid on the image that hold inliers (pose_signals.spread_signals), for
    # every pose. 0: no such rule.
    min_grid_cells: float = 0.0
    # Weak evidence: a pose with fewer than weak_inliers inliers needs an inlier ratio of weak_min_inlier_ratio, a
    # coverage of weak_min_coverage and weak_min_grid_cells grid cells with inliers. 0: no such rule.
    weak_inliers: float = 0.0
    weak_min_inlier_ratio: float = 0.0
    weak_min_coverage: float = 0.0
    weak_min_grid_cells: float = 0.0
    # Two places: the correspondences that are not inliers of the pose give a second pose (pose_signals.py). The
    # pose is refused when the second pose has more than second_max_ratio times its inliers and is more than
    # second_min_distance_m away: the image fits two places and the localizer cannot tell which. 0: no such rule
    # (and no second pose estimation).
    second_max_ratio: float = 0.0
    second_min_distance_m: float = 0.0

    @property
    def active(self) -> bool:
        return (
            self.min_coverage > 0
            or self.min_inlier_ratio > 0
            or (self.far_distance_m > 0 and self.far_min_inlier_ratio > 0)
            or self.min_grid_cells > 0
            or self.weak
            or self.needs_second_pose
        )

    @property
    def weak(self) -> bool:
        return self.weak_inliers > 0 and (
            self.weak_min_inlier_ratio > 0 or self.weak_min_coverage > 0 or self.weak_min_grid_cells > 0
        )

    @property
    def needs_second_pose(self) -> bool:
        return self.second_max_ratio > 0

    @classmethod
    def parse(cls, text: str | None) -> PoseGate:
        text = (text or "").strip()
        if not text or text == "off":
            return cls()
        if text in NAMED_RULES:
            return NAMED_RULES[text]
        names = {f.name for f in fields(cls)}
        values: dict[str, float] = {}
        for part in text.split(","):
            name, sep, value = part.partition("=")
            name = name.strip()
            if not sep or name not in names:
                raise ValueError(f"{ENV}: unknown setting {part!r}; known: {', '.join(sorted(names))}")
            try:
                values[name] = float(value)
            except ValueError as e:
                raise ValueError(f"{ENV}: bad value in {part!r}") from e
        return cls(**values)

    @classmethod
    def from_environment(cls) -> PoseGate:
        return cls.parse(environ.get(ENV))

    def refusals(
        self,
        num_inliers: int,
        num_correspondences: int,
        coverage: float,
        camera_centre: np.ndarray,
        retrieved_centres: np.ndarray,
        grid_cells: float | None = None,
    ) -> list[str]:
        """The reasons the pose fails the gate; empty when it passes. camera_centre: the pose's camera centre;
        retrieved_centres (k x 3): the camera centres of the retrieved map images; both in the map frame.
        grid_cells: pose_signals.spread_signals; None: the rules that use it are not applied. The two-places rule
        is apart (second_pose_refusals), so the second pose is estimated only for a pose that passes these rules."""
        out: list[str] = []
        ratio = num_inliers / num_correspondences if num_correspondences else 0.0
        if coverage < self.min_coverage:
            out.append(f"inliers cover {100 * coverage:.1f}% of the image (min {100 * self.min_coverage:g}%)")
        if ratio < self.min_inlier_ratio:
            out.append(f"inlier ratio {ratio:.2f} (min {self.min_inlier_ratio:g})")
        if self.far_distance_m > 0 and self.far_min_inlier_ratio > 0 and len(retrieved_centres):
            d = float(np.linalg.norm(np.asarray(retrieved_centres) - np.asarray(camera_centre), axis=1).min())
            if d > self.far_distance_m and ratio < self.far_min_inlier_ratio:
                out.append(
                    f"{d:.0f} m from the nearest retrieved image (over {self.far_distance_m:g} m) with inlier ratio "
                    f"{ratio:.2f} (min {self.far_min_inlier_ratio:g} there)"
                )
        if grid_cells is not None and grid_cells < self.min_grid_cells:
            out.append(f"inliers in {grid_cells:g} of {GRID * GRID} image cells (min {self.min_grid_cells:g})")
        if self.weak and num_inliers < self.weak_inliers:
            weak: list[str] = []
            if ratio < self.weak_min_inlier_ratio:
                weak.append(f"inlier ratio {ratio:.2f} (min {self.weak_min_inlier_ratio:g})")
            if coverage < self.weak_min_coverage:
                weak.append(f"coverage {100 * coverage:.1f}% (min {100 * self.weak_min_coverage:g}%)")
            if grid_cells is not None and grid_cells < self.weak_min_grid_cells:
                weak.append(f"inliers in {grid_cells:g} image cells (min {self.weak_min_grid_cells:g})")
            if weak:
                out.append(f"weak evidence, {num_inliers} inliers (under {self.weak_inliers:g}): " + ", ".join(weak))
        return out

    def second_pose_refusals(self, second_ratio: float, second_distance_m: float) -> list[str]:
        """second_ratio: inliers of the second pose / inliers of the pose; second_distance_m: between the two camera
        centres (pose_signals.second_pose_signals)."""
        if (
            self.needs_second_pose
            and second_ratio > self.second_max_ratio
            and second_distance_m > self.second_min_distance_m
        ):
            reason = (
                f"two places: a second pose {second_distance_m:.0f} m away has {second_ratio:.2f} of the inliers "
                f"(max {self.second_max_ratio:g})"
            )
            return [reason]
        return []


DEFAULT_RULE = PoseGate(min_coverage=0.03, far_distance_m=25.0, far_min_inlier_ratio=0.5)
# Task #468: the #160 rule with a higher coverage, inliers in 3 or more of the 16 image cells, and the two-places rule.
TIGHT_RULE = PoseGate(
    min_coverage=0.05,
    far_distance_m=25.0,
    far_min_inlier_ratio=0.5,
    min_grid_cells=3,
    second_max_ratio=0.5,
    second_min_distance_m=2.0,
)
# TIGHT_RULE, and a pose with fewer than 300 inliers needs a coverage of 10%. Off-map queries accepted: 2.1%
# (TIGHT_RULE 5.2%, DEFAULT_RULE 9.2%); it refuses about 1 in 8 right single-frame phone poses (task #468).
STRICT_RULE = PoseGate(
    min_coverage=0.05,
    far_distance_m=25.0,
    far_min_inlier_ratio=0.5,
    min_grid_cells=3,
    second_max_ratio=0.5,
    second_min_distance_m=2.0,
    weak_inliers=300,
    weak_min_coverage=0.1,
)
NAMED_RULES = {"default": DEFAULT_RULE, "tight": TIGHT_RULE, "strict": STRICT_RULE}
