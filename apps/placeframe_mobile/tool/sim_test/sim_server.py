"""Test server for the emulator tests of the mobile app (tool/sim_test/run_all.py).

The app (debug build with PF_SIM=true, PF_SERVER=http://10.0.2.2:8170) talks to this server as it would to Placeframe
and the map-updater; no real account or token is involved:

  POST /auth/realms/<realm>/protocol/openid-connect/token   a test token (any user and password)
  GET  /localization-maps                                   the test maps (lakehouse, Fairhills)
  POST /localize/track                                      the logged answer of the recorded frame named in the image
                                                            ("PFSIM <index>", lib/sim.dart), after its recorded latency;
                                                            in follow mode an identity alignment; with
                                                            "map_loading": N in the scenario, the first N frames get
                                                            503 {"extra": {"code": "map_loading"}} and Retry-After
                                                            ("retry_after_s", 2), as the API while a map loads
  GET  /mapper/api/maps                                     no folders
  POST /mapper/api/uploads/check, POST /mapper/api/uploads, GET and PATCH /mapper/api/uploads/<id>,
  GET  /mapper/api/uploads, POST /mapper/api/uploads/<id>/info
                                                             the recording upload protocol in memory (UploadStubs)
  GET, POST /sim/uploads                                    the uploads' state, and test controls (token, failures)
  GET  /mapper/api/maps/<id>/floorplan                      the viewer's floor plan (~/pf_x5/viewer/maps/<plan id>)
  GET  /mapper/api/maps/<id>/slices                         404 (no slices: the tests do not need the picture)
  GET/POST/PATCH/DELETE /mapper/api/maps/<id>/pois[/<poi>]  points of interest, in memory (seeded by the tests)
  POST /mapper/api/maps/<id>/route                          the real map-updater's route planner (its visualizer
                                                            endpoint on this host, no sign-in), on the same plan

Control (from the test runner on the host):
  POST /sim/scenario   {"mode": "track", "track": name, "t0", "t1"} | {"mode": "follow", "map_id", "start": {...}};
                       either with "map_loading": N, "retry_after_s"
  GET  /sim/scenario   what the app plays (lib/sim.dart): poses and frame times of the track part, or the follow start
  POST /sim/pois       {"map_id", "pois": [...]}: replace the map's points
  POST /sim/command    {"op": "tap", "label"} | {"op": "labels"}: the app polls GET /sim/command (lib/sim.dart)
  GET  /sim/log        the requests so far (JSON lines also in --log)

  python3 tool/sim_test/sim_server.py [--port 8170] [--log FILE]
"""
from __future__ import annotations

import argparse
import datetime as dt
import hashlib
import json
import re
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

HOME = Path.home()
TRACKS = HOME / "github" / "placeframe-insta360" / "research" / "spoken_directions" / "tracks"
VIEWER = HOME / "pf_x5" / "viewer" / "maps"
ROUTER = "http://127.0.0.1:8150/api/visualizer/maps/{}/route"
# Map id (as the app localizes in it) -> (name, the map whose floor plan and route planner it uses: same frame).
# The device tests the map-updater serves (placeframe-insta360 mapper/device_tests.json).
DEVICE_TESTS = Path.home() / "github" / "placeframe-insta360" / "mapper" / "device_tests.json"
MAPS = {
    "913aee92-baec-4cf5-9ce0-2f2a075a858c": ("lakehouse", "913aee92-baec-4cf5-9ce0-2f2a075a858c"),
    "a981e274-5f05-42c2-9bef-8a41480a021d": ("Fairhills Ct", "a981e274-5f05-42c2-9bef-8a41480a021d"),
    "e45a5b33-6b33-4860-a1f0-eb7b3187dcb9": ("Fairhills Ct merged", "a981e274-5f05-42c2-9bef-8a41480a021d"),
}
AGENTS_ENV = HOME / ".config" / "placeframe" / "agents_client.env"
CREDENTIALS = HOME / "github" / "placeframe" / ".credentials"
_token: dict = {}


def router_token() -> str | None:
    """The route API needs a sign-in (task #132): a token of the agents' service account (client credentials),
    cached until shortly before it expires. None when the client is not set up (the route call then gets 401)."""
    if _token.get("exp", 0) - time.time() > 60:
        return _token["t"]
    env: dict[str, str] = {}
    for f in (CREDENTIALS, AGENTS_ENV):
        if f.exists():
            env |= dict(ln.split("=", 1) for ln in f.read_text().splitlines() if "=" in ln and not ln.startswith("#"))
    if not env.get("PLACEFRAME_CLIENT_SECRET") or not env.get("PLACEFRAME_URL"):
        return None
    url = env["PLACEFRAME_URL"].rstrip("/") + "/auth/realms/placeframe-dev/protocol/openid-connect/token"
    form = urllib.parse.urlencode({"grant_type": "client_credentials", "client_id": env.get("PLACEFRAME_CLIENT_ID",
                                   "placeframe-agents"), "client_secret": env["PLACEFRAME_CLIENT_SECRET"],
                                   "scope": "openid"}).encode()  # userinfo (the mapper's token check) needs openid
    with urllib.request.urlopen(urllib.request.Request(url, data=form), timeout=30) as r:
        j = json.loads(r.read())
    _token.update(t=j["access_token"], exp=time.time() + j.get("expires_in", 300))
    return _token["t"]


IDENTITY = {"translation": {"x": 0.0, "y": 0.0, "z": 0.0}, "rotation": {"x": 0.0, "y": 0.0, "z": 0.0, "w": 1.0}}


def transform(pose: dict) -> dict:
    q, t = pose["q"], pose["t"]
    return {"translation": dict(zip("xyz", t)), "rotation": dict(zip("xyzw", q))}


class State:
    def __init__(self, log: Path | None, router: str):
        self.lock = threading.Lock()
        self.scenario: dict = {}
        self.track: dict | None = None
        self.pois: dict[str, list] = {}
        self.requests: list[dict] = []
        self.log = log.open("a") if log else None
        self.router = router
        self.follow_fixes = 0
        self.map_loading_left = 0
        self.retry_after = "2"
        self.commands: list[dict] = []
        self.devices = DeviceStubs()
        self.uploads = UploadStubs()

    def record(self, entry: dict) -> None:
        entry = {"time": dt.datetime.now().isoformat(timespec="milliseconds")} | entry
        with self.lock:
            self.requests.append(entry)
            if self.log:
                self.log.write(json.dumps(entry) + "\n")
                self.log.flush()

    def set_scenario(self, sc: dict) -> dict:
        if sc.get("mode") == "track":
            tr = json.loads((TRACKS / f"{sc['track']}.json").read_text())
            t0 = float(sc.get("t0", 0))
            t1 = float(sc.get("t1", tr["poses"][-1]["t"]))
            warm = float(sc.get("warmup_s", 0))  # odometry before t0 is played too: the walk's history
            poses = [p for p in tr["poses"] if t0 - warm - 1 <= p["t"] <= t1 + 1]
            self.track = tr
            app = {"mode": "track", "name": sc.get("name", sc["track"]), "t0": t0 - warm, "t1": t1, "poses": poses,
                   "hold": t0 if sc.get("hold", True) else None,
                   "frames": [r["t"] for r in tr["responses"]], "map_id": tr["map_id"]}
        else:
            plan = json.loads((VIEWER / MAPS[sc["map_id"]][1] / "floorplan.json").read_text())
            self.track = None
            self.follow_fixes = 0
            app = sc | {"up": plan["frame"]["gravity_up"],
                        "floor_heights": [lv["floor_height"] for lv in plan["levels"]]}
        with self.lock:
            self.scenario = sc
            self.app_scenario = app
            self.map_loading_left = int(sc.get("map_loading", 0))
            self.retry_after = str(sc.get("retry_after_s", 2))
        return {"ok": True, "mode": app["mode"]}

    def answer(self, image: bytes) -> tuple[int, dict, float]:
        """The /localize/track answer for a simulated frame: (status, body, delay seconds)."""
        m = re.search(rb"PFSIM (\d+|follow)", image)
        sc = self.scenario
        if m is None:
            return 400, {"detail": "not a simulated frame"}, 0.0
        if m.group(1) == b"follow":
            self.follow_fixes += 1
            return 201, {"map_id": sc["map_id"], "probability": 0.99, "sigma_m": 0.15, "fixes": self.follow_fixes,
                         "hypotheses": 1, "unknown": 0.01, "odometry_from_map_transform": IDENTITY,
                         "frame_candidates": 1, "frame_agreed": True, "frame_confidence": 0.9, "frame_inliers": 300,
                         "frame_source": "sim follow"}, float(sc.get("latency_s", 0.3))
        tr = self.track
        i = int(m.group(1))
        if tr is None or i >= len(tr["responses"]):
            return 404, {"detail": "no such recorded frame"}, 0.0
        r = tr["responses"][i]
        delay = max(0.0, r["avail"] - r["t"])
        if r["status"] >= 400:
            return r["status"], {"detail": "recorded error"}, delay
        p = r["probability"]
        body = {"map_id": tr["map_id"], "probability": p, "sigma_m": r["sigma_m"], "fixes": r["fixes"] or 0,
                "hypotheses": 1, "unknown": round(1 - p, 4), "frame_candidates": 1 if r["frame_agreed"] else 0,
                "frame_agreed": r["frame_agreed"], "frame_source": "recorded"}
        if r["align"] is not None:
            body["odometry_from_map_transform"] = transform(r["align"])
        if r["frame_agreed"]:
            body |= {"frame_confidence": 0.8, "frame_inliers": 200}
        return 201, body, delay

    # The Retry-After of a 503 map_loading answer while the scenario's map still loads, else None.
    def map_loading(self) -> str | None:
        with self.lock:
            if self.map_loading_left <= 0:
                return None
            self.map_loading_left -= 1
            return self.retry_after


class DeviceStubs:
    """The device pairing API of #360 (docker/api/src/routers/devices.py), in memory, for Pair a device (#362):
    POST/GET/DELETE /devices/pairings, GET /devices, PATCH/DELETE /devices/{id}. POST /sim/pair is the device camera
    that reads the open code (POST /devices/pair at the real server). The code is not recorded in the request log."""

    TTL_S = 300
    ALPHABET = "0123456789ABCDEFGHJKMNPQRSTVWXYZ"

    def __init__(self):
        self.lock = threading.Lock()
        self.pairings: dict[str, dict] = {}
        self.devices: dict[str, dict] = {}
        self.n = 0

    @staticmethod
    def _now() -> str:
        return dt.datetime.now(dt.UTC).isoformat(timespec="seconds").replace("+00:00", "Z")

    def _state(self, p: dict) -> str:
        return "expired" if p["state"] == "waiting" and time.time() > p["expires"] else p["state"]

    def handle(self, method: str, path: str, body: dict) -> tuple[int, object] | None:
        import secrets
        with self.lock:
            if path == "/devices/pairings" and method == "POST":
                for p in self.pairings.values():
                    if p["state"] == "waiting":
                        p["state"] = "cancelled"
                self.n += 1
                pid = f"00000000-0000-4000-8000-{self.n:012d}"
                code = "".join(secrets.choice(self.ALPHABET) for _ in range(8))
                self.pairings[pid] = {"id": pid, "code": code, "state": "waiting", "expires": time.time() + self.TTL_S,
                                      "map_ids": body.get("map_ids") or [], "device_id": None}
                exp = (dt.datetime.now(dt.UTC) + dt.timedelta(seconds=self.TTL_S)).isoformat(timespec="seconds")
                return 201, {"id": pid, "code": code, "qr_text": f"HTTP://10.0.2.2:8170/PAIR/{code}", "expires_at": exp,
                             "expires_in": self.TTL_S}
            m = re.fullmatch(r"/devices/pairings/([0-9a-f-]+)", path)
            if m:
                p = self.pairings.get(m.group(1))
                if p is None:
                    return 404, {"detail": "no pairing", "extra": {"code": "not_found"}}
                if method == "DELETE":
                    if p["state"] == "waiting":
                        p["state"] = "cancelled"
                    return 204, b""
                return 200, {"id": p["id"], "state": self._state(p), "expires_at": self._now(),
                             "device": self.devices.get(p["device_id"])}
            if path == "/sim/pair" and method == "POST":  # the device camera reads the open code
                p = next((p for p in self.pairings.values() if self._state(p) == "waiting"), None)
                if p is None:
                    return 410, {"detail": "no open code", "extra": {"code": "pairing_code_invalid"}}
                self.n += 1
                did = f"11111111-0000-4000-8000-{self.n:012d}"
                self.devices[did] = {"id": did, "name": body.get("name") or "Sim camera", "model": "ESP32-P4 fisheye",
                                     "hardware_id": "sim", "firmware": "1.0.0", "created_at": self._now(),
                                     "last_seen_at": None, "requests_today": 0, "map_ids": p["map_ids"],
                                     "camera_profile_id": None, "revoked_at": None}
                p["state"], p["device_id"] = "paired", did
                return 201, {"device_id": did, "code": p["code"]}  # the code: for the test's "never logged" check
            if path == "/devices" and method == "GET":
                return 200, list(self.devices.values())
            m = re.fullmatch(r"/devices/([0-9a-f-]+)", path)
            if m:
                d = self.devices.get(m.group(1))
                if d is None:
                    return 404, {"detail": "no device", "extra": {"code": "not_found"}}
                if method == "DELETE":
                    d["revoked_at"] = d["revoked_at"] or self._now()
                    return 204, b""
                if method == "PATCH":
                    for k in ("name", "map_ids"):
                        if body.get(k) is not None:
                            d[k] = body[k]
                    return 200, d
        return None


class UploadStubs:
    """The map updater's recording upload protocol in memory (placeframe-insta360 mapper/server.py), for the app's
    upload queue: POST /uploads/check, POST /uploads (an unfinished upload of the same name, size and last_modified
    continues), GET /uploads/{id}, PATCH /uploads/{id} (409 with the server's offset, 422 for a bad piece checksum,
    415 when the file is not an MP4), GET /uploads. The file's bytes are not kept: only the count and the SHA-256.
    Test controls (POST /sim/uploads): "token" sets the access token that is valid (another token gets 401, and the
    token endpoint gives the valid one), "refuse_refresh" makes the token endpoint refuse a refresh (400),
    "fail" is a list of {"method", "status", "retry_after"} for the next upload requests, "delay_ms" slows each
    piece, "job" sets {"id", "state", "map_name", "error", "match", "shared_candidate"} of an upload's job (#545: match
    is {"outcome", "by", "gps", "text"}, shared_candidate {"map_id", "name", "owner", "distance_m"}). POST
    /uploads/{id}/info (#541) takes location_note always and the map fields until the job runs; each request is kept
    in the upload's "infos". GET /sim/uploads shows the uploads."""

    def __init__(self):
        self.lock = threading.Lock()
        self.uploads: dict[str, dict] = {}
        self.token = "sim-token"
        self.refuse_refresh = False
        self.fail: list[dict] = []
        self.delay_ms = 0
        self.refreshes = 0
        self.n = 0

    def control(self, b: dict) -> dict:
        with self.lock:
            if "token" in b:
                self.token = b["token"]
            if "refuse_refresh" in b:
                self.refuse_refresh = bool(b["refuse_refresh"])
            if "fail" in b:
                self.fail = list(b["fail"])
            if "delay_ms" in b:
                self.delay_ms = int(b["delay_ms"])
            if b.get("clear"):
                self.uploads.clear()
            j = b.get("job")
            if j and j.get("id") in self.uploads:
                self.uploads[j["id"]].update(job_state=j.get("state"), map_name=j.get("map_name"), error=j.get("error"),
                                             match=j.get("match"), shared_candidate=j.get("shared_candidate"))
            return self.view()

    def view(self) -> dict:
        return {"token": self.token, "refreshes": self.refreshes,
                "uploads": [{k: v for k, v in u.items() if k != "hash"} | {"sha256_now": u["hash"].hexdigest()}
                            for u in self.uploads.values()]}

    def token_reply(self, form: dict) -> tuple[int, dict]:
        with self.lock:
            if form.get("grant_type") == "refresh_token":
                self.refreshes += 1
                if self.refuse_refresh:
                    return 400, {"error": "invalid_grant", "error_description": "Session not active"}
            return 200, {"access_token": self.token, "refresh_token": "sim-refresh", "expires_in": 36000,
                         "refresh_expires_in": 360000, "token_type": "Bearer"}

    def _status(self, u: dict) -> dict:
        return {"id": u["id"], "offset": u["offset"], "size": u["size"], "complete": u["complete"],
                "job_id": u["id"] if u["complete"] else None,
                "state": "uploaded" if u["complete"] else "paused"}

    def _info(self, u: dict, b: dict) -> dict:
        """POST /uploads/{id}/info with the server's rules: the note always, the map fields until the job runs."""
        u["infos"].append(b)
        applied, not_applied = [], {}
        if "location_note" in b:
            u["location_note"] = str(b["location_note"])[:500] or None
            applied.append("location_note")
        started = u["complete"] and u["job_state"] not in (None, "queued")
        for k in ("map_id", "new_map", "new_name", "folder", "replace"):
            if k not in b:
                continue
            name = "map" if k in ("map_id", "new_map") else k
            if started:
                not_applied[name] = "the job of this upload has started: its map and name cannot change now"
                continue
            if name == "map":
                u["map_id"], u["new_map"], u["group"] = b.get("map_id"), bool(b.get("new_map")), b.get("group")
            if name not in applied:
                applied.append(name)
        return {"id": u["id"], "applied": applied, "not_applied": not_applied, "location_note": u["location_note"],
                "map_id": u["map_id"], "map_name": u["map_name"], "new_map": u["new_map"], "job_state": u["job_state"]}

    def handle(self, method: str, path: str, headers, read_body) -> tuple[int, object, dict]:
        """(status, body, extra headers). read_body() gives the request's bytes."""
        rest = path[len("/mapper/api/uploads"):]
        body = read_body()
        with self.lock:
            if headers.get("Authorization") != f"Bearer {self.token}":
                return 401, {"detail": "session expired — sign in again"}, {}
            for i, f in enumerate(self.fail):
                if f.get("method", "PATCH") == method:
                    del self.fail[i]
                    extra = {"Retry-After": str(f["retry_after"])} if "retry_after" in f else {}
                    return int(f["status"]), {"detail": f.get("detail", "test failure")}, extra
            delay = self.delay_ms if method == "PATCH" else 0
        if delay:
            time.sleep(delay / 1000)
        with self.lock:
            if rest == "/check" and method == "POST":
                out = []
                for f in json.loads(body).get("files") or []:
                    hits = [u for u in self.uploads.values() if u["filename"] == f["name"] and u["size"] == f["size"]]
                    u = next((u for u in hits if u["complete"]), hits[0] if hits else None)
                    item = {"name": f["name"], "size": f["size"]}
                    if u is None:
                        item["status"] = "new"
                    elif u["complete"]:
                        item |= {"status": "uploaded", "upload_id": u["id"], "job_id": u["id"], "job_state": u["job_state"],
                                 "map_name": u["map_name"], "error": u["error"], "current": None}
                    else:
                        item |= {"status": "paused", "upload_id": u["id"], "offset": u["offset"]}
                    out.append(item)
                return 200, out, {}
            if rest == "" and method == "POST":
                b = json.loads(body)
                name, size = str(b.get("filename", "")), int(b.get("size", 0))
                if not name.lower().endswith(".insv"):
                    return 400, {"detail": "upload the raw .insv recording"}, {}
                if size <= 0 or not (b.get("map_id") or b.get("new_map")):
                    return 400, {"detail": "size and either map_id or new_map are required"}, {}
                fp = f"{name}|{size}|{b.get('last_modified')}"
                for u in self.uploads.values():
                    if u["fingerprint"] == fp and not u["complete"]:
                        return 200, {"id": u["id"], "offset": u["offset"], "size": size, "resumed": True}, {}
                self.n += 1
                uid = f"{self.n:012x}"
                self.uploads[uid] = {"id": uid, "fingerprint": fp, "filename": name, "size": size, "offset": 0,
                                     "complete": False, "hash": hashlib.sha256(), "sha256": b.get("sha256"),
                                     "client": b.get("client"), "map_id": b.get("map_id"), "new_map": bool(b.get("new_map")),
                                     "group": b.get("group"), "job_state": None, "map_name": None, "error": None,
                                     "allow_shared": bool(b.get("allow_shared")), "location_note": b.get("location_note"),
                                     "match": None, "shared_candidate": None, "infos": [], "pieces": []}
                return 200, {"id": uid, "offset": 0, "size": size, "resumed": False}, {}
            if rest == "" and method == "GET":
                return 200, {"uploads": [self._status(u) | {"filename": u["filename"], "job_state": u["job_state"],
                                                              "current": None, "error": u["error"], "map_id": u["map_id"],
                                                              "map_name": u["map_name"], "new_map": u["new_map"],
                                                              "client": u["client"], "match": u["match"],
                                                              "location_note": u["location_note"]}
                                         | ({"shared_candidate": u["shared_candidate"]} if u["shared_candidate"] else {})
                                         for u in reversed(self.uploads.values())]}, {}
            if rest.endswith("/info") and method == "POST":
                u = self.uploads.get(rest[1:-len("/info")])
                if u is None:
                    return 404, {"detail": "unknown upload"}, {}
                return 200, self._info(u, json.loads(body)), {}
            u = self.uploads.get(rest.lstrip("/"))
            if u is None:
                return 404, {"detail": "unknown upload"}, {}
            if method == "GET":
                return 200, self._status(u), {}
            if method == "PATCH":
                if u["complete"]:
                    return 200, self._status(u), {}
                want = headers.get("X-Chunk-SHA256", "")
                if want and hashlib.sha256(body).hexdigest() != want.lower():
                    return 422, {"detail": "chunk checksum mismatch — resend"}, {}
                if int(headers.get("Upload-Offset", -1)) != u["offset"]:
                    return 409, {"offset": u["offset"]}, {}
                if u["offset"] + len(body) > u["size"]:
                    return 400, {"detail": "chunk overruns declared size"}, {}
                if u["offset"] == 0 and body[4:8] != b"ftyp":
                    return 415, {"detail": "not an Insta360 recording (.insv is an MP4 file)"}, {}
                u["pieces"].append([u["offset"], len(body)])
                u["hash"].update(body)
                u["offset"] += len(body)
                if u["offset"] == u["size"]:
                    u["complete"], u["job_state"] = True, "queued"
                    u["sha256_ok"] = u["sha256"] is None or u["sha256"] == u["hash"].hexdigest()
                return 200, self._status(u), {}
        return 404, {"detail": "not found"}, {}


def make_handler(state: State):
    class H(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, *a):  # the request log is state.record
            pass

        def _send(self, code: int, body, ctype="application/json", headers: dict[str, str] | None = None):
            data = body if isinstance(body, bytes) else json.dumps(body).encode()
            self.send_response(code)
            self.send_header("Content-Type", ctype)
            for k, v in (headers or {}).items():
                self.send_header(k, v)
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)

        def _body(self) -> bytes:
            n = int(self.headers.get("Content-Length") or 0)
            return self.rfile.read(n) if n else b""

        def _json(self) -> dict:
            b = self._body()
            return json.loads(b) if b else {}

        def do_GET(self):
            self._route("GET")

        def do_POST(self):
            self._route("POST")

        def do_PATCH(self):
            self._route("PATCH")

        def do_DELETE(self):
            self._route("DELETE")

        def _route(self, method: str):
            path = self.path.split("?")[0]
            entry = {"method": method, "path": path}
            try:
                code = self._handle(method, path, entry)
            except Exception as e:  # noqa: BLE001 — a test server: report, do not die
                code = 500
                entry["error"] = repr(e)
                self._send(500, {"detail": repr(e)})
            entry["status"] = code
            if not path.startswith("/sim/log") and not (path == "/sim/command" and code == 204):
                state.record(entry)

        def _handle(self, method: str, path: str, entry: dict) -> int:
            if method == "POST" and path.endswith("/protocol/openid-connect/token"):
                form = dict(urllib.parse.parse_qsl(self._body().decode()))
                entry["grant_type"] = form.get("grant_type")
                code, reply = state.uploads.token_reply(form)
                self._send(code, reply)
                return code
            if path == "/sim/uploads":  # the upload queue tests: controls and the uploads' state
                self._send(200, state.uploads.control(self._json()) if method == "POST" else state.uploads.view())
                return 200
            if path.startswith("/mapper/api/uploads"):  # the recording upload protocol
                code, reply, extra = state.uploads.handle(method, path, self.headers, self._body)
                entry["offset"] = self.headers.get("Upload-Offset")
                self._send(code, reply, headers=extra)
                return code
            if path == "/sim/scenario":
                if method == "POST":
                    self._send(200, state.set_scenario(self._json()))
                    return 200
                self._send(200, getattr(state, "app_scenario", {}) or {"mode": "none"})
                return 200
            if path == "/sim/command":
                if method == "POST":
                    with state.lock:
                        state.commands.append(self._json())
                    self._send(200, {"ok": True})
                    return 200
                with state.lock:
                    cmd = state.commands.pop(0) if state.commands else None
                if cmd is None:
                    self._send(204, b"")
                    return 204
                entry["command"] = cmd
                self._send(200, cmd)
                return 200
            if path == "/sim/pois" and method == "POST":
                b = self._json()
                state.pois[b["map_id"]] = b["pois"]
                self._send(200, {"ok": True, "n": len(b["pois"])})
                return 200
            if path == "/sim/log":
                self._send(200, state.requests)
                return 200
            if path == "/localization-maps":
                self._send(200, [{"id": k, "name": v[0], "active": True, "created_at": "2026-11-18T00:00:00Z",
                                  "reconstruction_id": k, "position_x": 0, "position_y": 0, "position_z": 0}
                                 for k, v in MAPS.items()])
                return 200
            if path == "/localize/track" and method == "POST" and (retry := state.map_loading()) is not None:
                self._body()
                entry |= {"map_loading": True, "retry_after": retry}
                # The API's answer while the localizer loads the map (Litestar error body: the detail of a 5xx is
                # always "Internal Server Error"; the code is in extra).
                self._send(503, {"status_code": 503, "detail": "Internal Server Error", "extra": {"code": "map_loading"}},
                           headers={"Retry-After": retry})
                return 503
            if path == "/localize/track" and method == "POST":
                code, body, delay = state.answer(self._body())
                entry |= {"answer": {k: body.get(k) for k in ("probability", "frame_agreed")}, "delay": delay}
                time.sleep(delay)
                self._send(code, body)
                return code
            if path == "/mapper/api/device-tests" and method == "GET":  # What to test (#64), first-screen card (#281)
                place = urllib.parse.parse_qs(urllib.parse.urlsplit(self.path).query).get("place", [""])[0]
                doc = json.loads(DEVICE_TESTS.read_text())
                tests = [{**t, "status": "open", "last": None} for t in doc["tests"]
                         if not place or place in t.get("places", ["any"]) or "any" in t.get("places", ["any"])]
                self._send(200, {"place": place, "places": ["any", "fairhills", "lakehouse"], "tests": tests})
                return 200
            m = re.fullmatch(r"/mapper/api/device-tests/([a-z0-9-]+)/(start|result)", path)
            if m and method == "POST":
                entry["device_test"] = {"id": m.group(1), "kind": m.group(2), **self._json()}
                self._send(200, {"ok": True, "started": dt.datetime.now(dt.UTC).isoformat(timespec="seconds")})
                return 200
            if path.startswith("/devices") or path == "/sim/pair":  # Pair a device (#362)
                r = state.devices.handle(method, path, self._json())
                if r is not None:
                    self._send(r[0], r[1])
                    return r[0]
            if path == "/mapper/api/issues" and method == "POST":  # issue reports (#126), voice feedback (#127)
                b = self._json()
                entry["issue"] = {k: b.get(k) for k in ("text", "source", "page", "map_id", "version")}
                self._send(200, {"id": f"sim-issue-{len(state.requests)}", "area": "app", "status": "new"})
                return 200
            m = re.fullmatch(r"/mapper/api/maps(?:/([0-9a-f-]+)(/.*)?)?", path)
            if m is None:
                self._send(404, {"detail": "not found"})
                return 404
            mid, rest = m.group(1), m.group(2) or ""
            if mid is None:
                self._send(200, [])
                return 200
            plan_id = MAPS.get(mid, (None, mid))[1]
            if rest == "/floorplan":
                f = VIEWER / plan_id / "floorplan.json"
                if not f.is_file():
                    self._send(404, {"detail": "no floor plan"})
                    return 404
                self._send(200, f.read_bytes())
                return 200
            if rest.startswith("/slices"):
                self._send(404, {"detail": "no slices in the simulation"})
                return 404
            if rest == "/route" and method == "POST":
                body = self._body()
                entry["request"] = json.loads(body)
                headers = {"Content-Type": "application/json"}
                if token := router_token():
                    headers["Authorization"] = f"Bearer {token}"
                req = urllib.request.Request(state.router.format(plan_id), data=body, headers=headers)
                try:
                    with urllib.request.urlopen(req, timeout=60) as r:
                        data, code = r.read(), r.status
                except urllib.error.HTTPError as e:
                    data, code = e.read(), e.code
                if code == 200:
                    j = json.loads(data)
                    entry["route"] = {"length_m": j.get("length_m"), "goal": j.get("goal", {}).get("room_name")}
                self._send(code, data)
                return code
            if rest.startswith("/pois"):
                pois = state.pois.setdefault(mid, [])
                pid = rest[len("/pois/"):] if rest.startswith("/pois/") else None
                if method == "GET":
                    self._send(200, {"schema": "placeframe.pois/1", "map_id": mid, "pois": pois})
                    return 200
                if method == "POST":
                    b = self._json()
                    old = next((p for p in pois if p["id"] == b.get("id")), None)
                    if old:
                        self._send(200, old)
                        return 200
                    poi = {"id": b.get("id") or f"sim{len(pois)}", "name": b["name"], "p3": b["p3"],
                           "level": b.get("level"), "created": dt.datetime.now(dt.UTC).isoformat()}
                    pois.append(poi)
                    entry["poi"] = poi
                    self._send(201, poi)
                    return 201
                poi = next((p for p in pois if p["id"] == pid), None)
                if poi is None:
                    self._send(404, {"detail": "no such point"})
                    return 404
                if method == "PATCH":
                    poi["name"] = self._json()["name"]
                    self._send(200, poi)
                    return 200
                if method == "DELETE":
                    pois.remove(poi)
                    self._send(204, b"")
                    return 204
            self._send(404, {"detail": "not found"})
            return 404

    return H


class Server(ThreadingHTTPServer):
    def handle_error(self, request, client_address):  # the app was stopped mid-request: not an error here
        pass


def serve(port: int = 8170, log: Path | None = None, router: str = ROUTER) -> ThreadingHTTPServer:
    state = State(log, router)
    srv = Server(("127.0.0.1", port), make_handler(state))
    srv.daemon_threads = True
    srv.state = state  # type: ignore[attr-defined]
    return srv


def main() -> None:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--port", type=int, default=8170)
    ap.add_argument("--log", type=Path)
    ap.add_argument("--router", default=ROUTER)
    a = ap.parse_args()
    srv = serve(a.port, a.log, a.router)
    print(f"sim server on http://127.0.0.1:{a.port}", flush=True)
    srv.serve_forever()


if __name__ == "__main__":
    main()
