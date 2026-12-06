"""A fake Insta360 camera for the tests of Import from camera: a small HTTP server that speaks the Open Spherical
Camera API as the camera does on its own Wi-Fi. The app's FakeCameraSource (debug builds) connects to it.

  GET  /osc/info                        model, serial number, firmware, battery
  POST /osc/commands/execute            camera.listFiles: name, fileUrl, size, dateTimeZone, _recordTime, thumbnail
  GET  /DCIM/Camera01/<name>            the file, with Range support (206)
  GET, POST /mock                       the state, and controls while it runs: {"gone": true, "drop_after": N,
                                        "stall_after": N, "speed": MBPS, "range": false, "battery": 0.12}

  python3 tool/fake_insta360/osc_mock.py [--port 8765] [--dir DIR] [--size-mb 24] [--host-url http://10.0.2.2:8765]
      [--no-range] [--drop-after BYTES] [--stall-after BYTES] [--speed MBPS] [--gone]

The test recordings are made in DIR on the first run: files with a real MP4 start ("ftyp", a "moov" box with the
duration), random data and the Insta360 trailer magic at the end. The set has three normal recordings, one of
20 seconds, and one that the camera wrote as a pair of files (_00_ and _10_), plus the small LRV copies.

Faults: --drop-after closes the connection after that many bytes of each file answer (one time with the control
"drop_after"); --stall-after sends that many bytes and then nothing; --speed limits the bytes each second;
--no-range ignores Range and always sends the file from the start; --gone refuses each request.
"""
from __future__ import annotations

import argparse
import base64
import json
import os
import struct
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

TRAILER_MAGIC = b"8db42d694ccc418790edff439fe026bf"
# The smallest JPEG picture, for the list's thumbnail.
THUMB = base64.b64encode(bytes.fromhex(
    "ffd8ffdb004300030202020203020202030303030406040404040408060605060908"
    "0a0a090809090a0c0f0c0a0b0e0b09090d110d0e0f101011100a0c12131210130f101010"
    "ffc9000b080001000101011100ffcc000600101005ffda0008010100003f00d2cf20ffd9")).decode()

# name, seconds, time on the camera. The sizes come from --size-mb.
RECORDINGS = [
    ("VID_20261205_140500_00_003.insv", 720.0, "2026:12:05 14:05:00-08:00", 1.0),
    ("VID_20261205_100000_00_002.insv", 300.0, "2026:12:05 10:00:00-08:00", 0.5),
    ("VID_20261204_090000_00_001.insv", 20.0, "2026:12:04 09:00:00-08:00", 0.25),
    ("VID_20261203_083000_00_000.insv", 600.0, "2026:12:03 08:30:00-08:00", 0.25),
    ("VID_20261202_070000_00_009.insv", 400.0, "2026:12:02 07:00:00-08:00", 0.25),
    ("VID_20261202_070000_10_009.insv", 400.0, "2026:12:02 07:00:00-08:00", 0.25),
]


def insv_bytes(size: int, seconds: float, seed: int) -> bytes:
    """An Insta360 recording in small: ftyp, moov with an mvhd duration, data, and the trailer magic at the end."""
    ftyp = struct.pack(">I4s4sI4s", 20, b"ftyp", b"isom", 0, b"mp41")
    mvhd = struct.pack(">I4sIIIII", 108, b"mvhd", 0, 0, 0, 1000, int(seconds * 1000)) + bytes(80)
    moov = struct.pack(">I4s", 8 + len(mvhd), b"moov") + mvhd
    head = ftyp + moov
    rest = size - len(head) - len(TRAILER_MAGIC)
    mb = os.urandom(1 << 20)
    body = (struct.pack(">I", seed) + mb * (rest // len(mb) + 1))[:rest]
    return head + body + TRAILER_MAGIC


def make_files(folder: Path, size_mb: float):
    folder.mkdir(parents=True, exist_ok=True)
    for n, (name, seconds, _, factor) in enumerate(RECORDINGS):
        f = folder / name
        size = int(size_mb * factor * (1 << 20))
        if not f.exists() or f.stat().st_size != size:
            f.write_bytes(insv_bytes(size, seconds, n))
        lrv = folder / name.replace("VID_", "LRV_").replace(".insv", ".lrv")
        if not lrv.exists():
            lrv.write_bytes(b"\x00\x00\x00\x14ftypisom" + bytes(1000))


class State:
    def __init__(self, a):
        self.dir = Path(a.dir)
        self.host_url = a.host_url.rstrip("/")
        self.range = not a.no_range
        self.drop_after = a.drop_after  # each file answer
        self.drop_once = -1
        self.stall_after = a.stall_after
        self.speed = a.speed  # MB/s, 0: no limit
        self.gone = a.gone
        self.battery = 0.8
        self.requests: list[dict] = []
        self.active = 0
        self.max_parallel = 0
        self.lock = threading.Lock()

    def controls(self) -> dict:
        return {"range": self.range, "drop_after": self.drop_after, "drop_once": self.drop_once, "stall_after": self.stall_after,
                "speed": self.speed, "gone": self.gone, "battery": self.battery, "max_parallel": self.max_parallel,
                "requests": self.requests[-200:]}


def handler(st: State):
    class H(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, *a):
            pass

        def _json(self, obj, code=200):
            b = json.dumps(obj).encode()
            self.send_response(code)
            self.send_header("Content-Type", "application/json;charset=utf-8")
            self.send_header("Content-Length", str(len(b)))
            self.end_headers()
            self.wfile.write(b)

        def _gone(self) -> bool:
            if st.gone and not self.path.startswith("/mock"):
                self.close_connection = True
                self.connection.close()
                return True
            return False

        def do_POST(self):
            if self._gone():
                return
            body = json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0)) or 0) or b"{}")
            if self.path == "/mock":
                for k in ("range", "drop_after", "drop_once", "stall_after", "speed", "gone", "battery"):
                    if k in body:
                        setattr(st, k, body[k])
                if body.get("clear"):
                    st.requests.clear()
                    st.max_parallel = 0
                return self._json(st.controls())
            if self.path == "/osc/commands/execute" and body.get("name") == "camera.listFiles":
                entries = []
                for name, seconds, when, _ in RECORDINGS:
                    f = st.dir / name
                    entries.append({"name": name, "fileUrl": f"{st.host_url}/DCIM/Camera01/{name}", "size": f.stat().st_size,
                                    "dateTimeZone": when, "_recordTime": seconds, "width": 7680, "height": 3840, "thumbnail": THUMB})
                return self._json({"name": "camera.listFiles", "state": "done", "results": {"entries": entries, "totalEntries": len(entries)}})
            self._json({"error": {"code": "unknownCommand"}}, 400)

        def do_GET(self):
            if self._gone():
                return
            if self.path == "/mock":
                return self._json(st.controls())
            if self.path == "/osc/info":
                return self._json({"manufacturer": "Insta360", "model": "Insta360 X5", "serialNumber": "IAX5MOCK0001",
                                   "firmwareVersion": "1.0.9", "_batteryLevel": st.battery, "api": ["/osc/info", "/osc/commands/execute"]})
            f = st.dir / Path(self.path).name
            if not self.path.startswith("/DCIM/") or not f.is_file():
                return self._json({"error": "not found"}, 404)
            size = f.stat().st_size
            rng = self.headers.get("Range")
            start = 0
            if st.range and rng and rng.startswith("bytes="):
                start = int(rng[6:].split("-")[0] or 0)
            if start >= size:
                self.send_response(416)
                self.send_header("Content-Length", "0")
                return self.end_headers()
            with st.lock:
                st.active += 1
                st.max_parallel = max(st.max_parallel, st.active)
                st.requests.append({"name": f.name, "range": rng, "start": start, "t": time.time()})
            try:
                self.send_response(206 if start else 200)
                self.send_header("Content-Type", "video/mp4")
                self.send_header("Content-Length", str(size - start))
                self.send_header("Accept-Ranges", "bytes" if st.range else "none")
                if start:
                    self.send_header("Content-Range", f"bytes {start}-{size - 1}/{size}")
                self.end_headers()
                drop = st.drop_once if st.drop_once >= 0 else st.drop_after
                st.drop_once = -1
                sent = 0
                with f.open("rb") as src:
                    src.seek(start)
                    while True:
                        if st.gone or (drop >= 0 and sent >= drop):
                            self.close_connection = True
                            self.connection.close()
                            return
                        if st.stall_after >= 0 and sent >= st.stall_after:
                            time.sleep(1)
                            continue
                        n = 64 * 1024
                        if drop >= 0:
                            n = min(n, drop - sent)
                        if st.stall_after >= 0:
                            n = min(n, st.stall_after - sent)
                        chunk = src.read(n)
                        if not chunk:
                            return
                        self.wfile.write(chunk)
                        sent += len(chunk)
                        if st.speed > 0:
                            time.sleep(len(chunk) / (st.speed * 1e6))
            except (BrokenPipeError, ConnectionResetError, OSError):
                self.close_connection = True
            finally:
                with st.lock:
                    st.active -= 1
    return H


def serve(a) -> tuple[ThreadingHTTPServer, State]:
    make_files(Path(a.dir), a.size_mb)
    st = State(a)
    srv = ThreadingHTTPServer(("0.0.0.0", a.port), handler(st))
    srv.daemon_threads = True
    return srv, st


def arguments(argv=None):
    p = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    p.add_argument("--port", type=int, default=8765)
    p.add_argument("--dir", default=str(Path.home() / "pf_data" / "fake_insta360"))
    p.add_argument("--size-mb", type=float, default=24, help="the size of the largest test recording")
    p.add_argument("--host-url", default="http://10.0.2.2:8765", help="the camera's address as the app sees it (in the file URLs)")
    p.add_argument("--no-range", action="store_true")
    p.add_argument("--drop-after", type=int, default=-1)
    p.add_argument("--stall-after", type=int, default=-1)
    p.add_argument("--speed", type=float, default=0, help="megabytes each second; 0: no limit")
    p.add_argument("--gone", action="store_true")
    return p.parse_args(argv)


if __name__ == "__main__":
    args = arguments()
    server, _ = serve(args)
    print(f"fake camera on port {args.port}, recordings in {args.dir}", flush=True)
    server.serve_forever()
