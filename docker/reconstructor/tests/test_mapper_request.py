"""Tasks #446, #747: the "auto" mapper mode follows the pose prior rule; a capture's request (mapper_request.json)."""

from __future__ import annotations

import json
import tempfile
import unittest
from pathlib import Path

from core.reconstruction_options import ReconstructionOptions
from reconstructor import pose_prior_rule
from reconstructor.colmap import MAPPER_REQUEST_FILE, _requested_mode, auto_mode, pose_prior_decision
from reconstructor.options_builder import OptionsBuilder


def _decision(options: dict, manifest: dict | None = None, rigs: int = 1) -> pose_prior_rule.Decision:
    with tempfile.TemporaryDirectory() as d:
        if manifest is not None:
            (Path(d) / "manifest.json").write_text(json.dumps(manifest))
        return pose_prior_decision(OptionsBuilder(ReconstructionOptions(**options)), Path(d), rigs)


class AutoModeTest(unittest.TestCase):
    def test_device_6dof_poses(self) -> None:
        # The phone app: ARCore poses in the manifest, no prior options in the request.
        d = _decision({}, {"pose_source": "ARCore", "rigs": []})
        self.assertEqual(auto_mode(d), "prior_poses")
        self.assertEqual(d.sigma_m, 2.0)
        # An older app version without pose_source and with its toggle off ({}): a Placeframe capture has poses.
        self.assertEqual(auto_mode(_decision({}, {"rigs": []})), "prior_poses")
        self.assertEqual(auto_mode(_decision({"use_prior_position": True, "pose_prior_position_sigma_m": 2.0})),
                         "prior_poses")

    def test_openvio_poses_any_sigma(self) -> None:
        # Before #747 a sigma above 0.5 m (OpenVIO 1.0 m) fell back to incremental.
        d = _decision({"use_prior_position": True, "pose_prior_position_sigma_m": 1.0})
        self.assertEqual(auto_mode(d), "prior_poses")
        self.assertEqual(d.sigma_m, 1.0)

    def test_no_poses(self) -> None:
        d = _decision({"use_prior_position": False})
        self.assertEqual(auto_mode(d), "incremental")
        self.assertFalse(d.use_prior_position)

    def test_merge(self) -> None:
        self.assertEqual(auto_mode(_decision({"use_prior_position": False}, rigs=2)), "prior_poses")


class RequestedModeTest(unittest.TestCase):
    def _read(self, text: str | None) -> str | None:
        with tempfile.TemporaryDirectory() as d:
            if text is not None:
                (Path(d) / MAPPER_REQUEST_FILE).write_text(text)
            return _requested_mode(Path(d))

    def test_files(self) -> None:
        self.assertIsNone(self._read(None))
        self.assertEqual(self._read(json.dumps({"mode": "prior_poses", "why": "new map"})), "prior_poses")
        self.assertEqual(self._read(json.dumps({"mode": "incremental"})), "incremental")
        self.assertIsNone(self._read(json.dumps({"mode": "merge_new"})))  # only the merge tool's reuse.json asks that
        self.assertIsNone(self._read("not json"))
        self.assertIsNone(self._read("[1, 2]"))


if __name__ == "__main__":
    unittest.main()
