#!/usr/bin/env python3
"""Fail when a deploy job bypasses the INFRA_DEPLOY_ENABLED kill switch.

Every workflow job that invokes scripts/deploy-broker.sh must carry the repository-level switch in
its job-level `if:`. The read-only nightly audit is intentionally exempt: it uses the VPS key but
never the deploy broker. The check is dependency-free and runs in CI and `make guards`.
"""

from __future__ import annotations

import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
JOBS_PATTERN = re.compile(r"^jobs:\s*(?:#.*)?$")
JOB_PATTERN = re.compile(r"^(\s+)([A-Za-z0-9_-]+):\s*(?:#.*)?$")
IF_PATTERN = re.compile(r"^(\s+)if:\s*(.*)$")
SWITCH_PATTERN = re.compile(r"vars\.INFRA_DEPLOY_ENABLED\s*==\s*'true'")
BROKER = "deploy-broker.sh"


def check_file(path: Path, root: Path) -> list[str]:
    failures: list[str] = []
    lines = path.read_text(encoding="utf-8").splitlines()
    in_jobs = False
    job_indent: int | None = None
    job_name: str | None = None
    job_line = 0
    job_child_indent: int | None = None
    job_lines: list[str] = []

    def check_job() -> None:
        if job_name is None:
            return
        if not any(BROKER in line for line in job_lines):
            return
        condition = None
        for line in job_lines:
            if not line.strip() or line.lstrip().startswith("#"):
                continue
            indent = len(line) - len(line.lstrip())
            if indent != job_child_indent:
                continue
            match = IF_PATTERN.match(line)
            if match:
                condition = match.group(2)
                break
        if condition is None or not SWITCH_PATTERN.search(condition):
            failures.append(
                f"{path.relative_to(root)}:{job_line}: deploy job '{job_name}' does not gate on "
                "vars.INFRA_DEPLOY_ENABLED == 'true'"
            )

    for index, line in enumerate(lines, start=1):
        if not in_jobs:
            if JOBS_PATTERN.match(line):
                in_jobs = True
            elif line.startswith("jobs:"):
                # A flow-style jobs block cannot be checked line by line. Fail closed instead of
                # silently skipping every job in the file.
                failures.append(
                    f"{path.relative_to(root)}:{index}: unsupported jobs layout (use a block mapping)"
                )
            continue
        stripped = line.strip()
        if not stripped:
            if job_name is not None:
                job_lines.append(line)
            continue
        if stripped.startswith("#"):
            # Comments are legal at any indent, including column 0 between jobs.
            if job_name is not None:
                job_lines.append(line)
            continue
        indent = len(line) - len(line.lstrip())
        if indent == 0:
            check_job()
            in_jobs = False
            job_name = None
            continue
        if job_indent is None:
            job_indent = indent
        job_match = JOB_PATTERN.match(line)
        if job_match and indent == job_indent:
            check_job()
            job_name = job_match.group(2)
            job_line = index
            job_child_indent = None
            job_lines = []
            continue
        if job_name is not None:
            job_lines.append(line)
            if job_child_indent is None:
                job_child_indent = indent

    check_job()
    return failures


def main() -> int:
    root = Path(sys.argv[1]).resolve() if len(sys.argv) > 1 else ROOT
    workflows = root / ".github" / "workflows"
    if not workflows.is_dir():
        print(f"::error::No workflow directory at {workflows}")
        return 1

    failures: list[str] = []
    for pattern in ("*.yml", "*.yaml"):
        for path in sorted(workflows.glob(pattern)):
            failures.extend(check_file(path, root))

    if failures:
        for failure in failures:
            print(f"::error::{failure}")
        return 1

    print("Every deploy-broker job is gated on INFRA_DEPLOY_ENABLED.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
