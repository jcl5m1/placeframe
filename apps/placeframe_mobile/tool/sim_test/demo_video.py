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
import re
import math
import os
import shutil
import struct
import subprocess
import sys
import threading
import time
import wave
from pathlib import Path

import numpy as np
from PIL import Image, ImageDraw, ImageFont

import run_all as ra  # same folder

SEG_S = 170
TOP, BOTTOM = 90, 300  # bands above and below the phone screen: title, captions
PHONE_W, PHONE_H, MAP_W = 720, 1600, 900  # the phone screen and the debug map beside it
GUIDE_GAIN, USER_GAIN = 2.0, 0.75
RUN_GAP_S = 0.2  # a pause in the speaker file's growth longer than this starts a new run
SPLIT_SIL_S = 0.25  # silence inside a run that separates two spoken parts
RING, TAP_S = 120, 0.8  # tap marker: diameter (screen pixels) and how long it shows
SCREEN_TAPS = {"Choose destination", "Change destination"}  # taps that open another screen at once
TAP_TO_SCREEN_S = 0.25  # loudness of the phone's speech and of the synthetic user voice in the video
VIEWER_MAPS = Path.home() / "pf_x5" / "viewer" / "maps"  # floorplan.json per map (as the app gets it)
FONT = "/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf"
FONT_BOLD = "/usr/share/fonts/truetype/dejavu/DejaVuSans-Bold.ttf"


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--test", default="stt_room", help="one of " + ",".join(ra.TESTS))
    ap.add_argument("--out", type=Path, required=True)
    ap.add_argument("--title", default="Placeframe spoken directions (emulator test)")
    ap.add_argument("--recompose", action="store_true", help="only build the video again from the last recording")
    ap.add_argument("--voice", default="kokoro:am_michael",
                    help="the synthetic user's voice: kokoro:<voice> (Kokoro-82M) or a Piper .onnx file")
    args = ap.parse_args()
    if not args.recompose:
        ra.under_heavy([str(Path(__file__).resolve()), *sys.argv[1:]])  # the emulator job runs through bin/heavy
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
                              stderr=subprocess.STDOUT,
                              env=os.environ | ({"PF_SIM_USER_VOICE": args.voice} if args.voice.startswith("kokoro:")
                                                else {"PF_SIM_USER_VOICE": "piper", "PF_SIM_PIPER_VOICE": args.voice}))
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
            ra.adb("shell", "rm", "-f", s["file"])  # not left on the emulator's data partition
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
    # screenrecord starts a moment after it is launched. Its length does not tell the start: it records frames only
    # when the screen changes, so a still end is missing. The delay is measured: a tap that opens another screen
    # gives a scene change about TAP_TO_SCREEN_S later.
    t0 = segs[0]["wall"] + start_delay(Path(segs[0]["local"]), segs[0]["wall"], events)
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
        # The emulator writes about 0.046 s of sound per 0.05 s, also during silence. Each spoken part (split at
        # silences of SPLIT_SIL_S or more) is placed in one piece at the time its first sample was written. Placing
        # each 0.05 s step at its own time leaves a short gap every 50 ms (choppy sound); placing a whole run in one
        # piece drifts by up to 3 s against the picture.
        ws = np.array([w for w, _ in sizes])
        bs = np.array([max(b, 44) for _, b in sizes], np.float64)
        for wa, sa, sb in sound_runs(sizes):
            if wa < t0:
                continue
            sa, sb = sa - (sa - 44) % frame, sb - (sb - 44) % frame
            pcm = np.frombuffer(raw[sa:sb], np.int16).reshape(-1, ch).astype(np.float32) / 32768 * GUIDE_GAIN
            for i0, i1 in speech_parts(pcm, rate_s):
                # the wall time when byte sa + i0 * frame was written: the first sample when the file passed it
                k = int(np.searchsorted(bs, sa + i0 * frame + frame, side="left"))
                at = ws[min(k, len(ws) - 1)] - 0.05
                put(track, pcm[i0:i1], at - t0, rate_s, rate)
    for m in mic:
        with wave.open(m["file"]) as w:
            pcm = np.frombuffer(w.readframes(w.getnframes()), np.int16).reshape(-1, w.getnchannels())
            put(track, pcm.astype(np.float32) / 32768 * USER_GAIN, mic_time(m, events) - t0, w.getframerate(), rate)
    mix = work / "sound.wav"
    with wave.open(str(mix), "wb") as w:
        w.setnchannels(2)
        w.setsampwidth(2)
        w.setframerate(rate)
        w.writeframes((limit(track) * 32767).astype(np.int16).tobytes())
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
    taps = [(e["_wall"] - t0, e["xy"], e.get("label") or e.get("want")) for e in events
            if e.get("ev") == "tap" and e.get("xy") and e["_wall"] >= t0]
    for a, _, label in taps:
        subs.append((a, a + 1.5, f"Tap: {label}"))
    ass = work / "captions.ass"
    ass.write_text(ass_doc(sorted(subs), title))
    # The runner may still work (speech check) after the last cue: end 6 s after it.
    t_end = max([s[1] for s in subs] + [0.0]) + 3.0
    # 4. the debug map beside the phone (a blind user does not see it; it shows what the system does)
    map_video = render_map(work, events, t0, t_end)
    w_all = PHONE_W + MAP_W
    # 5. tap markers: a ring at each tapped control (screen pixels of the phone) for TAP_S seconds
    ring = tap_ring(work)
    fc = (f"[0:v]scale={PHONE_W}:{PHONE_H},setsar=1[ph];[2:v]setsar=1[mp];[ph][mp]hstack=inputs=2,"
          f"pad={w_all}:{PHONE_H + TOP + BOTTOM}:0:{TOP}:color=0x0f1115[b0]")
    for i, (a, (x, y), _) in enumerate(taps):
        r = RING // 2
        fc += (f";[b{i}][3:v]overlay=x={x - r:.0f}:y={y + TOP - r:.0f}:enable='between(t,{a - 0.1:.2f},{a + TAP_S:.2f})'"
               f"[b{i + 1}]")
    fc += f";[b{len(taps)}]subtitles={ass}[v]"
    run(["ffmpeg", "-y", "-i", video, "-i", mix, "-i", map_video, "-loop", "1", "-i", ring, "-t", f"{t_end:.2f}",
         "-filter_complex", fc,
         "-map", "[v]", "-map", "1:a", "-c:v", "libx264", "-preset", "medium", "-crf", "23", "-pix_fmt", "yuv420p",
         "-c:a", "aac", "-b:a", "160k", out])


def sound_runs(sizes: list) -> list[tuple[float, int, int]]:
    # (wall time of the first step, start byte, end byte) of each run of growth of the speaker file.
    runs: list[list] = []
    last_grow = -1e9
    for (wa, sa), (_, sb) in zip(sizes, sizes[1:]):
        sa, sb = max(sa, 44), max(sb, 44)
        if sb <= sa:
            continue
        if runs and wa - last_grow <= RUN_GAP_S and runs[-1][2] == sa:
            runs[-1][2] = sb
        else:
            runs.append([wa, sa, sb])
        last_grow = wa
    return [tuple(r) for r in runs]


def speech_parts(pcm: np.ndarray, rate: int) -> list[tuple[int, int]]:
    # Sample ranges of the sound between silences of SPLIT_SIL_S or more (with 50 ms kept on each side).
    win = rate // 100
    n = len(pcm) // win
    if n == 0:
        return []
    loud = np.sqrt((pcm[: n * win].mean(1).reshape(n, win) ** 2).mean(1)) > 0.003
    parts, start, quiet = [], None, 0
    for i, on in enumerate(loud):
        if on:
            start = i if start is None else start
            quiet = 0
        elif start is not None:
            quiet += 1
            if quiet * 0.01 >= SPLIT_SIL_S:
                parts.append((start, i - quiet + 1))
                start, quiet = None, 0
    if start is not None:
        parts.append((start, n))
    pad = 5
    return [(max(0, a - pad) * win, min(n, b + pad) * win) for a, b in parts]


def tap_ring(work: Path) -> Path:
    # A ring with a light fill: where the simulated finger touches the screen.
    im = Image.new("RGBA", (RING, RING), (0, 0, 0, 0))
    d = ImageDraw.Draw(im)
    d.ellipse((6, 6, RING - 6, RING - 6), fill=(255, 255, 255, 70), outline=(255, 196, 0, 255), width=8)
    d.ellipse((RING // 2 - 9, RING // 2 - 9, RING // 2 + 9, RING // 2 + 9), fill=(255, 196, 0, 255))
    out = work / "tap_ring.png"
    im.save(out)
    return out


def limit(x: np.ndarray) -> np.ndarray:
    # Soft limiter above 0.9 so that the louder guidance does not clip.
    a = np.abs(x)
    return np.where(a > 0.9, np.sign(x) * (0.9 + 0.1 * np.tanh((a - 0.9) / 0.1)), x)


def render_map(work: Path, events: list[dict], t0: float, t_end: float, fps: int = 10) -> Path:
    plan_ev = next(e for e in events if e.get("ev") == "plan")
    plan = json.loads((VIEWER_MAPS / plan_ev["map_id"] / "floorplan.json").read_text())
    poses = [(e["_wall"] - t0, e["p"], e.get("level") or 0) for e in events if e.get("ev") == "pose"]
    routes = [(e["_wall"] - t0, e.get("polyline") or []) for e in events if e.get("ev") == "route"]
    cues = [(e["_wall"] - t0, e["text"]) for e in events if e.get("ev") == "cue"]
    level = poses[0][2] if poses else 0
    lv = plan["levels"][level]
    # The view: the route and the walk with 3 m around them (at least 14 m across); the plan outside is cut off.
    pts = [p for _, p, _ in poses] + [q for _, r in routes for q in r] or [q for w in lv["walkable"] for q in w["outer"]]
    xs, zs = [q[0] for q in pts], [q[1] for q in pts]
    cx_, cz_ = (min(xs) + max(xs)) / 2, (min(zs) + max(zs)) / 2
    hx, hz = max(7.0, (max(xs) - min(xs)) / 2 + 3), max(7.0, (max(zs) - min(zs)) / 2 + 3)
    x0, x1, z0, z1 = cx_ - hx, cx_ + hx, cz_ - hz, cz_ + hz
    sc = min((MAP_W - 60) / (x1 - x0), (PHONE_H - 220) / (z1 - z0))
    ox, oy = (MAP_W - sc * (x1 - x0)) / 2, 150 + (PHONE_H - 220 - sc * (z1 - z0)) / 2

    def px(q):  # map [x, z] -> panel pixel; +z up (top view, as the viewer)
        return ox + (q[0] - x0) * sc, oy + (z1 - q[1]) * sc

    font, small, bold = ImageFont.truetype(FONT, 22), ImageFont.truetype(FONT, 17), ImageFont.truetype(FONT_BOLD, 26)
    base = Image.new("RGB", (MAP_W, PHONE_H), (15, 17, 21))
    layer = Image.new("RGBA", base.size, (0, 0, 0, 0))
    d = ImageDraw.Draw(layer)
    for w in lv["walkable"]:
        d.polygon([px(q) for q in w["outer"]], fill=(94, 201, 98, 38))
        for h in w["holes"]:
            d.polygon([px(q) for q in h], fill=(15, 17, 21, 255))
    base = Image.alpha_composite(base.convert("RGBA"), layer)
    d = ImageDraw.Draw(base)
    for wl in lv["walls"]:
        d.line([px(q) for q in wl["polyline"]], fill=(200, 205, 214), width=3)
    for r in lv["rooms"]:
        if r.get("center") and r.get("name"):
            d.text(px(r["center"]), r["name"], font=small, fill=(150, 156, 168), anchor="mm")
    d.text((24, 24), "Debug view (the blind user does not see this)", font=bold, fill=(231, 233, 238))
    d.text((24, 62), "Floor plan, planned route (magenta), walker position (cyan)", font=font, fill=(154, 161, 173))
    frames = work / "map_frames"
    shutil.rmtree(frames, ignore_errors=True)
    frames.mkdir()
    trail: list[tuple[float, float]] = []
    for k in range(int(t_end * fps) + 1):
        t = k / fps
        im = base.copy()
        d = ImageDraw.Draw(im)
        route = next((r for tr, r in reversed(routes) if tr <= t), None)
        if route and len(route) > 1:
            d.line([px(q) for q in route], fill=(255, 79, 216), width=7, joint="curve")
            gx, gy = px(route[-1])
            d.ellipse((gx - 11, gy - 11, gx + 11, gy + 11), fill=(255, 79, 216), outline=(0, 0, 0), width=2)
        p = pose_at(poses, t)
        if p is not None:
            trail.append(px(p))
        if len(trail) > 1:
            d.line(trail, fill=(76, 194, 255), width=3)
        if p is not None:
            cx, cy = px(p)
            prev = pose_at(poses, t - 0.6)
            if prev is not None and math.dist(prev, p) > 0.05:
                a = math.atan2(-(p[1] - prev[1]), p[0] - prev[0])
                tip = (cx + 26 * math.cos(a), cy + 26 * math.sin(a))
                d.line([(cx, cy), tip], fill=(76, 194, 255), width=5)
            d.ellipse((cx - 13, cy - 13, cx + 13, cy + 13), fill=(76, 194, 255), outline=(255, 255, 255), width=3)
        said = next((c for tc, c in reversed(cues) if tc <= t and t - tc < 6), None)
        if said:
            d.text((24, PHONE_H - 50), f"Last cue: {said}"[:80], font=small, fill=(231, 233, 238))
        im.convert("RGB").save(frames / f"{k:05d}.png")
    out = work / "map.mp4"
    run(["ffmpeg", "-y", "-framerate", str(fps), "-i", frames / "%05d.png", "-c:v", "libx264", "-pix_fmt", "yuv420p",
         "-r", str(fps), out])
    return out


def pose_at(poses: list, t: float):
    # The walker position at video time t, interpolated between the logged poses (None before the first one).
    if not poses or t < poses[0][0]:
        return None
    for (ta, pa, _), (tb, pb, _) in zip(poses, poses[1:]):
        if ta <= t <= tb:
            f = (t - ta) / max(tb - ta, 1e-6)
            return [pa[0] + f * (pb[0] - pa[0]), pa[1] + f * (pb[1] - pa[1])]
    return poses[-1][1]


def start_delay(video: Path, launch: float, events: list[dict]) -> float:
    r = subprocess.run(["ffmpeg", "-hide_banner", "-i", str(video), "-vf", "select='gt(scene,0.25)',showinfo", "-f",
                        "null", "-"], capture_output=True, text=True)
    scenes = [float(x) for x in re.findall(r"pts_time:([0-9.]+)", r.stderr)]
    delays = []
    for e in events:
        if e.get("ev") != "tap" or e.get("label") not in SCREEN_TAPS:
            continue
        rel = e["_wall"] - launch + TAP_TO_SCREEN_S
        near = [rel - v for v in scenes if -0.5 <= rel - v <= 2.0]
        if near:
            delays.append(min(near, key=abs))
    return float(np.clip(np.median(delays), 0.0, 2.0)) if delays else 0.5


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
PlayResX: 1620
PlayResY: 1990

[V4+ Styles]
Format: Name, Fontname, Fontsize, PrimaryColour, OutlineColour, BackColour, Bold, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV
Style: Cue,DejaVu Sans,32,&H00FFFFFF,&H00000000,&H00000000,1,1,0,0,2,30,30,40
Style: User,DejaVu Sans,32,&H0060E0FF,&H00000000,&H00000000,1,1,0,0,8,30,30,1720
Style: Tap,DejaVu Sans,30,&H0000C4FF,&H00000000,&H00000000,1,1,0,0,8,30,30,1780
Style: Title,DejaVu Sans,30,&H00FFFFFF,&H00000000,&H00000000,1,1,0,0,8,20,20,26

[Events]
Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text
"""
    lines = [f"Dialogue: 0,{ts(0)},{ts(9999)},Title,,0,0,0,,{title}"]
    for a, b, text in subs:
        style = "User" if text.startswith("User") else "Tap" if text.startswith("Tap") else "Cue"
        lines.append(f"Dialogue: 0,{ts(a)},{ts(b)},{style},,0,0,0,,{text}")
    return head + "\n".join(lines) + "\n"


def run(cmd) -> None:
    subprocess.run([str(c) for c in cmd], check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


if __name__ == "__main__":
    main()
