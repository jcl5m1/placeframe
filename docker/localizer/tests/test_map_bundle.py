"""The map download bundle (task #297): zstd tar of the binary model and the localizer files (src/map.py)."""

import ctypes
import ctypes.util
import io
import json
import tarfile
import tempfile
import unittest
from pathlib import Path
from uuid import uuid4

from src.map import BUNDLE_MEMBERS, BUNDLE_SCHEMA, MapChanged, ZstdReader, extract_bundle


def zstd_compress(data: bytes) -> bytes:
    lib = ctypes.CDLL(ctypes.util.find_library("zstd") or "libzstd.so.1")
    lib.ZSTD_compressBound.restype = ctypes.c_size_t
    lib.ZSTD_compress.restype = ctypes.c_size_t
    lib.ZSTD_compress.argtypes = [ctypes.c_void_p, ctypes.c_size_t, ctypes.c_char_p, ctypes.c_size_t, ctypes.c_int]
    out = ctypes.create_string_buffer(lib.ZSTD_compressBound(ctypes.c_size_t(len(data))))
    n = lib.ZSTD_compress(out, len(out), data, len(data), 3)
    return out.raw[:n]


def bundle(id, members: dict[str, bytes]) -> bytes:
    buf = io.BytesIO()
    with tarfile.open(fileobj=buf, mode="w") as tar:
        for name, data in members.items():
            ti = tarfile.TarInfo(name)
            ti.size = len(data)
            tar.addfile(ti, io.BytesIO(data))
    return zstd_compress(buf.getvalue())


class BundleTest(unittest.TestCase):
    def members(self, id):
        m = {n: (n * 1000).encode() for n in sorted(BUNDLE_MEMBERS)}
        m["bundle.json"] = json.dumps({"schema": BUNDLE_SCHEMA, "reconstruction_id": str(id)}).encode()
        return m

    def test_stream_round_trip(self):
        data = bytes(range(256)) * 50000
        with ZstdReader(io.BytesIO(zstd_compress(data)), chunk=4096) as z:
            self.assertEqual(io.BufferedReader(z).read(), data)

    def test_truncated(self):
        z = zstd_compress(bytes(range(256)) * 5000)
        with self.assertRaises(OSError), ZstdReader(io.BytesIO(z[: len(z) // 2])) as r:
            io.BufferedReader(r).read()

    def test_extract(self):
        id = uuid4()
        with tempfile.TemporaryDirectory() as d:
            m = self.members(id)
            (Path(d) / "b.zst").write_bytes(bundle(id, m))
            extract_bundle(id, Path(d) / "b.zst", Path(d) / "out")
            for name, data in m.items():
                self.assertEqual((Path(d) / "out" / name).read_bytes(), data)

    def test_refused(self):
        id = uuid4()
        cases = {
            "other member": self.members(id) | {"../x": b"x"},
            "missing member": {k: v for k, v in self.members(id).items() if k != "features.h5"},
            "other map": self.members(uuid4()) | {"bundle.json": json.dumps({"schema": BUNDLE_SCHEMA, "reconstruction_id": str(uuid4())}).encode()},
        }
        for why, m in cases.items():
            with self.subTest(why), tempfile.TemporaryDirectory() as d:
                (Path(d) / "b.zst").write_bytes(bundle(id, m))
                with self.assertRaises(MapChanged):
                    extract_bundle(id, Path(d) / "b.zst", Path(d) / "out")


if __name__ == "__main__":
    unittest.main()
