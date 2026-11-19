#!/usr/bin/env python3
"""Demo video of one emulator test (task #96): the phone screen, the phone's speech, the synthetic voice that the
test plays into the microphone, and the spoken cues as captions.

  tool/sim_test/demo_video.py --test stt_room --out ~/pf_data/sim_test/video/lakehouse_bathroom.mp4

Runs run_all.py --no-build --only <test> --keep-emulator (the APK must be built with PF_SIM, as run_all.sh does),
records the screen with adb screenrecord in segments of up to 170 s, then stops the emulator. Sound and picture are
aligned by wall clock: the emulator appends to its speaker file AUDIO/out.wav only while sound plays, so the file
size is sampled every 50 ms and each new piece of sound is placed at the time it was written; the microphone input
(AUDIO/in.wav) is added at the time the test writes it. A recording starts a moment after screenrecord is launched,
so its start is its stop time minus its length.
Captions come from the PF:EV cue events of the test (events.json, wall-clock times).
"""
from __future__ import annotations

import argparse
import json
import shutil
import struct
import subprocess
import sys
import threading
import time
import wave
from pathlib import Path

import numpy as np

import run_all as ra  # same folder

SEG_S = 170
TOP, BOTTOM = 90, 300  # bands above and below the phone screen: title, captions


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--test", default="stt_room", help="one of " + ",".join(ra.TESTS))
    ap.add_argument("--out", type=Path, required=True)
    ap.add_argument("--title", default="Placeframe spoken directions (emulator test)")
    ap.add_argument("--recompose", action="store_true", help="only build the video again from the last recording")
    args = ap.parse_args()
    work = args.out.with_suffix("")
    work.mkdir(parents=True, exist_ok=True)
    res_dir = work / "results"
    if args.recompose:
        rec = json.loads((work / "segments.json").read_text())
        events = json.loads(next(res_dir.glob("*/events.json")).read_text())
        compose(work, rec["segs"], rec["mic"], rec["sizes"], events, args.out, args.title)
        print(args.out)
        return
    runner = subprocess.Popen([sys.executable, "-u", str(ra.HERE / "run_all.py"), "--no-build", "--only", args.test,
                               "--keep-emulator", "--out", str(res_dir)], stdout=open(work / "run.log", "w"),
                              stderr=subprocess.STDOUT)
    segs: list[dict] = []
    mic: list[dict] = []
    sizes: list[tuple[float, int]] = []
    done = threading.Event()
    threading.Thread(target=watch_mic, args=(mic, done), daemon=True).start()
    threading.Thread(target=watch_speaker, args=(sizes, done), daemon=True).start()
    speaker = ra.Speaker()
    try:
        # The app runs: record until the runner ends.
        while runner.poll() is None and not ra.adb("shell", "pidof", ra.PACKAGE, timeout=10).strip():
            time.sleep(0.5)
        n = 0
        while runner.poll() is None:
            name = f"/sdcard/demo_{n}.mp4"
            seg = {"file": name, "wall": time.time(), "audio_off": speaker.offset()}
            p = subprocess.Popen([ra.ADB, "shell", "screenrecord", "--time-limit", str(SEG_S), "--bit-rate", "6000000",
                                  name])
            segs.append(seg)
            while p.poll() is None and runner.poll() is None:
                time.sleep(0.5)
            if p.poll() is None:  # the test ended: stop the recording cleanly (SIGINT finishes the mp4)
                ra.adb("shell", "pkill", "-INT", "screenrecord", timeout=10)
                p.wait(timeout=20)
            seg["end_wall"] = time.time()
            seg["audio_end"] = speaker.offset()
            n += 1
        time.sleep(2)
        for i, s in enumerate(segs):
            s["local"] = str(work / f"seg_{i}.mp4")
            ra.adb("pull", s["file"], s["local"], timeout=120)
    finally:
        done.set()
        ra.stop_emulator()
    if (ra.AUDIO / "out.wav").exists():
        shutil.copyfile(ra.AUDIO / "out.wav", work / "speaker.wav")
    (work / "segments.json").write_text(json.dumps({"segs": segs, "mic": mic, "sizes": sizes}, indent=1))
    events = json.loads(next(res_dir.glob("*/events.json")).read_text())
    compose(work, segs, mic, sizes, events, args.out, args.title)
    print(args.out)


def loud(f: Path) -> bool:
    with wave.open(str(f)) as w:
        pcm = np.frombuffer(w.readframes(w.getnframes()), np.int16)
    return len(pcm) > 0 and float(np.sqrt(np.mean(pcm.astype(np.float32) ** 2))) > 100


def watch_speaker(sizes: list[tuple[float, int]], done: threading.Event) -> None:
    # The emulator appends to out.wav only while sound plays: its size over time places each piece of sound.
    f = ra.AUDIO / "out.wav"
    while not done.is_set():
        sizes.append((time.time(), f.stat().st_size if f.exists() else 0))
        time.sleep(0.05)


def watch_mic(mic: list[dict], done: threading.Event) -> None:
    f = ra.AUDIO / "in.wav"
    last = f.stat().st_mtime if f.exists() else 0.0
    while not done.is_set():
        if f.exists() and f.stat().st_mtime != last:
            last = f.stat().st_mtime
            time.sleep(0.2)
            copy = Path(f"/tmp/demo_mic_{len(mic)}.wav")
            copy.write_bytes(f.read_bytes())
            if loud(copy):  # not the silence file
                mic.append({"wall": last, "file": str(copy)})
        time.sleep(0.1)


def compose(work: Path, segs: list[dict], mic: list[dict], sizes: list, events: list[dict], out: Path, title: str):
    # screenrecord starts a moment after it is launched and stops when it is stopped: true start = end - length.
    for sg in segs:
        sg["start"] = sg["end_wall"] - probe_duration(Path(sg["local"]))
    t0 = segs[0]["start"]
    dur = segs[-1]["end_wall"] - t0
    # 1. picture: the segments one after another
    lst = work / "segs.txt"
    lst.write_text("".join(f"file '{sg['local']}'\n" for sg in segs))
    video = work / "screen.mp4"
    run(["ffmpeg", "-y", "-f", "concat", "-safe", "0", "-i", lst, "-c", "copy", video])
    # 2. sound: each piece of the phone's speaker output at the time it was written, plus the microphone input
    rate = 44100
    track = np.zeros((int((dur + 1) * rate), 2), np.float32)
    spk = work / "speaker.wav"
    if spk.exists():
        raw = spk.read_bytes()
        rate_s, ch = 44100, 2  # the emulator's wav driver; its header can be incomplete while it writes
        if raw[:4] == b"RIFF":
            ch, rate_s = struct.unpack("<HI", raw[22:28])
        frame = 2 * ch
        for (wa, sa), (_, sb) in zip(sizes, sizes[1:]):
            sa, sb = max(sa, 44), max(sb, 44)
            if sb <= sa or wa < t0:
                continue
            pcm = np.frombuffer(raw[sa - (sa - 44) % frame: sb - (sb - 44) % frame], np.int16).reshape(-1, ch)
            put(track, pcm.astype(np.float32) / 32768, wa - t0, rate_s, rate)
    for m in mic:
        with wave.open(m["file"]) as w:
            pcm = np.frombuffer(w.readframes(w.getnframes()), np.int16).reshape(-1, w.getnchannels())
            put(track, pcm.astype(np.float32) / 32768, mic_time(m, events) - t0, w.getframerate(), rate)
    mix = work / "sound.wav"
    with wave.open(str(mix), "wb") as w:
        w.setnchannels(2)
        w.setsampwidth(2)
        w.setframerate(rate)
        w.writeframes((np.clip(track, -1, 1) * 32767).astype(np.int16).tobytes())
    # 3. captions: each cue from its start until the next cue (at most 6 s); the test's spoken phrase too
    subs = []
    cues = [e for e in events if e.get("ev") == "cue"]
    for i, c in enumerate(cues):
        a = c["_wall"] - t0
        b = min(a + 6, cues[i + 1]["_wall"] - t0 - 0.05) if i + 1 < len(cues) else a + 6
        subs.append((a, b, "Phone: " + c["text"]))
    heard = [e for e in events if e.get("ev") == "listen_result"]
    for m in mic:
        on, off = speech_span(Path(m["file"]))
        a = mic_time(m, events) - t0
        res = next((e for e in heard if e["_wall"] >= m["wall"]), None)
        said = f'"{res["phrases"][0]}"' if res and res.get("phrases") else ""
        subs.append((a + on, a + off + 1.5, f"User (synthetic voice): {said}"))
    ass = work / "captions.ass"
    ass.write_text(ass_doc(sorted(subs), title))
    # The runner may still work (speech check) after the last cue: end 6 s after it.
    t_end = max([s[1] for s in subs] + [0.0]) + 3.0
    vf = f"scale=720:1600,pad=720:{1600 + TOP + BOTTOM}:0:{TOP}:color=0x0f1115,subtitles={ass}"
    run(["ffmpeg", "-y", "-i", video, "-i", mix, "-t", f"{t_end:.2f}", "-vf", vf, "-c:v", "libx264", "-preset", "medium",
         "-crf", "23", "-pix_fmt", "yuv420p", "-c:a", "aac", "-b:a", "128k", "-shortest", out])


def mic_time(m: dict, events: list[dict]) -> float:
    # The test writes the microphone file before the app listens; the recognizer reads it once the speech dialog is
    # open and answers about 1 s after the words end: place the file so that its words end then.
    _, off = speech_span(Path(m["file"]))
    res = next((e for e in events if e.get("ev") == "listen_result" and e["_wall"] >= m["wall"]), None)
    return max(m["wall"], res["_wall"] - 1.0 - off) if res else m["wall"]


def speech_span(f: Path) -> tuple[float, float]:
    # Start and end (s) of the loud part of a phrase file (it has silence around the words).
    with wave.open(str(f)) as w:
        rate, ch = w.getframerate(), w.getnchannels()
        pcm = np.frombuffer(w.readframes(w.getnframes()), np.int16).reshape(-1, ch).astype(np.float32).mean(1)
    win = rate // 50
    n = len(pcm) // win
    loud = np.flatnonzero(np.sqrt((pcm[: n * win].reshape(n, win) ** 2).mean(1)) > 300)
    return (loud[0] / 50, (loud[-1] + 1) / 50) if len(loud) else (0.0, len(pcm) / rate)


def put(track, pcm, at: float, rate_in: int, rate: int) -> None:
    if pcm.shape[1] == 1:
        pcm = np.repeat(pcm, 2, axis=1)
    if rate_in != rate:
        idx = np.arange(0, len(pcm), rate_in / rate).astype(int)
        pcm = pcm[idx[idx < len(pcm)]]
    i = int(at * rate)
    if i < 0:
        pcm, i = pcm[-i:], 0
    n = min(len(pcm), len(track) - i)
    if n > 0:
        track[i:i + n] += pcm[:n, :2]


def probe_duration(f: Path) -> float:
    r = subprocess.run(["ffprobe", "-v", "error", "-show_entries", "format=duration", "-of", "csv=p=0", str(f)],
                       capture_output=True, text=True, check=True)
    return float(r.stdout.strip())


def ass_doc(subs, title: str) -> str:
    def ts(s: float) -> str:
        s = max(0.0, s)
        return f"{int(s // 3600)}:{int(s % 3600 // 60):02d}:{s % 60:05.2f}"
    head = """[Script Info]
ScriptType: v4.00+
PlayResX: 720
PlayResY: 1990

[V4+ Styles]
Format: Name, Fontname, Fontsize, PrimaryColour, OutlineColour, BackColour, Bold, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV
Style: Cue,DejaVu Sans,32,&H00FFFFFF,&H00000000,&H00000000,1,1,0,0,2,30,30,40
Style: User,DejaVu Sans,32,&H0060E0FF,&H00000000,&H00000000,1,1,0,0,8,30,30,1720
Style: Title,DejaVu Sans,30,&H00FFFFFF,&H00000000,&H00000000,1,1,0,0,8,20,20,26

[Events]
Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text
"""
    lines = [f"Dialogue: 0,{ts(0)},{ts(9999)},Title,,0,0,0,,{title}"]
    for a, b, text in subs:
        style = "User" if text.startswith("User") else "Cue"
        lines.append(f"Dialogue: 0,{ts(a)},{ts(b)},{style},,0,0,0,,{text}")
    return head + "\n".join(lines) + "\n"


def run(cmd) -> None:
    subprocess.run([str(c) for c in cmd], check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


if __name__ == "__main__":
    main()
