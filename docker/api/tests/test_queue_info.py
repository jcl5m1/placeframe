from uuid import uuid4

from src.queue_info import Job, queue_info


def job(status: str = "queued", current: int | None = None, total: int | None = None) -> Job:
    return Job(id=uuid4(), status=status, progress_current=current, progress_total=total)


def test_a_queued_job_behind_a_running_build():
    d10 = job("reconstructing", 722, 16422)
    phone = job()
    assert queue_info(phone, [phone], [d10]) == {
        "queue_position": 1,
        "waiting_for": "waiting for a free build worker: they build another build (reconstructing 722/16422)",
    }


def test_position_counts_every_older_queued_job():
    a, b, me, later = job(), job(), job(), job()
    info = queue_info(me, [a, b, me, later], [job("matching_features", 10, 20)])
    assert info["queue_position"] == 3
    assert info["waiting_for"] == (
        "waiting for a free build worker: they build another build (matching features 10/20); 2 jobs ahead"
    )


def test_one_job_ahead_and_no_running_build():
    a, me = job(), job()
    assert queue_info(me, [a, me], []) == {
        "queue_position": 2,
        "waiting_for": "waiting for a free build worker; 1 job ahead",
    }


def test_the_next_job_with_no_running_build():
    me = job()
    assert queue_info(me, [me], []) == {
        "queue_position": 1,
        "waiting_for": "next in the queue; waiting for a build worker to take it",
    }


def test_a_job_that_is_not_queued_has_no_queue_info():
    running = job("reconstructing")
    assert queue_info(running, [], [running]) == {}
