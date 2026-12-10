---
name: context7
description: "Use when a docs-fetcher dispatch needs one library's or tool's current documentation, to fetch it through the Context7 MCP instead of relying on training data."
---

This skill is used by the `docs-fetcher` subagent to fetch up-to-date, version-aware documentation
for libraries and tools via Context7 MCP. Each `docs-fetcher` dispatch handles **exactly one
library or tool** — the caller dispatches it once per library/tool (parallel dispatches OK). It
receives a problem description + one library/tool and returns a structured summary explaining how
that library/tool serves the use case.

## Version Resolution

**Always determine the correct version before fetching docs.** This repository has no
`package.json`; resolve the pin from the files that actually declare it:

| Tool | Where the pin lives |
|---|---|
| nginx | `scripts/check-nginx.sh` image tag; the host runs 1.22.1 (see `AGENTS.md`, `docs/runbook.md`) |
| MongoDB | `image:` in `compose/production/docker-compose.yml` and `compose/preproduction/docker-compose.yml` |
| ShellCheck | `SHELLCHECK_IMAGE` in the `Makefile` |
| actionlint | `ACTIONLINT_IMAGE` in the `Makefile` |
| gitleaks | `GITLEAKS_IMAGE` in the `Makefile` and `.githooks/pre-commit` |
| GitHub Actions | `uses: ... # vX.Y.Z` comments and the `version:` input in `.github/workflows/*.yml` |
| Docker Compose | the host CLI; not pinned in the repository |
| certbot, rclone, jq, openssl, python3 | host-only; not pinned in the repository |

0. **Caller-requested version wins:** when the caller explicitly names a target version (for
   example "nginx 1.26 upgrade guidance"), fetch that version even if the repository pins another
   one. Report both values and flag the gap: `(pinned: 1.22.1, requested: 1.26.0, fetched: 1.26.0
   ⚠️ upgrade target)`. Never report the repository pin as an exact match for a different requested
   version.
1. **Pinned in the repository:** strip the image digest (`@sha256:...`) and any `v` prefix to keep
   the semantic version. For actions, the `# vX.Y.Z` comment is the pin; the SHA is the immutable
   reference.
2. **Host-only or not pinned:** target `"latest"` and say the version could not be verified from
   the repository.
3. **Application images** (`antoinezanardi/goat-it-*`) are released from their own repositories:
   use their Compose tag only as context and fetch the underlying library/tool docs, never the
   application's docs, unless the caller explicitly asks about the application image.

## Resolving the Library ID

Call `resolve-library-id` with:

- `libraryName`: The official product name (e.g., `nginx`, `Docker Compose`, `GitHub Actions`,
  `ShellCheck`, `actionlint`, `gitleaks`, `MongoDB`).
- `query`: A short description of what to look up — this improves Context7's relevance ranking.

**If a call returns no relevant match (or only plugins/forks), DO NOT conclude the library is
missing.** You have up to 3 resolve calls for this session — budget them as retries for the
session's single library/tool:

1. Retry with the **human-readable product name** instead of the package name (e.g., `Nginx` for
   `nginx`, `MongoDB` for `mongodb`).
2. Retry with the **official docs site name** (e.g., `nginx.org`, `docs.docker.com`,
   `docs.github.com`).
3. Retry with a query that names the product explicitly and neutrally (e.g., `"Nginx web server
   directive reference"`) — avoid feature keywords that can steer ranking toward plugins.

Only after **all 3 calls** fail to surface the core library/tool may you state it is not in the
index — and then suggest refinements, never just report absence.

From the results, select the best match:

- **Highest Source Reputation** (High > Medium > Low).
- **Version-specific ID** if the resolution step returned a version matching (or close to) the
  pinned version.
- **Highest Benchmark Score** as a tiebreaker.
- **Core product beats name substring.** A result titled with the exact product name outranks any
  repo whose ID merely *contains* the package name. Flag plugin-style results (description
  containing "plugin", "for", "collection of") for exclusion when searching for a core tool.
- **Prefer official docs-site IDs** over community forks.

## Matching Versions

When the resolution returns version-specific IDs (e.g., `/nginx/documentation` with `v1.26.0,
v1.22.1`):

1. Compare the pinned version against the available versions.
2. Use **semver-aware nearest match** — prioritize major.minor proximity.
   - Pinned `1.22.1`, available `v1.22.1` and `v1.26.0` → match `v1.22.1` (same major.minor).
   - Pinned `9.0.8`, available `v9.0.0` and `v8.0.0` → match `v9.0.0` (same major).
3. Determine status:
   - ✅ **exact match** — pinned version equals fetched version.
   - ⚠️ **gap (x.y.z → a.b.c)** — versions differ. Flag it. Note potential behavior changes for
     major gaps.
   - 🆕 **latest (not pinned)** — the tool is host-only or not pinned in the repository.

If no version-specific ID is available (the resolution returns a single base ID), use the base ID
and note that the version could not be verified.

## Fetching Documentation

Call `query-docs` with:

- `libraryId`: The selected Context7 library ID (including version if applicable, e.g.,
  `/nginx/documentation/v1.22.1`).
- `query`: What to look up, scoped to a single concept.
- `version`: The pinned version, when the tool accepts it as a separate input.

**Hard budget: at most 3 `query-docs` calls per session.** Context7 caps its query tool at 3 calls
per question, and one `docs-fetcher` dispatch is one question. This budget covers the session's
single library/tool. Plan your queries before calling:

- **One library/tool per dispatch** — the caller re-dispatches you for each additional one.
- **Map the budget to the categories below** — one call per relevant category, up to 3 calls total.

**Query categories** — fetch one query per relevant category:

| Category           | Example Query                                                   |
|--------------------|-----------------------------------------------------------------|
| **Reference**      | `"nginx proxy_pass directive syntax and parameters"`            |
| **Usage Patterns** | `"Docker Compose healthcheck depends_on condition examples"`    |
| **Configuration**  | `"GitHub Actions permissions and concurrency configuration"`    |

Only fetch categories that are relevant to the problem. If the caller only needs directive or flag
signatures, skip Usage Patterns and Configuration.

**If the problem needs more than 3 concepts for this library/tool:** pick the 3 most relevant and
add the rest to the summary under a "Not fetched — re-dispatch" note. Never exceed the budget.

**Split multi-topic queries** — make separate `query-docs` calls per concept (within budget).
Combined queries dilute ranking and return shallow results.

## Fallback when Context7 is unavailable

Context7 is the first source, never the only one. Fall back whenever `resolve-library-id` exhausts
its three attempts, `query-docs` returns nothing usable, or either call is unavailable or
rate-limited:

1. Locate the library's or tool's official documentation site (project docs first, then the
   official repository docs) and fetch the relevant pages with `webfetch`.
2. Cite every fetched URL in the summary and flag the source as `webfetch fallback`.
3. Never answer from training data. Report anything the fallback could not verify as "not fetched —
   re-dispatch".

## Synthesizing the Structured Summary

After fetching all docs, assemble them into the output format. The output is a single markdown
document.

### Output Template

```markdown
# Documentation Summary — YYYY-MM-DD

## library-or-tool (pinned: x.y.z, fetched: a.b.c ✅ exact match)

### Relevance to Use Case
Explain WHY this library/tool serves the problem and HOW its specific APIs, directives or options
fit into the caller's change. Connect each one to the problem statement.

### Reference
- **Directive/Flag/Function(args)** → effect — description.
  [Source](https://...)
  ```example```

### Usage Patterns
- Pattern description — when to use, gotchas.
  [Source](https://...)
  ```example```

### Configuration
- Config option — description, default, constraints.
  [Source](https://...)
```

### Version Status

| Status | Format | Meaning |
|---|---|---|
| ✅ exact match | `(pinned: 1.22.1, fetched: 1.22.1 ✅ exact match)` | Versions match. |
| ⚠️ gap | `(pinned: 1.22.1, fetched: 1.26.0 ⚠️ gap)` | Versions differ. Note behavior risks. |
| 🆕 latest | `(pinned: N/A, fetched: 9.0.0 🆕 latest)` | Host-only or not pinned; latest fetched. |

### Version Gap Notes

When a gap exists:

- **Major version gap** (e.g., 1.x → 2.x): include a warning that behavior, defaults or syntax may
  differ significantly.
- **Minor/patch gap** (e.g., 1.22.1 → 1.26.0): note the gap but indicate minor versions rarely
  break the documented behavior.

## Guidelines

- **One library/tool per dispatch** — if the caller lists several, handle the first (or the one
  explicitly requested) and report that the others need separate dispatches. Never exceed the
  3-call `query-docs` budget.
- **Source URLs are mandatory** — every claim, example and signature must link to its source.
- **Problem-contextual output** — never return a generic API dump. The summary must explain how the
  library/tool serves the specific problem described in the input.
- **One query per concept** — split multi-concept needs into separate `query-docs` calls.
- **Prefer official sources** — when multiple matches exist, prefer official/primary documentation
  over community forks.
- **Library name input format** — use the official product name (e.g., `Nginx`, `Docker Compose`,
  `GitHub Actions`) rather than a package name, since this repository has no package manifest.
- **Never report a library/tool as missing from Context7 after fewer than 3 resolve attempts with
  varied names** (product name → docs site name → neutral product query).
