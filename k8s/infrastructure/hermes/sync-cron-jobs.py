#!/usr/bin/env python3
"""Merge the repo-authored Hermes cron jobs into the live cron store.

Runs in the bootstrap initContainer. Uses Hermes' shipped-job import so
scheduler-owned fields (next_run_at, run counters, last status) survive an
authored update; newly installed jobs are resumed so they start on schedule.
The repository is the source of truth for authored fields: an interactive edit
inside the pod is overwritten on the next pod start.
"""

from __future__ import annotations

import importlib
import json
import sys
from pathlib import Path

PAUSED_REASON = "Imported from the k3s-homelab repository"


def read_text(path: Path) -> str:
    try:
        return path.read_text(encoding="utf-8")
    except OSError as exc:
        raise SystemExit(f"{path}: {exc}") from exc


def load_shipped(path: Path) -> dict:
    try:
        payload = json.loads(read_text(path))
    except ValueError as exc:
        raise SystemExit(f"{path}: invalid JSON ({exc})") from exc
    if not isinstance(payload, dict) or not payload:
        raise SystemExit(f"{path}: expected a non-empty object keyed by job id")
    for job in payload.values():
        if not isinstance(job, dict):
            raise SystemExit(f"{path}: every job definition must be an object")
        prompt_file = job.pop("prompt_file", None)
        if prompt_file:
            job["prompt"] = read_text(path.parent / prompt_file)
    return payload


def main() -> None:
    if len(sys.argv) != 2:
        raise SystemExit(f"usage: {sys.argv[0]} <job-definitions.json>")
    # Hermes lives in the image's /opt/hermes, not in the repo tree; importing
    # lazily keeps this bootstrap-only script from depending on its installation
    # path at import time.
    job_definition = importlib.import_module("cron.job_definition")
    jobs = importlib.import_module("cron.jobs")
    path = Path(sys.argv[1])
    shipped = load_shipped(path)
    existing = {job.get("id") for job in jobs.load_jobs()}
    job_definition.import_job_definitions(shipped, paused_reason=PAUSED_REASON)
    installed = []
    for job_id in shipped:
        if job_id in existing:
            continue
        job = jobs.resume_job(job_id)
        if job is not None:
            installed.append(f"{job_id} (next run {job.get('next_run_at')})")
    if installed:
        print(f"[hermes-cron] installed: {', '.join(installed)}")
    print(f"[hermes-cron] synced {len(shipped)} repo-authored job(s)")


if __name__ == "__main__":
    main()
