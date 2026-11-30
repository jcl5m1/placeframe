"""Approved landmark removals (task #330): the localizer leaves out the points of the map's landmark_ledger approved
list (src/map.py LedgerIndex, remove_approved_points; placeframe-insta360 landmark_ledger.py)."""

import json
import os
import tempfile
import unittest
from pathlib import Path
from uuid import uuid4

import numpy as np
from pycolmap import AbsolutePoseEstimationOptions, Camera, Reconstruction, Rigid3d, Rotation3d, estimate_and_refine_absolute_pose

from src.map import LedgerIndex, remove_approved_points

W, H, F = 640, 480, 500.0


def project(cam_from_world: Rigid3d, xyz: np.ndarray) -> np.ndarray:
    c = (cam_from_world.rotation.matrix() @ xyz.T).T + cam_from_world.translation
    return np.stack([F * c[:, 0] / c[:, 2] + W / 2, F * c[:, 1] / c[:, 2] + H / 2], 1)


def pose(x: float) -> Rigid3d:
    return Rigid3d(Rotation3d(np.eye(3)), np.array([-x, 0.0, 0.0]))  # camera at (x, 0, 0), looking along +z


def write_model(d: Path, points: np.ndarray, image_xs: list[float]) -> None:
    """A text COLMAP model: one PINHOLE camera, images on the x axis looking at +z, every visible point observed."""
    d.mkdir(parents=True)
    (d / "cameras.txt").write_text(f"1 PINHOLE {W} {H} {F} {F} {W / 2} {H / 2}\n")
    tracks: dict[int, list[str]] = {i: [] for i in range(len(points))}
    lines = []
    for n, x in enumerate(image_xs, start=1):
        uv = project(pose(x), points)
        keep = [i for i in range(len(points)) if 0 <= uv[i, 0] < W and 0 <= uv[i, 1] < H]
        lines.append(f"{n} 1 0 0 0 {-x} 0 0 1 img{n}.jpg")
        lines.append(" ".join(f"{uv[i, 0]} {uv[i, 1]} {i + 1}" for i in keep))
        for k, i in enumerate(keep):
            tracks[i] += [str(n), str(k)]
    (d / "images.txt").write_text("\n".join(lines) + "\n")
    (d / "points3D.txt").write_text(
        "".join(f"{i + 1} {p[0]} {p[1]} {p[2]} 128 128 128 0.5 {' '.join(tracks[i])}\n" for i, p in enumerate(points) if tracks[i])
    )


def correspondences(rec: Reconstruction, query: Rigid3d) -> tuple[np.ndarray, np.ndarray]:
    """As localize.py: each matched database keypoint with a 3D point gives one 2D-3D pair (here every keypoint of
    every image is matched; the query keypoint is the point's projection in the query camera)."""
    ids = []
    for image_id in sorted(rec.images):
        for p2 in rec.images[image_id].points2D:
            if p2.has_point3D():
                ids.append(int(p2.point3D_id))
    xyz = np.vstack([rec.points3D[i].xyz for i in ids])
    uv = project(query, xyz)
    ok = (uv[:, 0] >= 0) & (uv[:, 0] < W) & (uv[:, 1] >= 0) & (uv[:, 1] < H)
    return uv[ok], xyz[ok]


def localize(rec: Reconstruction, query: Rigid3d) -> np.ndarray:
    uv, xyz = correspondences(rec, query)
    cam = Camera(model="PINHOLE", width=W, height=H, params=[F, F, W / 2, H / 2])
    r = estimate_and_refine_absolute_pose(uv, xyz, cam, AbsolutePoseEstimationOptions())
    assert r is not None
    return r["cam_from_world"].matrix()


class LedgerFilterTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.dir = Path(self.tmp.name)
        rng = np.random.default_rng(330)
        # 200 points 4-8 m in front of a row of images; the 5 to remove are in the far right corner (x > 6 m).
        self.points = np.column_stack([rng.uniform(-3, 3, 200), rng.uniform(-2, 2, 200), rng.uniform(4, 8, 200)])
        self.points[:5] = [[7.0 + 0.1 * i, 0.5, 6.0] for i in range(5)]
        write_model(self.dir / "sfm_model", self.points, [-1.0, 0.0, 1.0, 2.0, 7.0])
        self.rid = uuid4()
        self.approved_ids = [1, 2, 3, 4, 5]
        self.ledgers = self.dir / "ledger"
        self.ledgers.mkdir()
        self.write_ledger(self.approved_ids)

    def tearDown(self):
        self.tmp.cleanup()

    def write_ledger(self, ids, rid=None, xyz=None):
        led = {
            "map_id": "m-1",
            "reconstruction_id": str(rid or self.rid),
            "points": {str(i): {"xyz": [round(float(v), 3) for v in (xyz if xyz is not None else self.points[i - 1])]}
                       for i in range(1, 11)},
            "approved": {"points": ids, "by": "test", "at": "2026-11-29T22:00:00"} if ids is not None else None,
        }
        path = self.ledgers / "m-1.json"
        path.write_text(json.dumps(led))
        os.utime(path, ns=(path.stat().st_mtime_ns + 10**9,) * 2)  # a new mtime also on a coarse clock

    def model(self) -> Reconstruction:
        return Reconstruction(str(self.dir / "sfm_model"))

    def test_five_fewer_points(self):
        before = self.model()
        stamp, approved = LedgerIndex(self.ledgers, check_s=0).approved(self.rid)
        self.assertEqual(sorted(approved), self.approved_ids)
        self.assertIsNotNone(stamp)
        after = self.model()
        self.assertEqual(remove_approved_points(after, approved), 5)
        self.assertEqual(after.num_points3D(), before.num_points3D() - 5)
        for i in self.approved_ids:
            self.assertFalse(after.exists_point3D(i))
        # No 2D-3D link points to a removed point; every other link is unchanged.
        for image_id in before.images:
            b = [int(p.point3D_id) if p.has_point3D() else None for p in before.images[image_id].points2D]
            a = [int(p.point3D_id) if p.has_point3D() else None for p in after.images[image_id].points2D]
            self.assertEqual(a, [None if v in approved else v for v in b])
            for v in a:
                if v is not None:
                    self.assertTrue(after.exists_point3D(v))

    def test_same_pose_away_from_removed_points(self):
        before, after = self.model(), self.model()
        remove_approved_points(after, LedgerIndex(self.ledgers, check_s=0).approved(self.rid)[1])
        query = Rigid3d(Rotation3d(np.array([0.0, 0.05, 0.0, 1.0]) / np.linalg.norm([0.0, 0.05, 0.0, 1.0])),
                        np.array([0.3, -0.1, 0.2]))
        uv_b, _ = correspondences(before, query)
        uv_a, _ = correspondences(after, query)
        self.assertEqual(len(uv_a), len(uv_b))  # the query does not see the removed points
        np.testing.assert_allclose(localize(after, query), localize(before, query), atol=1e-9)
        np.testing.assert_allclose(localize(after, query), query.matrix(), atol=1e-6)
        # A query that sees the removed corner still localizes with the other points.
        near = pose(5.5)
        self.assertLess(len(correspondences(after, near)[0]), len(correspondences(before, near)[0]))
        np.testing.assert_allclose(localize(after, near), near.matrix(), atol=1e-6)

    def test_no_ledger_other_map_or_no_approval(self):
        self.assertEqual(LedgerIndex(self.ledgers, check_s=0).approved(uuid4()), (None, {}))
        self.assertEqual(LedgerIndex(self.dir / "missing", check_s=0).approved(self.rid), (None, {}))
        self.write_ledger(None)
        self.assertEqual(LedgerIndex(self.ledgers, check_s=0).approved(self.rid), (None, {}))
        (self.ledgers / "m-1.json").write_text("{not json")
        self.assertEqual(LedgerIndex(self.ledgers, check_s=0).approved(self.rid), (None, {}))

    def test_point_not_at_ledger_position_is_kept(self):
        self.write_ledger(self.approved_ids, xyz=[0.0, 0.0, 0.0])
        rec = self.model()
        self.assertEqual(remove_approved_points(rec, LedgerIndex(self.ledgers, check_s=0).approved(self.rid)[1]), 0)
        self.assertEqual(rec.num_points3D(), self.model().num_points3D())

    def test_reload_when_approved_list_changes(self):
        now = [0.0]
        index = LedgerIndex(self.ledgers, check_s=60, clock=lambda: now[0])
        stamp1, _ = index.approved(self.rid)
        self.write_ledger([1, 2])
        self.assertEqual(index.approved(self.rid)[0], stamp1)  # not read again within check_s
        now[0] = 61
        stamp2, approved2 = index.approved(self.rid)
        self.assertNotEqual(stamp2, stamp1)
        self.assertEqual(sorted(approved2), [1, 2])
        # The same list written again (an update of the ledger's other fields): same stamp, no reload.
        self.write_ledger([1, 2])
        now[0] = 122
        self.assertEqual(index.approved(self.rid)[0], stamp2)
        # The approval withdrawn: no stamp, the map loads in full again.
        self.write_ledger(None)
        now[0] = 183
        self.assertEqual(index.approved(self.rid), (None, {}))


if __name__ == "__main__":
    unittest.main()
