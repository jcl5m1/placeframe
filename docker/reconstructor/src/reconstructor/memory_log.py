from __future__ import annotations

import ctypes
import ctypes.util
import gc
import json
import os
import re
import subprocess
import tempfile
import sys
import time
from pathlib import Path
from typing import Any

# Memory of a build at each stage (task #291), for the RAM model (placeframe-insta360/reconstruct_ram.py), the job
# census and the dashboard. At the end of each stage the build prints one line:
#   [memory] {"stage": "matching", "seconds": 812.3, "rss_gib": 9.1, "peak_rss_gib": 10.2, "gpu_gib": 3.1,
#             "peak_gpu_gib": 3.8, "gpu_device_gib": 6.0, "hwm_gib": 12.5, "threads": 41}
# rss_gib: resident memory at the end of the stage; peak_rss_gib, peak_gpu_gib: the highest sample in the stage
# (every 0.5 s for RAM, every 2 s for GPU memory); gpu_gib: this process's GPU memory (nvidia-smi), gpu_device_gib:
# all processes on the GPU; hwm_gib: the process peak so far (VmHWM). With RECONSTRUCTOR_STAGE_LOG=<file>, each line
# is also appended to that file as JSON.
#
# Task #484: each line also has the glibc heap numbers of mallinfo2() at the end of the stage: heap_arena_gib (bytes
# that malloc holds from the system outside mmap: the main heap and the other arenas' heaps), heap_used_gib (bytes in
# use: small blocks + mmap blocks), heap_free_gib (free bytes that malloc keeps; malloc_trim can give back the free
# pages of it), heap_mmap_gib (blocks of their own mmap) and arenas (the arena count). The keys are absent if the
# process does not use glibc's malloc (for example jemalloc by LD_PRELOAD).
#
# release_memory() (task #484) runs gc.collect() and malloc_trim(0) at a stage border: after the matching and just
# before the mapper. The build has then deleted the descriptors and the matches, but glibc keeps their pages as free
# heap. RECONSTRUCTOR_MALLOC_TRIM=0 turns it off.
#
# A separate sampler process takes the samples: long COLMAP steps (bundle adjustment) hold the GIL, so a thread of
# this process would miss their peaks.
TAG = "[memory]"
SAMPLE_S = 0.5
GPU_EVERY = 4  # RAM samples per GPU sample (nvidia-smi takes about 50 ms)
GIB = 2**30


def _status() -> dict[str, str]:
    return dict(line.split(":", 1) for line in Path("/proc/self/status").read_text().splitlines() if ":" in line)


def _kib(value: str) -> float:
    return float(value.split()[0]) * 1024


class _Mallinfo2(ctypes.Structure):
    _fields_ = [(name, ctypes.c_size_t) for name in (
        "arena", "ordblks", "smblks", "hblks", "hblkhd", "usmblks", "fsmblks", "uordblks", "fordblks", "keepcost",
    )]


def _libc() -> ctypes.CDLL | None:
    try:
        libc = ctypes.CDLL(ctypes.util.find_library("c") or "libc.so.6")
        libc.mallinfo2.restype = _Mallinfo2
        libc.malloc_trim.argtypes = [ctypes.c_size_t]
        libc.malloc_trim.restype = ctypes.c_int
        libc.malloc_info.argtypes = [ctypes.c_int, ctypes.c_void_p]
        libc.fopen.argtypes = [ctypes.c_char_p, ctypes.c_char_p]
        libc.fopen.restype = ctypes.c_void_p
        libc.fclose.argtypes = [ctypes.c_void_p]
        return libc
    except (OSError, AttributeError):  # not glibc (musl) or glibc older than 2.33
        return None


_LIBC = _libc()


def glibc_malloc_used() -> bool:
    """False when another allocator replaces glibc's malloc (jemalloc by LD_PRELOAD): its numbers are then empty."""
    return _LIBC is not None and "malloc" not in os.environ.get("LD_PRELOAD", "")


def _arena_count() -> int:
    """Arenas of glibc's malloc: the <heap nr=...> elements of malloc_info()."""
    if _LIBC is None:
        return 0
    with tempfile.NamedTemporaryFile(prefix="malloc_info_") as tmp:
        stream = _LIBC.fopen(tmp.name.encode(), b"w")
        if not stream:
            return 0
        _LIBC.malloc_info(0, stream)
        _LIBC.fclose(stream)
        return len(re.findall(r"<heap nr=", Path(tmp.name).read_text()))


def heap_stats() -> dict[str, Any]:
    """glibc heap numbers (GiB) for a [memory] line; empty if glibc's malloc is not used."""
    if not glibc_malloc_used():
        return {}
    try:
        info = _LIBC.mallinfo2()
        return {
            "heap_arena_gib": round(info.arena / GIB, 2),
            "heap_used_gib": round((info.uordblks + info.hblkhd) / GIB, 2),
            "heap_free_gib": round(info.fordblks / GIB, 2),
            "heap_mmap_gib": round(info.hblkhd / GIB, 2),
            "arenas": _arena_count(),
        }
    except Exception:  # noqa: BLE001 - memory logging must never stop a build
        return {}


def malloc_trim_enabled() -> bool:
    return os.environ.get("RECONSTRUCTOR_MALLOC_TRIM", "1") != "0"


def release_memory(where: str) -> dict[str, Any] | None:
    """gc.collect() and malloc_trim(0): give the free heap pages back to the system. One [memory] trim line."""
    if not malloc_trim_enabled() or not glibc_malloc_used():
        return None
    t0 = time.time()
    before = _kib(_status().get("VmRSS", "0 kB"))
    try:
        gc.collect()
        _LIBC.malloc_trim(0)
    except Exception as e:  # noqa: BLE001
        print(f"{TAG} trim {where}: {e}")
        return None
    after = _kib(_status().get("VmRSS", "0 kB"))
    row = {"trim": where, "seconds": round(time.time() - t0, 1), "rss_before_gib": round(before / GIB, 2),
           "rss_after_gib": round(after / GIB, 2)} | heap_stats()
    print(f"{TAG} {json.dumps(row)}", flush=True)
    return row


class StageMemory:
    def __init__(self, samples: Path | None = None) -> None:
        self.samples = samples or Path(f"/tmp/reconstruction_memory_{os.getpid()}.txt")
        self.samples.unlink(missing_ok=True)
        self.stage: str | None = None
        self.t0 = time.time()
        self.rows: list[dict[str, Any]] = []
        self.sampler: subprocess.Popen[bytes] | None = None
        try:
            self.sampler = subprocess.Popen(
                [sys.executable, "-I", __file__, str(os.getpid()), str(self.samples)],
                stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
            )
        except Exception as e:  # noqa: BLE001 - memory logging must never stop a build
            print(f"{TAG} no sampler: {e}")

    def mark(self, stage: str) -> None:
        """End the current stage (one log line) and start `stage`."""
        now = time.time()
        if self.stage is not None:
            row = self._row(self.stage, self.t0, now)
            self.rows.append(row)
            print(f"{TAG} {json.dumps(row)}", flush=True)
            stage_log = os.environ.get("RECONSTRUCTOR_STAGE_LOG")
            if stage_log:
                try:
                    with open(stage_log, "a") as f:
                        f.write(json.dumps(row) + "\n")
                except OSError as e:
                    print(f"{TAG} {stage_log}: {e}")
        self.stage, self.t0 = stage, now

    def close(self) -> None:
        self.mark("done")
        if self.sampler is not None:
            self.sampler.terminate()
            try:
                self.sampler.wait(timeout=5)
            except subprocess.TimeoutExpired:
                self.sampler.kill()
        if self.rows:
            print(f"{TAG} summary: " + ", ".join(
                f"{r['stage']} {r['peak_rss_gib']:.1f}/{r['peak_gpu_gib']:.1f}" for r in self.rows
            ) + " (peak RSS / peak GPU GiB)", flush=True)
        self.samples.unlink(missing_ok=True)

    def _row(self, stage: str, t0: float, t1: float) -> dict[str, Any]:
        status = _status()
        rss = _kib(status.get("VmRSS", "0 kB"))
        peak_rss, peak_gpu, gpu, device = rss, 0.0, 0.0, 0.0
        try:
            for line in self.samples.read_text().splitlines():
                t, r, g, d = (float(x) for x in line.split())
                if t0 <= t <= t1:
                    peak_rss, peak_gpu = max(peak_rss, r), max(peak_gpu, g)
                if t <= t1 and g >= 0:
                    gpu, device = g, d
        except (OSError, ValueError):
            pass
        peak_gpu = max(peak_gpu, gpu)  # a stage shorter than the GPU sample interval: the last reading
        return {
            "stage": stage,
            "seconds": round(t1 - t0, 1),
            "rss_gib": round(rss / GIB, 2),
            "peak_rss_gib": round(peak_rss / GIB, 2),
            "gpu_gib": round(gpu / GIB, 2),
            "peak_gpu_gib": round(peak_gpu / GIB, 2),
            "gpu_device_gib": round(device / GIB, 2),
            "hwm_gib": round(_kib(status.get("VmHWM", "0 kB")) / GIB, 2),
            "threads": int(status.get("Threads", "0").strip() or 0),
        } | heap_stats()


def _gpu(pid: int) -> tuple[float, float]:
    """(this process's GPU memory, all processes'), bytes; nvidia-smi gives MiB. (-1, -1): no reading."""
    try:
        apps = subprocess.run(
            ["nvidia-smi", "--query-compute-apps=pid,used_memory", "--format=csv,noheader,nounits"],
            capture_output=True, text=True, timeout=10,
        ).stdout
        total = subprocess.run(
            ["nvidia-smi", "--query-gpu=memory.used", "--format=csv,noheader,nounits"],
            capture_output=True, text=True, timeout=10,
        ).stdout.split()
        own = sum(float(used) for p, used in (line.split(",") for line in apps.splitlines() if "," in line)
                  if p.strip() == str(pid))
        return own * 2**20, (float(total[0]) if total else 0.0) * 2**20
    except Exception:  # noqa: BLE001
        return -1.0, -1.0


def _sample(pid: int, out: Path) -> None:
    page = os.sysconf("SC_PAGE_SIZE")
    gpu, device, n = -1.0, -1.0, 0
    with out.open("a") as f:
        while True:
            try:
                rss = int(Path(f"/proc/{pid}/statm").read_text().split()[1]) * page
            except (OSError, IndexError, ValueError):
                return  # the build process ended
            if n % GPU_EVERY == 0:
                gpu, device = _gpu(pid)
            f.write(f"{time.time():.2f} {rss} {gpu:.0f} {device:.0f}\n")
            f.flush()
            n += 1
            time.sleep(SAMPLE_S)


if __name__ == "__main__":
    _sample(int(sys.argv[1]), Path(sys.argv[2]))
