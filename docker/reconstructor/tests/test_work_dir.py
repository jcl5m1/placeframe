"""Every build starts from an empty work folder of its own (tasks #166, #167): a file an earlier build left there
(location.json, reuse.json, masks, frames) must never be read as the next build's."""

from __future__ import annotations

import os
import tempfile
import unittest
from pathlib import Path
from unittest import mock

from reconstructor import run_reconstruction as rr


class WorkDir(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.work = Path(self.tmp.name) / "reconstruction"

    def tearDown(self) -> None:
        self.tmp.cleanup()

    def test_previous_build_files_are_gone(self) -> None:
        rr.prepare_work_dir("build-a", self.work)
        capture = self.work / "capture_session"
        (capture / "location.json").write_text('{"latitude": 39.05, "longitude": -77.37}')
        (capture / "reuse.json").write_text('{"base_reconstruction_id": "x"}')
        (capture / "rig0" / "camera0").mkdir(parents=True)
        (capture / "rig0" / "camera0" / "0.mask.png").write_bytes(b"mask")
        (self.work / "sfm_output").mkdir()
        (self.work / "sfm_output" / "points3D.txt").write_text("old")

        rr.prepare_work_dir("build-b", self.work)

        self.assertEqual(sorted(p.name for p in self.work.iterdir()), [".reconstruction_id", "capture_session"])
        self.assertEqual(list(capture.iterdir()), [])
        self.assertEqual((self.work / ".reconstruction_id").read_text(), "build-b")

    def test_a_folder_that_cannot_be_emptied_stops_the_build(self) -> None:
        rr.prepare_work_dir("build-a", self.work)
        with mock.patch.object(rr, "rmtree", side_effect=PermissionError("busy")):
            with self.assertRaises(PermissionError):
                rr.prepare_work_dir("build-b", self.work)
        with mock.patch.object(rr, "rmtree", lambda path: None):  # "removed" but still there
            with self.assertRaises(RuntimeError):
                rr.prepare_work_dir("build-b", self.work)

    def test_results_only_leave_from_the_builds_own_folder(self) -> None:
        rr.prepare_work_dir("build-a", self.work)
        rr.check_work_dir("build-a", self.work)
        rr.prepare_work_dir("build-b", self.work)  # another job took the folder over
        with self.assertRaises(RuntimeError):
            rr.check_work_dir("build-a", self.work)

    def test_a_file_or_link_in_place_of_the_folder_is_replaced(self) -> None:
        self.work.parent.mkdir(parents=True, exist_ok=True)
        other = Path(self.tmp.name) / "elsewhere"
        other.mkdir()
        (other / "keep.txt").write_text("not ours")
        os.symlink(other, self.work)
        rr.prepare_work_dir("build-a", self.work)
        self.assertFalse(self.work.is_symlink())
        self.assertTrue((other / "keep.txt").exists())  # the link is removed, not what it points to


if __name__ == "__main__":
    unittest.main()
