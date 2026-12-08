from __future__ import annotations

import tempfile
import unittest
from pathlib import Path
from unittest import mock

import numpy as np
from tests.test_merge_new import _options, _path, _priors, _room, _write_database

from reconstructor import prior_mapper
from reconstructor.prior_mapper import ROUND_TOLERANCES, prior_pose_mapping


class ColourPassTest(unittest.TestCase):
    # Only the last triangulation pass reads the images for the point colours; the rounds before it get a folder
    # with no images, so a 16,000-image map is not read from disk once per round.
    def test_only_track_completion_reads_images(self) -> None:
        rng = np.random.default_rng(0)
        rigs = {"rig0": _path(14, np.array([-3.0, -1.5, -3.0]), np.array([3.0, -1.5, 3.0]), 0, 180)}
        calls: list[tuple[str, int]] = []
        real = prior_mapper.triangulate_points

        def spy(reconstruction, database_path, image_path, *args):
            calls.append((image_path, prior_mapper.logging.minloglevel))
            return real(reconstruction, database_path, image_path, *args)

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _write_database(root / "map.db", rigs, _room(rng), np.random.default_rng(1))
            (root / "images").mkdir()
            with mock.patch.object(prior_mapper, "triangulate_points", side_effect=spy):
                result = prior_pose_mapping(
                    root / "map.db", root / "images", root / "map", _priors(rigs), _options(), 0.1
                )[0]
            self.assertGreater(result.num_points3D(), 100)
            self.assertEqual(len(calls), len(ROUND_TOLERANCES) + 1)
            empty = str(root / "map" / "prior" / "no_images")
            self.assertEqual(calls[:-1], [(empty, 2)] * len(ROUND_TOLERANCES))
            self.assertEqual(calls[-1], (str(root / "images"), 1))
            self.assertEqual(list(Path(empty).iterdir()), [])


class RoundRefinementsTest(unittest.TestCase):
    def test_rounds_use_round_refinements_and_completion_keeps_the_pipeline_value(self) -> None:
        rng = np.random.default_rng(0)
        rigs = {"rig0": _path(14, np.array([-3.0, -1.5, -3.0]), np.array([3.0, -1.5, 3.0]), 0, 180)}
        seen: list[int] = []
        real = prior_mapper.triangulate_points

        def spy(reconstruction, database_path, image_path, output_path, clear_points, options, refine):
            seen.append(options.ba_global_max_refinements)
            return real(reconstruction, database_path, image_path, output_path, clear_points, options, refine)

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _write_database(root / "map.db", rigs, _room(rng), np.random.default_rng(1))
            (root / "images").mkdir()
            options = _options()
            default = options.ba_global_max_refinements
            with mock.patch.object(prior_mapper, "triangulate_points", side_effect=spy):
                result = prior_pose_mapping(
                    root / "map.db", root / "images", root / "map", _priors(rigs), options, 0.1, round_refinements=1
                )[0]
            self.assertGreater(result.num_points3D(), 100)
            self.assertEqual(seen, [1] * len(ROUND_TOLERANCES) + [default])
            self.assertEqual(options.ba_global_max_refinements, default)
