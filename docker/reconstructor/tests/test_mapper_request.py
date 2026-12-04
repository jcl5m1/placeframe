"""Task #446: the "auto" mapper mode, and a capture's request for a mapper (mapper_request.json)."""

from __future__ import annotations

import json
import tempfile
import unittest
from pathlib import Path

from reconstructor.colmap import MAPPER_REQUEST_FILE, _requested_mode, auto_mode


class AutoModeTest(unittest.TestCase):
    def test_rules_without_request(self) -> None:
        self.assertEqual(auto_mode(2, True, 1.0), "prior_poses")  # a merge
        self.assertEqual(auto_mode(1, True, 0.5), "prior_poses")  # a tight trusted prior
        self.assertEqual(auto_mode(1, True, 1.0), "incremental")  # one recording, VIO priors
        self.assertEqual(auto_mode(1, False, None), "incremental")

    def test_request(self) -> None:
        self.assertEqual(auto_mode(1, True, 1.0, "prior_poses"), "prior_poses")
        self.assertEqual(auto_mode(1, False, 1.0, "prior_poses"), "incremental")  # no priors: nothing to start from
        self.assertEqual(auto_mode(2, True, 1.0, "incremental"), "prior_poses")  # a merge stays prior_poses
        self.assertEqual(auto_mode(1, True, 1.0, "incremental"), "incremental")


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
