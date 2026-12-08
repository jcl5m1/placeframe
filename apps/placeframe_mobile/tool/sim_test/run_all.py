"""Emulator tests of the spoken directions (task #43) with the real app: one command, a pass/fail table.

  tool/sim_test/run_all.sh [--no-build] [--keep-emulator] [--only NAME[,NAME]] [--out DIR]

1. Builds the debug APK with the simulation input (lib/sim.dart: --dart-define=PF_SIM=true) and the test server
   address (http://10.0.2.2:8170: the host, seen from the emulator).
2. Starts the test server (sim_server.py, in this process) and the Android emulator (emulator/start.sh: Docker,
   KVM, Android 14 with Google Play services; the phone's speaker and microphone are WAV files).
3. Installs the APK and runs the tests. Each test clears the app, sets the scenario (a recorded walk, or a walker
   who follows the route), seeds test points of interest from the floor plan's object labels, presses the app's
   controls through the accessibility tree, and checks the app's "PF:EV" log lines. Spoken destinations are
   said by a synthetic voice (Piper) into the emulator's microphone and recognized by the phone's own recognizer
   (the Google speech dialog). What the phone says is recorded and transcribed (faster-whisper, CPU) and compared
   with the cues the app logged.
4. Writes everything to DIR (default ~/pf_data/sim_test/results/<time>): results.json, results.md (the table),
   logcat.txt, requests.jsonl (what the app asked the server), audio per test and its transcript.
5. Stops the emulator (unless --keep-emulator).

Needs: Docker with /dev/kvm, the Android SDK (~/sdk/android) with "emulator" and
"system-images;android-34;google_apis_playstore;x86_64", Flutter (~/sdk/flutter), the map-updater on
http://127.0.0.1:8150 (route planner), the floor plans in ~/pf_x5/viewer/maps, the recorded walks of
placeframe-insta360 research/spoken_directions/tracks, internet access for the Google recognizer, and the Python
venv of run_all.sh (faster-whisper, piper-tts, jiwer).
"""
from __future__ import annotations

import argparse
import datetime as dt
import hashlib
import json
import math
import os
import re
import sqlite3
import struct
import subprocess
import sys
import threading
import time
import urllib.request
import wave
from pathlib import Path

import soundfile
from kokoro_onnx import Kokoro

HERE = Path(__file__).resolve().parent
APP = HERE.parent.parent
sys.path.insert(0, str(HERE))
import sim_server  # noqa: E402

HOME = Path.home()
SDK = Path(os.environ.get("ANDROID_SDK_ROOT", HOME / "sdk" / "android"))
ADB = str(SDK / "platform-tools" / "adb")
FLUTTER = str(Path(os.environ.get("FLUTTER", HOME / "sdk" / "flutter" / "bin" / "flutter")))
PORT = int(os.environ.get("PF_SIM_PORT", 5580))
SERIAL = f"emulator-{PORT}"
SERVER_PORT = 8170
SERVER = f"http://127.0.0.1:{SERVER_PORT}"
AUDIO = Path(os.environ.get("PF_SIM_AUDIO", HOME / "pf_data" / "sim_test" / "audio"))
PIPER_VOICE = Path(os.environ.get("PF_SIM_PIPER_VOICE", "/mnt/hdd12t/shared/piper_voices/en_US-lessac-medium.onnx"))
# The synthetic user's voice: "piper" (PIPER_VOICE) or "kokoro:<voice>" (Kokoro-82M, KOKORO_DIR).
USER_VOICE = os.environ.get("PF_SIM_USER_VOICE", "piper")
KOKORO_DIR = Path(os.environ.get("PF_SIM_KOKORO_DIR", "/mnt/hdd12t/shared/kokoro"))
PACKAGE = "org.outernet.placeframe.placeframe_mobile"
VIEWER = HOME / "pf_x5" / "viewer" / "maps"
LAKEHOUSE = "913aee92-baec-4cf5-9ce0-2f2a075a858c"
FAIRHILLS = "a981e274-5f05-42c2-9bef-8a41480a021d"
DEFINES = {"PF_SIM": "true", "PF_SERVER": "http://10.0.2.2:8170", "PF_USER": "sim",
           "PF_MAPPER_URL": "http://10.0.2.2:8170/mapper/api", "PF_DEFAULT_MAP": "lakehouse",
           # Import from camera is hidden in phone builds until the cable transfer works (#719); the tests keep it.
           "PF_CAMERA_IMPORT": "true"}
# Test points of interest: the object of this label with the highest confidence (the first of equals), named as a
# user would. Map -> [(object label, level, POI name)].
TEST_POIS = {
    LAKEHOUSE: [("stove", 0, "stove"), ("sofa", 0, "sofa"), ("toilet", 0, "toilet"), ("bed", 0, "my bed")],
    FAIRHILLS: [("refrigerator", 1, "fridge"), ("toilet", 0, "toilet"), ("bed", 2, "my bed")],
}
TTS_WER_MAX = 0.25  # per test: word error rate of the transcript against the cues that were said in full


def adb(*args: str, check: bool = False, timeout: float = 60) -> str:
    r = subprocess.run([ADB, "-s", SERIAL, *args], capture_output=True, text=True, timeout=timeout)
    if check and r.returncode != 0:
        raise RuntimeError(f"adb {' '.join(args)}: {r.stderr.strip()}")
    return r.stdout


def clear_app() -> None:
    """Clears the app's data like `pm clear`, but keeps the Flutter assets that a debug app extracts on its first
    start (app_flutter/flutter_assets, 118 MB, and its res_timestamp marker): `pm clear` before every test made the
    app write them again each time (task #135). Falls back to `pm clear` if run-as fails."""
    script = (f"cd /data/data/{PACKAGE} && for f in * .[!.]*; do [ -e \"$f\" ] || continue; "
              "[ \"$f\" = app_flutter ] || rm -rf \"$f\"; done; cd app_flutter 2>/dev/null && for f in * .[!.]*; do "
              "[ -e \"$f\" ] || continue; case \"$f\" in flutter_assets|res_timestamp-*) ;; *) rm -rf \"$f\";; esac; "
              "done; echo cleared")
    if "cleared" not in adb("shell", f"run-as {PACKAGE} sh -c '{script}'"):
        adb("shell", "pm", "clear", PACKAGE)
        return
    adb("shell", "rm", "-rf", f"/sdcard/Android/data/{PACKAGE}", f"/sdcard/Android/media/{PACKAGE}")


NOTIFICATIONS = "android.permission.POST_NOTIFICATIONS"


def notifications_granted() -> bool:
    return f"{NOTIFICATIONS}: granted=true" in adb("shell", "dumpsys", "package", PACKAGE)


def window_focus() -> str:
    """The window that has the input focus (for example the permission dialog of Android, or the app)."""
    return " ".join(line.strip() for line in adb("shell", "dumpsys", "window").splitlines() if "mCurrentFocus" in line)


# Google apps that no test uses. The Play Store of the emulator updates them by itself, and each update is a second
# copy of the app in the data partition (6 GB): on 12-05 the partition had 0.8 GB free, and the app refused each
# copy from a camera ("Not enough space on the phone": its rule keeps 2 GB free, SpaceRule in Copier.kt).
# Not in the list: Google Play services, the Google app (speech recognition), the text-to-speech engine, the keyboard.
UNUSED_APPS = ["com.google.android.youtube", "com.google.android.apps.youtube.music", "com.google.android.apps.maps",
               "com.google.android.gm", "com.google.android.apps.photos", "com.google.android.apps.docs",
               "com.google.android.calendar", "com.google.android.apps.messaging", "com.google.android.dialer",
               "com.google.android.contacts", "com.google.android.deskclock", "com.google.android.apps.wellbeing",
               "com.android.chrome", "com.google.android.apps.restore"]
SPACE_MB = 2400  # the app's 2 GB that stay free, and the test recordings (42 MB from the camera, 80 MB uploads)


def free_mb() -> int:
    """The free space of the emulator's data partition in MB (0: not known)."""
    line = adb("shell", "df", "-k", "/data/user/0").strip().splitlines()[-1].split()
    return int(line[3]) // 1024 if len(line) > 3 and line[3].isdigit() else 0


def make_space() -> int:
    """Makes room on the emulator when it has less than SPACE_MB free: removes the Play Store updates of the Google
    apps that no test uses (each app falls back to the version of the system image). Returns the free MB."""
    free = free_mb()
    if free >= SPACE_MB:
        return free
    for p in UNUSED_APPS:
        adb("shell", "pm", "uninstall-system-updates", p, timeout=120)
    adb("shell", "pm", "trim-caches", "4096M", timeout=120)
    time.sleep(5)
    print(f"emulator storage: {free} MB free, {free_mb()} MB after the updates of {len(UNUSED_APPS)} unused Google apps were removed", flush=True)
    return free_mb()


def install_apk(apk: Path) -> None:
    """Installs the APK unless the same one (by SHA-1) is installed already: an install writes its 200 MB again."""
    sha = hashlib.sha1(apk.read_bytes()).hexdigest()
    mark = "/data/local/tmp/pf_sim_apk.sha1"
    if adb("shell", "pm", "path", PACKAGE).strip() and adb("shell", "cat", mark).strip() == sha:
        print("APK already installed (same SHA-1)", flush=True)
        return
    adb("install", "-r", "-g", str(apk), check=True, timeout=300)
    adb("shell", f"echo {sha} > {mark}")


def under_heavy(argv: list[str]) -> None:
    """Re-runs this command through bin/heavy (class android-emulator, one job at a time; a memory cap; waits while
    the machine is loaded; shows in the job report) unless it runs there already. emulator/start.sh labels the
    container with the job, so heavy stops it with the job. PF_SIM_NO_HEAVY=1: run directly."""
    heavy = os.environ.get("PF_SIM_HEAVY", str(HOME / "github" / "jcl5m1" / "discord_agent" / "bin" / "heavy"))
    if os.environ.get("HEAVY_UNIT") or os.environ.get("PF_SIM_NO_HEAVY") or not os.access(heavy, os.X_OK):
        return
    os.execv(heavy, [heavy, "--class", "android-emulator", "--mem", os.environ.get("PF_SIM_HEAVY_MEM", "8G"),
                     "--name", "sim-test " + Path(argv[0]).stem, "--", sys.executable, "-u", *argv])


def post(path: str, body: dict) -> dict:
    req = urllib.request.Request(SERVER + path, data=json.dumps(body).encode(), headers={"Content-Type": "application/json"})
    with urllib.request.urlopen(req, timeout=30) as r:
        return json.loads(r.read() or b"{}")


def server_log() -> list[dict]:
    with urllib.request.urlopen(SERVER + "/sim/log", timeout=10) as r:
        return json.loads(r.read())


def plan(map_id: str) -> dict:
    return json.loads((VIEWER / map_id / "floorplan.json").read_text())


def p3_on(doc: dict, level: int, p: list[float], height: float = 1.3) -> list[float]:
    """The map point [x, y, z] at plan point p of level, [height] above its floor (along gravity_up)."""
    up = doc["frame"]["gravity_up"]
    h = doc["levels"][level]["floor_height"] + height
    return [p[0], (h - up[0] * p[0] - up[2] * p[1]) / up[1], p[1]]


def test_pois(map_id: str) -> list[dict]:
    doc = plan(map_id)
    out = []
    for label, k, name in TEST_POIS[map_id]:
        objs = [o for o in doc["levels"][k]["objects"] if o["label"] == label]
        o = max(objs, key=lambda o: o.get("confidence") or 0)
        out.append({"id": f"test-{map_id[:4]}-{name.replace(' ', '-')}", "name": name, "level": k,
                    "p3": [round(v, 3) for v in p3_on(doc, k, o["center"])], "object": o["id"]})
    return out


def room_goal(map_id: str, label: str) -> tuple[int, list[float]]:
    for k, lv in enumerate(plan(map_id)["levels"]):
        for r in lv["rooms"]:
            if r.get("label") == label:
                return k, r["goal"]
    raise KeyError(label)


# ------------------------------------------------------------------------------------------------ the app's log

SYSTEM_TAGS = ["PFTransfer:V", "JobScheduler:V", "JobServiceContext:V", "JobScheduler.Concurrency:V", "JobScheduler.Connectivity:V",
               "JobScheduler.Quota:V", "ActivityManager:I", "ConnectivityService:I", "AndroidRuntime:E"]


class Log:
    """adb logcat (flutter tag) into a file; the PF:EV lines parsed as they come."""

    def __init__(self, path: Path):
        adb("logcat", "-c")
        self.f = path.open("w")
        self.proc = subprocess.Popen([ADB, "-s", SERIAL, "logcat", "-v", "epoch", "flutter:I", "*:S"],
                                     stdout=subprocess.PIPE, text=True)
        # The system's side of the same time, for the cause of a failure: the upload job (tag PFTransfer), Android's
        # job scheduler, the start and the end of processes, the networks. Only warnings of the other tags.
        self.system = subprocess.Popen([ADB, "-s", SERIAL, "logcat", "-v", "epoch", *SYSTEM_TAGS, "*:W"],
                                       stdout=path.with_name("logcat_system.txt").open("w"), stderr=subprocess.DEVNULL)
        self.events: list[dict] = []
        self.lines: list[str] = []
        self.lock = threading.Lock()
        threading.Thread(target=self._read, daemon=True).start()

    def _read(self):
        for line in self.proc.stdout:  # type: ignore[union-attr]
            self.f.write(line)
            self.f.flush()
            m = re.match(r"\s*(\d+\.\d+).*?PF:EV (\{.*\})\s*$", line)
            with self.lock:
                self.lines.append(line)
                if m:
                    try:
                        e = json.loads(m.group(2))
                    except ValueError:
                        continue
                    e["_wall"] = float(m.group(1))
                    self.events.append(e)

    def mark(self) -> int:
        with self.lock:
            return len(self.events)

    def since(self, i: int) -> list[dict]:
        with self.lock:
            return list(self.events[i:])

    def wait(self, i: int, pred, timeout: float) -> dict | None:
        end = time.time() + timeout
        while time.time() < end:
            for e in self.since(i):
                if pred(e):
                    return e
            time.sleep(0.2)
        return None

    def line_count(self) -> int:
        with self.lock:
            return len(self.lines)

    def wait_line(self, text: str, timeout: float, since: int = 0) -> bool:
        end = time.time() + timeout
        while time.time() < end:
            with self.lock:
                if any(text in ln for ln in self.lines[since:]):
                    return True
            time.sleep(0.2)
        return False

    def close(self):
        self.proc.terminate()
        self.system.terminate()
        self.f.close()


# ------------------------------------------------------------------------------------------------ audio

class Speaker:
    """The phone's audio output: /audio/out.wav of the emulator (44-byte header, then PCM as the header says)."""

    path = AUDIO / "out.wav"

    def __init__(self):
        self.rate, self.channels = 44100, 2

    def offset(self) -> int:
        return self.path.stat().st_size if self.path.exists() else 0

    def cut(self, a: int, b: int, out: Path) -> Path:
        hdr = self.path.open("rb").read(44)
        if hdr[:4] == b"RIFF":
            self.channels, self.rate = struct.unpack("<HI", hdr[22:28])
        a = max(a, 44)
        frame = 2 * self.channels
        with self.path.open("rb") as f:
            f.seek(a - (a - 44) % frame)
            data = f.read(max(0, b - a))
        data = data[: len(data) // frame * frame]
        import wave
        with wave.open(str(out), "wb") as w:
            w.setnchannels(self.channels)
            w.setsampwidth(2)
            w.setframerate(self.rate)
            w.writeframes(data)
        return out


def say_into_mic(text: str, out_dir: Path, write: bool = True) -> Path:
    """The phrase in a synthetic voice (Piper or Kokoro) as a WAV for the emulator's microphone (/audio/in.wav);
    with write=False only made (speak_destination writes it once the phone has opened the microphone)."""
    raw = out_dir / f"voice_{re.sub(r'[^a-z]+', '_', text.lower()).strip('_')}.wav"
    if USER_VOICE.startswith("kokoro:"):  # Kokoro-82M (kokoro-onnx), e.g. "kokoro:am_michael": a realistic voice
        kokoro_say(text, USER_VOICE.split(":", 1)[1], raw)
    else:
        subprocess.run([sys.executable, "-m", "piper", "-m", str(PIPER_VOICE), "-f", str(raw)], input=text.encode(),
                       check=True, capture_output=True)
    mic = out_dir / (raw.stem + "_mic.wav")
    # 0.8 s of silence first (the recognizer starts listening), 3 s after (it ends on silence); 44.1 kHz stereo.
    subprocess.run(["ffmpeg", "-loglevel", "error", "-y", "-i", str(raw), "-af", "adelay=800|800,apad=pad_dur=3",
                    "-ar", "44100", "-ac", "2", "-c:a", "pcm_s16le", str(mic)], check=True)
    if write:
        _mic(mic)
    return mic


def kokoro_say(text: str, voice: str, out: Path) -> None:
    k = Kokoro(str(KOKORO_DIR / "kokoro-v1.0.onnx"), str(KOKORO_DIR / "voices-v1.0.bin"))
    pcm, rate = k.create(text, voice=voice, speed=1.0, lang="en-us")
    soundfile.write(str(out), pcm, rate)


def _mic(wav: Path) -> None:
    # Write into the same file (same inode): the emulator opens it when the phone opens the microphone.
    (AUDIO / "in.wav").write_bytes(wav.read_bytes())


def mic_silence() -> None:
    _mic(HERE / "emulator" / "silence.wav")


def mic_empty() -> None:
    """A WAV without samples. The emulator keeps in.wav open from the first recording on and goes on reading where
    the last recording stopped; only at the end of the file does it start again from the beginning (task #136: after
    a shorter phrase, 'I have feedback: ...' was heard from the middle, 'message came too late'). An empty file
    puts it at the end, so the phrase written after the phone opened the microphone is read from its start."""
    with wave.open(str(AUDIO / "in.wav.tmp"), "wb") as w:
        w.setnchannels(2)
        w.setsampwidth(2)
        w.setframerate(44100)
    _mic(AUDIO / "in.wav.tmp")
    (AUDIO / "in.wav.tmp").unlink()


class MicOpen:
    """Tells when the phone opens its microphone: the Google recognizer logs '#audio# open audio source'
    (tag ALT.AudioRecordSource)."""

    def __init__(self):
        self.opened = threading.Event()
        self.proc = subprocess.Popen([ADB, "-s", SERIAL, "logcat", "-T", "1", "-v", "epoch", "ALT.AudioRecordSource:I",
                                      "*:S"], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True)
        self.armed = 0.0
        threading.Thread(target=self._read, daemon=True).start()

    def _read(self):
        for line in self.proc.stdout:
            try:
                t = float(line.split()[0])
            except (ValueError, IndexError):
                continue
            if "open audio source" in line and self.armed and t >= self.armed - 1:
                self.opened.set()

    def arm(self):
        self.opened.clear()
        self.armed = time.time()

    def close(self):
        self.proc.kill()


_whisper = None


# Whisper's voice activity filter (#132): without it, Whisper missed a short first cue after seconds of silence
# ('Where would you like to go?' in 2 of 5 voice_feedback runs); with it, 13 saved runs pass (WER equal or lower).
VAD = True


def transcribe(wav: Path) -> list[dict]:
    """Words with times (faster-whisper "small", CPU, int8)."""
    global _whisper
    import numpy as np
    import wave
    from faster_whisper import WhisperModel

    if _whisper is None:
        _whisper = WhisperModel(os.environ.get("PF_SIM_WHISPER", "small"), device="cpu", compute_type="int8",
                                cpu_threads=8)
    with wave.open(str(wav)) as w:
        n, ch, rate = w.getnframes(), w.getnchannels(), w.getframerate()
        a = np.frombuffer(w.readframes(n), dtype="<i2").reshape(-1, ch).mean(1) / 32768.0
    if len(a) < rate // 2:
        return []
    # The speech is quiet next to the recognizer's beeps: clip the beeps, then to full scale (else Whisper skips
    # the quiet speech next to them).
    loud = np.abs(a)[np.abs(a) > 3e-4]  # not the digital silence between utterances
    p = max(1e-3, float(np.percentile(loud, 99))) if len(loud) else 1.0
    a = np.clip(a, -p, p) * (0.9 / p)
    m = int(len(a) * 16000 / rate)
    x = np.interp(np.arange(m) * rate / 16000, np.arange(len(a)), a).astype(np.float32)
    segs, _ = _whisper.transcribe(x, language="en", word_timestamps=True, vad_filter=VAD)
    return [{"start": round(wd.start, 2), "end": round(wd.end, 2), "word": wd.word} for s in segs for wd in s.words]


NUMBERS = {w: str(i) for i, w in enumerate("zero one two three four five six seven eight nine ten eleven twelve "
                                          "thirteen fourteen fifteen sixteen seventeen eighteen nineteen twenty".split())}


def norm(text: str) -> str:
    t = text.lower().replace("o'clock", " oclock").replace("o clock", " oclock").replace("metres", "meters")
    t = t.replace("metre", "meter").replace("-", " ")
    t = re.sub(r"[^a-z0-9 ]", " ", t)
    t = re.sub(r"\bo clock\b", "oclock", " ".join(t.split()))
    return " ".join(NUMBERS.get(w, w) for w in t.split())


def tts_check(events: list[dict], words: list[dict]) -> dict:
    """The cues said in full (tts_done before the next tts_start) against the transcript: word error rate of their
    text in order, and their order in the transcript."""
    import jiwer

    starts = {e["id"]: e["_wall"] for e in events if e["ev"] == "tts_start"}
    dones = {e["id"]: e["_wall"] for e in events if e["ev"] == "tts_done"}
    cut_ids = {e["id"] for e in events if e["ev"] == "tts_done" and e.get("how") in ("cut", "error")}
    cues = [e for e in events if e["ev"] == "cue" and e["id"] in starts]
    full = []
    for i, c in enumerate(cues):
        nxt = cues[i + 1]["id"] if i + 1 < len(cues) else None
        d = dones.get(c["id"])
        cut = d is None or c["id"] in cut_ids or (nxt is not None and nxt in starts and starts[nxt] < d - 0.05)
        if not cut:
            full.append(c)
    hyp = norm(" ".join(w["word"] for w in words)).split()
    if not full:
        return {"ok": False, "why": "no cue was said in full", "cues": len(cues)}
    # Each cue said in full, in order, in the transcript: the window of the transcript (after the previous cue's)
    # with the lowest word error rate against the cue's text. Words of cut cues and the recognizer's beeps fall
    # between the windows and do not count.
    pos, per, errs, words_n = 0, [], 0.0, 0
    for c in full:
        ref = norm(c["text"]).split()
        best = (1.0, pos, pos)
        for j in range(pos, max(pos, len(hyp)) + 1):
            for n in range(max(1, len(ref) - 2), len(ref) + 3):
                if j + n > len(hyp):
                    break
                w = jiwer.wer(" ".join(ref), " ".join(hyp[j:j + n]))
                if w < best[0] - 1e-9:
                    best = (w, j, j + n)
            if best[0] == 0:
                break
        found = best[0] <= 0.5
        per.append({"cue": c["text"], "wer": round(best[0], 3), "heard": " ".join(hyp[best[1]:best[2]]) if found else ""})
        errs += min(1.0, best[0]) * len(ref)
        words_n += len(ref)
        if found:
            pos = best[2]
    wer = errs / max(1, words_n)
    order_ok = all(x["wer"] <= 0.5 for x in per)
    return {"ok": wer <= TTS_WER_MAX and order_ok, "wer": round(wer, 3), "order_ok": order_ok,
            "cues_full": len(full), "cues": len(cues), "per_cue": per, "hyp": " ".join(hyp)}


# ------------------------------------------------------------------------------------------------ test steps

class Runner:
    def __init__(self, out: Path, log: Log):
        self.out, self.log = out, log
        self.mic_open = MicOpen()
        self.speaker = Speaker()
        self.results: list[dict] = []

    def tap(self, label: str, timeout: float = 15, scroll: bool = False) -> str | None:
        """scroll: when the screen has no such control, its list scrolls one step (lib/sim.dart), for the next try."""
        i = self.log.mark()
        post("/sim/command", {"op": "tap", "label": label, "scroll": scroll})
        e = self.log.wait(i, lambda e: e["ev"] == "tap" and e.get("want") == label, timeout)
        return e.get("label") if e else None

    def labels(self, match: str = "") -> list[str]:
        """The labels on the screen that contain [match] (without case): a whole screen is longer than a logcat line."""
        i = self.log.mark()
        post("/sim/command", {"op": "labels", "match": match})
        e = self.log.wait(i, lambda e: e["ev"] == "labels", 15)
        return [x["label"] for x in (e or {}).get("labels", [])]

    def tap_retry(self, label: str, tries: int = 10, scroll: bool = False) -> str | None:
        """scroll: a scroll-to. Each try that does not find the control scrolls the screen's list one step."""
        for _ in range(tries):
            got = self.tap(label, scroll=scroll)
            if got:
                return got
            time.sleep(1)
        return None

    def launch(self, scenario: dict, pois: dict[str, list] | None = None) -> int:
        """Clears the app, sets the scenario and points, starts the app and localizing; returns the log mark."""
        adb("shell", "am", "force-stop", PACKAGE)
        clear_app()
        mic_silence()
        for mid in (LAKEHOUSE, FAIRHILLS, "e45a5b33-6b33-4860-a1f0-eb7b3187dcb9"):
            post("/sim/pois", {"map_id": mid, "pois": (pois or {}).get(mid, [])})
        post("/sim/scenario", scenario)
        self.req_mark = len(server_log())
        i = self.log.mark()
        n = self.log.line_count()
        adb("shell", "am", "start", "-n", f"{PACKAGE}/.MainActivity")
        if not self.log.wait_line("PF: selected", 40, since=n):  # the maps are listed and one is selected
            adb("shell", "am", "force-stop", PACKAGE)  # rarely the first start shows nothing: once more
            adb("shell", "am", "start", "-n", f"{PACKAGE}/.MainActivity")
            if not self.log.wait_line("PF: selected", 40, since=n):
                raise RuntimeError("the app did not list the maps")
        # Localization starts by itself after sign-in (task #304): no tap.
        if self.log.wait(i, lambda e: e["ev"] == "sim_start", 30):
            return i
        raise RuntimeError("localizing did not start by itself")

    def wait_certain(self, i: int, timeout: float = 60) -> dict | None:
        return self.log.wait(i, lambda e: e["ev"] == "certain" and e["certain"], timeout)

    def speak_destination(self, phrase: str, delay: float = 0.3, label: str = "Get directions") -> None:
        # Voice first (tasks #285, #318): "Get directions" on the Localize tab asks where to go and listens.
        self.speak_after(phrase, label, delay)

    def speak_after(self, phrase: str, label: str | None, delay: float = 0.3) -> None:
        """Taps [label] (None: no tap, the app opens the microphone by itself), waits until the microphone is open,
        then says [phrase] [delay] seconds later."""
        mic = say_into_mic(phrase, self.out, write=False)
        mic_empty()  # see mic_empty: the phrase is written once the microphone is open
        self.mic_open.arm()
        if label and not self.tap_retry(label):
            raise RuntimeError(f"no {label} button")
        if self.mic_open.opened.wait(25):
            time.sleep(delay)
        else:
            print("no 'open audio source' in the log: the phrase is written anyway", flush=True)
        _mic(mic)

    def choose_from_list(self, label: str) -> str | None:
        # Task #318: "Get directions" listens first; when the speech dialog is closed (Back, as a user does) with
        # nothing heard, the list of places opens.
        i = self.log.mark()
        mic_silence()
        self.mic_open.arm()
        if not self.tap_retry("Get directions"):
            raise RuntimeError("no Get directions button")
        self.mic_open.opened.wait(15)
        time.sleep(1.0)
        adb("shell", "input", "keyevent", "KEYCODE_BACK")
        if not self.log.wait(i, lambda e: e["ev"] == "listen_result", 30):
            raise RuntimeError("Get directions did not listen")
        time.sleep(1.5)
        return self.tap_retry(label)

    def record(self, name: str, checks: list[tuple[str, bool, str]], events: list[dict], audio: tuple[int, int] | None,
               expect_speech: bool = True, extra: dict | None = None) -> None:
        tdir = self.out / name
        tdir.mkdir(parents=True, exist_ok=True)
        (tdir / "events.json").write_text(json.dumps(events, indent=1))
        res = {"test": name, "ok": all(c[1] for c in checks),
               "checks": [{"check": c, "ok": o, "detail": d} for c, o, d in checks], **(extra or {})}
        if audio and expect_speech:
            # Transcribed after the emulator has stopped (transcribe_all): Whisper and the emulator together need
            # too much memory on a shared host.
            res["_audio"] = str(self.speaker.cut(audio[0], audio[1], tdir / "phone_audio.wav"))
        self.results.append(res)
        print(f"{'pass' if res['ok'] else 'FAIL'} (speech check later)  {name}")
        for c, o, d in checks:
            print(f"    {'ok ' if o else 'BAD'} {c}: {d}")

    def transcribe_all(self) -> None:
        for res in self.results:
            wav = res.pop("_audio", None)
            if wav is None:
                continue
            tdir = Path(wav).parent
            events = json.loads((tdir / "events.json").read_text())
            words = transcribe(Path(wav))
            (tdir / "transcript.json").write_text(json.dumps(words, indent=1))
            tc = tts_check(events, words)
            (tdir / "tts_check.json").write_text(json.dumps(tc, indent=1))
            detail = (f"WER {tc.get('wer')}, {tc.get('cues_full', 0)}/{tc.get('cues', 0)} cues said in full, order "
                      f"{'ok' if tc.get('order_ok') else 'wrong'}") if "wer" in tc else tc.get("why", "")
            res["checks"].append({"check": "speech heard = cues logged (whisper)", "ok": tc["ok"], "detail": detail})
            res["ok"] = all(c["ok"] for c in res["checks"])
            print(f"{'PASS' if res['ok'] else 'FAIL'}  {res['test']}: speech {detail}")

    # A guided trip: the route requested, the start cue, then arrival (or what happened), within [timeout].
    def follow_trip(self, i: int, timeout: float) -> tuple[list[dict], dict]:
        route = self.log.wait(i, lambda e: e["ev"] in ("route", "route_error"), 30)
        arrive = None
        if route and route["ev"] == "route":
            limit = timeout + float(route.get("length_m") or 0) * 1.5
            arrive = self.log.wait(i, lambda e: e["ev"] == "cue" and e["kind"] == "arrive", limit)
            if arrive:
                self.log.wait(i, lambda e: e["ev"] == "tts_done" and e["id"] == arrive["id"], 15)
        time.sleep(1.5)
        ev = self.log.since(i)
        return ev, {"route": route, "arrive": arrive}


def summary_checks(ev: list[dict], r: dict, *, expect_reroutes: int | None = 0, stairs: bool = False) -> list[tuple]:
    route, arrive = r["route"], r["arrive"]
    cues = [e for e in ev if e["ev"] == "cue"]
    starts = [c for c in cues if c["key"] == "start"]
    rer = [e for e in ev if e["ev"] == "reroute"]
    routes = [e for e in ev if e["ev"] == "route"]
    errs = [e for e in ev if e["ev"] == "route_error"]
    out = [
        ("route from the map-updater", bool(route and route["ev"] == "route"),
         f"{route.get('length_m')} m" if route and route["ev"] == "route" else f"{route}"),
        ("start cue spoken", bool(starts), starts[0]["text"] if starts else "none"),
        # Task #283: said at once for a tap and for a spoken destination alike.
        # "Found your position. Starting directions to ..." when the destination was given before the first fix.
        ("'Starting directions to ...' said", any(c["key"] == "go" and "Starting directions to" in c["text"]
                                                  for c in cues), next((c["text"] for c in cues if c["key"] == "go"), "none")),
        ("arrival announced", arrive is not None, arrive["text"] if arrive else "no arrival cue"),
        ("every re-route got a new route", len(errs) == 0 and len(routes) == 1 + len(rer),
         f"{len(rer)} re-routes, {len(routes)} routes, {len(errs)} errors"),
    ]
    if expect_reroutes is not None:
        out.append((f"re-routes = {expect_reroutes}", len(rer) == expect_reroutes, f"{len(rer)}"))
    if stairs:
        st = [c for c in cues if "stairs" in c["key"] or "Stairs" in c["text"] or "stairs" in c["text"]]
        now = [c for c in st if "now" in c["text"]]
        end = [c for c in cues if "of the stairs" in c["text"]]
        # The end-of-stairs cue gives way to the arrival when the goal is at the foot of the stairs.
        out.append(("stairs cues (stairs now, then end of stairs or arrival)", bool(now) and (bool(end) or arrive is not None),
                    " | ".join(c["text"] for c in st + end)[:240]))
    return out


# ------------------------------------------------------------------------------------------------ the tests

def t_where_am_i(rn: Runner):
    k, p = room_goal(LAKEHOUSE, "bathroom")
    i = rn.launch({"mode": "follow", "map_id": LAKEHOUSE, "start": {"level": k, "p": p, "heading_deg": 0}})
    a = rn.speaker.offset()
    cert = rn.wait_certain(i)
    rn.tap_retry("Where am I?")
    cue = rn.log.wait(i, lambda e: e["ev"] == "cue" and e.get("key") == "where", 15)
    if cue:
        rn.log.wait(i, lambda e: e["ev"] == "tts_done" and e["id"] == cue["id"], 15)
    time.sleep(1)
    cut = hazard_cuts_answer(rn)
    ev = rn.log.since(i)
    found = next((e for e in ev if e["ev"] == "cue" and e.get("key") == "certain"), None)
    rn.record("where_am_i", [
        ("position certain after the first fixes", cert is not None, f"t={cert['t']:.1f} s" if cert else "never"),
        # One rule for tracking speech (user issue 20261129-221521-456f7d): the first fix is quiet when not guiding.
        ("nothing said about the position at the first fix", found is None, found["text"] if found else "quiet"),
        ("'Where am I?' says the room (start in the bathroom)", bool(cue and "bathroom" in cue["text"]),
         cue["text"] if cue else "no cue"),
        *cut,
    ], ev, (a, rn.speaker.offset()))


HAZARD_TEXT = "Caution, a chair ahead in 2 metres."


def hazard_cuts_answer(rn: Runner) -> list[tuple]:
    """#537: a hazard cue while the answer to 'Where am I?' is said: the answer is cut, the hazard is said in full,
    then the answer again in full. The hazard comes in through the test command 'cue' (lib/sim.dart), as the
    guidance engine gives it to the speech queue."""
    i = rn.log.mark()
    rn.tap_retry("Where am I?")
    ans = rn.log.wait(i, lambda e: e["ev"] == "cue" and e.get("key") == "where", 15)
    started = ans and rn.log.wait(i, lambda e: e["ev"] == "tts_start" and e["id"] == ans["id"], 10)
    time.sleep(1.0)  # the answer is being said (it is longer than 3 s)
    post("/sim/command", {"op": "cue", "kind": "warning", "priority": 2, "key": "ev:hazard:sim", "text": HAZARD_TEXT,
                          "id": f"hazard-{time.time()}"})
    haz = rn.log.wait(i, lambda e: e["ev"] == "cue" and e.get("key") == "ev:hazard:sim", 10)
    again = haz and rn.log.wait(i, lambda e: e["ev"] == "cue" and e.get("key") == "where" and e["id"] != ans["id"], 20)
    if again:
        rn.log.wait(i, lambda e: e["ev"] == "tts_done" and e["id"] == again["id"], 20)
    time.sleep(1)
    ev = rn.log.since(i)
    dones = {e["id"]: e.get("how") for e in ev if e["ev"] == "tts_done"}
    said = [e for e in ev if e["ev"] == "cue"]
    order = [("hazard" if c["key"] == "ev:hazard:sim" else c["key"]) for c in said]
    return [
        ("second 'Where am I?' answer started", bool(started), ans["text"] if ans else "no cue"),
        ("hazard cue said at once, cutting the answer", bool(ans and haz and dones.get(ans["id"]) == "cut"),
         f"answer end: {dones.get(ans['id']) if ans else None}"),
        ("hazard said in full", bool(haz and dones.get(haz["id"]) == "done"),
         f"{dones.get(haz['id']) if haz else None}"),
        ("the answer said again in full after the hazard",
         bool(again and ans and again["text"] == ans["text"] and dones.get(again["id"]) == "done"),
         " | ".join(order)),
        ("spoken order: answer, hazard, answer", order[:3] == ["where", "hazard", "where"], " | ".join(order)),
    ]


def t_menus_keep_tracking(rn: Runner):
    """Task #283: go through the menus (Settings) and come back: the AR poses and the localization go on (task #304:
    localization is app-level state, there is no localizing page to leave); 'Where am I?' then says the room."""
    i = rn.launch({"mode": "follow", "map_id": LAKEHOUSE, "start": {"level": 0, "p": [0.0, 0.0], "heading_deg": 0}})
    a = rn.speaker.offset()
    cert = rn.wait_certain(i)
    j = rn.log.mark()
    settings = rn.tap_retry("Settings")
    time.sleep(4)
    k = rn.log.mark()
    back = rn.tap_retry("Localize")
    time.sleep(3)
    rn.tap_retry("Where am I?")  # a cue for the speech check: the directions still know the position
    cue = rn.log.wait(k, lambda e: e["ev"] == "cue" and e.get("key") == "where", 15)
    if cue:
        rn.log.wait(k, lambda e: e["ev"] == "tts_done" and e["id"] == cue["id"], 15)
    ev = rn.log.since(i)
    away = [e for e in rn.log.since(j)[: k - j] if e["ev"] == "pose"]
    after = [e for e in rn.log.since(k) if e["ev"] == "pose"]
    rn.record("menus_keep_tracking", [
        ("position certain", cert is not None, f"t={cert['t']:.1f} s" if cert else "never"),
        ("poses go on while Settings is open", bool(settings) and len(away) >= 6, f"{len(away)} poses"),
        ("back on the Localize tab, poses go on", bool(back) and len(after) >= 3, f"{len(after)} poses"),
        ("not stopped or started again", not any(e["ev"] in ("localizing", "localizing_stopped")
                                                 for e in rn.log.since(j)), "no new start"),
        ("'Where am I?' after coming back says the room", bool(cue and "You are" in cue["text"]),
         cue["text"] if cue else "no cue"),
    ], ev, (a, rn.speaker.offset()))


def t_voice_help(rn: Runner):
    """Task #318: the big microphone button; 'What can you do?' says the commands, 'Take me to the sofa' starts
    directions."""
    pois = {LAKEHOUSE: test_pois(LAKEHOUSE)}
    i = rn.launch({"mode": "follow", "map_id": LAKEHOUSE, "start": {"level": 0, "p": [0.0, 0.0], "heading_deg": 0}},
                  pois)
    a = rn.speaker.offset()
    cert = rn.wait_certain(i)
    rn.log.wait(i, lambda e: e["ev"] == "pois" and e["names"], 20)
    rn.speak_destination("What can you do?", label="Microphone")
    help_cmd = rn.log.wait(i, lambda e: e["ev"] == "voice_command", 30)
    mic_silence()
    cue = rn.log.wait(i, lambda e: e["ev"] == "cue" and e["text"].startswith("You can say"), 5)
    if cue:
        rn.log.wait(i, lambda e: e["ev"] == "tts_done" and e["id"] == cue["id"], 40)
    j = rn.log.mark()
    rn.speak_destination("Take me to the sofa.", label="Microphone")
    go_cmd = rn.log.wait(j, lambda e: e["ev"] == "voice_command", 30)
    mic_silence()
    match = rn.log.wait(j, lambda e: e["ev"] == "match", 5)
    started = rn.log.wait(j, lambda e: e["ev"] == "destination", 20)
    time.sleep(2)
    rn.tap_retry("Stop directions")
    time.sleep(2)
    ev = rn.log.since(i)
    rn.record("voice_help", [
        ("position certain", cert is not None, f"t={cert['t']:.1f} s" if cert else "never"),
        ("'What can you do?' is the help command", bool(help_cmd and help_cmd["kind"] == "help"),
         json.dumps(help_cmd["phrases"]) if help_cmd else "no command"),
        ("the commands are said", cue is not None, cue["text"][:120] if cue else "no cue"),
        ("'Take me to the sofa' starts directions to the sofa",
         bool(go_cmd and go_cmd["kind"] == "goTo" and match and match.get("label") == "sofa" and started),
         f"{go_cmd and go_cmd['kind']} {go_cmd and go_cmd['text']} -> {match and match.get('label')}"),
    ], ev, (a, rn.speaker.offset()), extra={"pois": pois[LAKEHOUSE]})


def t_poi_list(rn: Runner):
    pois = {LAKEHOUSE: test_pois(LAKEHOUSE)}
    i = rn.launch({"mode": "follow", "map_id": LAKEHOUSE, "start": {"level": 0, "p": [0.0, 0.0], "heading_deg": 0}},
                  pois)
    a = rn.speaker.offset()
    rn.wait_certain(i)
    loaded = rn.log.wait(i, lambda e: e["ev"] == "pois" and e["names"], 20)
    got = rn.choose_from_list("stove")
    ev, r = rn.follow_trip(i, 40)
    dest = next((e for e in ev if e["ev"] == "destination"), None)
    rn.record("poi_from_list_follow", [
        ("test POIs from floor plan labels loaded", bool(loaded), ", ".join(loaded["names"]) if loaded else "none"),
        ("POI chosen in the destination list (TalkBack tap)", bool(got and dest and dest["kind"] == "poi"),
         f"{got} -> {dest and dest['label']}"),
        *summary_checks(ev, r),
    ], ev, (a, rn.speaker.offset()), extra={"pois": pois[LAKEHOUSE]})


def t_stt(rn: Runner, name: str, map_id: str, start: dict, phrase: str, expect_label: str, expect_kind: str,
          stairs: bool = False, delay: float = 0.3):
    pois = {map_id: test_pois(map_id)}
    i = rn.launch({"mode": "follow", "map_id": map_id, "start": start}, pois)
    a = rn.speaker.offset()
    rn.wait_certain(i)
    rn.log.wait(i, lambda e: e["ev"] == "pois" and e["names"], 20)
    rn.speak_destination(phrase, delay)
    heard = rn.log.wait(i, lambda e: e["ev"] == "listen_result", 30)
    mic_silence()
    match = rn.log.wait(i, lambda e: e["ev"] == "match", 5)
    prompt = rn.log.wait(i, lambda e: e["ev"] == "cue" and e["text"] == "Where would you like to go?", 1)
    ev, r = rn.follow_trip(i, 60 if stairs else 40) if match and match.get("label") else (rn.log.since(i), {"route": None, "arrive": None})
    rn.record(name, [
        ("app asks 'Where would you like to go?'", prompt is not None, ""),
        (f"recognizer heard the synthetic voice ('{phrase}')", bool(heard and heard["phrases"]),
         " | ".join(heard["phrases"]) if heard else "no result"),
        (f"destination = {expect_kind} '{expect_label}'",
         bool(match and match.get("label") == expect_label and match.get("kind") == expect_kind),
         f"{match and match.get('how')}: {match and match.get('label')}"),
        *summary_checks(ev, r, stairs=stairs),
    ], ev, (a, rn.speaker.offset()))


def t_tests_card(rn: Runner):
    """First-screen card (#281) and the spoken test guide (#236): the card says that tests need the user, Start speaks
    the first test, and the guide's bar stays usable on the Localizing page (it is part of the app's frame)."""
    adb("shell", "am", "force-stop", PACKAGE)
    clear_app()
    post("/sim/scenario", {"mode": "follow", "map_id": LAKEHOUSE, "start": {"level": 0, "p": [0.0, 0.0], "heading_deg": 0}})
    i = rn.log.mark()
    a = rn.speaker.offset()
    adb("shell", "am", "start", "-n", f"{PACKAGE}/.MainActivity")
    card = rn.log.wait(i, lambda e: e["ev"] == "tests_card", 60)
    started = rn.tap_retry("Start with spoken steps", 20)
    intro = rn.log.wait(i, lambda e: e["ev"] == "cue" and e.get("key") == "test_guide", 15)
    srv = []
    for _ in range(20):  # the start is sent after the first cue: give it a moment
        srv = [r.get("device_test") for r in server_log() if r.get("device_test")]
        if srv:
            break
        time.sleep(0.5)
    localizing = rn.log.wait(i, lambda e: e["ev"] == "sim_start", 20)
    # Auto-advance (user feedback 11-29): no Next step taps. Work item 'localize-start' has two steps: 1 "Hold the
    # phone up and turn slowly until it knows where you are." (done when the position is certain) and 2 "Check the
    # room in the top-down view." (manual). Localizing starts by itself (task #304), so the guide goes to step 2 by
    # itself once the position is known.
    # Verbose speech is off by default (#321): the steps the guide goes to by itself, and "Work item stopped.", are
    # not said; the app logs them as cue_muted.
    said = ("cue", "cue_muted")
    certain = rn.log.wait(i, lambda e: e["ev"] == "certain" and e["certain"], 90)
    step2 = rn.log.wait(i, lambda e: e["ev"] in said and e["text"].startswith("Step 2:"), 90)
    bar = rn.labels("Stop work item")
    stop = rn.tap_retry("Stop work item", 10)
    rn.log.wait(i, lambda e: e["ev"] in said and e["text"] == "Work item stopped.", 15)
    time.sleep(3)
    bar_after = rn.labels("Stop work item")
    rn.record("tests_card_and_guide", [
        ("first screen: card lists the tests that need the user", bool(card and card["needed"]),
         f"{len(card['needed'])} need the user at {card['place']}" if card else "no tests_card event"),
        ("Start with spoken steps (TalkBack tap) speaks the test", bool(started and intro), intro["text"][:120] if intro else "no cue"),
        ("start sent to the map-updater", any(d.get("kind") == "start" for d in srv), json.dumps(srv[-1:]) if srv else "none"),
        ("localizing runs (started by itself) under the running test", bool(localizing), ""),
        ("the position is known (localizing started by itself)", bool(certain), ""),
        ("the known position moves the guide to step 2 by itself", bool(step2), step2["text"][:120] if step2 else "no cue"),
        ("Stop work item on the Localize tab ends it (the work item bar is gone)", bool(bar and stop and not bar_after),
         f"before: {bar}, after: {bar_after}"),
    ], rn.log.since(i), (a, rn.speaker.offset()))


def t_feedback(rn: Runner):
    """Voice feedback (#127): 'feedback ...' at the destination prompt becomes an issue report, and the app thanks."""
    # Common words the recognizer handles well ('turn cue' came back as 'turnkey'); "I have" before the keyword, so a
    # late start of the recognizer cuts those words and not 'feedback'.
    phrase = "I have feedback: the arrival message came too late."
    i = rn.launch({"mode": "follow", "map_id": LAKEHOUSE, "start": {"level": 0, "p": [0.0, 0.0], "heading_deg": 0}},
                  {LAKEHOUSE: test_pois(LAKEHOUSE)})
    a = rn.speaker.offset()
    rn.wait_certain(i)
    rn.speak_destination(phrase)
    heard = rn.log.wait(i, lambda e: e["ev"] == "listen_result", 30)
    mic_silence()
    fb = rn.log.wait(i, lambda e: e["ev"] == "voice_feedback", 5)
    sent = rn.log.wait(i, lambda e: e["ev"] == "voice_feedback_sent", 30)
    thanks = rn.log.wait(i, lambda e: e["ev"] == "cue" and e["text"].startswith("Thank you for giving feedback"), 10)
    time.sleep(5)  # the thanks is said
    ev = rn.log.since(i)
    issue = next((r["issue"] for r in reversed(server_log()) if r.get("issue")), None)
    rn.record("voice_feedback", [
        (f"recognizer heard the synthetic voice ('{phrase}')", bool(heard and heard["phrases"]),
         " | ".join(heard["phrases"]) if heard else "no result"),
        ("taken as feedback, not as a destination", bool(fb) and not any(e["ev"] == "match" for e in ev),
         fb["text"] if fb else "no voice_feedback event"),
        # The recognizer may write a word differently: the report holds what the app took from the phrase, and the
        # check asks only for some of the phrase's words in it.
        ("report stored with source=voice", bool(sent and fb and issue and issue["source"] == "voice"
                                                 and issue["text"] == fb["text"]
                                                 and any(w in issue["text"].lower() for w in ("arrival", "message", "late"))),
         json.dumps(issue) if issue else "no report at the server"),
        ("thanks spoken", thanks is not None, thanks["text"] if thanks else "no cue"),
    ], ev, (a, rn.speaker.offset()))


def t_walked(rn: Runner, name: str, track: str, map_id: str, t0: float, t1: float, goal: dict, offline: dict,
             stairs: bool = False):
    """A recorded walk (the logged phone queries) to a POI at the walk's goal point."""
    doc = plan(map_id)
    poi = {"id": "test-walk-goal", "name": "walk goal", "level": goal["level"],
           "p3": [round(v, 3) for v in p3_on(doc, goal["level"], goal["p"])]}
    i = rn.launch({"mode": "track", "track": track, "t0": t0, "t1": t1 + 20, "warmup_s": min(t0, 15.0), "hold": True},
                  {map_id: [poi], "e45a5b33-6b33-4860-a1f0-eb7b3187dcb9": [poi]})
    a = rn.speaker.offset()
    cert = rn.wait_certain(i, 60)
    rn.log.wait(i, lambda e: e["ev"] == "pois" and e["names"], 20)
    # The walk reached the trip start and waits there (the user stands) until a route is set.
    hold = rn.log.wait(i, lambda e: e["ev"] == "sim_hold", 60)
    got = rn.choose_from_list("walk goal")
    ev, r = rn.follow_trip(i, (t1 - t0) + 30)
    rer = [e for e in ev if e["ev"] == "reroute"]
    loc = [x for x in server_log()[rn.req_mark:] if x["path"] == "/localize/track"]
    rn.record(name, [
        ("position certain from the recorded answers", cert is not None, f"t={cert['t']:.1f} s" if cert else "never"),
        ("walk at the trip start when the destination is chosen", hold is not None, ""),
        ("destination chosen in the list", bool(got), f"{got}"),
        ("recorded localization answers replayed", len(loc) > 0 and all(x["status"] == 201 for x in loc),
         f"{len(loc)} /localize/track requests"),
        *summary_checks(ev, r, expect_reroutes=None, stairs=stairs),
        ("re-routes as the offline replay (+-1)", abs(len(rer) - offline["reroutes"]) <= 1,
         f"app {len(rer)}, offline replay {offline['reroutes']}"),
    ], ev, (a, rn.speaker.offset()))


def t_session(rn: Runner):
    """Localization is app-level state (task #304): it starts with no tap, keeps running (the same AR session, poses
    all the time) while Settings, a work item list and the Localize tab again are opened, and 'Stop localizing' at
    the bottom of the Localize tab stops it; 'Start localizing' then starts it again."""
    i = rn.launch({"mode": "follow", "map_id": LAKEHOUSE, "start": {"level": 0, "p": [0.0, 0.0], "heading_deg": 0}})
    cert = rn.wait_certain(i)
    first = rn.labels("stop") + rn.labels("start localizing")
    a = rn.log.mark()
    nav = [rn.tap_retry("Settings"), rn.tap_retry("Work items")]
    time.sleep(4)
    nav += [rn.tap_retry("Back"), rn.tap_retry("Localize")]
    time.sleep(3)
    b = rn.log.mark()
    during = rn.log.since(a)[: b - a]
    poses = [e["t"] for e in during if e["ev"] == "pose"]
    gap = max((y - x for x, y in zip(poses, poses[1:])), default=99.0)
    stops = [e for e in during if e["ev"] in ("localizing_stopped", "sim_start", "ar_restarted")]
    after = rn.labels("localizing")
    stop = rn.tap_retry("Stop localizing")
    stopped = rn.log.wait(b, lambda e: e["ev"] == "localizing_stopped" and e.get("by_user"), 10)
    time.sleep(1)
    when_stopped = rn.labels("localizing")
    c = rn.log.mark()
    restart = rn.tap_retry("Start localizing")
    again = rn.log.wait(c, lambda e: e["ev"] == "sim_start", 20)
    time.sleep(2)

    def has(labels: list[str], prefix: str) -> bool:
        return any(x.startswith(prefix) for x in labels)

    rn.record("localize_session", [
        ("localizing started with no tap; position certain", cert is not None, f"t={cert['t']:.1f} s" if cert else "never"),
        ("Localize tab: 'Stop localizing' (at the bottom), no 'Start localizing', no top-bar Stop",
         has(first, "Stop localizing") and not has(first, "Start localizing") and "Stop" not in first, " | ".join(first)),
        ("Settings, Work items, Back, Localize tapped", all(nav), " | ".join(str(x) for x in nav)),
        ("kept running through the pages: no stop or restart", not stops, json.dumps(stops)[:200]),
        ("poses all the time (largest gap < 2 s)", len(poses) > 10 and gap < 2.0, f"{len(poses)} poses, gap {gap:.1f} s"),
        ("back on the Localize tab: still 'Stop localizing'", has(after, "Stop localizing"), ""),
        ("'Stop localizing' stops it", bool(stop and stopped), ""),
        ("stopped: 'Start localizing' shows", has(when_stopped, "Start localizing") and not has(when_stopped, "Stop localizing"), ""),
        ("'Start localizing' starts it again", bool(restart and again), ""),
    ], rn.log.since(i), None)


def t_map_loading(rn: Runner, n: int = 3, retry_after_s: float = 2.0):
    # #464: while the server loads the map it answers 503 {"extra": {"code": "map_loading"}} with Retry-After. The
    # status line says "Loading the map…", never "Error", the next frame waits for Retry-After, and the app localizes
    # once the map is loaded.
    i = rn.launch({"mode": "follow", "map_id": LAKEHOUSE, "start": {"level": 0, "p": [0.0, 0.0], "heading_deg": 0},
                   "map_loading": n, "retry_after_s": retry_after_s})
    seen: list[str] = []
    cert = None
    deadline = time.time() + 60
    while cert is None and time.time() < deadline:
        seen += [x for x in rn.labels("Localization status") if x not in seen]
        cert = rn.log.wait(i, lambda e: e["ev"] == "certain" and e["certain"], 0.5)
    ev = rn.log.since(i)
    errors = [e for e in ev if e["ev"] == "frame_error"]
    loading = [e for e in errors if e["answer"] == "mapLoading"]
    other = [e for e in errors if e["answer"] != "mapLoading"]
    reqs = [r for r in server_log()[rn.req_mark:] if r["path"] == "/localize/track"]
    times = [dt.datetime.fromisoformat(r["time"]).timestamp() for r in reqs]
    gaps = [b - a for a, b in zip(times, times[1:])][:n]
    shown = [x for x in seen if "Loading the map" in x]
    shown_error = [x for x in seen if x.endswith(": Error")]
    rn.record("map_loading", [
        (f"the server answered {n} x 503 map_loading", sum(1 for r in reqs if r.get("map_loading")) == n,
         f"{len(reqs)} frames, statuses {[r['status'] for r in reqs][:n + 2]}"),
        (f"the app read them as map_loading ({n} frame errors, no other)", len(loading) == n and not other,
         json.dumps([e["answer"] for e in errors])),
        ("status 'Loading the map…' shown", bool(shown), " | ".join(seen)[:240]),
        ("status 'Error' never shown", not shown_error, " | ".join(shown_error) or "never"),
        (f"the next frame waited Retry-After ({retry_after_s:g} s)",
         len(gaps) == n and all(g >= retry_after_s - 0.2 for g in gaps), ", ".join(f"{g:.1f}" for g in gaps)),
        ("localized after the load: position certain", cert is not None, f"t={cert['t']:.1f} s" if cert else "never"),
        ("map_loading, then map_loading_over", any(e["ev"] == "map_loading" for e in ev)
         and any(e["ev"] == "map_loading_over" for e in ev), ""),
    ], ev, None)


def t_startup(rn: Runner, log: Log):
    post("/sim/scenario", {"mode": "follow", "map_id": LAKEHOUSE, "start": {"level": 0, "p": [0.0, 0.0]}})
    i = log.mark()
    adb("shell", "am", "force-stop", PACKAGE)
    clear_app()
    adb("shell", "am", "start", "-n", f"{PACKAGE}/.MainActivity")
    login = log.wait_line("PF: auto-login ok", 40)
    maps = log.wait_line("PF: 3 maps:", 20)
    # Localization (and the directions' voice) starts by itself after sign-in (task #304).
    started = bool(maps) and log.wait(i, lambda e: e["ev"] == "sim_start", 30) is not None
    taps = [e for e in log.since(i) if e["ev"] == "tap"]
    tts = log.wait(i, lambda e: e["ev"] == "tts_info", 30)
    rn.record("startup_and_tts_engine", [
        ("auto-login to the test server", login, ""),
        ("maps listed", maps, ""),
        ("localizing starts with no tap", started and not taps, f"{len(taps)} taps"),
        ("Android TTS ready, Google engine", bool(tts and tts.get("ready") and tts.get("engine") == "com.google.android.tts"),
         json.dumps({k: tts.get(k) for k in ("engine", "voice", "locale", "quality", "network")}) if tts else "no info"),
    ], log.since(i), None)


def t_feedback_only(rn: Runner):
    """#317: 'Feedback.' alone at the destination prompt: the app asks 'What is the problem?', listens again and
    sends the answer; never an empty report."""
    i = rn.launch({"mode": "follow", "map_id": LAKEHOUSE, "start": {"level": 0, "p": [0.0, 0.0], "heading_deg": 0}},
                  {LAKEHOUSE: test_pois(LAKEHOUSE)})
    a = rn.speaker.offset()
    rn.wait_certain(i)
    mark = len(server_log())
    rn.speak_destination("Feedback.")
    heard = rn.log.wait(i, lambda e: e["ev"] == "listen_result", 30)
    mic_silence()
    asked = rn.log.wait(i, lambda e: e["ev"] == "voice_feedback_ask", 5)
    q = rn.log.wait(i, lambda e: e["ev"] == "cue" and e["text"] == "What is the problem?", 10)
    phrase = "The arrival message came too late."
    j = rn.log.mark()
    rn.speak_after(phrase, None)
    heard2 = rn.log.wait(j, lambda e: e["ev"] == "listen_result", 30)
    mic_silence()
    sent = rn.log.wait(i, lambda e: e["ev"] == "voice_feedback_sent", 30)
    thanks = rn.log.wait(i, lambda e: e["ev"] == "cue" and e["text"].startswith("Thank you for giving feedback"), 10)
    time.sleep(5)
    ev = rn.log.since(i)
    issues = [r["issue"] for r in server_log()[mark:] if r.get("issue")]
    rn.record("voice_feedback_keyword_only", [
        ("recognizer heard 'Feedback.'", bool(heard and heard["phrases"]), " | ".join(heard["phrases"]) if heard else "no result"),
        ("app asks 'What is the problem?'", bool(asked and q), ""),
        (f"recognizer heard the answer ('{phrase}')", bool(heard2 and heard2["phrases"]),
         " | ".join(heard2["phrases"]) if heard2 else "no result"),
        ("one report, with the answer (not empty, not 'feedback')",
         len(issues) == 1 and any(w in issues[0]["text"].lower() for w in ("arrival", "message", "late")),
         json.dumps(issues)),
        ("thanks spoken", bool(sent and thanks), thanks["text"] if thanks else "no cue"),
    ], ev, (a, rn.speaker.offset()))


def t_feedback_form(rn: Runner):
    """#317: Report an issue with 'Microphone first' (the default): the form asks, the microphone opens by itself, and
    the report is sent 5 s after the speech ends."""
    i = rn.launch({"mode": "follow", "map_id": LAKEHOUSE, "start": {"level": 0, "p": [0.0, 0.0], "heading_deg": 0}},
                  {LAKEHOUSE: test_pois(LAKEHOUSE)})
    a = rn.speaker.offset()
    rn.wait_certain(i)
    mark = len(server_log())
    phrase = "The stairs warning came too late."
    rn.tap_retry("Settings", 5)  # the Report an issue button in Settings (TalkBack tap)
    rn.speak_after(phrase, "Report an issue")
    q = rn.log.wait(i, lambda e: e["ev"] == "cue" and e["text"] == "What is the problem?", 5)
    heard = rn.log.wait(i, lambda e: e["ev"] == "issue_form_heard", 30)
    mic_silence()
    early = [r["issue"] for r in server_log()[mark:] if r.get("issue")]
    sent = rn.log.wait(i, lambda e: e["ev"] == "issue_sent" and e.get("source") == "app", 20)
    thanks = rn.log.wait(i, lambda e: e["ev"] == "cue" and e["text"] == "Thank you for submitting feedback.", 10)
    time.sleep(4)
    ev = rn.log.since(i)
    issues = [r["issue"] for r in server_log()[mark:] if r.get("issue")]
    rn.record("feedback_form_voice_first", [
        ("form asks 'What is the problem?' and opens the microphone", q is not None, ""),
        (f"recognizer heard the synthetic voice ('{phrase}')", bool(heard and heard["text"]), heard["text"] if heard else "no result"),
        ("not sent at once (5 s to edit or cancel)", not early, json.dumps(early)),
        ("sent by itself, source app", bool(sent) and len(issues) == 1 and issues[0]["source"] == "app"
         and any(w in issues[0]["text"].lower() for w in ("stairs", "warning", "late")), json.dumps(issues)),
        ("thanks spoken", thanks is not None, ""),
    ], ev, (a, rn.speaker.offset()))


def t_pair_device(rn: Runner):
    """Pair a device (#362): Settings > Devices > Pair a device shows the code and says how to hold the phone; a hint
    after 15 s; the device camera reads the code (POST /sim/pair); the app says "Found. Paired: Hall camera. It
    localizes in <map>." and Undo removes the device (DELETE /devices/{id}); the list is empty again. All taps go
    through the accessibility tree, as TalkBack does. The code never shows in the log."""
    i = rn.launch({"mode": "follow", "map_id": LAKEHOUSE, "start": {"level": 0, "p": [0.0, 0.0], "heading_deg": 0}})
    a = rn.speaker.offset()
    rn.wait_certain(i, 40)
    settings = rn.tap_retry("Settings")
    time.sleep(1.5)
    devices = rn.tap_retry("Devices")
    listed = rn.log.wait(i, lambda e: e["ev"] == "devices" and e.get("name") == "list", 20)
    pair = rn.tap_retry("Pair a device")
    waiting = rn.log.wait(i, lambda e: e["ev"] == "pair" and e.get("name") == "waiting", 20)
    ready = rn.log.wait(i, lambda e: e["ev"] == "cue" and e.get("key") == "pair", 10)
    hint = rn.log.wait(i, lambda e: e["ev"] == "cue" and e.get("key") == "pair:hint", 25)
    if hint:
        rn.log.wait(i, lambda e: e["ev"] == "tts_done" and e["id"] == hint["id"], 15)
    read = post("/sim/pair", {"name": "Hall camera"})
    paired = rn.log.wait(i, lambda e: e["ev"] == "pair" and e.get("name") == "paired", 15)
    found = rn.log.wait(i, lambda e: e["ev"] == "cue" and e.get("text", "").startswith("Found. Paired: Hall camera"), 10)
    if found:
        rn.log.wait(i, lambda e: e["ev"] == "tts_done" and e["id"] == found["id"], 15)
    undo = rn.tap_retry("Undo")
    undone = rn.log.wait(i, lambda e: e["ev"] == "pair" and e.get("name") == "undone", 15)
    removed = rn.log.wait(i, lambda e: e["ev"] == "cue" and e.get("text", "").startswith("Removed: Hall camera"), 10)
    if removed:
        rn.log.wait(i, lambda e: e["ev"] == "tts_done" and e["id"] == removed["id"], 15)
    j = rn.log.mark()
    done = rn.tap_retry("Done")
    empty = rn.log.wait(j, lambda e: e["ev"] == "devices" and e.get("name") == "list", 15)
    no_devices = []
    for _ in range(5):  # the list event comes before the frame that shows the empty list
        time.sleep(1)
        no_devices = rn.labels("No paired devices")
        if no_devices:
            break
    reqs = server_log()[rn.req_mark:]
    deleted = any(r["method"] == "DELETE" and r["path"] == f"/devices/{read.get('device_id')}" and r["status"] == 204
                  for r in reqs)
    code = read.get("code") or "-"
    code_logged = any(code in ln for ln in rn.log.lines)
    ev = rn.log.since(i)
    rn.record("pair_device", [
        ("Settings > Devices opens the list", bool(settings and devices and listed),
         f"{listed.get('count')} devices" if listed else "no list"),
        ("Pair a device shows a code", bool(pair and waiting), "waiting" if waiting else "no code"),
        ("says how to hold the phone", bool(ready and "15 to 30 centimetres" in ready["text"]),
         ready["text"] if ready else "no cue"),
        ("a hint while it waits", bool(hint), hint["text"] if hint else "no hint in 25 s"),
        ("the device reads the code: Found. Paired, with the map", bool(paired and found and "It localizes in" in found["text"]),
         found["text"] if found else "no cue"),
        ("Undo removes the device (DELETE /devices/{id})", bool(undo and undone and deleted and removed),
         removed["text"] if removed else f"undo={undo} undone={bool(undone)} deleted={deleted}"),
        ("the list is empty again", bool(done and empty and empty.get("count") == 0 and no_devices),
         f"{empty.get('count') if empty else '?'} devices, {no_devices}"),
        ("the code is not in the log", not code_logged, "not found" if not code_logged else "FOUND"),
    ], ev, (a, rn.speaker.offset()))


REFLECTION_ERRORS = ("NoSuchMethodException", "ClassNotFoundException", "NoSuchFieldException", "NoClassDefFoundError",
                     "NoSuchMethodError", "InstantiationException", "AbstractMethodError")


def crash_report(pid: str) -> tuple[str, list[str]]:
    """Android's crash log (FATAL EXCEPTION of each process) and the app's log lines that show a class or a method
    that R8 removed (a library can catch such an error and go on without the feature)."""
    crash = adb("logcat", "-b", "crash", "-d", timeout=60)
    lines = adb("logcat", "-d", f"--pid={pid}", timeout=120).splitlines() if pid else []
    return crash, [ln for ln in lines if any(x in ln for x in REFLECTION_ERRORS)]


def started_apk(apk: Path) -> str:
    """Installs [apk] on a clean emulator (the app's old data removed) with all permissions, and starts it."""
    adb("shell", "am", "force-stop", PACKAGE)
    adb("uninstall", PACKAGE, timeout=120)
    adb("shell", "rm", "-f", "/data/local/tmp/pf_sim_apk.sha1")  # the next debug test installs its APK again
    adb("install", "-g", str(apk), check=True, timeout=300)
    adb("logcat", "-b", "crash", "-c")
    adb("shell", "am", "start", "-n", f"{PACKAGE}/.MainActivity")
    return str(apk)


def t_release_smoke(rn: Runner, sim_apk: Path, install_apk: Path | None):
    """The release build starts and its upload queue works. Release builds go through R8, which removes and renames
    classes; debug builds do not. A class that a library makes by name (WorkManager's Room database, a worker, a
    service of the manifest) can be gone only in the release build, and the app then stops at the start (#512).
    Part 1: a release APK with the simulation input (PF_SIM, PF_SIM_RELEASE) starts, signs in (the token store with
    its encrypted preferences), lists the maps, opens Settings > Uploads, adds a small recording and uploads it to
    the test server (the queue database, the upload job service, a token refresh, WorkManager's job poll).
    Part 2 (--install-apk): the APK that will go on a phone starts and stays up for 20 s. Run this test before
    each install on a phone."""
    mb = 1 << 20
    checks = []
    i = rn.log.mark()
    n = rn.log.line_count()
    post("/sim/scenario", {"mode": "follow", "map_id": LAKEHOUSE, "start": {"level": 0, "p": [0.0, 0.0], "heading_deg": 0}})
    post("/sim/uploads", {"clear": True, "token": "sim-token", "refuse_refresh": False, "fail": [], "delay_ms": 0})
    started_apk(sim_apk)
    first = rn.log.wait_line("PF: auto-login ok", 60, since=n) and rn.log.wait_line("PF: selected", 40, since=n)
    time.sleep(5)
    pid = adb("shell", "pidof", PACKAGE).strip()
    crash, missing = crash_report(pid)
    tdir = rn.out / "release_smoke"
    tdir.mkdir(parents=True, exist_ok=True)
    (tdir / "crash_at_start.txt").write_text(crash)
    checks.append(("the release APK starts: the test user is signed in, the maps are listed, the app runs",
                   bool(first and pid), f"first screen={bool(first)} pid={pid or 'none'}"))
    checks.append(("no FATAL EXCEPTION at the start", "FATAL EXCEPTION" not in crash,
                   "none" if "FATAL EXCEPTION" not in crash else crash[crash.index("FATAL EXCEPTION"):][:600]))

    def command(body: dict, ev: str, timeout: float = 30) -> dict:
        j = rn.log.mark()
        post("/sim/command", body)
        return rn.log.wait(j, lambda e: e["ev"] == ev, timeout) or {}

    if first and pid:
        # The Uploads screen, with the empty queue (the queue database is read).
        nav = [rn.tap_retry("Settings", 5), rn.tap_retry("Uploads", 5)]
        time.sleep(2)
        empty = rn.labels("recordings")
        checks.append(("Settings > Uploads opens and shows the empty list", bool(all(nav) and any("No recordings" in x for x in empty)),
                       f"taps={nav} labels={empty}"))
        # A recording of 9 MB (2 pieces), made by the app. The access token is not valid any more, so the upload
        # job must refresh it with the refresh token from the encrypted preferences.
        size = 9 * mb
        blob = bytearray((k * 31 + 7) & 0xFF for k in range(size))
        blob[4:8] = b"ftyp"
        before = json.loads(urllib.request.urlopen(SERVER + "/sim/uploads", timeout=10).read())["refreshes"]
        post("/sim/uploads", {"token": "sim-token-2"})
        made = command({"op": "make_file", "name": "VID_smoke_1.insv", "size": size}, "make_file")
        added = command({"op": "transfer", "method": "enqueue", "id": "smoke", "args": {
            "paths": [made.get("path", "")], "target": {"new_map": True}, "server": DEFINES["PF_MAPPER_URL"],
            "user": DEFINES["PF_USER"]}}, "transfer")

        def upload() -> dict:
            ups = json.loads(urllib.request.urlopen(SERVER + "/sim/uploads", timeout=10).read())
            return {**next((u for u in ups["uploads"] if u["filename"] == "VID_smoke_1.insv"), {}), "refreshes": ups["refreshes"]}

        end = time.time() + 120
        while time.time() < end and not upload().get("complete"):
            time.sleep(1)
        u = upload()
        checks.append(("a recording added in the release build uploads (queue database, upload job service)",
                       bool(added.get("result") and u.get("complete") and u.get("sha256_now") == hashlib.sha256(blob).hexdigest()),
                       f"file={made.get('path') or made.get('error')} ids={added.get('result')} err={added.get('error')} "
                       f"complete={u.get('complete')} pieces={len(u.get('pieces', []))}"))
        checks.append(("the upload job refreshed the token (the token store reads its encrypted preferences)",
                       u["refreshes"] - before == 1, f"refreshes={u['refreshes'] - before}"))
        time.sleep(4)
        rows = command({"op": "transfer", "method": "queue", "id": "smoke-q"}, "transfer").get("result") or []
        shown = rn.labels("VID_smoke_1")
        jobs = adb("shell", "dumpsys", "jobscheduler", PACKAGE)
        checks.append(("the row is in processing and the Uploads screen shows it",
                       bool(rows and rows[0].get("state") == "processing" and shown),
                       f"state={rows[0].get('state') if rows else None} labels={shown}"))
        checks.append(("WorkManager has the job state poll scheduled (its database opened)",
                       "androidx.work.impl.background.systemjob.SystemJobService" in jobs,
                       "SystemJobService job found" if "SystemJobService" in jobs else "no WorkManager job"))
        pid2 = adb("shell", "pidof", PACKAGE).strip()
        crash, missing = crash_report(pid2)
        (tdir / "crash_after_upload.txt").write_text(crash)
        (tdir / "missing_classes.txt").write_text("\n".join(missing))
        checks.append(("no FATAL EXCEPTION after the upload, and the app still runs with the same process",
                       "FATAL EXCEPTION" not in crash and pid2 == pid,
                       f"pid {pid} -> {pid2 or 'none'}" + ("" if "FATAL EXCEPTION" not in crash else " " + crash[crash.index("FATAL EXCEPTION"):][:600])))
        checks.append(("the app's log has no class or method that is missing (removed by R8)", not missing,
                       "none" if not missing else " | ".join(missing[:5])[:800]))
    events = rn.log.since(i)

    if install_apk is not None:
        # The APK for the phone has no simulation input: it shows the sign-in screen. It must start and stay up.
        started_apk(install_apk)
        time.sleep(20)
        pid = adb("shell", "pidof", PACKAGE).strip()
        top = adb("shell", "dumpsys", "activity", "activities")
        resumed = any(PACKAGE in ln for ln in top.splitlines() if "ResumedActivity" in ln)
        crash, missing = crash_report(pid)
        (tdir / "crash_install_apk.txt").write_text(crash)
        checks.append((f"the APK for the phone starts and stays up for 20 s ({install_apk.name})",
                       bool(pid and resumed and "FATAL EXCEPTION" not in crash),
                       f"pid={pid or 'none'} resumed={resumed}" + ("" if "FATAL EXCEPTION" not in crash else " " + crash[crash.index("FATAL EXCEPTION"):][:600])))
        checks.append(("the log of the APK for the phone has no class or method that is missing", not missing,
                       "none" if not missing else " | ".join(missing[:5])[:800]))
    adb("shell", "am", "force-stop", PACKAGE)
    adb("uninstall", PACKAGE, timeout=120)  # the debug tests must not run on the release APK
    post("/sim/uploads", {"clear": True, "token": "sim-token", "refuse_refresh": False, "fail": [], "delay_ms": 0})
    rn.record("release_smoke", checks, events, None, expect_speech=False,
              extra={"sim_apk": str(sim_apk), "install_apk": str(install_apk) if install_apk else None})


def queue_rows(tmp: Path) -> list[dict]:
    """The rows of the app's recording queue, read from its database file (no_backup/transfer.db) through run-as
    (debug builds). The channel method 'queue' is not used for this: its answer comes through the log, where a line
    is cut after about 1000 characters (two rows are longer), and the test command needs the network (no answer in
    airplane mode)."""
    tmp.mkdir(parents=True, exist_ok=True)
    for _ in range(4):
        for suffix in ("", "-wal"):
            r = subprocess.run([ADB, "-s", SERIAL, "exec-out", f"run-as {PACKAGE} cat no_backup/transfer.db{suffix}"],
                               capture_output=True, timeout=30)
            (tmp / f"transfer.db{suffix}").write_bytes(r.stdout if r.returncode == 0 else b"")
        (tmp / "transfer.db-shm").unlink(missing_ok=True)
        try:
            con = sqlite3.connect(tmp / "transfer.db")
            con.row_factory = sqlite3.Row
            rows = [dict(r) for r in con.execute("SELECT * FROM transfer ORDER BY id")]
            con.close()
            return rows
        except sqlite3.Error:  # the app wrote between the two copies: read again
            time.sleep(0.5)
    return []


def transfer_log(out: Path, since: int = 0) -> list[str]:
    """The lines of the app's upload code (logcat tag PFTransfer) in logcat_system.txt, from line number [since]."""
    lines = (out / "logcat_system.txt").read_text(errors="replace").splitlines()[since:]
    return [line.split("PFTransfer:", 1)[1].strip() for line in lines if "PFTransfer:" in line]


def system_log_lines(out: Path) -> int:
    return len((out / "logcat_system.txt").read_text(errors="replace").splitlines())


# The limit for "the upload continues after the app's process ended, with no app start".
# Android 14 makes the upload job ready again after the process end, but it gives no time for the next start: the job
# starts when the job scheduler looks at it the next time. In most runs that is at once; in the run of 12-05 it was
# 340 s later (JobSchedulerService.onJobCompletedLocked sends no check for the new job). So the app has a watchdog job
# (UploadScheduler in UploadJob.kt): a normal job that starts WATCH_DELAY_MS = 60 s after its last renewal and
# continues the upload itself. Android starts a job at the end of its delay, and it does not hold a normal job back
# while the app is in the "active" bucket (the user opened it in the last hours; the emulator test is that case).
# The limit is: 60 s (the watchdog's delay) + 45 s (the start of the job and of the app's process on this emulator)
# + 30 s (the rest of the 80 MB: 8 pieces with the test server's 1.5 s delay) = 135 s; the test allows 180 s.
# On a phone that is not used for a day or more, Android can hold the watchdog back for up to 31 minutes more.
KILL_RESTART_S = 180


def default_network_metered() -> bool | None:
    """True when the phone's default network is metered (Android's connectivity service); None: no network.
    In the emulator, mobile data is metered and the Wi-Fi is not."""
    text = adb("shell", "dumpsys", "connectivity", timeout=60)
    m = re.search(r"Active default network: (\d+)", text)
    if not m:
        return None
    line = next((ln for ln in text.splitlines() if "NetworkAgentInfo{" in ln and f"network{{{m.group(1)}}}" in ln), None)
    return None if line is None else "IS_UNMETERED" not in line


def set_wifi(on: bool) -> bool | None:
    """Wi-Fi on or off; with it off the emulator has mobile data only. Waits until Android's default network is the
    new one (Wi-Fi needs about 10 s to connect) and returns if that network is metered.
    After Wi-Fi goes off, the emulator can have no default network for some seconds, until its mobile data connects
    again (run of 12-07, sim3_r1: the old loop stopped at that gap and returned None). So the loop waits for the
    network that it expects (Wi-Fi: not metered; mobile data: metered), not only for a change."""
    adb("shell", "svc", "wifi", "enable" if on else "disable")
    want = not on
    end = time.time() + 60
    metered = default_network_metered()
    while time.time() < end and metered is not want:
        time.sleep(1)
        metered = default_network_metered()
    return metered


def t_upload_queue(rn: Runner):
    """The recording upload queue: a file in the app's storage is added by the test command (no camera), uploads to
    the test server in pieces, continues after a process kill and after airplane mode, waits on a metered network
    (mobile data) with 'Waiting for Wi-Fi' until Wi-Fi is back (there is no setting for mobile data, and an old
    allow_metered=true is ignored), refreshes the token after a 401, and waits for a sign-in (one notification, one
    spoken line) when the session ended. The file is made here; nothing goes to a real server."""
    mb = 1 << 20
    i = rn.launch({"mode": "follow", "map_id": LAKEHOUSE, "start": {"level": 0, "p": [0.0, 0.0], "heading_deg": 0}})
    a = rn.speaker.offset()
    post("/sim/uploads", {"clear": True, "token": "sim-token", "refuse_refresh": False, "fail": [], "delay_ms": 0})
    imports = f"/data/data/{PACKAGE}/no_backup/imports"

    def transfer(method: str, args: dict | None = None, timeout: float = 20):
        j = rn.log.mark()
        post("/sim/command", {"op": "transfer", "method": method, "args": args or {}, "id": f"{method}-{time.time()}"})
        e = rn.log.wait(j, lambda e: e["ev"] == "transfer" and e.get("method") == method, timeout)
        return (e or {}).get("result"), (e or {}).get("error", None if e else "no answer")

    def make(name: str, size: int) -> str:
        """A test recording of [size] bytes in the app's private storage; returns its SHA-256."""
        local = rn.out / name
        blob = bytearray(os.urandom(mb)) * (size // mb)
        blob[4:8] = b"ftyp"
        local.write_bytes(blob)
        adb("push", str(local), f"/data/local/tmp/{name}", timeout=300)
        adb("shell", "chmod", "644", f"/data/local/tmp/{name}")
        adb("shell", f"run-as {PACKAGE} sh -c 'mkdir -p no_backup/imports && cp /data/local/tmp/{name} no_backup/imports/{name}'", timeout=300)
        adb("shell", "rm", f"/data/local/tmp/{name}")
        local.unlink()
        return hashlib.sha256(blob).hexdigest()

    def enqueue(name: str):
        return transfer("enqueue", {"paths": [f"{imports}/{name}"], "target": {"map_id": "gps"}, "server": DEFINES["PF_MAPPER_URL"],
                                    "user": DEFINES["PF_USER"]})

    def uploads() -> dict:
        with urllib.request.urlopen(SERVER + "/sim/uploads", timeout=10) as r:
            return json.loads(r.read())

    def upload(name: str) -> dict:
        return next((u for u in uploads()["uploads"] if u["filename"] == name), {})

    def wait_for(pred, timeout: float, step: float = 1.0) -> bool:
        end = time.time() + timeout
        while time.time() < end:
            if pred():
                return True
            time.sleep(step)
        return False

    def row(name: str) -> dict:
        return next((r for r in queue_rows(rn.out / "upload_queue_db") if r["name"] == name), {})

    def waiting_row(name: str, timeout: float = 30) -> dict:
        """The row after it left the state 'uploading' (or after [timeout]). The upload connection can end some
        seconds before Android stops the upload job for the lost network; only then the app marks the row as waiting
        (run of 12-08 on msi-gt72s: the last piece at the command, the job stop 8 s later, the row read at that time)."""
        wait_for(lambda: row(name).get("state") != "uploading", timeout)
        return row(name)

    def stopped_at(name: str, quiet: float = 8, timeout: float = 45) -> tuple[int, int, float]:
        """Waits until the server's offset of the upload did not change for [quiet] seconds. Returns the offset at the
        start and at the end of the quiet time (equal when the upload stopped; not equal after [timeout]) and the
        seconds until the last change. The first version of the test read the offset 8 s and 16 s after the command:
        on 12-05 the emulator needed 9 s from 'airplane-mode enable' to the cut of the connection, the upload sent
        two more pieces, and the check failed with the row in the right state."""
        t0 = time.time()
        last, since = upload(name).get("offset", 0), time.time()
        while time.time() - t0 < timeout:
            time.sleep(1)
            now = upload(name).get("offset", 0)
            if now != last:
                last, since = now, time.time()
            elif time.time() - since >= quiet:
                return last, now, since - t0
        return last, upload(name).get("offset", 0) + 1, since - t0

    def has_copy(name: str) -> bool:
        return name in adb("shell", f"run-as {PACKAGE} ls no_backup/imports")

    checks = []
    unsupported, _ = transfer("unsupported")
    # The emulator's Android keeps its state between runs. A job that Android runs again after a process kill is under
    # the app's job quota, and many test runs use it up: then that job waits until the app is open. Start with a
    # full quota, as a phone with normal use has.
    adb("shell", "cmd", "jobscheduler", "reset-execution-quota", PACKAGE)
    # 1. A plain upload: 20 MB is 3 pieces of 8 MB.
    sha1 = make("VID_sim_1.insv", 20 * mb)
    ids, err = enqueue("VID_sim_1.insv")
    done1 = wait_for(lambda: upload("VID_sim_1.insv").get("complete"), 90)
    u1 = upload("VID_sim_1.insv")
    time.sleep(2)
    r1 = row("VID_sim_1.insv")
    checks.append(("the phone can run the upload job (Android 14)", unsupported is None, str(unsupported)))
    checks.append(("a local file added by the test command uploads in 8 MB pieces", bool(ids and done1 and len(u1.get("pieces", [])) == 3),
                   f"ids={ids} err={err} pieces={u1.get('pieces')}"))
    checks.append(("the server has the same bytes (SHA-256), client 'app', the whole-file hash sent",
                   u1.get("sha256_now") == sha1 and u1.get("sha256") == sha1 and u1.get("client") == "app",
                   f"client={u1.get('client')} sha_ok={u1.get('sha256_ok')}"))
    checks.append(("the row is in processing and the copy on the phone is deleted",
                   r1.get("state") == "processing" and not has_copy("VID_sim_1.insv"), f"state={r1.get('state')} local_path={r1.get('local_path')}"))
    # #545: the map by GPS, late information (POST /uploads/{id}/info), and the server's match in the row.
    checks.append(("the upload asks the server to pick the map by GPS (map_id gps, no new map)",
                   u1.get("map_id") == "gps" and not u1.get("new_map"), f"map_id={u1.get('map_id')} new_map={u1.get('new_map')}"))
    info1, ierr = transfer("info", {"id": (ids or [0])[0], "fields": {"location_note": "Lake house, ground floor"}})
    post("/sim/uploads", {"job": {"id": u1.get("id"), "state": "queued", "match": {"outcome": None, "by": "time", "gps": "none",
                                                                              "text": "Grouped by time."},
                                  "shared_candidate": {"map_id": "m9", "name": "Library", "owner": "bob", "distance_m": 120}}})
    transfer("refresh")
    time.sleep(2)
    server_json = json.loads(row("VID_sim_1.insv").get("server_json") or "{}")
    checks.append(("a location note after the upload goes to the server (POST /uploads/{id}/info), and the job poll keeps the match and another user's map",
                   bool(info1 and info1.get("sent") and upload("VID_sim_1.insv").get("location_note") == "Lake house, ground floor"
                        and server_json.get("match_gps") == "none" and (server_json.get("shared") or {}).get("map_id") == "m9"),
                   f"answer={info1} err={ierr} server note={upload('VID_sim_1.insv').get('location_note')} row={server_json}"))
    # The short line with no file name (#529): one recording in the round.
    said_up = rn.log.wait(i, lambda e: e["ev"] == "cue" and e.get("text", "") == "Uploaded. Placeframe now builds the map.", 10)
    checks.append(("the app says 'Uploaded' (the app is open)", bool(said_up), said_up["text"] if said_up else "no cue"))

    # 2. A process kill in the middle: Android starts the job again and the upload continues from the server's offset.
    post("/sim/uploads", {"delay_ms": 1500})
    sha2 = make("VID_sim_2.insv", 80 * mb)
    enqueue("VID_sim_2.insv")
    started = wait_for(lambda: upload("VID_sim_2.insv").get("offset", 0) >= 16 * mb, 90)
    pid = adb("shell", "pidof", PACKAGE).strip()
    mark2 = system_log_lines(rn.out)
    adb("shell", f"run-as {PACKAGE} kill -9 {pid}")
    t_kill = time.time()
    at_kill = upload("VID_sim_2.insv").get("offset", 0)
    time.sleep(3)
    dead = adb("shell", "pidof", PACKAGE).strip() != pid
    wait_for(lambda: upload("VID_sim_2.insv").get("offset", 0) > at_kill + 8 * mb, 30)
    (rn.out / "upload_queue_jobscheduler_after_kill.txt").write_text(adb("shell", "dumpsys", "jobscheduler", PACKAGE))
    done2 = wait_for(lambda: upload("VID_sim_2.insv").get("complete"), KILL_RESTART_S - (time.time() - t_kill), 2)
    took2 = time.time() - t_kill
    u2 = upload("VID_sim_2.insv")
    offsets = [p[0] for p in u2.get("pieces", [])]
    starts2 = [line for line in transfer_log(rn.out, mark2) if "starts" in line]
    checks.append((f"after a process kill the upload continues with no app start, in {KILL_RESTART_S} s (Android's upload job or the app's watchdog job)",
                   bool(started and dead and done2 and u2.get("sha256_now") == sha2 and len(offsets) == len(set(offsets)) == 10),
                   f"killed at {at_kill // mb} MB, dead={dead}, complete={done2} after {took2:.0f} s, pieces={len(offsets)}, started by: {starts2}"))
    app_running = bool(adb("shell", "pidof", PACKAGE).strip())

    # 2b. The case of 12-05 on purpose: Android does not start the upload job again. The test kills the process and
    # cancels the upload job from the shell, so only the app's watchdog job can continue the upload. The app is not
    # started. (The app in front first: the test command that adds a recording needs it.)
    n = rn.log.line_count()
    adb("shell", "am", "start", "-n", f"{PACKAGE}/.MainActivity")
    rn.log.wait_line("PF: selected", 40, since=n)
    time.sleep(3)
    sha2b = make("VID_sim_2b.insv", 80 * mb)
    enqueue("VID_sim_2b.insv")
    started2b = wait_for(lambda: upload("VID_sim_2b.insv").get("offset", 0) >= 16 * mb, 90)
    pid = adb("shell", "pidof", PACKAGE).strip()
    mark2b = system_log_lines(rn.out)
    adb("shell", f"run-as {PACKAGE} kill -9 {pid}")
    cancelled = adb("shell", "cmd", "jobscheduler", "cancel", PACKAGE, "51201").strip()
    t_kill = time.time()
    at_kill2b = upload("VID_sim_2b.insv").get("offset", 0)
    time.sleep(5)
    adb("shell", "cmd", "jobscheduler", "cancel", PACKAGE, "51201")  # also a job that Android started again at once
    (rn.out / "upload_queue_jobscheduler_watchdog.txt").write_text(adb("shell", "dumpsys", "jobscheduler", PACKAGE))
    done2b = wait_for(lambda: upload("VID_sim_2b.insv").get("complete"), KILL_RESTART_S - (time.time() - t_kill), 2)
    took2b = time.time() - t_kill
    u2b = upload("VID_sim_2b.insv")
    offsets2b = [p[0] for p in u2b.get("pieces", [])]
    log2b = transfer_log(rn.out, mark2b)
    by_watchdog = any("upload watchdog" in line and "starts" in line for line in log2b)
    checks.append((f"Android does not start the upload job again (cancelled by the test): the watchdog job continues the upload in {KILL_RESTART_S} s, with no app start",
                   bool(started2b and done2b and by_watchdog and u2b.get("sha256_now") == sha2b and len(offsets2b) == len(set(offsets2b)) == 10),
                   f"killed at {at_kill2b // mb} MB, cancel: {cancelled}, complete={done2b} after {took2b:.0f} s, pieces={len(offsets2b)}, "
                   f"log: {[line for line in log2b if 'starts' in line or 'end' in line][-4:]}"))

    # The app in front again for the next steps.
    j = rn.log.mark()
    n = rn.log.line_count()
    adb("shell", "am", "start", "-n", f"{PACKAGE}/.MainActivity")
    rn.log.wait_line("PF: selected", 40, since=n)
    time.sleep(3)

    # 3. Airplane mode in the middle: the job stops, and continues when the network is back.
    # A piece takes 3 s here (not 1.5 s), so the 64 MB after the command take 24 s or more: the emulator can need
    # 10 s to cut the connection, and the upload must not be complete before that.
    post("/sim/uploads", {"delay_ms": 3000})
    sha3 = make("VID_sim_3.insv", 80 * mb)
    enqueue("VID_sim_3.insv")
    wait_for(lambda: upload("VID_sim_3.insv").get("offset", 0) >= 16 * mb, 90)
    adb("shell", "cmd", "connectivity", "airplane-mode", "enable")
    off_a, off_b, cut3 = stopped_at("VID_sim_3.insv")
    r3 = waiting_row("VID_sim_3.insv")
    adb("shell", "cmd", "connectivity", "airplane-mode", "disable")
    done3 = wait_for(lambda: upload("VID_sim_3.insv").get("complete"), 300, 2)
    u3 = upload("VID_sim_3.insv")
    time.sleep(2)
    r3_end = row("VID_sim_3.insv")
    errors3 = [e["text"] for e in rn.log.since(j) if e["ev"] == "cue" and "VID_sim_3" in e.get("text", "")
               and not e["text"].startswith("Uploaded")]
    checks.append(("airplane mode stops the upload: the row waits for the network, with no retry count and no error speech",
                   bool(16 * mb <= off_a == off_b < 80 * mb and r3.get("state") == "upload_waiting"
                        and r3.get("error_code") == "no_network" and r3.get("retries") == 0 and not errors3),
                   f"offset {off_a // mb} MB = {off_b // mb} MB (the last piece {cut3:.0f} s after the command), state={r3.get('state')} "
                   f"code={r3.get('error_code')} retries={r3.get('retries')} spoken={errors3}"))
    checks.append(("the upload continues by itself when the network is back",
                   bool(done3 and u3.get("sha256_now") == sha3 and r3_end.get("state") == "processing" and r3_end.get("retries") == 0),
                   f"complete={done3} state={r3_end.get('state')} retries={r3_end.get('retries')}"))

    # 4. A metered network (Wi-Fi off: mobile data only). Android stops the upload job, and the row waits for Wi-Fi
    # with no retry count.
    post("/sim/uploads", {"delay_ms": 3000})
    sha4 = make("VID_sim_4.insv", 80 * mb)
    enqueue("VID_sim_4.insv")
    wait_for(lambda: upload("VID_sim_4.insv").get("offset", 0) >= 16 * mb, 90)
    metered = set_wifi(False)
    off_a, off_b, _ = stopped_at("VID_sim_4.insv")
    r4 = waiting_row("VID_sim_4.insv")
    job = adb("shell", "dumpsys", "jobscheduler", PACKAGE)
    (rn.out / "upload_queue_jobscheduler_mobile_data.txt").write_text(job)
    checks.append(("Wi-Fi goes away in the middle of an upload (mobile data only): the row waits for Wi-Fi, with no retry count",
                   bool(metered and 16 * mb <= off_a == off_b < 80 * mb and r4.get("state") == "upload_waiting"
                        and r4.get("error_code") == "no_network" and r4.get("retries") == 0),
                   f"network metered={metered} offset {off_a // mb} MB = {off_b // mb} MB state={r4.get('state')} "
                   f"code={r4.get('error_code')} retries={r4.get('retries')} job_unmetered={'UNMETERED' in job or 'NOT_METERED' in job}"))
    # A recording that is added on mobile data does not start.
    post("/sim/uploads", {"delay_ms": 300})
    make("VID_sim_4b.insv", 20 * mb)
    enqueue("VID_sim_4b.insv")
    time.sleep(20)
    r4b = row("VID_sim_4b.insv")
    waits = not upload("VID_sim_4.insv").get("complete") and not upload("VID_sim_4b.insv").get("offset")
    checks.append(("on mobile data a new recording waits (Wi-Fi only, always)",
                   bool(metered and waits and r4b.get("state") == "copied" and r4b.get("retries") == 0),
                   f"network metered={metered} offset={upload('VID_sim_4b.insv').get('offset')} state={r4b.get('state')}"))
    # The screens: Settings has no switch for mobile data, and Uploads says 'Waiting for Wi-Fi' for both rows.
    nav4 = [rn.tap_retry("Settings", 5)]
    time.sleep(1)
    mobile_labels = rn.labels("mobile data")
    nav4.append(rn.tap_retry("Uploads", 5, scroll=True))
    time.sleep(2)
    waiting_labels = rn.labels("Waiting for Wi-Fi")
    checks.append(("Settings has no switch for uploads on mobile data",
                   bool(nav4[0] and not mobile_labels), f"tap={nav4[0]} labels={mobile_labels}"))
    checks.append(("on mobile data the Uploads screen says 'Waiting for Wi-Fi' for the waiting rows",
                   bool(nav4[1] and any("VID_sim_4.insv" in x for x in waiting_labels)
                        and any("VID_sim_4b.insv" in x for x in waiting_labels)),
                   f"tap={nav4[1]} labels={waiting_labels}"))
    _, serr4 = transfer("settings", {"allow_metered": True})
    time.sleep(10)
    checks.append(("the app has no 'settings' method for mobile data any more, and the uploads still wait",
                   bool(serr4 and not upload("VID_sim_4.insv").get("complete") and not upload("VID_sim_4b.insv").get("offset")),
                   f"err={serr4} offset4b={upload('VID_sim_4b.insv').get('offset')}"))
    # Wi-Fi again: the two uploads continue by themselves.
    unmetered = set_wifi(True) is False
    done4 = wait_for(lambda: upload("VID_sim_4.insv").get("complete") and upload("VID_sim_4b.insv").get("complete"), 300, 2)
    u4 = upload("VID_sim_4.insv")
    offsets4 = [p[0] for p in u4.get("pieces", [])]
    checks.append(("on Wi-Fi the uploads continue by themselves, from the server's offset",
                   bool(unmetered and done4 and u4.get("sha256_now") == sha4 and len(offsets4) == len(set(offsets4)) == 10),
                   f"network metered={not unmetered} complete={bool(done4)} pieces={len(offsets4)}"))
    # An older build stored the setting 'Upload recordings on mobile data' as allow_metered=true. The app deletes it
    # at its start and ignores it: on mobile data the upload still waits, and continues on Wi-Fi.
    prefs = "shared_prefs/pf_transfer.xml"
    adb("shell", "am", "force-stop", PACKAGE)
    adb("shell", f"run-as {PACKAGE} sed -i 's#</map>#<boolean name=\"allow_metered\" value=\"true\" /></map>#' {prefs}")
    stored = 'name="allow_metered" value="true"' in adb("shell", f"run-as {PACKAGE} cat {prefs}")
    n = rn.log.line_count()
    adb("shell", "am", "start", "-n", f"{PACKAGE}/.MainActivity")
    rn.log.wait_line("PF: auto-login ok", 40, since=n)
    time.sleep(3)
    dropped = "allow_metered" not in adb("shell", f"run-as {PACKAGE} cat {prefs}")
    metered = set_wifi(False)
    make("VID_sim_4c.insv", 20 * mb)
    enqueue("VID_sim_4c.insv")
    time.sleep(30)
    r4c = row("VID_sim_4c.insv")
    held = not upload("VID_sim_4c.insv").get("offset")
    checks.append(("an old stored allow_metered=true is deleted and ignored: on mobile data the upload waits",
                   bool(stored and dropped and metered and held and r4c.get("state") == "copied"),
                   f"stored={stored} deleted at start={dropped} network metered={metered} waited={held} state={r4c.get('state')}"))
    unmetered = set_wifi(True) is False
    done4c = wait_for(lambda: upload("VID_sim_4c.insv").get("complete"), 120, 2)
    checks.append(("on Wi-Fi again that upload continues by itself", bool(unmetered and done4c),
                   f"network metered={not unmetered} complete={done4c}"))
    time.sleep(5)

    # 5. The access token is not valid any more (401): one refresh, then the upload goes on.
    before = uploads()["refreshes"]
    post("/sim/uploads", {"token": "sim-token-2"})
    make("VID_sim_5.insv", 20 * mb)
    enqueue("VID_sim_5.insv")
    done5 = wait_for(lambda: upload("VID_sim_5.insv").get("complete"), 120, 2)
    refreshes = uploads()["refreshes"] - before
    checks.append(("a 401 makes one token refresh in the background, and the upload completes", bool(done5 and refreshes == 1),
                   f"complete={done5} refreshes={refreshes}"))

    # 6. The session ended (the refresh is refused): the row waits for the sign-in, the copy stays, one notification
    # and one spoken line; no retry count.
    k = rn.log.mark()
    post("/sim/uploads", {"token": "sim-token-3", "refuse_refresh": True})
    make("VID_sim_6.insv", 20 * mb)
    enqueue("VID_sim_6.insv")
    said = rn.log.wait(k, lambda e: e["ev"] == "cue" and e.get("text", "").startswith("Sign in again to continue the upload"), 60)
    time.sleep(3)
    r6 = row("VID_sim_6.insv")
    notes = adb("shell", "dumpsys", "notification", "--noredact")
    lines = [e for e in rn.log.since(k) if e["ev"] == "cue" and e.get("text", "").startswith("Sign in again")]
    checks.append(("an ended session: the row waits for the sign-in, with the copy and no retry count",
                   r6.get("state") == "upload_waiting" and r6.get("error_code") == "sign_in" and r6.get("retries") == 0 and has_copy("VID_sim_6.insv"),
                   f"state={r6.get('state')} code={r6.get('error_code')} retries={r6.get('retries')}"))
    checks.append(("one notification and one spoken line 'Sign in again to continue the upload'",
                   bool(said and len(lines) == 1 and notes.count("Sign in again to continue the upload") >= 1),
                   f"cues={len(lines)} in notifications={notes.count('Sign in again to continue the upload')}"))
    # 7. The user signs in again (the app starts again and signs the test user in): the row continues by itself.
    post("/sim/uploads", {"refuse_refresh": False})
    n = rn.log.line_count()
    adb("shell", "am", "force-stop", PACKAGE)
    adb("shell", "am", "start", "-n", f"{PACKAGE}/.MainActivity")
    rn.log.wait_line("PF: auto-login ok", 40, since=n)
    done6 = wait_for(lambda: upload("VID_sim_6.insv").get("complete"), 120, 2)
    time.sleep(2)
    r6b = row("VID_sim_6.insv")
    checks.append(("after the sign-in the row continues by itself", bool(done6 and r6b.get("state") == "processing"),
                   f"complete={done6} state={r6b.get('state')} code={r6b.get('error_code')}"))
    public = adb("shell", "ls", "-R", f"/sdcard/Android/data/{PACKAGE}", "/sdcard/Download", "/sdcard/DCIM")
    checks.append(("no copy of a recording is in a public folder", "VID_sim_" not in public, "none" if "VID_sim_" not in public else public[-300:]))
    post("/sim/uploads", {"clear": True, "token": "sim-token", "refuse_refresh": False, "fail": [], "delay_ms": 0})
    rn.record("upload_queue", checks, rn.log.since(i), (a, rn.speaker.offset()), expect_speech=False,
              extra={"app_running_after_kill": app_running})


def t_import_fake_camera(rn: Runner):
    """Import from camera with the fake camera (tool/fake_insta360/osc_mock.py, an OSC camera on this computer): the
    Capture tab's button opens the screen, the app connects, lists the recordings (new and 30 s or longer are
    selected; the 20 s one and the pair of two files are not), Start copies them one at a time into the app's
    storage (with one connection drop in the middle of a file), the app says "You can turn the camera off", the
    upload to the test server continues after a process kill, and a job state of the test server gives "Map ready".
    All taps go through the accessibility tree, as TalkBack does. Nothing goes to a real server."""
    sys.path.insert(0, str(HERE.parent / "fake_insta360"))
    import osc_mock  # noqa: PLC0415
    mb = 1 << 20
    cam_dir = rn.out / "fake_camera"
    cam, cam_state = osc_mock.serve(osc_mock.arguments(["--port", "8765", "--dir", str(cam_dir), "--size-mb", "24", "--speed", "6"]))
    threading.Thread(target=cam.serve_forever, daemon=True).start()
    checks = []
    try:
        post("/sim/uploads", {"clear": True, "token": "sim-token", "refuse_refresh": False, "fail": [], "delay_ms": 1500})
        # The first import of a new install: the notification permission is not given yet. The test's install gives
        # all permissions (adb install -g), so this one is taken back here, with the marks of an answer of the user.
        # Then Android shows its dialog as on a new phone. The other case (the permission is there, no dialog) is the
        # second import at the end of this test.
        adb("shell", "am", "force-stop", PACKAGE)
        adb("shell", "pm", "revoke", PACKAGE, NOTIFICATIONS)
        adb("shell", "pm", "clear-permission-flags", PACKAGE, NOTIFICATIONS, "user-set", "user-fixed")
        dialog_comes = not notifications_granted()
        # The folder of the test import_folder, if a run that was stopped left it: it has recordings with the same
        # names, and this test checks that no copy of a recording is in a public folder.
        adb("shell", "rm", "-rf", SIM_FOLDER)
        i = rn.launch({"mode": "follow", "map_id": LAKEHOUSE, "start": {"level": 0, "p": [0.0, 0.0], "heading_deg": 0}})
        a = rn.speaker.offset()
        rn.wait_certain(i, 40)

        def cue(start: str, timeout: float, since: int | None = None):
            return rn.log.wait(i if since is None else since, lambda e: e["ev"] == "cue" and e.get("text", "").startswith(start), timeout)

        def step(name: str, timeout: float, since: int | None = None):
            return rn.log.wait(i if since is None else since, lambda e: e["ev"] == "import" and e.get("step") == name, timeout)

        def uploads() -> list[dict]:
            with urllib.request.urlopen(SERVER + "/sim/uploads", timeout=10) as r:
                return json.loads(r.read())["uploads"]

        def wait_for(pred, timeout: float, pause: float = 1.0) -> bool:
            end = time.time() + timeout
            while time.time() < end:
                if pred():
                    return True
                time.sleep(pause)
            return False

        def transfer(method: str, args: dict | None = None, timeout: float = 20):
            j = rn.log.mark()
            post("/sim/command", {"op": "transfer", "method": method, "args": args or {}, "id": f"{method}-{time.time()}"})
            e = rn.log.wait(j, lambda e: e["ev"] == "transfer" and e.get("method") == method, timeout)
            return (e or {}).get("result")

        room = free_mb()
        checks.append(("the emulator has room for the copy (the app keeps 2 GB free; else it refuses the import)", room >= SPACE_MB - 200, f"{room} MB free"))
        # 1. Open and connect.
        rn.tap_retry("Capture")
        time.sleep(1.5)
        opened = rn.tap_retry("Import from camera")
        # The first time Android asks for the notification permission: the app says which button to choose, then the
        # dialog opens. The test chooses Allow in the dialog. With the permission there already, the app must say
        # nothing about notifications and Android shows no dialog.
        line = "Android now asks to send notifications."
        asked = cue(line, 15 if dialog_comes else 5)
        allowed = False
        for _ in range(10 if dialog_comes else 0):
            time.sleep(1.5)
            adb("shell", "uiautomator", "dump", "/sdcard/pf_ui.xml")
            ui = adb("shell", "cat", "/sdcard/pf_ui.xml")
            m = re.search(r'text="Allow"[^>]*bounds="\[(\d+),(\d+)\]\[(\d+),(\d+)\]"', ui)
            if m:
                x0, y0, x1, y1 = map(int, m.groups())
                adb("shell", "input", "tap", str((x0 + x1) // 2), str((y0 + y1) // 2))
                allowed = True
                break
        time.sleep(1)
        granted = notifications_granted()
        if not granted:  # the dialog was not found: the permission by adb, so the rest of the test can go on
            adb("shell", "pm", "grant", PACKAGE, NOTIFICATIONS)
        focus = window_focus()
        if "permissioncontroller" in focus:
            # Only when Android's permission dialog is really open: BACK closes it. BACK with no dialog closes the
            # Import screen (that was the failure of 12-05, when the permission was there and no dialog came).
            adb("shell", "input", "keyevent", "BACK")
        if dialog_comes:
            checks.append(("before Android's notification dialog the app says 'Choose Allow', and the dialog has that button",
                           bool(asked and allowed and granted), f"cue={bool(asked)} dialog button found={allowed} granted after={granted}"))
        else:
            checks.append(("the notification permission is there already: the app says no notification line, and no dialog opens",
                           not asked and "permissioncontroller" not in focus, f"cue={bool(asked)} focus={focus}"))
        searching = cue("Turn the camera on and keep it near the phone", 15)
        found = cue("Found: X5. Connecting.", 20)
        connected = step("connected", 30)
        said = cue("Connected to the X5. Battery 80 percent. 5 recordings, 4 are new. 3 selected", 15)
        if said:
            rn.log.wait(i, lambda e: e["ev"] == "tts_done" and e["id"] == said["id"], 20)
        checks.append(("the Capture tab has the button Import from camera", bool(opened), str(opened)))
        checks.append(("the app says the steps of the connection", bool(searching and found), f"searching={bool(searching)} found={bool(found)}"))
        checks.append(("connected: 5 recordings, 4 new, 3 selected (said and logged)",
                       bool(said and connected and connected.get("recordings") == 5 and connected.get("selected") == 3),
                       f"event={connected} cue={(said or {}).get('text')}"))

        # 2. The list, as TalkBack reads it.
        rows = rn.labels("gigabytes,") + rn.labels("megabytes,")
        selected = [r for r in rows if r.endswith("new, selected.")]
        short = [r for r in rows if "20 seconds" in r and r.endswith("new, not selected.")]
        pair = [r for r in rows if "not supported yet" in r]
        checks.append(("each recording is one sentence; 3 are selected, the 20 s one is not, the pair is not supported",
                       len(selected) == 3 and len(short) == 1 and len(pair) == 1, f"rows={rows}"))

        # 3. Start, with no map question (#545). One connection drop in the middle of the first file.
        no_question = not rn.labels("Create a new map") and not rn.labels("Where the recordings go")
        new_map = bool(rn.labels("the server picks it from the GPS"))
        checks.append(("no map question before Start: one line says that the server picks the map by GPS", no_question and new_map,
                       f"no question={no_question} gps line={new_map}"))
        post_url("http://127.0.0.1:8765/mock", {"drop_once": 2 * mb, "clear": True})
        j = rn.log.mark()
        start = rn.tap_retry("Start import", scroll=True)  # at the bottom of the screen, no scroll needed
        started = cue("Copying 3 recordings from the camera", 15, j)
        copy_end = step("copy_end", 180, j)
        # The line can wait in the speech queue behind an "Uploaded 1 of 3." line of the small test recordings (their
        # upload ends before the copy of the last one). It is never dropped (Cue.keep). The limit is from the time
        # when these lines named the file (13 s each); the short lines (#529) take about 2 s.
        off = cue("All 3 recordings are on the phone. You can turn the camera off.", 60, j)
        mock = get_url("http://127.0.0.1:8765/mock")
        ranges = [r for r in mock["requests"] if r.get("range")]
        checks.append(("Start: the app says how many recordings it copies", bool(new_map and start and started), (started or {}).get("text", "no cue")))
        checks.append(("the copy ends with all 3 recordings on the phone, and the app says 'You can turn the camera off'",
                       bool(copy_end and copy_end.get("reason") == "done" and copy_end.get("copied") == 3 and off),
                       f"event={copy_end} cue={(off or {}).get('text')}"))
        checks.append(("after the connection drop the copy continues with a Range request",
                       len(ranges) >= 1 and ranges[0]["start"] > 0, f"range requests={[(r['name'], r['start']) for r in ranges]}"))
        checks.append(("the camera gets one file request at a time", mock["max_parallel"] == 1, f"max parallel={mock['max_parallel']}"))

        # 4. The upload: a process kill in the middle, then it continues by itself.
        began = wait_for(lambda: any(u.get("offset", 0) >= 8 * mb for u in uploads()), 120)
        pid = adb("shell", "pidof", PACKAGE).strip()
        adb("shell", f"run-as {PACKAGE} kill -9 {pid}")
        time.sleep(3)
        dead = adb("shell", "pidof", PACKAGE).strip() != pid
        want = {n: hashlib.sha256((cam_dir / n).read_bytes()).hexdigest() for n in
                ("VID_20261205_140500_00_003.insv", "VID_20261205_100000_00_002.insv", "VID_20261203_083000_00_000.insv")}
        all_up = wait_for(lambda: sum(1 for u in uploads() if u.get("complete")) == 3, 400, 2)
        ups = {u["filename"]: u for u in uploads()}
        same = all(ups.get(n, {}).get("sha256_now") == h for n, h in want.items())
        checks.append(("the upload continues after a process kill, and the server has the same bytes of the 3 recordings",
                       bool(began and dead and all_up and same), f"began={began} dead={dead} complete={all_up} same bytes={same}"))
        checks.append(("the 3 recordings are sent with map_id gps: the server picks the map",
                       all(u.get("map_id") == "gps" and not u.get("new_map") and not u.get("allow_shared") for u in ups.values()),
                       f"targets={[(u.get('map_id'), u.get('new_map')) for u in ups.values()]}"))
        left = adb("shell", f"run-as {PACKAGE} ls no_backup/imports")
        checks.append(("the copies on the phone are deleted after the upload", wait_for(lambda: ".insv" not in adb("shell", f"run-as {PACKAGE} ls no_backup/imports"), 20),
                       left.strip() or "empty"))

        # 5. The app in front again; the server's job ends: "Map ready".
        n = rn.log.line_count()
        k = rn.log.mark()
        adb("shell", "am", "start", "-n", f"{PACKAGE}/.MainActivity")
        rn.log.wait_line("PF: selected", 40, since=n)
        time.sleep(3)

        # 5a (#545). Import status: one recording has no GPS (the window asks for the place; typing stops its timer;
        # Save sends the note), Change… sends a new map, and another user's map shows as information only.
        no_gps, other, shared_one = "VID_20261205_140500_00_003.insv", "VID_20261205_100000_00_002.insv", "VID_20261203_083000_00_000.insv"
        post("/sim/uploads", {"job": {"id": ups[no_gps]["id"], "state": "queued",
                                      "match": {"outcome": None, "by": "time", "gps": "none", "text": "No GPS: grouped by time."}}})
        post("/sim/uploads", {"job": {"id": ups[shared_one]["id"], "state": "queued", "shared_candidate":
                                      {"map_id": "m9", "name": "Library", "owner": "bob", "distance_m": 120}}})
        transfer("refresh")
        time.sleep(2)
        j = rn.log.mark()
        nav = [rn.tap_retry("Settings", 5), rn.tap_retry("Uploads", 5)]
        asked = cue("This recording has no GPS. Type where you made it", 20, j)
        # The app says the line, then opens the window (a page transition): the first look can come before it.
        window = wait_for(lambda: bool(rn.labels("Place of the recording")), 10)
        field = rn.tap_retry("Place of the recording", 5)
        time.sleep(1)
        adb("shell", "input", "text", "Lake%shouse")
        time.sleep(35)  # past the 30 s limit: the timer stopped at the first input
        still = bool(rn.labels("Place of the recording"))
        saved = rn.tap_retry("Save", 5)
        time.sleep(3)
        note = next((u for u in uploads() if u["filename"] == no_gps), {}).get("location_note")
        checks.append(("a recording without GPS: Import status opens one window, the app says it, typing stops the 30 s timer, Save sends the note",
                       bool(all(nav) and asked and window and field and still and saved and note == "Lake house"),
                       f"nav={nav} cue={bool(asked)} window={window} open after 35 s={still} note={note}"))
        changed = rn.tap_retry(f"Change the map of {other}", 5, scroll=True)
        new_choice = rn.tap_retry("Create a new map", 5)
        save2 = rn.tap_retry("Save", 5)
        time.sleep(3)
        info2 = (next((u for u in uploads() if u["filename"] == other), {}).get("infos") or [{}])[-1]
        checks.append(("Change… of a row: Create a new map goes to the server (POST /uploads/{id}/info)",
                       bool(changed and new_choice and save2 and info2.get("new_map") is True), f"info={info2}"))
        offer = rn.labels("A map of another user is near")
        checks.append(("another user's map is shown as information with an Add button; nothing goes there without the user",
                       bool(offer and rn.labels("Add VID_20261203_083000_00_000.insv to the map Library of bob too"))
                       and not any(u.get("allow_shared") for u in uploads()), f"labels={offer}"))
        adb("shell", "input", "keyevent", "BACK")
        time.sleep(1)
        for u in uploads():
            post("/sim/uploads", {"job": {"id": u["id"], "state": "succeeded", "map_name": "Lakehouse import"}})
        transfer("refresh")
        ready = cue("Map ready: Lakehouse import", 30, k)
        # The queue from the app's database file: the answer of the channel method 'queue' in the log is cut after
        # about 1000 characters (three rows are longer), so it gave no rows.
        time.sleep(2)
        rows_now = queue_rows(rn.out / "import_fake_camera_db")
        # One line for the map, not one for each of its 3 recordings (#529).
        readies = [e["text"] for e in rn.log.since(k) if e["ev"] == "cue" and e.get("text", "").startswith("Map ready")]
        checks.append(("a finished job on the server gives 'Map ready' one time for the map (said, and in the queue)",
                       bool(ready) and len(readies) == 1 and sum(1 for r in rows_now if r.get("state") == "done") == 3,
                       f"cue={(ready or {}).get('text')} said={readies} states={[r.get('state') for r in rows_now]}"))

        # 6. Import again: the recordings show as on the server, and nothing new is selected but the rest.
        k = rn.log.mark()
        rn.tap_retry("Capture")
        time.sleep(1.5)
        rn.tap_retry("Import from camera")
        again = step("connected", 40, k)
        checks.append(("the next import shows the 3 recordings as done: 1 is new (the short one), none is selected",
                       bool(again and again.get("new") == 1 and again.get("selected") == 0), f"event={again}"))
        # The second import: the notification permission is there, so no line about it and no dialog.
        time.sleep(2)
        lines2 = [e["text"] for e in rn.log.since(k) if e["ev"] == "cue" and e.get("text", "").startswith(line)]
        focus2 = window_focus()
        checks.append(("the next import, with the notification permission: no notification line, no dialog, the screen stays open",
                       bool(again) and notifications_granted() and not lines2 and "permissioncontroller" not in focus2
                       and bool(rn.labels("Start import")), f"lines={lines2} focus={focus2}"))
        public = adb("shell", "ls", "-R", f"/sdcard/Android/data/{PACKAGE}", "/sdcard/Download", "/sdcard/DCIM")
        checks.append(("no copy of a recording is in a public folder", "VID_2026" not in public, "none" if "VID_2026" not in public else public[-300:]))
    finally:
        cam.shutdown()
        cam.server_close()
        post("/sim/uploads", {"clear": True, "token": "sim-token", "refuse_refresh": False, "fail": [], "delay_ms": 0})
    rn.record("import_fake_camera", checks, rn.log.since(i), (a, rn.speaker.offset()), expect_speech=False)


SIM_FOLDER = "/sdcard/Download/pf_camera"  # lib/main.dart opens the folder picker here in a PF_SIM build


def t_import_folder(rn: Runner):
    """Import from a folder through Android's folder picker (the cable source "Use a cable or a card"): the test
    puts the folders of a camera card (DCIM/Camera01 with recordings, small copies, a pair of two files) into a
    folder of the emulator's storage, which stands in for the camera's drive. No test camera runs, so the screen
    shows "Use a cable or a card". The app says which buttons to choose, Android's folder picker opens, the test
    chooses "Use this folder" and "Allow" in Android's own windows, the app lists the recordings, copies 3 of them
    into its storage and uploads them to the test server. A second connection needs no picker."""
    sys.path.insert(0, str(HERE.parent / "fake_insta360"))
    import osc_mock  # noqa: PLC0415
    card = rn.out / "fake_card"
    osc_mock.make_files(card / "DCIM" / "Camera01", 8)
    adb("shell", "rm", "-rf", SIM_FOLDER)
    adb("push", str(card), SIM_FOLDER, check=True, timeout=300)
    checks = []

    def press(text: str, tries: int = 12) -> bool:
        """Presses a button of an Android system window by its text (the picker and its dialog are not our app)."""
        for _ in range(tries):
            time.sleep(1.5)
            adb("shell", "uiautomator", "dump", "/sdcard/pf_ui.xml")
            ui = adb("shell", "cat", "/sdcard/pf_ui.xml")
            m = re.search(rf'text="{text}"[^>]*bounds="\[(\d+),(\d+)\]\[(\d+),(\d+)\]"', ui, re.IGNORECASE)
            if m:
                x0, y0, x1, y1 = map(int, m.groups())
                adb("shell", "input", "tap", str((x0 + x1) // 2), str((y0 + y1) // 2))
                return True
        return False

    try:
        post("/sim/uploads", {"clear": True, "token": "sim-token", "refuse_refresh": False, "fail": [], "delay_ms": 0})
        adb("shell", "pm", "grant", PACKAGE, NOTIFICATIONS)
        i = rn.launch({"mode": "follow", "map_id": LAKEHOUSE, "start": {"level": 0, "p": [0.0, 0.0], "heading_deg": 0}})
        a = rn.speaker.offset()
        rn.wait_certain(i, 40)

        def cue(start: str, timeout: float, since: int | None = None):
            return rn.log.wait(i if since is None else since, lambda e: e["ev"] == "cue" and e.get("text", "").startswith(start), timeout)

        def step(name: str, timeout: float, since: int | None = None):
            return rn.log.wait(i if since is None else since, lambda e: e["ev"] == "import" and e.get("step") == name, timeout)

        def uploads() -> list[dict]:
            with urllib.request.urlopen(SERVER + "/sim/uploads", timeout=10) as r:
                return json.loads(r.read())["uploads"]

        def wait_for(pred, timeout: float, pause: float = 1.0) -> bool:
            end = time.time() + timeout
            while time.time() < end:
                if pred():
                    return True
                time.sleep(pause)
            return False

        def transfer(method: str, args: dict | None = None, timeout: float = 30):
            j = rn.log.mark()
            post("/sim/command", {"op": "transfer", "method": method, "args": args or {}, "id": f"{method}-{time.time()}"})
            return rn.log.wait(j, lambda e: e["ev"] == "transfer" and e.get("method") == method, timeout) or {}

        room = free_mb()
        checks.append(("the emulator has room for the copy (the app keeps 2 GB free; else it refuses the import)", room >= SPACE_MB - 200, f"{room} MB free"))
        # 1. No camera answers: the screen shows the cable source.
        rn.tap_retry("Capture")
        time.sleep(1.5)
        rn.tap_retry("Import from camera")
        failed = step("failed", 40)
        # The user chooses the cable source at once, while the app still says the lines of the search with no result
        # ("Turn the camera on ... Searching", then "No camera found ... choose Search again").
        j = rn.log.mark()
        button = rn.tap_retry("Use a cable or a card", scroll=True)
        t_tap = next((e["_wall"] for e in rn.log.since(j) if e["ev"] == "tap" and e.get("label")), 0.0)  # the phone's clock
        cable = cue("Turn the camera on and connect it to the phone with the cable.", 15, j)
        # The emulator has no removable drive: after the search the app says the picker's buttons, then the picker opens.
        line = cue("The phone does not see the camera as a drive. Android now shows a folder list.", 30, j)
        dialog = rn.log.wait(j, lambda e: e["ev"] == "import" and e.get("step") == "dialog", 5)
        old = [e["text"] for e in rn.log.since(j) if e["ev"] == "cue" and e.get("text", "").startswith(("No camera found", "Turn the camera on and keep"))]
        checks.append(("the button 'Use a cable or a card' is active, and the app says the cable step", bool(button and cable), f"button={button} cue={bool(cable)}"))
        checks.append(("the cable step is said at once (in 3 s), and the old lines of the search are not said after the user's choice",
                       bool(failed and cable and cable["_wall"] - t_tap < 3 and not old),
                       f"cable step {(cable['_wall'] - t_tap) if cable else -1:.1f} s after the tap; old lines after it={old}"))
        checks.append(("before the folder picker the app says which buttons to choose", bool(line and dialog and dialog.get("kind") == "folder_picker_no_drive"),
                       (line or {}).get("text", "no cue")))
        said_end = rn.log.wait(j, lambda e: e["ev"] == "tts_done" and e["id"] == line["id"], 40) if line else None
        opened = rn.log.wait(j, lambda e: e["ev"] == "import" and e.get("step") == "dialog_said", 15)
        checks.append(("Android's folder picker opens only after the line was said to its end",
                       bool(said_end and said_end.get("how") == "done" and opened and opened["_wall"] >= said_end["_wall"] - 0.3),
                       f"line end={said_end} picker asked {(opened['_wall'] - said_end['_wall']) if opened and said_end else None} s after it"))
        use = press("Use this folder")
        allow = press("Allow")
        checks.append(("Android's folder picker opens at the folder and has the buttons 'Use this folder' and 'Allow'", use and allow, f"use={use} allow={allow}"))
        connected = step("connected", 40, j)
        said = cue("Connected to the folder pf_camera. 5 recordings, 4 are new. 3 selected", 15, j)
        checks.append(("the recordings of DCIM/Camera01 are listed: 5 recordings, 4 new, 3 selected (said and logged)",
                       bool(said and connected and connected.get("recordings") == 5 and connected.get("selected") == 3),
                       f"event={connected} cue={(said or {}).get('text')}"))
        rows = rn.labels("megabytes,") + rn.labels("gigabytes,")
        timed = [r for r in rows if r.startswith("5 December 14:05") or r.startswith("Today 14:05")]
        exact = [r for r in rows if "about" not in r and ("minutes" in r or "seconds" in r)]
        pair = [r for r in rows if "not supported yet" in r]
        checks.append(("each row has the time of the file name and the length from the file's header; the pair is not supported",
                       len(timed) == 1 and len(exact) >= 4 and len(pair) == 1, f"rows={rows}"))

        # 2. Copy and upload, with no map question (#545).
        j = rn.log.mark()
        rn.tap_retry("Start import", scroll=True)  # at the bottom of the screen, no scroll needed
        started = cue("Copying 3 recordings from the camera", 15, j)
        copy_end = step("copy_end", 180, j)
        checks.append(("the copy ends with all 3 recordings on the phone",
                       bool(started and copy_end and copy_end.get("reason") == "done" and copy_end.get("copied") == 3), f"event={copy_end}"))
        want = {n: hashlib.sha256((card / "DCIM" / "Camera01" / n).read_bytes()).hexdigest() for n in
                ("VID_20261205_140500_00_003.insv", "VID_20261205_100000_00_002.insv", "VID_20261203_083000_00_000.insv")}
        all_up = wait_for(lambda: sum(1 for u in uploads() if u.get("complete")) == 3, 300, 2)
        ups = {u["filename"]: u for u in uploads()}
        same = all(ups.get(n, {}).get("sha256_now") == h for n, h in want.items())
        checks.append(("the server has the same bytes of the 3 recordings", bool(all_up and same), f"complete={all_up} same bytes={same}"))
        kept = adb("shell", "ls", f"{SIM_FOLDER}/DCIM/Camera01")
        checks.append(("the recordings are still in the folder (the app does not delete)", all(n in kept for n in want), kept.strip()[-200:]))
        checks.append(("the recordings are sent with map_id gps", all(ups.get(n, {}).get("map_id") == "gps" for n in want),
                       f"{[ups.get(n, {}).get('map_id') for n in want]}"))

        # 2b (#545). A recording without GPS, and the user enters nothing: the window closes by itself after 30 s.
        # Import status opens first: the Import screen under it does not ask (it asks only when it is the top
        # screen), so the window opens on Import status. The log mark is set before the server answer: the app asks
        # as soon as the answer comes.
        first = ups.get("VID_20261205_140500_00_003.insv", {})
        rn.tap_retry("Import status", 5, scroll=True)
        time.sleep(2)
        j = rn.log.mark()
        post("/sim/uploads", {"job": {"id": first.get("id"), "state": "running",
                                      "match": {"outcome": None, "by": "time", "gps": "none", "text": "No GPS."}}})
        transfer("refresh")
        asked = cue("This recording has no GPS.", 20, j)
        opened = wait_for(lambda: bool(rn.labels("Place of the recording")), 10)
        time.sleep(36)
        closed = not rn.labels("Place of the recording")
        said_closed = cue("The location question closed by itself.", 10, j)
        rn.tap_retry("Import status", 3, scroll=True)  # when the window opened on the Import screen
        later = bool(rn.labels("Add a location note to VID_20261205_140500_00_003.insv"))
        note = next((u for u in uploads() if u["filename"] == "VID_20261205_140500_00_003.insv"), {}).get("location_note")
        checks.append(("the window for a recording without GPS closes by itself after 30 s when the user enters nothing, and the row offers a note later",
                       bool(asked and opened and closed and said_closed and later and not note),
                       f"cue={bool(asked)} opened={opened} closed={closed} said={bool(said_closed)} add button={later}"))
        adb("shell", "input", "keyevent", "BACK")
        time.sleep(1)

        # 3. A second connection of the same folder: the kept permission, no picker.
        j = rn.log.mark()
        info = transfer("connect", {"source": "saf", "options": {"auto": True}})
        asked = [e for e in rn.log.since(j) if e["ev"] == "import" and e.get("step") == "dialog"]
        checks.append(("the next connection of the same folder needs no folder picker",
                       bool((info.get("result") or {}).get("serial", "").startswith("folder-")) and not asked, f"answer={info} dialogs={asked}"))
        transfer("disconnect")
    finally:
        adb("shell", "rm", "-rf", SIM_FOLDER)
        post("/sim/uploads", {"clear": True, "token": "sim-token", "refuse_refresh": False, "fail": [], "delay_ms": 0})
    rn.record("import_folder", checks, rn.log.since(i), (a, rn.speaker.offset()), expect_speech=False)


def post_url(url: str, body: dict) -> dict:
    rq = urllib.request.Request(url, data=json.dumps(body).encode(), headers={"Content-Type": "application/json"}, method="POST")
    with urllib.request.urlopen(rq, timeout=10) as r:
        return json.loads(r.read())


def get_url(url: str) -> dict:
    with urllib.request.urlopen(url, timeout=10) as r:
        return json.loads(r.read())


TESTS = ["startup", "session", "where_am_i", "menus_keep_tracking", "voice_help", "poi_list", "stt_room", "stt_poi", "stt_stairs",
         "stt_late", "feedback", "feedback_only", "feedback_form", "pair_device", "upload_queue", "import_fake_camera", "import_folder", "map_loading",
         "walked_lakehouse",
         "walked_fairhills_stairs", "release_smoke"]
# The release APK with the simulation input, for the test release_smoke only. It is kept apart from Flutter's output
# folder, so nobody installs it on a phone as "the release APK".
SIM_RELEASE_APK = APP / "build" / "pf_sim" / "app-release-sim.apk"


def run_tests(rn: Runner, log: Log, only: set[str] | None, install_apk: Path | None = None):
    def want(n):
        return only is None or n in only

    fh_start = {"level": 0, "p": [1.097, 3.778], "heading_deg": 0}  # Fairhills basement (recorded walk bc5550)
    lh_start = {"level": 0, "p": [0.0, 0.0], "heading_deg": 0}  # lakehouse living room
    steps = [
        ("startup", lambda: t_startup(rn, log)),
        ("session", lambda: t_session(rn)),
        ("where_am_i", lambda: t_where_am_i(rn)),
        ("menus_keep_tracking", lambda: t_menus_keep_tracking(rn)),
        ("voice_help", lambda: t_voice_help(rn)),
        ("poi_list", lambda: t_poi_list(rn)),
        ("stt_room", lambda: t_stt(rn, "stt_room_bathroom", LAKEHOUSE, lh_start, "bathroom", "bathroom", "room")),
        ("stt_poi", lambda: t_stt(rn, "stt_poi_sofa", LAKEHOUSE, lh_start, "Take me to the sofa.", "sofa", "poi")),
        ("stt_stairs", lambda: t_stt(rn, "stt_poi_fridge_stairs_fairhills", FAIRHILLS, fh_start, "The fridge.",
                                     "fridge", "poi", stairs=True)),
        ("feedback", lambda: t_feedback(rn)),
        ("feedback_only", lambda: t_feedback_only(rn)),
        ("feedback_form", lambda: t_feedback_form(rn)),
        # #317: Google's "Didn't catch that" (user 11-29): the user starts to speak 2 s after the microphone opens.
        ("stt_late", lambda: t_stt(rn, "stt_room_bathroom_late_2s", LAKEHOUSE, lh_start, "bathroom", "bathroom", "room",
                                   delay=2.0)),
        ("tests_card", lambda: t_tests_card(rn)),
        ("pair_device", lambda: t_pair_device(rn)),
        ("upload_queue", lambda: t_upload_queue(rn)),
        ("import_fake_camera", lambda: t_import_fake_camera(rn)),
        ("import_folder", lambda: t_import_folder(rn)),
        ("map_loading", lambda: t_map_loading(rn)),
        ("walked_lakehouse", lambda: t_walked(rn, "walked_lakehouse_be1ef2_trip2", "lakehouse_2026-11-18_be1ef2",
                                              LAKEHOUSE, 14.4, 26.8, _goal("lakehouse_2026-11-18_be1ef2", 2),
                                              _offline("lakehouse_2026-11-18_be1ef2", 2))),
        ("walked_fairhills_stairs", lambda: t_walked(rn, "walked_fairhills_bc5550_trip2_stairs",
                                                     "fairhills_2026-11-17_bc5550", FAIRHILLS, 31.0, 48.6,
                                                     _goal("fairhills_2026-11-17_bc5550", 2),
                                                     _offline("fairhills_2026-11-17_bc5550", 2), stairs=True)),
        # The last test: it replaces the debug APK on the emulator with the release APK.
        ("release_smoke", lambda: t_release_smoke(rn, SIM_RELEASE_APK, install_apk)),
    ]
    for n, f in steps:
        if not want(n):
            continue
        if not emulator_running():
            rn.results.append({"test": n, "ok": False, "checks": [{"check": "ran", "ok": False,
                               "detail": "the emulator container is not running (out of memory?)"}]})
            continue
        try:
            f()
        except Exception as e:  # noqa: BLE001 — one test failing must not stop the others
            rn.results.append({"test": n, "ok": False, "checks": [{"check": "ran", "ok": False, "detail": repr(e)}]})
            print(f"FAIL  {n}: {e!r}")


TRANSCRIPTS = HOME / "github" / "placeframe-insta360" / "research" / "spoken_directions" / "transcripts"


def _trip(track: str, n: int) -> dict:
    for t in json.loads((TRANSCRIPTS / f"{track}.json").read_text()):
        if t["trip"]["mode"] == "walked" and t["trip"]["name"].endswith(f"_trip{n}"):
            return t
    raise KeyError(f"{track} trip {n}")


def _goal(track: str, n: int) -> dict:
    return _trip(track, n)["trip"]["goal"]


def _offline(track: str, n: int) -> dict:
    return _trip(track, n)["summary"]


# ------------------------------------------------------------------------------------------------ main

def write_report(out: Path, results: list[dict], meta: dict) -> None:
    (out / "results.json").write_text(json.dumps({"meta": meta, "results": results}, indent=1))
    lines = [f"# Emulator tests {meta['started']}", "", f"APK: {meta['apk']} (commit {meta['commit']})", "",
             "| Test | Result | Checks |", "|---|---|---|"]
    for r in results:
        bad = [c for c in r["checks"] if not c["ok"]]
        lines.append(f"| {r['test']} | {'PASS' if r['ok'] else 'FAIL'} | "
                     f"{len(r['checks']) - len(bad)}/{len(r['checks'])}"
                     f"{'; failed: ' + '; '.join(c['check'] + ' (' + str(c['detail'])[:80] + ')' for c in bad) if bad else ''} |")
    lines += ["", "## Checks", ""]
    for r in results:
        lines.append(f"- **{r['test']}**: {'PASS' if r['ok'] else 'FAIL'}")
        for c in r["checks"]:
            lines.append(f"  - {'ok' if c['ok'] else 'FAILED'}: {c['check']}: {str(c['detail'])[:300]}")
    (out / "results.md").write_text("\n".join(lines) + "\n")


def emulator_running() -> bool:
    r = subprocess.run(["docker", "inspect", "-f", "{{.State.Running}} {{.State.OOMKilled}}",
                        os.environ.get("PF_SIM_CONTAINER", "pf-sim-emulator")], capture_output=True, text=True)
    return r.stdout.startswith("true")


def stop_emulator() -> None:
    # The emulator is stopped hard. Without a sync the last changes of its storage are lost: on 12-05 the folder
    # that import_folder had removed at its end was there again in the next run.
    try:
        adb("shell", "sync", timeout=60)
    except (subprocess.TimeoutExpired, OSError):
        pass
    subprocess.run(["docker", "rm", "-f", os.environ.get("PF_SIM_CONTAINER", "pf-sim-emulator")], capture_output=True)


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--no-build", action="store_true", help="use the APK already built")
    ap.add_argument("--keep-emulator", action="store_true", help="leave the emulator running at the end")
    ap.add_argument("--only", help="comma-separated: " + ",".join(TESTS))
    ap.add_argument("--install-apk", type=Path, help="release_smoke: the APK that will go on a phone; it must start too")
    ap.add_argument("--out", type=Path)
    a = ap.parse_args()
    under_heavy([str(Path(__file__).resolve()), *sys.argv[1:]])
    started = dt.datetime.now().strftime("%Y-%m-%d_%H%M%S")
    out = a.out or HOME / "pf_data" / "sim_test" / "results" / started
    out.mkdir(parents=True, exist_ok=True)
    apk = APP / "build" / "app" / "outputs" / "flutter-apk" / "app-debug.apk"
    commit = subprocess.run(["git", "rev-parse", "--short", "HEAD"], cwd=APP, capture_output=True, text=True).stdout.strip()
    env = dict(os.environ, JAVA_HOME=str(HOME / "sdk" / "jdk"), ANDROID_HOME=str(SDK))
    only = set(a.only.split(",")) if a.only else None
    if only and only - set(TESTS):
        ap.error(f"unknown test: {', '.join(sorted(only - set(TESTS)))}")
    if a.install_apk and not a.install_apk.is_file():
        ap.error(f"no such APK: {a.install_apk}")
    defs = [f"--dart-define={k}={v}" for k, v in DEFINES.items()]
    if not a.no_build and only != {"release_smoke"}:
        print("building the debug APK with the simulation input ...", flush=True)
        subprocess.run([FLUTTER, "build", "apk", "--debug", *defs], cwd=APP, check=True, env=env,
                       stdout=(out / "build.log").open("w"), stderr=subprocess.STDOUT)
    if not a.no_build and (only is None or "release_smoke" in only):
        # The same Gradle and R8 settings as the APK for a phone. Different: the Dart defines, and plain HTTP is
        # allowed (the test server has no HTTPS; a release build refuses plain HTTP).
        print("building the release APK with the simulation input ...", flush=True)
        made = APP / "build" / "app" / "outputs" / "flutter-apk" / "app-release.apk"
        subprocess.run([FLUTTER, "build", "apk", "--release", *defs, "--dart-define=PF_SIM_RELEASE=true",
                        "--android-project-arg=pf_sim_cleartext=true"], cwd=APP,
                       check=True, env=env, stdout=(out / "build_release.log").open("w"), stderr=subprocess.STDOUT)
        SIM_RELEASE_APK.parent.mkdir(parents=True, exist_ok=True)
        made.replace(SIM_RELEASE_APK)
        made.with_name(made.name + ".sha1").unlink(missing_ok=True)
    srv = sim_server.serve(SERVER_PORT, out / "requests.jsonl")
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    print("starting the emulator ...", flush=True)
    subprocess.run([str(HERE / "emulator" / "start.sh")], check=True)
    log = None
    try:
        time.sleep(20)  # booted, but the system services are still starting (2 GB guest)
        if only != {"release_smoke"}:
            install_apk(apk)
        make_space()
        for cmd in (["settings", "put", "system", "screen_off_timeout", "1800000"], ["svc", "power", "stayon", "true"],
                    ["input", "keyevent", "KEYCODE_WAKEUP"], ["wm", "dismiss-keyguard"],
                    ["cmd", "media_session", "volume", "--stream", "3", "--set", "15"]):
            try:
                adb("shell", *cmd, timeout=90)
            except subprocess.TimeoutExpired:
                print("slow: adb shell", *cmd, flush=True)
        log = Log(out / "logcat.txt")
        rn = Runner(out, log)
        run_tests(rn, log, only, a.install_apk.resolve() if a.install_apk else None)
        log.close()
        log = None
        if not a.keep_emulator:
            stop_emulator()
        rn.transcribe_all()
        meta = {"started": started, "apk": str(SIM_RELEASE_APK if only == {"release_smoke"} else apk), "commit": commit, "serial": SERIAL,
                "image": "system-images;android-34;google_apis_playstore;x86_64"}
        write_report(out, rn.results, meta)
        print()
        print((out / "results.md").read_text().split("## Checks")[0])
        print(f"results: {out}")
        return 0 if all(r["ok"] for r in rn.results) else 1
    finally:
        if log:
            log.close()
        srv.shutdown()
        if not a.keep_emulator:
            stop_emulator()


if __name__ == "__main__":
    sys.exit(main())
