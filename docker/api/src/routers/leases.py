from __future__ import annotations

import asyncio
import os
from datetime import timedelta
from typing import Any, Optional
from uuid import UUID

from core.reconstruction_manifest import MANIFEST_VERSION, Manifest
from core.reconstruction_metrics import ReconstructionMetrics
from core.reconstruction_options import ReconstructionOptions
from datamodels.public_tables import Reconstruction, ReconstructionStatus
from litestar import Request, Router, post, put
from litestar.di import Provide
from litestar.exceptions import NotFoundException
from pydantic import BaseModel
from sqlalchemy import select, update
from sqlalchemy.ext.asyncio import AsyncSession
from sqlalchemy.sql import func

from .. import lease_lanes
from ..database import get_worker_session
from ..storage import get_storage

CAPTURES_BUCKET = "dev-captures"
OPEN_ACTIVE = tuple(
    s
    for s in ReconstructionStatus
    if s
    not in (
        ReconstructionStatus.QUEUED,
        ReconstructionStatus.SUCCEEDED,
        ReconstructionStatus.FAILED,
        ReconstructionStatus.CANCELLED,
    )
)
_capture_sizes: dict[UUID, int] = {}

# Local addition: LEASE_TIMEOUT_MINUTES shortens the reaper for preemptible (rented) workers, which send a
# progress heartbeat every minute; a worker that stops heartbeating is treated as gone after this long.
LEASE_TIMEOUT = timedelta(minutes=int(os.environ.get("LEASE_TIMEOUT_MINUTES", "30")))
# Local addition: LEASE_REQUEUE=1 puts a timed-out job back on the queue (a preempted worker's job is retried by the
# next worker) instead of failing it, for jobs younger than LEASE_REQUEUE_MAX_AGE_HOURS; older ones still fail, so a
# job that keeps killing its workers cannot loop forever.
LEASE_REQUEUE = os.environ.get("LEASE_REQUEUE") == "1"
LEASE_REQUEUE_MAX_AGE = timedelta(hours=float(os.environ.get("LEASE_REQUEUE_MAX_AGE_HOURS", "24")))


class LeaseResponse(BaseModel):
    reconstruction_id: UUID
    capture_session_id: UUID
    options: ReconstructionOptions


class ProgressUpdate(BaseModel):
    status: ReconstructionStatus
    progress_current: Optional[int] = None
    progress_total: Optional[int] = None
    progress_attempt: Optional[int] = None
    error: Optional[str] = None


@post("/request")
async def request_lease(session: AsyncSession, request: Request[Any, Any, Any]) -> LeaseResponse:
    # Reap stale leases — a worker crash skips complete_lease and would otherwise stall the queue.
    # A lease is "stale" when it has been off the queued list for longer than LEASE_TIMEOUT
    # without any updated_at refresh (every progress write touches updated_at via the trigger).
    # The reap runs in its own transaction on the same engine: when no job is queued this request ends in
    # NotFoundException, which rolls the request's session back and would undo the reap, leaving a dead worker's
    # job "in progress" indefinitely.
    async with AsyncSession(session.bind) as reaper, reaper.begin():
        await _reap_stale_leases(reaper)

    lane = lease_lanes.lane_of(request.headers.get(lease_lanes.LANE_HEADER))
    if lane == lease_lanes.SMALL:
        lease_lanes.STATE.saw_small()
    queued, _ = await open_jobs(session)
    job = lease_lanes.pick(queued, lane, lease_lanes.STATE.small_active())
    if job is None:
        raise NotFoundException("No pending jobs")

    # Lock the chosen row; another worker that took it in the meantime makes this poll find nothing (it polls again).
    result = await session.execute(
        select(Reconstruction)
        .where(Reconstruction.id == job.id, Reconstruction.status == ReconstructionStatus.QUEUED)
        .with_for_update(skip_locked=True)
    )
    row = result.scalar_one_or_none()

    if not row:
        raise NotFoundException("No pending jobs")

    # Flip out of QUEUED so subsequent request_lease polls skip this row. The reconstructor's
    # first action is to download model inputs, so DOWNLOADING is the honest first phase.
    row.status = ReconstructionStatus.DOWNLOADING

    await session.flush()
    await session.commit()

    manifest = Manifest.model_validate(row.manifest)
    return LeaseResponse(
        reconstruction_id=row.id,
        capture_session_id=row.capture_session_id,
        options=manifest.options,
    )


async def open_jobs(session: AsyncSession) -> tuple[list[lease_lanes.Job], list[lease_lanes.Job]]:
    result = await session.execute(
        select(Reconstruction)
        .where(Reconstruction.status.in_((ReconstructionStatus.QUEUED, *OPEN_ACTIVE)))
        .order_by(Reconstruction.created_at)
    )
    rows = list(result.scalars().all())
    sizes = await asyncio.gather(*(capture_size(r.capture_session_id) for r in rows))
    jobs = [
        lease_lanes.Job(
            id=r.id,
            capture_session_id=r.capture_session_id,
            status=r.status.value,
            size=size,
            progress_current=r.progress_current,
            progress_total=r.progress_total,
        )
        for r, size in zip(rows, sizes)
    ]
    return [j for j in jobs if j.status == "queued"], [j for j in jobs if j.status != "queued"]


# A capture tar never changes after its upload, so its size is cached once known.
async def capture_size(capture_session_id: UUID) -> int | None:
    if capture_session_id in _capture_sizes:
        return _capture_sizes[capture_session_id]
    size = await asyncio.to_thread(get_storage().object_size, CAPTURES_BUCKET, f"{capture_session_id}.tar")
    if size is not None:
        _capture_sizes[capture_session_id] = size
    return size


async def _reap_stale_leases(session: AsyncSession) -> None:
    stale = (
        ~Reconstruction.status.in_((
            ReconstructionStatus.SUCCEEDED,
            ReconstructionStatus.FAILED,
            ReconstructionStatus.CANCELLED,
            ReconstructionStatus.QUEUED,
        )),
        Reconstruction.updated_at < func.now() - LEASE_TIMEOUT,
    )
    if LEASE_REQUEUE:
        await session.execute(
            update(Reconstruction)
            .where(*stale, Reconstruction.created_at >= func.now() - LEASE_REQUEUE_MAX_AGE)
            .values(
                status=ReconstructionStatus.QUEUED,
                progress_current=None,
                progress_total=None,
                progress_attempt=None,
                error="Lease timed out; re-queued",
            )
        )
    await session.execute(
        update(Reconstruction).where(*stale).values(status=ReconstructionStatus.FAILED, error="Lease timed out")
    )


@put("/{id:uuid}/progress")
async def update_progress(session: AsyncSession, id: UUID, data: ProgressUpdate) -> None:
    row = await session.get(Reconstruction, id)

    if not row:
        raise NotFoundException("Reconstruction not found")

    row.status = data.status
    row.progress_current = data.progress_current
    row.progress_total = data.progress_total
    row.progress_attempt = data.progress_attempt
    row.error = data.error
    # A progress call is the lease heartbeat. An unchanged update (a rented worker still downloading reports the same
    # phase every minute) would otherwise write nothing, leave updated_at alone, and the job would be re-leased to
    # another worker while the first still runs it.
    row.updated_at = func.now()

    await session.flush()
    await session.commit()


@put("/{id:uuid}/succeed")
async def succeed_lease(session: AsyncSession, id: UUID, data: ReconstructionMetrics) -> None:
    row = await _finalize_lease(session, id, ReconstructionStatus.SUCCEEDED)
    row.error = None

    existing = Manifest.model_validate(row.manifest)
    merged = Manifest(options=existing.options, metrics=data)
    row.manifest = merged.model_dump(mode="json")
    row.manifest_version = MANIFEST_VERSION

    await session.flush()
    await session.commit()


@put("/{id:uuid}/fail")
async def fail_lease(session: AsyncSession, id: UUID, data: str) -> None:
    row = await _finalize_lease(session, id, ReconstructionStatus.FAILED)
    row.error = data

    await session.flush()
    await session.commit()


async def _finalize_lease(session: AsyncSession, id: UUID, status: ReconstructionStatus) -> Reconstruction:
    row = await session.get(Reconstruction, id)

    if not row:
        raise NotFoundException("Reconstruction not found")

    row.status = status
    # Clear progress fields on terminal transition so callers don't see stale phase numbers.
    row.progress_current = None
    row.progress_total = None
    row.progress_attempt = None

    return row


router = Router(
    path="/internal/leases",
    tags=["Leases", "Internal"],
    dependencies={"session": Provide(get_worker_session)},
    route_handlers=[request_lease, update_progress, succeed_lease, fail_lease],
)
