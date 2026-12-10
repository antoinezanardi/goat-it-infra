# Security Policy

## Supported versions

The configuration on `main` is the supported version. Production and preproduction run the commit
deployed from `main`; older commits are unsupported. Security fixes land on `main` and go through the
normal validation and deployment gate.

## Reporting a vulnerability

Do not open a public issue. Report privately through GitHub private vulnerability reporting:

https://github.com/antoinezanardi/goat-it-infra/security/advisories/new

Include the affected environment (production, preproduction or local), the component (Compose, Nginx,
a deploy/backup script, a workflow, the host configuration), a reproduction or proof of concept, and
the impact. Do not include real credentials, personal data or production data.

If the report concerns an application (API, web-admin or web-game), use that repository's security
policy instead; this repository only owns how the images run.

## Response

We aim to acknowledge a report within 72 hours. After triage we share an assessment and a remediation
plan; the timeline depends on severity and exploitability. Please keep the report private until a fix
is deployed and coordinated disclosure is agreed.

## Scope

This policy covers the `goat-it-infra` repository and the host configuration it manages: the
production and preproduction Docker Compose stacks, the six Nginx vhosts, the deploy/health/backup
scripts and the GitHub workflows.

## Out of scope

- Findings that require a compromised maintainer account, host, CI secret or VPS SSH key.
- The intentional public exposure of `admin.staging.goat-it.fr`: it is a preproduction sandbox with
  no production data. See [the accepted risks](docs/security-model.md#accepted-risks). Report
  production data exposure there as a vulnerability.
- The known gaps already documented in [docs/security-model.md](docs/security-model.md), unless you
  can demonstrate an impact beyond the documented one.
- Findings in the application code; use the matching application repository.
- Denial of service from a single client beyond the documented limits, unless it bypasses them.

## Disclosure

We publish a GitHub security advisory when a fix ships, with credit unless the reporter asks to stay
anonymous. No bug bounty is offered.

Last reviewed: 2026-12-10.
