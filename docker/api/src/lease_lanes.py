from __future__ import annotations

import os
import time
from dataclasses import dataclass
from typing import Callable, Iterable, Optional, Sequence
from uuid import UUID

# Lease lanes: small captures never wait behind a big build. A reconstructor that sends "X-Placeframe-Lane: small"
# is a small-job worker and leases only reconstructions whose capture tar is at most SMALL_LANE_MAX_CAPTURE_MB
# (default 120 MB, about 2000 phone frames at about 58 KB each; a 6-camera rig capture is about 130 KB per image, so a
# big rig build never fits). The measure is the tar's byte size (one HEAD request, cached per capture) because the API
# keeps no frame count and counting a tar's images reads the whole tar.
# While a small-job worker polled in the last SMALL_LANE_ACTIVE_S seconds, the other workers leave small jobs to it;
# with no small-job worker present every worker takes every job, so a small job cannot starve.
LANE_HEADER = "x-placeframe-lane"
SMALL = "small"
SMALL_MAX_BYTES = int(float(os.environ.get("SMALL_LANE_MAX_CAPTURE_MB", "120")) * 1_000_000)
SMALL_LANE_ACTIVE_S = float(os.environ.get("SMALL_LANE_ACTIVE_S", "300"))


@dataclass(frozen=True)
class Job:
    id: UUID
    capture_session_id: UUID
    status: str
    size: Optional[int] = None
    progress_current: Optional[int] = None
    progress_total: Optional[int] = None


class LaneState:
    def __init__(self, clock: Callable[[], float] = time.monotonic) -> None:
        self.clock = clock
        self.small_seen: Optional[float] = None

    def saw_small(self) -> None:
        self.small_seen = self.clock()

    def small_active(self, window: float = SMALL_LANE_ACTIVE_S) -> bool:
        return self.small_seen is not None and self.clock() - self.small_seen <= window


STATE = LaneState()


def lane_of(header: Optional[str]) -> Optional[str]:
    return SMALL if (header or "").strip().lower() == SMALL else None


def pick(queued: Sequence[Job], lane: Optional[str], small_active: bool, limit: int = SMALL_MAX_BYTES) -> Optional[Job]:
    return next((job for job in queued if eligible(job, lane, small_active, limit)), None)


def queue_info(
    job: Job, queued: Sequence[Job], running: Iterable[Job], small_active: bool, limit: int = SMALL_MAX_BYTES
) -> dict[str, object]:
    if job.status != "queued":
        return {}
    small_lane = is_small(job.size, limit) and small_active

    def same_lane(other: Job) -> bool:
        return not small_active or is_small(other.size, limit) == small_lane

    ids = [q.id for q in queued]
    mine = ids.index(job.id) if job.id in ids else len(ids)
    ahead = [q for q in queued[:mine] if same_lane(q)]
    busy = [r for r in running if same_lane(r)]
    worker = "the small-job worker" if small_lane else "the reconstruction worker"
    if busy:
        why = f"waiting for {worker}: it builds " + ", ".join(label(r) for r in busy)
    elif ahead:
        why = f"waiting for {worker}"
    else:
        why = f"next for {worker}; waiting for it to take the job"
    if ahead:
        why += f"; {len(ahead)} job{'s' if len(ahead) != 1 else ''} ahead"
    return {"queue_position": len(ahead) + 1, "waiting_for": why}


def eligible(job: Job, lane: Optional[str], small_active: bool, limit: int = SMALL_MAX_BYTES) -> bool:
    small = is_small(job.size, limit)
    if lane == SMALL:
        return small
    return not (small and small_active)


# An unknown size is not small: a 4 GiB small-job worker must not get a capture it cannot build.
def is_small(size: Optional[int], limit: int = SMALL_MAX_BYTES) -> bool:
    return size is not None and size <= limit


# Other jobs can belong to other tenants: the label has no name, only the build's step and progress.
def label(job: Job) -> str:
    step = job.status.replace("_", " ")
    if job.progress_current is not None and job.progress_total:
        step += f" {job.progress_current}/{job.progress_total}"
    return f"another build ({step})"
