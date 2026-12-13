#!/usr/bin/env python3
"""Fail when a deploy job bypasses the INFRA_DEPLOY_ENABLED kill switch.

Every workflow job that invokes scripts/deploy-broker.sh, or that sends a structured
`deploy <sha> <environment> stack|service` command to the restricted SSH dispatcher, must carry the
repository-level switch in its job-level `if:`. The read-only nightly audit is intentionally exempt:
it uses the VPS key but never the deploy dispatcher. Job headers and gate expressions the checker
cannot inspect fail closed, so a quoted key, an anchor or an OR gate can never hide an ungated job.
Supported headers are plain or quoted job ids with an optional anchor; supported gates are a
`${{ }}`-wrapped or plain conjunction of `&&` terms in the job-level `if:`. A trailing YAML comment
on `if:` or a quoted `if:` scalar is reported as an unsupported form instead of being guessed. The
check is dependency-free and runs in CI and `make guards`.
"""

from __future__ import annotations

import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
JOBS_PATTERN = re.compile(r"^jobs:\s*(?:#.*)?$")
# A job id may be quoted and its mapping may carry an anchor. Every other header form is rejected
# instead of silently hiding the job from the checker.
JOB_PATTERN = re.compile(
    r"^(\s+)([\"']?)([A-Za-z0-9_-]+)\2:\s*(?:&[A-Za-z0-9_-]+\s*)?(?:#.*)?$"
)
IF_PATTERN = re.compile(r"^(\s+)if:\s*(.*)$")
SWITCH_PATTERN = re.compile(r"^vars\.INFRA_DEPLOY_ENABLED\s*==\s*'true'$")
BROKER = "deploy-broker.sh"
STRUCTURED_DEPLOY = re.compile(
    r"^(?:remote-command:\s*)?(?:>-\s*)?deploy\s+.*\s+"
    r"(?:production|preproduction|\$\{\{[^}]*\}\})\s+(?:stack|service)(?:\s|$)"
)


def split_condition(expression: str) -> list[str] | None:
    """Split a job condition into its top-level `&&` terms.

    Returns None when the expression cannot be inspected. Only a conjunction makes the switch a
    necessary condition: a top-level `||`, an unbalanced parenthesis or an unterminated quote makes
    the gate unverifiable, so the caller fails closed.
    """
    text = expression.strip()
    if text.startswith("${{") and text.endswith("}}"):
        text = text[3:-2].strip()
    terms: list[str] = []
    current: list[str] = []
    depth = 0
    quote: str | None = None
    index = 0
    while index < len(text):
        char = text[index]
        if quote is not None:
            current.append(char)
            if char == quote:
                quote = None
            index += 1
            continue
        if char in {"'", '"'}:
            quote = char
        elif char == "(":
            depth += 1
        elif char == ")":
            depth -= 1
            if depth < 0:
                return None
        elif text[index : index + 2] == "||" and depth == 0:
            return None
        elif text[index : index + 2] == "&&" and depth == 0:
            terms.append("".join(current).strip())
            current = []
            index += 2
            continue
        current.append(char)
        index += 1
    if quote is not None or depth != 0:
        return None
    terms.append("".join(current).strip())
    return terms


def strip_outer_parentheses(term: str) -> str:
    """Remove balanced outer parentheses so `(switch)` is accepted like `switch`."""
    text = term.strip()
    while text.startswith("(") and text.endswith(")"):
        depth = 0
        for position, char in enumerate(text):
            if char == "(":
                depth += 1
            elif char == ")":
                depth -= 1
            if depth == 0 and position != len(text) - 1:
                return text
        text = text[1:-1].strip()
    return text


def gate_is_necessary(condition: str) -> bool:
    """True only when the kill switch is one conjunct of the job condition."""
    terms = split_condition(condition)
    if terms is None:
        return False
    return any(SWITCH_PATTERN.match(strip_outer_parentheses(term)) for term in terms)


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
        if not any(
            BROKER in line or STRUCTURED_DEPLOY.match(line.strip()) for line in job_lines
        ):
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
        if condition is None or not gate_is_necessary(condition):
            failures.append(
                f"{path.relative_to(root)}:{job_line}: deploy job '{job_name}' does not gate on "
                "vars.INFRA_DEPLOY_ENABLED == 'true' (or uses a form this checker cannot inspect)"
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
        if indent == job_indent:
            job_match = JOB_PATTERN.match(line)
            if not job_match:
                # Anything else at the job indent could hide a job header, so fail closed.
                failures.append(
                    f"{path.relative_to(root)}:{index}: unsupported job header "
                    "(use an unquoted or quoted job id with an optional anchor)"
                )
                job_name = None
                continue
            check_job()
            job_name = job_match.group(3)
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

    print("Every deploy job is gated on INFRA_DEPLOY_ENABLED.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
