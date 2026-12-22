"""Jobs the API runs every day at a set time (Berlin). To add one, add it to JOBS: main.py stays as
it is, its lifespan calls start() when the API starts and stop() when it stops.

Every API worker runs the same jobs; a PostgreSQL lock per job lets only one worker run each one.
A job is SQL run on its own connection outside a transaction, so a procedure can commit as it goes.
Each job has its own time limit (timeout): the pool's COMMAND_TIMEOUT, meant for requests, does not apply.
"""
import asyncio
import logging
import zlib
from dataclasses import dataclass
from datetime import datetime, time, timedelta
from zoneinfo import ZoneInfo

import db
import privacy_job
from config import settings

TZ = ZoneInfo("Europe/Berlin")
_log = logging.getLogger("uvicorn.error")


@dataclass(frozen=True)
class Job:
    name: str           # unique; also in the logs
    at: time            # every day at this time, Berlin
    sql: str | None     # None for the restricted account worker
    timeout: float = 3600   # seconds it may take before it is cancelled


JOBS = [
    *([Job("account_privacy", time(0, 30), None)] if settings.PRIVACY_DATABASE_URL.get_secret_value() else []),
    # The system key (the live group key of the app group, CREATE_SYSTEM_KEY) also in the groups
    # created since yesterday
    Job("system_key_groups", time(0, 45),
        "SELECT iam.spread_api_key(k.id, iam.system_group_id())"
        " FROM iam.api_keys k JOIN iam.api_key_groups g ON g.api_key_id = k.id AND g.group_id = iam.system_group_id()"
        " WHERE k.individual_id IS NULL AND k.revoked_at IS NULL AND (k.expires_at IS NULL OR k.expires_at > now())"),
]

_tasks: list[asyncio.Task] = []


def start() -> None:
    """Start every job's daily loop in the background. Called by main.py's lifespan after db.connect()."""
    _tasks.extend(asyncio.create_task(_every_day(job), name=job.name) for job in JOBS)


def stop() -> None:
    """Stop the loops. Called by main.py's lifespan when the API stops."""
    for task in _tasks:
        task.cancel()
    _tasks.clear()


async def _every_day(job: Job) -> None:
    lock_id = zlib.crc32(job.name.encode())      # the same number in every worker
    while True:
        now = datetime.now(TZ)
        next_run = datetime.combine(now.date(), job.at, TZ)
        if next_run <= now:
            next_run += timedelta(days=1)
        _log.info("Job %s: next run %s", job.name, next_run.isoformat(timespec="minutes"))
        # Seconds between the timestamps: also right on the nights the clocks change
        await asyncio.sleep(next_run.timestamp() - now.timestamp())
        await _run(job, lock_id)
        # A minute's pause, so the loop never sees the same run time ahead again (the sleep's clock and
        # the wall clock may differ by a few milliseconds) and a second worker can't start it right after
        await asyncio.sleep(60)


async def _run(job: Job, lock_id: int) -> None:
    """Run the job, unless another worker is running it already."""
    try:
        async with db.get_pool().acquire() as conn:
            if not await conn.fetchval("SELECT pg_try_advisory_lock($1)", lock_id):
                return
            try:
                if job.sql is None:
                    await asyncio.wait_for(privacy_job.maintenance(), job.timeout)
                else:
                    await conn.execute(job.sql, timeout=job.timeout)
                _log.info("Job %s done", job.name)
            finally:
                await conn.execute("SELECT pg_advisory_unlock($1)", lock_id)
    except Exception:
        _log.exception("Job %s failed", job.name)
