#!/usr/bin/env python3
"""Fail when a read-only agent drifts from the canonical permission deny list.

OpenCode has no cross-file permission include: every agent file repeats its own YAML rules. The
canonical list lives in scripts/lib/agent-deny-list.txt and this guard verifies that each read-only
agent still carries every rule and that a later `allow` did not undo a canonical `deny` (the last
matching rule wins). Agent-specific rules stay in the agent files.

The guard is dependency-free and runs in CI and `make guards`.
"""

from __future__ import annotations

import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
CANONICAL_RELATIVE = Path("scripts/lib/agent-deny-list.txt")
AGENTS = ("final-reviewer.md", "gatekeeper.md", "receiving-code-review.md")
ACTION_PATTERN = re.compile(r"^\s*-\s*action:\s*(.+?)\s*$")
RESOURCE_PATTERN = re.compile(r"^\s*resource:\s*(.+?)\s*$")
EFFECT_PATTERN = re.compile(r"^\s*effect:\s*(.+?)\s*$")


class GuardError(Exception):
    """A malformed permission file the checker cannot inspect."""


def unquote(value: str) -> str:
    value = value.strip()
    if len(value) >= 2 and value[0] == value[-1] and value[0] in {"'", '"'}:
        return value[1:-1]
    return value


def parse_frontmatter(path: Path) -> list:
    lines = path.read_text(encoding="utf-8").splitlines()
    if not lines or lines[0].strip() != "---":
        raise GuardError(f"{path}: missing YAML frontmatter")
    try:
        end = next(index for index in range(1, len(lines)) if lines[index].strip() == "---")
    except StopIteration as error:
        raise GuardError(f"{path}: unterminated YAML frontmatter") from error
    return lines[1:end]


def parse_rules(path: Path) -> list:
    rules = []
    action = None
    for line in parse_frontmatter(path):
        match = ACTION_PATTERN.match(line)
        if match:
            action = unquote(match.group(1))
            continue
        match = RESOURCE_PATTERN.match(line)
        if match and action is not None:
            rules.append([action, unquote(match.group(1)), None])
            continue
        match = EFFECT_PATTERN.match(line)
        if match and rules and rules[-1][2] is None:
            rules[-1][2] = unquote(match.group(1))
    if any(rule[2] is None for rule in rules):
        raise GuardError(f"{path}: a permission rule is missing its effect")
    return rules


def load_canonical(path: Path) -> list:
    rules = []
    for number, line in enumerate(path.read_text(encoding="utf-8").splitlines(), start=1):
        if not line.strip() or line.lstrip().startswith("#"):
            continue
        parts = line.split("\t")
        if len(parts) != 3 or not all(parts):
            raise GuardError(f"{path}:{number}: expected action<TAB>resource<TAB>effect")
        rules.append(tuple(parts))
    if not rules:
        raise GuardError(f"{path}: the canonical deny list is empty")
    return rules


def check() -> int:
    root = Path(sys.argv[1]).resolve() if len(sys.argv) > 1 else ROOT
    canonical_path = root / CANONICAL_RELATIVE
    if not canonical_path.is_file():
        print(f"::error::Missing canonical permission list: {canonical_path}")
        return 1

    try:
        canonical = load_canonical(canonical_path)
    except GuardError as error:
        print(f"::error::{error}")
        return 1

    failures = []
    for agent in AGENTS:
        path = root / ".opencode" / "agents" / agent
        relative = path.relative_to(root)
        if not path.is_file():
            failures.append(f"{relative}: missing agent file")
            continue
        try:
            rules = parse_rules(path)
        except GuardError as error:
            failures.append(str(error))
            continue
        present = {tuple(rule) for rule in rules}
        last_effect = {}
        for action, resource, effect in rules:
            last_effect[(action, resource)] = effect
        for action, resource, effect in canonical:
            if (action, resource, effect) not in present:
                failures.append(
                    f"{relative}: missing permission rule action={action} "
                    f"resource={resource} effect={effect}"
                )
            elif last_effect.get((action, resource)) != effect:
                failures.append(
                    f"{relative}: permission rule action={action} resource={resource} is "
                    f"{last_effect.get((action, resource))} after an allow (expected {effect})"
                )

    if failures:
        for failure in failures:
            print(f"::error::{failure}")
        return 1

    print("Read-only agents match the canonical permission deny list.")
    return 0


if __name__ == "__main__":
    sys.exit(check())
