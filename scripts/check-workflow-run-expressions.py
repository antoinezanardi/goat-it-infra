#!/usr/bin/env python3
"""Fail when a GitHub Actions `run:` body contains an expression.

Expressions belong in `env:` or `with:` so workflow values never reach the
shell through template interpolation. This is a small, dependency-free check
for the infra repository.
"""

from __future__ import annotations

import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
TARGETS = [
    ROOT / ".github" / "workflows",
    ROOT / ".github" / "actions",
]
RUN_PATTERN = re.compile(r"^(?:-\s+)?run:(.*)$")


def check_file(path: Path) -> list[str]:
    failures: list[str] = []
    lines = path.read_text(encoding="utf-8").splitlines()

    for index, line in enumerate(lines):
        stripped = line.strip()
        match = RUN_PATTERN.match(stripped)
        if not match:
            continue

        rest = match.group(1).strip()
        if rest and not rest.startswith(("|", ">")):
            if "${{" in rest:
                failures.append(f"{path.relative_to(ROOT)}:{index + 1}: expression inside an inline run body")
            continue

        base_indent = len(line) - len(line.lstrip())
        body_index = index + 1
        while body_index < len(lines):
            body_line = lines[body_index]
            if body_line.strip() == "":
                body_index += 1
                continue
            body_indent = len(body_line) - len(body_line.lstrip())
            if body_indent <= base_indent:
                break
            if "${{" in body_line:
                failures.append(f"{path.relative_to(ROOT)}:{body_index + 1}: expression inside a run body")
            body_index += 1

    return failures


def main() -> int:
    failures: list[str] = []
    for target in TARGETS:
        for path in sorted(target.rglob("*.yml")):
            failures.extend(check_file(path))
        for path in sorted(target.rglob("*.yaml")):
            failures.extend(check_file(path))

    if failures:
        for failure in failures:
            print(f"::error::{failure}")
        return 1

    print("No workflow expressions found in run bodies.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
