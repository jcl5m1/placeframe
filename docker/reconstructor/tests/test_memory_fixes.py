"""Task #291: the build frees its data after use and writes checkpoints through files. The results must not change:
the KD-tree pairs are the same as the N x N version's, checkpoints load back the same arrays."""

from __future__ import annotations

import io
import json
import tarfile
import tempfile
import time
import unittest
from pathlib import Path
from unittest import mock

import numpy as np
from scipy.spatial.transform import Rotation

from reconstructor import checkpoints, memory_log
from reconstructor import pairs as pairs_module
from reconstructor import run_reconstruction as rr
from reconstructor.colmap import _chunks
from reconstructor.rig import Transform


def _dense_pairs(images, num_neighbors, rotation_thresh_deg, gate_frames=None):
    # The N x N version before task #291 (numpy only), for comparison.
    names = list(images)
    rotations = np.stack([images[n].rotation for n in names])
    centers = np.stack([images[n].translation for n in names])
    dists = np.linalg.norm(centers[:, None, :] - centers[None, :, :], axis=-1)
    axes = rotations[:, :, 2]
    ang = np.degrees(np.arccos(np.clip(axes @ axes.T, -1.0, 1.0)))
    invalid = ang >= rotation_thresh_deg
    if gate_frames is not None:
        ungated = np.array([not gate_frames[n] for n in names])
        invalid[ungated, :] = False
        invalid[:, ungated] = False
    np.fill_diagonal(invalid, True)
    scores = np.where(invalid, np.inf, dists)
    out = set()
    for i in range(len(names)):
        order = np.argsort(scores[i], kind="stable")[: min(num_neighbors, len(names))]
        out |= {(names[i], names[j]) for j in order if np.isfinite(scores[i, j])}
    return out


def _frames(count, seed, spread=20.0):
    rng = np.random.default_rng(seed)
    rotations = Rotation.from_euler("y", rng.uniform(-180, 180, (count, 1)), degrees=True).as_matrix()
    centers = rng.uniform(-spread, spread, (count, 3)) * [1.0, 0.1, 1.0]
    return {("rig0", str(i)): Transform(rotations[i], centers[i]) for i in range(count)}


class KdTreePairs(unittest.TestCase):
    def test_same_as_dense(self):
        for count, k, thresh, seed in [(300, 10, 30.0, 0), (500, 20, 90.0, 1), (50, 60, 45.0, 2), (200, 5, 5.0, 3)]:
            frames = _frames(count, seed)
            got = set(pairs_module.pairs_from_poses(frames, k, thresh))
            self.assertEqual(got, _dense_pairs(frames, k, thresh), (count, k, thresh))

    def test_same_as_dense_with_panoramic_frames(self):
        frames = _frames(400, 4)
        gate = {name: i % 3 != 0 for i, name in enumerate(frames)}
        got = set(pairs_module.pairs_from_poses(frames, 12, 20.0, gate_frames=gate))
        self.assertEqual(got, _dense_pairs(frames, 12, 20.0, gate))

    def test_small_query_budget_grows_k(self):
        frames = _frames(300, 5)
        with mock.patch.object(pairs_module, "KD_QUERY_BUDGET", 50):
            got = set(pairs_module.pairs_from_poses(frames, 8, 10.0))
        self.assertEqual(got, _dense_pairs(frames, 8, 10.0))

    def test_one_frame(self):
        self.assertEqual(pairs_module.pairs_from_poses(_frames(1, 6), 5, 30.0), [])


class FileStorage:
    """boto3's file methods on a folder (download_file of a missing key raises, as boto3 does)."""

    def __init__(self, root: Path) -> None:
        self.root = root
        self.uploaded: list[str] = []

    def upload_file(self, Filename, Bucket, Key):  # noqa: N803
        target = self.root / Key
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_bytes(Path(Filename).read_bytes())
        self.uploaded.append(Key)

    def download_file(self, Bucket, Key, Filename):  # noqa: N803
        Path(Filename).write_bytes((self.root / Key).read_bytes())


class BytesStorage:
    """A client with get_object and put_object only (the fallback path)."""

    def __init__(self) -> None:
        self.objects: dict[str, bytes] = {}

    def put_object(self, Bucket, Key, Body):  # noqa: N803
        self.objects[Key] = bytes(Body)

    def get_object(self, Bucket, Key):  # noqa: N803
        return {"Body": io.BytesIO(self.objects[Key])}


class CopyStorage(FileStorage):
    def __init__(self, root: Path) -> None:
        super().__init__(root)
        self.copied: list[str] = []

    def copy(self, CopySource, Bucket, Key):  # noqa: N803
        target = self.root / Key
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_bytes((self.root / CopySource["Key"]).read_bytes())
        self.copied.append(Key)


class Checkpoints(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        root = Path(self.tmp.name)
        for name, value in [("LOCAL_DIR", root / "local"), ("ENABLED", True)]:
            patcher = mock.patch.object(checkpoints, name, value)
            patcher.start()
            self.addCleanup(patcher.stop)
        rng = np.random.default_rng(0)
        self.names = [f"rig0/camera{c}/{t}.jpg" for c in range(2) for t in range(5)]
        self.keypoints = {n: rng.random((30, 2), dtype=np.float32) for n in self.names}
        self.descriptors = {n: rng.random((30, 128)).astype(np.float16) for n in self.names}
        self.globals = {n: rng.random((3, 64), dtype=np.float32) for n in self.names}
        self.sizes = {n: (1024, 768) for n in self.names}
        self.matches = {(a, b): (np.arange(5), np.arange(5)[::-1].copy()) for a, b in zip(self.names, self.names[1:])}

    def _round_trip(self, storage):
        checkpoints.save_features(storage, "b", "r1", self.keypoints, self.descriptors, self.globals, self.sizes)
        checkpoints.save_matches(storage, "b", "r1", self.matches)
        features = checkpoints.load_features(storage, "b", "r1")
        matches = checkpoints.load_matches(storage, "b", "r1")
        self.assertIsNotNone(features)
        keypoints, descriptors, globals_, sizes = features
        for n in self.names:
            np.testing.assert_array_equal(keypoints[n], self.keypoints[n])
            np.testing.assert_array_equal(descriptors[n], self.descriptors[n])
            np.testing.assert_array_equal(globals_[n], self.globals[n])
            self.assertEqual(sizes[n], self.sizes[n])
        self.assertEqual(set(matches), set(self.matches))
        for pair, (a, b) in self.matches.items():
            np.testing.assert_array_equal(matches[pair][0], a)
            np.testing.assert_array_equal(matches[pair][1], b)
        self.assertEqual(list(checkpoints.LOCAL_DIR.iterdir()), [])  # no file left on the disk

    def test_round_trip_through_files(self):
        storage = FileStorage(Path(self.tmp.name) / "s3")
        self._round_trip(storage)
        self.assertEqual(storage.uploaded, ["r1/checkpoints/features.npz", "r1/checkpoints/matches.npz"])

    def test_round_trip_put_object_client(self):
        self._round_trip(BytesStorage())

    def test_missing_checkpoint(self):
        storage = FileStorage(Path(self.tmp.name) / "s3")
        self.assertIsNone(checkpoints.load_features(storage, "b", "none"))
        self.assertIsNone(checkpoints.load_matches(BytesStorage(), "b", "none"))
        self.assertEqual(list(checkpoints.LOCAL_DIR.iterdir()), [])

    def test_upload_failure_leaves_no_file(self):
        storage = FileStorage(Path(self.tmp.name) / "s3")
        with mock.patch.object(storage, "upload_file", side_effect=RuntimeError("R2 400")):
            with self.assertRaises(RuntimeError):
                checkpoints.save_matches(storage, "b", "r1", self.matches)
        self.assertEqual(list(checkpoints.LOCAL_DIR.iterdir()), [])

    def test_copy_takes_the_base_checkpoint(self):
        storage = CopyStorage(Path(self.tmp.name) / "s3")
        checkpoints.save_features(storage, "b", "base", self.keypoints, self.descriptors, self.globals, self.sizes)
        self.assertTrue(checkpoints.copy_checkpoint(storage, "b", "base", "r2", "features"))
        self.assertEqual(storage.copied, ["r2/checkpoints/features.npz"])
        features = checkpoints.load_features(storage, "b", "r2", names=set(self.names[:3]))
        self.assertIsNotNone(features)
        np.testing.assert_array_equal(features[0][self.names[0]], self.keypoints[self.names[0]])

    def test_copy_without_client_support_or_base(self):
        self.assertFalse(checkpoints.copy_checkpoint(FileStorage(Path(self.tmp.name) / "s3"), "b", "base", "r2",
                                                     "features"))
        storage = mock.Mock(spec=["copy"])
        storage.copy.side_effect = RuntimeError("NoSuchKey")
        self.assertFalse(checkpoints.copy_checkpoint(storage, "b", "base", "r2", "matches"))

    def test_off_copies_nothing(self):
        storage = mock.Mock(spec=["copy"])
        with mock.patch.object(checkpoints, "ENABLED", False), mock.patch.object(checkpoints, "KEEP", False):
            self.assertTrue(checkpoints.copy_checkpoint(storage, "b", "base", "r2", "features"))
        storage.copy.assert_not_called()

    def test_reused_matches_whole_base(self):
        storage = FileStorage(Path(self.tmp.name) / "s3")
        checkpoints.save_matches(storage, "b", "base", self.matches)
        pairs = list(self.matches)
        reused, whole = rr._reused_matches(storage, "b", "base", pairs)
        self.assertEqual((set(reused), whole), (set(pairs), True))
        reused, whole = rr._reused_matches(storage, "b", "base", pairs[:-1])  # base has one more
        self.assertEqual((len(reused), whole), (len(pairs) - 1, False))
        flipped = [(b, a) for a, b in pairs]  # same pairs, other order of images: the arrays are swapped
        reused, whole = rr._reused_matches(storage, "b", "base", flipped)
        self.assertEqual((len(reused), whole), (len(pairs), False))
        self.assertEqual(rr._reused_matches(storage, "b", None, pairs), ({}, False))
        self.assertEqual(rr._reused_matches(storage, "b", "none", pairs), ({}, False))


class Unpack(unittest.TestCase):
    def _archive(self, mode: str = "w") -> bytes:
        buffer = io.BytesIO()
        with tarfile.open(fileobj=buffer, mode=mode) as tar:  # type: ignore[call-overload]
            body = json.dumps({"rigs": []}).encode()
            info = tarfile.TarInfo("manifest.json")
            info.size = len(body)
            tar.addfile(info, io.BytesIO(body))
        return buffer.getvalue()

    def test_archive_deleted_after_unpack(self):
        with tempfile.TemporaryDirectory() as tmp:
            work = Path(tmp) / "reconstruction"
            rr.prepare_work_dir("r", work)
            storage = BytesStorage()
            storage.objects["c.tar"] = self._archive()
            rr._download_and_unpack(storage, "captures", "c.tar", work)
            self.assertTrue((work / "capture_session/manifest.json").exists())
            self.assertFalse((work / "capture.tar").exists())

            files = FileStorage(Path(tmp) / "s3")
            (Path(tmp) / "s3").mkdir()
            (Path(tmp) / "s3/c.tar").write_bytes(self._archive())
            rr._download_and_unpack(files, "captures", "c.tar", work)
            self.assertFalse((work / "capture.tar").exists())

    def test_capture_larger_than_the_free_disk_is_not_unpacked(self):
        with tempfile.TemporaryDirectory() as tmp:
            work = Path(tmp) / "reconstruction"
            rr.prepare_work_dir("r", work)
            storage = BytesStorage()
            storage.objects["c.tar"] = self._archive()
            with mock.patch.object(rr, "disk_usage", return_value=mock.Mock(free=rr.UNPACK_FREE_RESERVE_BYTES)):
                with self.assertRaisesRegex(RuntimeError, "unpacks to"):
                    rr._download_and_unpack(storage, "captures", "c.tar", work)
            self.assertFalse((work / "capture_session/manifest.json").exists())
            self.assertFalse((work / "capture.tar").exists())

    # Only plain capture tars are unpacked (#697, user decision 12-08): each compressed kind is refused from its first
    # bytes, and nothing is decompressed or unpacked.
    def test_compressed_capture_is_refused(self):
        for mode in ("w:gz", "w:bz2", "w:xz"):
            with self.subTest(mode=mode), tempfile.TemporaryDirectory() as tmp:
                work = Path(tmp) / "reconstruction"
                rr.prepare_work_dir("r", work)
                storage = BytesStorage()
                storage.objects["c.tar"] = self._archive(mode)
                with mock.patch.object(rr.tarfile, "open", side_effect=AssertionError("tarfile opened the archive")):
                    with self.assertRaisesRegex(RuntimeError, "plain .tar"):
                        rr._download_and_unpack(storage, "captures", "c.tar", work)
                self.assertFalse((work / "capture_session/manifest.json").exists())
                self.assertFalse((work / "capture.tar").exists())

    def test_zstd_lz4_and_bzip2_heads_are_refused(self):
        for head in (b"\x28\xb5\x2f\xfd", b"\x04\x22\x4d\x18", b"BZh9"):
            with self.subTest(head=head), tempfile.TemporaryDirectory() as tmp:
                work = Path(tmp) / "reconstruction"
                rr.prepare_work_dir("r", work)
                storage = BytesStorage()
                storage.objects["c.tar"] = head + bytes(1024)
                with self.assertRaisesRegex(RuntimeError, "plain .tar"):
                    rr._download_and_unpack(storage, "captures", "c.tar", work)

    def test_gzip_bomb_is_not_decompressed(self):
        with tempfile.TemporaryDirectory() as tmp:
            work = Path(tmp) / "reconstruction"
            rr.prepare_work_dir("r", work)
            buffer = io.BytesIO()
            with tarfile.open(fileobj=buffer, mode="w:gz") as tar:
                info = tarfile.TarInfo("zeros")
                info.size = 64 * 2**20
                tar.addfile(info, io.BytesIO(bytes(info.size)))
            self.assertLess(len(buffer.getvalue()), 2**20)
            storage = BytesStorage()
            storage.objects["c.tar"] = buffer.getvalue()
            with mock.patch("zlib.decompressobj", side_effect=AssertionError("decompressed")):
                with self.assertRaisesRegex(RuntimeError, "plain .tar"):
                    rr._download_and_unpack(storage, "captures", "c.tar", work)
            self.assertFalse((work / "capture_session/zeros").exists())


class Chunks(unittest.TestCase):
    def test_chunks_cover_all_pairs_once(self):
        items = list(range(10))
        self.assertEqual(list(_chunks(items, 4)), [[0, 1, 2, 3], [4, 5, 6, 7], [8, 9]])
        self.assertEqual(list(_chunks([], 4)), [])


class StageLog(unittest.TestCase):
    def test_stage_lines(self):
        with tempfile.TemporaryDirectory() as tmp:
            log = Path(tmp) / "stages.jsonl"
            with mock.patch.dict("os.environ", {"RECONSTRUCTOR_STAGE_LOG": str(log)}):
                memory = memory_log.StageMemory(Path(tmp) / "samples.txt")
                memory.mark("one")
                block = np.ones(8 * 2**20)  # noqa: F841 - 64 MB of resident memory for the sampler to see
                time.sleep(1.2)
                memory.mark("two")
                memory.close()
            rows = [json.loads(line) for line in log.read_text().splitlines()]
            self.assertEqual([r["stage"] for r in rows], ["one", "two"])
            self.assertGreater(rows[0]["peak_rss_gib"], 0.0)
            self.assertGreaterEqual(rows[0]["peak_rss_gib"], rows[0]["rss_gib"] - 0.1)
            self.assertFalse((Path(tmp) / "samples.txt").exists())
            if memory_log.glibc_malloc_used():  # task #484: the glibc heap numbers
                for key in ("heap_arena_gib", "heap_used_gib", "heap_free_gib", "heap_mmap_gib"):
                    self.assertGreaterEqual(rows[0][key], 0.0, key)
                self.assertGreaterEqual(rows[0]["arenas"], 1)


class ReleaseMemory(unittest.TestCase):
    """Task #484: gc.collect() and malloc_trim(0) give the free heap pages back to the system."""

    @unittest.skipUnless(memory_log.glibc_malloc_used(), "glibc malloc only")
    def test_trim_gives_back_freed_small_blocks(self):
        with mock.patch.dict("os.environ", {"RECONSTRUCTOR_MALLOC_TRIM": "1"}):
            blocks = [bytearray(1000) for _ in range(300_000)]  # 0.3 GB of small blocks in the heap (not mmap)
            del blocks
            row = memory_log.release_memory("test")
        self.assertIsNotNone(row)
        self.assertEqual(row["trim"], "test")
        self.assertLess(row["rss_after_gib"], row["rss_before_gib"] - 0.1)

    def test_off(self):
        with mock.patch.dict("os.environ", {"RECONSTRUCTOR_MALLOC_TRIM": "0"}):
            self.assertIsNone(memory_log.release_memory("test"))

    def test_other_allocator(self):
        with mock.patch.dict("os.environ", {"LD_PRELOAD": "/usr/lib/x86_64-linux-gnu/libjemalloc.so.2"}):
            self.assertEqual(memory_log.heap_stats(), {})
            self.assertIsNone(memory_log.release_memory("test"))


if __name__ == "__main__":
    unittest.main()
