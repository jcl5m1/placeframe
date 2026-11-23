"""Plausibility gate of a single-frame pose, after the confidence gate (task #160 of the placeframe-insta360 worklog).

The placeholder confidence is a function of the PnP inlier count alone (38 inliers pass). On the OverMaps360 phone
photos (50 scenes, 2,000 photos), 87 poses 2-150 m from the right place passed it. Most of them have their inliers on a
small part of the image: a sign, a window, a patch of a facade that looks the same at another place. Some (scene
5bb3848a) see a distant facade that the map has at two places 110 m apart; their pose is 33-40 m from every retrieved
map image and only a small part of the correspondences agree with it.

Two rules, offline on the same photos: (1) the inliers' convex hull covers at least 3% of the image; (2) a pose more
than 25 m from every retrieved image needs an inlier ratio of at least 0.5. They refuse 72 of the 87 wrong poses and
13 of 1,381 right ones (0.9%).

The gate is set with one environment variable, LOCALIZER_POSE_GATE: "default" (DEFAULT_RULE), or comma-separated
name=value pairs, for example "min_coverage=0.03,far_distance_m=25,far_min_inlier_ratio=0.5". Empty, unset or "off":
no gate, the behaviour before #160.
"""

from __future__ import annotations

from dataclasses import dataclass, fields
from os import environ

import numpy as np

ENV = "LOCALIZER_POSE_GATE"


@dataclass(frozen=True)
class PoseGate:
    min_coverage: float = 0.0  # convex hull of the inliers in the image / image area
    min_inlier_ratio: float = 0.0  # inliers / 2D-3D correspondences, for every pose
    # A pose farther than far_distance_m (map units: metres in a metric map) from the camera centre of every
    # retrieved image needs an inlier ratio of at least far_min_inlier_ratio. 0: no such rule.
    far_distance_m: float = 0.0
    far_min_inlier_ratio: float = 0.0

    @property
    def active(self) -> bool:
        return (
            self.min_coverage > 0
            or self.min_inlier_ratio > 0
            or (self.far_distance_m > 0 and self.far_min_inlier_ratio > 0)
        )

    @classmethod
    def parse(cls, text: str | None) -> PoseGate:
        text = (text or "").strip()
        if not text or text == "off":
            return cls()
        if text == "default":
            return DEFAULT_RULE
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
    ) -> list[str]:
        """The reasons the pose fails the gate; empty when it passes. camera_centre: the pose's camera centre;
        retrieved_centres (k x 3): the camera centres of the retrieved map images; both in the map frame."""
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
        return out


DEFAULT_RULE = PoseGate(min_coverage=0.03, far_distance_m=25.0, far_min_inlier_ratio=0.5)
