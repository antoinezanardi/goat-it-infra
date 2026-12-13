#!/usr/bin/env python3
"""Fail when a read-only agent drifts from the canonical permission deny list.

OpenCode has no cross-file permission include: every agent file repeats its own YAML rules. The
canonical list lives in scripts/lib/agent-deny-list.txt and this guard verifies that each read-only
agent still carries every rule and that a later `allow` did not undo a canonical `deny` (the last
matching rule wins). Agent-specific rules stay in the agent files.

Resources are whole-value wildcards (`*`, `?`), so a later allow with a different pattern can still
overlap a canonical deny (for example `git diff*` after `git *--output*`). The guard builds a small
NFA for each pattern and rejects any later allow whose language intersects a canonical deny. The
baseline `shell *` deny (whose specific allows follow it on purpose) and the `read *.env.example`
exception are intentional and stay allowed.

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


def epsilon_closure(pattern: str, states: set) -> set:
    """Follow the zero-width transitions of `*` states."""
    pending = list(states)
    while pending:
        state = pending.pop()
        if state < len(pattern) and pattern[state] == "*" and state + 1 not in states:
            states.add(state + 1)
            pending.append(state + 1)
    return states


def step(pattern: str, state: int, symbol: str) -> set:
    """Consume one character in the glob automaton."""
    if state >= len(pattern):
        return set()
    char = pattern[state]
    if char == "*":
        return {state}
    if char == "?" or char == symbol:
        return {state + 1}
    return set()


def glob_overlap(first: str, second: str) -> bool:
    """True when one command string matches both whole-value patterns.

    OpenCode matches `*` (zero or more characters, including `/`), `?` (exactly one) and treats every
    other character literally. The patterns are therefore small NFAs; a product search decides
    whether their intersection is empty, without guessing a sample string. The shell-only exception
    where a pattern ending in ` *` also matches the bare command is not modelled; the canonical
    patterns all contain wildcards, so it does not change the checked-in verdicts.
    """
    alphabet = sorted(set(first) | set(second) | {"\x00"})
    first_starts = epsilon_closure(first, {0})
    second_starts = epsilon_closure(second, {0})
    pending = [(one, two) for one in first_starts for two in second_starts]
    seen = set(pending)
    while pending:
        first_state, second_state = pending.pop()
        if first_state == len(first) and second_state == len(second):
            return True
        for symbol in alphabet:
            first_next = epsilon_closure(first, step(first, first_state, symbol))
            second_next = epsilon_closure(second, step(second, second_state, symbol))
            for next_first in first_next:
                for next_second in second_next:
                    state = (next_first, next_second)
                    if state not in seen:
                        seen.add(state)
                        pending.append(state)
    return False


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
        positions = {}
        for index, (action, resource, effect) in enumerate(rules):
            positions[(action, resource)] = (index, effect)
        for action, resource, effect in canonical:
            if (action, resource, effect) not in present:
                failures.append(
                    f"{relative}: missing permission rule action={action} "
                    f"resource={resource} effect={effect}"
                )
                continue
            index, last = positions[(action, resource)]
            if last != effect:
                failures.append(
                    f"{relative}: permission rule action={action} resource={resource} is "
                    f"{last} after an allow (expected {effect})"
                )
            # Under last-match ordering a later allow with an overlapping pattern undoes this deny.
            # The canonical list is a deny-only baseline; a later allow is a drift risk only when
            # its whole-value pattern can match a command this deny also matches.
            for later_action, later_resource, later_effect in rules[index + 1 :]:
                if later_effect != "allow" or later_action not in {action, "*"}:
                    continue
                if (action, resource) == ("shell", "*"):
                    # Baseline catch-all: specific allows follow it on purpose.
                    continue
                if (later_action, later_resource) == ("read", "*.env.example"):
                    # Example files stay readable on purpose.
                    continue
                if not glob_overlap(resource, later_resource):
                    continue
                failures.append(
                    f"{relative}: allow permission rule action={later_action} "
                    f"resource={later_resource} overlaps the canonical deny "
                    f"action={action} resource={resource} and appears after it"
                )

    if failures:
        for failure in failures:
            print(f"::error::{failure}")
        return 1

    print("Read-only agents match the canonical permission deny list.")
    return 0


if __name__ == "__main__":
    sys.exit(check())
