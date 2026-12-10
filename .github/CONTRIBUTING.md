# 🫶 Contributing to Goat It Infrastructure

Thank you for your interest in contributing — we appreciate your time and help! This document explains
how to prepare, test and submit changes so they integrate smoothly with the project workflow.

## Table of contents

- 📌 [High-level rules](#-high-level-rules)
- ✅ [Quick checklist](#-quick-checklist)
- 🔍 [Local checks](#-local-checks)
- 🌿 [Branching, commits and pull requests](#-branching-commits-and-pull-requests)
- 🔒 [Security rules](#-security-rules)
- 🤝 [Code of Conduct](#-code-of-conduct)
- 📞 [Contact and questions](#-contact-and-questions)

## 📌 High-level rules

- The integration and deploy branch is `main`. Open pull requests against `main`; the production
  deploy is a manual dispatch from `main`.
- A pull request must **not** touch the VPS. VPS changes are applied by the maintainer from the
  [runbook](../docs/runbook.md).
- `scripts/`, `.github/`, `compose/` and `nginx/` are security-sensitive: explain the impact and test
  on preproduction before production.
- Never commit secrets, real environment values, host addresses, database dumps, TLS material or
  `.htpasswd` files.
- Follow [`.editorconfig`](../.editorconfig): 2-space indent, LF, final newline; Nginx vhosts keep
  4 spaces and the Makefile uses tabs.
- Use [Conventional Commits](https://www.conventionalcommits.org/) for commit messages and PR titles.
- Search existing issues before opening a new one. For security issues, use [SECURITY.md](../SECURITY.md)
  instead of a public issue.

## ✅ Quick checklist

- [ ] I read the [architecture](../docs/architecture.md), [security model](../docs/security-model.md) and
      [runbook](../docs/runbook.md) sections relevant to the change.
- [ ] I ran `make check` locally.
- [ ] I added or updated the documentation when behavior changes.
- [ ] My change does not include a secret, a real env file, a host address or resolved Compose output.
- [ ] I did not include VPS changes; those stay in the runbook.
- [ ] I read the [Code of Conduct](../CODE_OF_CONDUCT.md).

## 🔍 Local checks

```bash
make hooks     # once per clone: pre-commit secret scan and pre-push guards
make check     # guards, ShellCheck, actionlint, nginx -t, tests and gitleaks
```

`make check` needs a running Docker daemon with Compose v2, plus `jq`, `openssl`, `python3` and
`git`. The Bash tests run in a disposable Debian container because they need root and a fake
`/etc/nginx`; never execute `tests/test_*.sh` directly on the host. Use `make lint`, `make nginx`,
`make test` or `make secrets` for a single target.

## 🌿 Branching, commits and pull requests

- Branch from `main` and use a conventional prefix: `feat/...`, `fix/...`, `docs/...`, `chore/...`.
- Commit messages and PR titles follow Conventional Commits, for example
  `fix(scripts): ...`, `docs(runbook): ...`, `ci: ...`.
- Target `main` with your pull request. The `main` ruleset requires the validation checks; do not
  force-push or bypass it.
- The maintainer reviews and merges. A merge to `main` triggers the preproduction deploy for the
  config paths listed in the README.
- Fill in the pull request template, including the security checklist.

## 🔒 Security rules

- Never paste `docker compose config` output (it prints resolved secrets), a real env file, an SSH
  key, `.htpasswd`, TLS material or production data into an issue or pull request.
- The staging admin is intentionally open for contributor testing. Never restore production data
  into preproduction.
- Do not add a gitleaks allow-list to silence a finding. Use `CHANGE_ME`, `*.invalid` or values
  generated at runtime, as `tests/lib.sh` does.
- Report vulnerabilities privately through [SECURITY.md](../SECURITY.md), not in a public issue.

## 🤝 Code of Conduct

This project follows the [Contributor Covenant Code of Conduct](../CODE_OF_CONDUCT.md). By
participating, you are expected to uphold it. Report unacceptable behavior to the contact address in
that document.

## 📞 Contact and questions

Open an issue for a non-sensitive question or a documentation gap. For security reports, use the
private channel in [SECURITY.md](../SECURITY.md).
