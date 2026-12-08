from __future__ import annotations

from dataclasses import dataclass
from typing import Iterable, Optional, Sequence
from uuid import UUID


@dataclass(frozen=True)
class Job:
    id: UUID
    status: str
    progress_current: Optional[int] = None
    progress_total: Optional[int] = None


# Why a queued reconstruction waits, for the app: queue_position (1 = the next job of the one queue, oldest first, as
# the lease request takes them) and waiting_for. queued holds every queued job in creation order; running holds the
# jobs that a worker builds now.
def queue_info(job: Job, queued: Sequence[Job], running: Iterable[Job]) -> dict[str, object]:
    if job.status != "queued":
        return {}
    ids = [q.id for q in queued]
    ahead = ids.index(job.id) if job.id in ids else len(ids)
    busy = list(running)
    if busy:
        why = "waiting for a free build worker: they build " + ", ".join(label(r) for r in busy)
    elif ahead:
        why = "waiting for a free build worker"
    else:
        why = "next in the queue; waiting for a build worker to take it"
    if ahead:
        why += f"; {ahead} job{'s' if ahead != 1 else ''} ahead"
    return {"queue_position": ahead + 1, "waiting_for": why}


# Other jobs can belong to other tenants: the label has no name, only the build's step and progress.
def label(job: Job) -> str:
    step = job.status.replace("_", " ")
    if job.progress_current is not None and job.progress_total:
        step += f" {job.progress_current}/{job.progress_total}"
    return f"another build ({step})"
