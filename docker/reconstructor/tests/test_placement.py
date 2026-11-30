"""Task #293: the all-frames placement of a tile (SPEC decision D3). The similarity fit to the priors of all frames
gives back a known world_from_map, leaves out frames with bad priors, and keeps the roll of a straight walk."""

from __future__ import annotations

import json
import tempfile
import unittest
from pathlib import Path

import numpy as np
from scipy.spatial.transform import Rotation

from reconstructor.colmap import (
    PLACEMENT_ALL_FRAMES,
    PLACEMENT_FIRST_FRAME,
    TILE_FILE,
    _placement,
    prior_similarity,
)


def _scene(centres: np.ndarray, seed: int = 0):
    rng = np.random.default_rng(seed)
    n = len(centres)
    world_rotations = Rotation.from_euler("y", rng.uniform(-180, 180, (n, 1)), degrees=True).as_matrix()
    scale, rotation, translation = 0.37, Rotation.from_rotvec([0.3, -1.1, 0.4]).as_matrix(), np.array([5.0, -2.0, 9.0])
    # map = inverse(world_from_map) applied to the world poses
    map_centres = ((centres - translation) @ rotation) / scale
    map_rotations = np.einsum("ji,njk->nik", rotation, world_rotations)
    return world_rotations, map_centres, map_rotations, (scale, rotation, translation)


class PriorSimilarityTest(unittest.TestCase):
    def test_recovers_world_from_map(self) -> None:
        rng = np.random.default_rng(1)
        centres = np.column_stack([rng.uniform(0, 40, 200), rng.normal(0, 0.05, 200), rng.uniform(0, 15, 200)])
        world_r, map_c, map_r, (s, R, t) = _scene(centres)
        fit = prior_similarity(centres, world_r, map_c, map_r)
        self.assertAlmostEqual(fit.scale, s, places=6)
        np.testing.assert_allclose(fit.rotation, R, atol=1e-6)
        np.testing.assert_allclose(fit.translation, t, atol=1e-5)
        self.assertEqual(fit.inliers, 200)
        self.assertLess(fit.rms_m, 1e-6)

    def test_leaves_out_bad_priors(self) -> None:
        rng = np.random.default_rng(2)
        centres = np.column_stack([rng.uniform(0, 40, 300), rng.normal(0, 0.05, 300), rng.uniform(0, 15, 300)])
        world_r, map_c, map_r, (s, R, t) = _scene(centres)
        priors = centres + rng.normal(0, 0.01, centres.shape)
        bad = rng.choice(300, 30, replace=False)
        priors[bad] += rng.normal(0, 3.0, (30, 3))
        fit = prior_similarity(priors, world_r, map_c, map_r)
        self.assertLessEqual(fit.inliers, 275)
        self.assertGreaterEqual(fit.inliers, 260)
        placed = fit.scale * map_c @ fit.rotation.T + fit.translation
        self.assertLess(np.abs(placed - centres).max(), 0.02)

    def test_straight_walk_keeps_roll(self) -> None:
        # All centres on one line: the positions do not fix the rotation about it; the frames' axes do.
        x = np.linspace(0, 60, 120)
        centres = np.column_stack([x, np.zeros_like(x), np.zeros_like(x)])
        world_r, map_c, map_r, (s, R, t) = _scene(centres, seed=3)
        fit = prior_similarity(centres + np.random.default_rng(4).normal(0, 0.01, centres.shape), world_r, map_c, map_r)
        angle = np.degrees(Rotation.from_matrix(fit.rotation @ R.T).magnitude())
        self.assertLess(angle, 0.2)

    def test_needs_three_frames(self) -> None:
        with self.assertRaises(RuntimeError):
            prior_similarity(np.zeros((2, 3)), np.stack([np.eye(3)] * 2), np.zeros((2, 3)), np.stack([np.eye(3)] * 2))


class PlacementTest(unittest.TestCase):
    def test_tile_capture_selects_all_frames(self) -> None:
        with tempfile.TemporaryDirectory() as d:
            capture = Path(d)
            self.assertEqual(_placement(capture, {}), PLACEMENT_FIRST_FRAME)
            self.assertEqual(_placement(capture, {"placement": "all_frames"}), PLACEMENT_ALL_FRAMES)
            self.assertEqual(_placement(capture, {"placement": "nonsense"}), PLACEMENT_FIRST_FRAME)
            (capture / TILE_FILE).write_text(json.dumps({"group": "g", "tile": "tile_00"}))
            self.assertEqual(_placement(capture, {}), PLACEMENT_ALL_FRAMES)
            self.assertEqual(_placement(capture, {"placement": "first_frame"}), PLACEMENT_ALL_FRAMES)


if __name__ == "__main__":
    unittest.main()
