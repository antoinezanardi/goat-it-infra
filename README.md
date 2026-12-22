<h1 align="center">
  <strong>Goat It Infrastructure</strong>
</h1>

<p align="center">
  <img src="docs/assets/banner.png" alt="Goat It Infrastructure" width="100%"/>
</p>

---

[![Docker](https://img.shields.io/badge/-Docker-black?style=for-the-badge&logo=docker&logoColor=white&color=004EA2)](https://www.docker.com/)
[![Nginx](https://img.shields.io/badge/-Nginx-black?style=for-the-badge&logo=nginx&logoColor=white&color=009639)](https://nginx.org/)
[![MongoDB](https://img.shields.io/badge/-MongoDB-black?style=for-the-badge&logo=mongodb&logoColor=white&color=127237)](https://www.mongodb.com/)
[![Bash](https://img.shields.io/badge/-Bash-black?style=for-the-badge&logo=gnubash&logoColor=white&color=4EAA25)](https://www.gnu.org/software/bash/)
[![GitHub Actions](https://img.shields.io/badge/-GitHub%20Actions-black?style=for-the-badge&logo=githubactions&logoColor=white&color=2088FF)](https://github.com/features/actions)
[![Debian](https://img.shields.io/badge/-Debian-black?style=for-the-badge&logo=debian&logoColor=white&color=A81D33)](https://www.debian.org/)

[![✅ Validate Configuration Workflow](https://github.com/antoinezanardi/goat-it-infra/actions/workflows/validate.yml/badge.svg)](https://github.com/antoinezanardi/goat-it-infra/actions/workflows/validate.yml)
[![⛵️ Deploy To Preproduction Workflow](https://github.com/antoinezanardi/goat-it-infra/actions/workflows/deploy-preproduction.yml/badge.svg)](https://github.com/antoinezanardi/goat-it-infra/actions/workflows/deploy-preproduction.yml)
[![🚀 Deploy To Production Workflow](https://github.com/antoinezanardi/goat-it-infra/actions/workflows/deploy-production.yml/badge.svg)](https://github.com/antoinezanardi/goat-it-infra/actions/workflows/deploy-production.yml)
[![🩺 Nightly Operations Audit Workflow](https://github.com/antoinezanardi/goat-it-infra/actions/workflows/operations-audit.yml/badge.svg)](https://github.com/antoinezanardi/goat-it-infra/actions/workflows/operations-audit.yml)

[![GitHub license](https://img.shields.io/github/license/antoinezanardi/goat-it-infra.svg)](https://github.com/antoinezanardi/goat-it-infra/blob/main/LICENSE)

Source of truth for the Goat It runtime configuration: two Docker Compose stacks, six Nginx vhosts,
deployment and backup tooling, and the CI that applies them. The application source, Dockerfiles and
image releases live in the application repositories; this repository only decides how those images
run.

> **Status:** production and preproduction run this configuration from `/home/debian/goat-it-infra`.

## <a name="toc">📖 Table of Contents</a>

- [🐐 What is this repository?](#what-is-this-repository)
- [🏗️ Architecture](#architecture)
- [🌍 Environments](#environments)
- [🧩 Services](#services)
- [📁 Layout](#layout)
- [✅ Local checks](#local-checks)
- [🔐 Secrets](#secrets)
- [🚀 Deploying](#deploying)
- [🌐 Nginx](#nginx)
- [💾 Backups](#backups)
- [🛡️ Security](#security)
- [🐙 CI/CD](#cicd)
- [📚 Documentation](#documentation)
- [©️ License](#license)
- [❤️ Maintainer](#maintainer)

## <a name="what-is-this-repository">🐐 What is this repository?</a>

This repository owns:

- Docker Compose stacks for `production` and `preproduction`.
- The six Goat It Nginx virtual hosts and the shared TLS, security-header and proxy snippets.
- Deployment, health-check, Nginx apply, MongoDB backup and restore scripts, with tests.
- Host configuration references for SSH, fail2ban, cron and an optional sudoers rule.
- Validation and config-only deployment workflows.

This repository does **not** own:

- Application source code or Dockerfiles ([`goat-it-api`](https://github.com/antoinezanardi/goat-it-api),
  [`goat-it-web-admin`](https://github.com/antoinezanardi/goat-it-web-admin),
  [`goat-it-web-game`](https://github.com/antoinezanardi/goat-it-web-game)).
- Docker image builds and releases; those stay in each application repository.
- TLS certificates and private keys; `/etc/letsencrypt` stays on the VPS.
- MongoDB data.
- Real secret values.

`web-admin` is the admin UI and the server-side BFF for admin operations. If a dedicated BFF service
is introduced, add it here and to both Compose stacks.

## <a name="architecture">🏗️ Architecture</a>

At a glance: only host Nginx is exposed; every container port is published on `127.0.0.1` and
MongoDB publishes nothing. The two environments have separate Compose projects, edge and internal
backend networks, and MongoDB volumes. Web-admin and web-game share only the edge network; MongoDB
is on the backend with the API. Every service has explicit memory, CPU and PID limits. The app
containers run non-root with a read-only root filesystem, `cap_drop: [ALL]` and a bounded `/tmp`
tmpfs; MongoDB runs as uid 999 with `cap_drop: [ALL]`, an explicit WiredTiger cache and SCRAM
authentication. Root credentials reach MongoDB as mode-0400 secret files; the API and migrations
use a least-privilege `readWrite` user on the `goat-it` database. See the
[security model](docs/security-model.md#container-runtime-limits).

```mermaid
flowchart LR
  user([Internet]) -->|443| nginx[Host Nginx<br/>TLS from /etc/letsencrypt]
  subgraph vps[VPS: Docker, loopback ports only]
    nginx -->|127.0.0.1:3007 / 3005| game[web-game]
    nginx -->|127.0.0.1:3006 / 3004<br/>production: Basic Auth| admin[web-admin]
    nginx -->|127.0.0.1:9696 / 9494| api[api]
    game -->|edge| api
    admin -->|edge| api
    api -->|backend, internal, auth| mongo[(mongodb<br/>SCRAM auth, no published port)]
  end
```

See [docs/architecture.md](docs/architecture.md) for the runtime and change-flow diagrams, the
glossary and the list of what lives where.

## <a name="environments">🌍 Environments</a>

| Environment | Compose project | Compose file | Public domains |
|---|---|---|---|
| Production | `goat-it-production` | `compose/production/docker-compose.yml` | `goat-it.fr`, `admin.goat-it.fr`, `api.goat-it.fr` |
| Preproduction (a.k.a. staging) | `goat-it-preproduction` | `compose/preproduction/docker-compose.yml` | `staging.goat-it.fr`, `admin.staging.goat-it.fr`, `api.staging.goat-it.fr` |

## <a name="services">🧩 Services</a>

| Service | Container (prod / preprod) | Loopback port | `health-check.sh` probe |
|---|---|---|---|
| `api` | `goat-it-api-production` / `goat-it-api-preproduction` | `9696` / `9494` | `GET /health` (readiness) |
| `web-admin` | `goat-it-web-admin-production` / `goat-it-web-admin-preproduction` | `3006` / `3004` | `GET /` |
| `web-game` | `goat-it-web-game-production` / `goat-it-web-game-preproduction` | `3007` / `3005` | `GET /healthz` |
| `mongodb` | `goat-it-mongodb-production` / `goat-it-mongodb-preproduction` | internal only | authenticated `mongosh` ping |

The ports, container names and vhosts above are defined once in `scripts/lib/common.sh`;
`scripts/check-consistency.sh` fails CI if Compose or Nginx disagree.

## <a name="layout">📁 Layout</a>

```text
compose/                  Production and preproduction stacks
env/                      Committed example files (no secrets; CORS origin is public); real files live on the VPS
nginx/sites-available/    The six Goat It virtual hosts
nginx/snippets/           Repository-owned TLS, security-header and proxy snippets
scripts/                  Deploy, health-check, Nginx, backup tooling and CI guards (lib/ = shared helpers)
tests/                    Script tests, run in a disposable container (tests/run.sh)
host/                     Host-level references (ssh, fail2ban, logrotate, journald, swap, firewall, Docker, cron, optional sudoers)
docs/                     Architecture, security model, DNS, runbook and assets
.github/                  Workflows, actions, Renovate, community files and issue/PR templates
.opencode/                Agent definitions (docs-fetcher, gatekeeper, final-reviewer, receiving-code-review) and the context7 skill
opencode.json             Shared model, permission guardrails and compaction for OpenCode
.githooks/                Local pre-commit / pre-push guards (make hooks)
.editorconfig             EditorConfig rules (2-space, LF, final newline; vhosts and logrotate keep 4 spaces)
.gitleaks.toml            Secret-scanning rules for local and CI scans
```

## <a name="local-checks">✅ Local checks</a>

```bash
make hooks     # once per clone: installs the pre-commit secret scan and pre-push guards
make check     # local gate: guards, ShellCheck, actionlint, edge policy + nginx -t, tests, fail2ban, gitleaks
```

`make check` needs a running Docker daemon with Compose v2, plus `jq`, `openssl`, `python3` and
`git`. ShellCheck, actionlint, gitleaks and the fail2ban check run from the versions pinned in
`scripts/lib/images.sh`; the Nginx parser is pinned in `scripts/check-nginx.sh`, so you do not need
local installs. CI calls the same ShellCheck, actionlint, Nginx, fail2ban and gitleaks versions. The
CI-only checks are zizmor and CodeQL. See `make help` for single targets.

The Bash tests need root and a fake `/etc/nginx`, so `tests/run.sh` runs them in a disposable Debian
container; never run `tests/test_*.sh` directly on the host. The [scripts guide](scripts/README.md)
documents every script and the guarantees they share.

The `.opencode/` agents wrap this workflow: `gatekeeper` runs the gate with auto-fix,
`final-reviewer` reviews a branch read-only, `receiving-code-review` triages PR feedback and applies
approved fixes, and `docs-fetcher` fetches current documentation instead of relying on training
data.

## <a name="secrets">🔐 Secrets</a>

Real values live only on the VPS and in your password manager:

| What | Where |
|---|---|
| Production env | `/home/debian/goat-it-secrets/production.env` |
| Preproduction env | `/home/debian/goat-it-secrets/preproduction.env` |
| Admin Basic Auth file | `/etc/nginx/.htpasswd_admin` (not in Git; prefer a bcrypt hash) |
| TLS keys | `/etc/letsencrypt/` |
| CI deploy SSH keys | GitHub repository secrets (see [CI/CD](#cicd)) |

- Env files are owned by the deploy user, mode `600`, in a directory with mode `700`. The deploy
  scripts **stop** otherwise.
- Copy the matching `env/*.env.example`, replace every `CHANGE_ME`, then `chmod 600`. The
  placeholders are deliberately invalid for the applications and the scripts refuse to deploy while
  one remains. Use different values in production and preproduction.
- Never commit the real file, its values, TLS material, `.htpasswd` files or database dumps. The
  `.gitignore`, the CI guards and the pre-commit hook all enforce this. Secret scanning and push
  protection are enabled, but they are a safety net, not a reason to be careless.
- The scripts pass the file with `docker compose --env-file`; Compose uses `${VAR:?}` for every
  required value, so a missing variable stops the deployment before any container is touched. Any
  inherited variable of the same name is cleared before Compose runs, so the file is the only source
  (an explicit `deploy-service.sh` image tag is the one deliberate override).

| Variable | Purpose |
|---|---|
| `API_TAG`, `WEB_ADMIN_TAG`, `WEB_GAME_TAG` | Image tags to run (an explicit tag deployed with `deploy-service.sh` takes precedence, see below). Production only accepts `vX.Y.Z` release tags and the production Compose file has no `latest` fallback |
| `CORS_ORIGIN` | Public web origin allowed by the API CORS policy: `https://goat-it.fr` in production, `https://staging.goat-it.fr` in preproduction; `*` and the other environment's origin are refused |
| `API_KEY_HMAC_SECRET` | API key signing secret (min. 32 characters, checked before the deploy); must not contain `$` (Compose would interpolate it) |
| `ADMIN_API_KEY`, `GAME_API_KEY` | API authentication keys (min. 24 characters, must differ, checked before the deploy); must not contain `$` (Compose would interpolate them) |
| `MONGODB_ROOT_USERNAME`, `MONGODB_ROOT_PASSWORD` | MongoDB administrator used by the healthcheck, backups, restores and user provisioning; usernames are 1-64 characters from letters, digits, `.`, `_` or `-` and start with a letter or digit; passwords are at least 32 literal URI-safe characters, differ from the application password and contain no `$`. The root credentials are mounted inside MongoDB as mode-0400 files and read through its `_FILE` variables |
| `MONGODB_USERNAME`, `MONGODB_PASSWORD` | Least-privilege MongoDB user for the API and migrations (`readWrite` on `goat-it`); same username/password rules, distinct from the root user and password |
| `SENTRY_DSN` | API Sentry DSN |
| `NUXT_PUBLIC_SENTRY_DSN` | Web-game Sentry DSN |

## <a name="deploying">🚀 Deploying</a>

All commands run on the VPS as the deploy user, from `/home/debian/goat-it-infra`. Every run takes
the global deploy lock (waiting up to `GOAT_IT_DEPLOY_LOCK_TIMEOUT`, default 600s), checks the
secrets file, and appends to `/home/debian/goat-it-state/deploy-history.log`.

> **Production wait timer:** the `production` GitHub environment has a 10-minute wait timer. Every
> production deploy — config or service — sits in `Waiting` for 10 minutes before the job starts; you
> can cancel during that window. The nightly operations audit uses the same environment and therefore
> starts around 04:47 UTC instead of 04:37.

### Apply a configuration change

```bash
./scripts/sync-checkout.sh                      # tip of origin/main (or: <sha>, --require-tip <sha>)
./scripts/deploy-stack.sh preproduction
./scripts/deploy-stack.sh production
```

`deploy-stack.sh` validates the Compose model and MongoDB credentials, refuses a Docker subnet
overlap with the co-located project, verifies MongoDB, takes a verified backup, applies pending API
migrations, runs `docker compose up -d --remove-orphans`, and checks health. It does
**not** pull images (unless you pass `--pull`, which pulls only `api`, `web-admin` and `web-game`,
never MongoDB) and never runs `docker compose down`, so only changed containers are recreated. A
failed backup or migration stops the deploy before the API is recreated. On a host with no MongoDB
container, the script audits the first-boot probe, starts MongoDB alone, provisions the application
user, then takes the first backup and applies the initial migrations before starting the rest of
the stack. Before the migrations, an authenticated deploy also provisions the configured
application user when it is missing and leaves an existing user untouched. On a legacy
unauthenticated container, it refuses when a configured user is missing or a password does not
match; otherwise it recreates MongoDB with `--auth` after the verified backup and before the
migrations. The [runbook](docs/runbook.md#enabling-mongodb-authentication) documents the one-time
user preparation and rollback.

In production, the script also refuses an app tag that is not `vX.Y.Z` and a recorded image digest
that no longer matches the local image (`GOAT_IT_ALLOW_IMAGE_DRIFT=1` overrides the digest check).
In both environments it refuses a Compose change to the MongoDB image unless
`GOAT_IT_ALLOW_MONGODB_CHANGE=1` is set. Follow [runbook section 7](docs/runbook.md) for a planned
MongoDB change.

### Deploy one application image

```bash
./scripts/deploy-service.sh production api v1.2.3
./scripts/deploy-service.sh preproduction web-game develop
```

Production only accepts immutable `vX.Y.Z` release tags; `latest`, `develop` and any other mutable
tag are refused by the workflow, the broker and the script. Preproduction keeps the development
tags. The third argument is optional; without it the tag already in effect is used. The script pulls
only the target image and recreates only that service with `--no-deps`. An `api` deploy also takes
a verified backup and applies pending migrations first; `web-admin` and `web-game` never migrate.
When the service is healthy, the tag and its registry digest are recorded in
`/home/debian/goat-it-state/<environment>.images.env`, which later `deploy-stack.sh` runs load after
the secrets file. A rollback is therefore not undone by the next configuration deploy, and a moved
production tag cannot silently change the image. In production, a deploy whose registry digest
cannot be resolved stops before any migration or recreation.

If the post-deploy gate fails, the script redeploys the previously running image for that service,
pinned to its registry digest, re-checks health and exits non-zero; the broker stays red. An API
deploy that applied a migration skips this automatic rollback. `GOAT_IT_DEPLOY_WAIT_TIMEOUT`
(default 180) bounds the wait.

### From an application release

An app release triggers `deploy-service.yml` in this repository through a short-lived
`goat-it-shepherd` installation token minted by the application workflow. The workflow dispatches one
service and tag to the matching environment, waits for the deploy run, and then the app workflow
runs its public health check. A production dispatch only accepts a `vX.Y.Z` release tag; a dispatch
for any other tag fails validation. The broker runs `deploy-broker.sh`, which holds the deploy lock
across the checkout sync and the deploy, so concurrent releases queue instead of racing the shared
checkout. Only this repository holds the VPS SSH keys; the manual command above remains for
break-glass.

The broker also publishes a `deploy-summary` artifact for every **service** deploy: environment,
service, requested tag, deployed tag and manifest digest, health, migrations, rollback details and
the matching audit lines. Config deploys do not publish it. The app repositories consume it for
GitHub Deployments. The VPS `deploy-history.log` remains the source of truth.

### Health checks

```bash
./scripts/health-check.sh production
./scripts/health-check.sh production api
```

The checks hit loopback ports, not the public domains. The full endpoint matrix and the
liveness/readiness distinction live in the [runbook](docs/runbook.md#3-health-checks).

## <a name="nginx">🌐 Nginx</a>

```bash
./scripts/apply-nginx.sh --dry-run
sudo ./scripts/apply-nginx.sh
```

`--only <vhost>` applies a subset of the six managed vhosts for a staged rollout, for example
`admin.staging.goat-it.fr` before the production admin. The three shared snippets in
`nginx/snippets/` (TLS policy, security headers, proxy timeouts) are always installed first, so a
vhost cannot drift from its snippets; a shared-snippet change reaches every environment at the next
apply, even with `--only`. The script backs up the current files, installs the repository versions,
runs `nginx -t`, reloads Nginx only if the test passes, and restores the previous files with `cp -a`
on failure; it re-tests the restored configuration and reloads only if that test passes (covered by a
test). It only manages the six Goat It vhosts; vhosts owned by other projects on the shared host are
untouched. `goat-it.fr` is the explicit `:443` default, so unknown SNI and Host reach the public
site. TLS is 1.2/1.3 only from the repository snippet, the apps keep their nonce CSP and nginx owns
HSTS and the other security headers on HTTPS responses, including the `301` redirect and the
production admin `401`. Both admin vhosts apply a per-IP `limit_req` (1 request/second, burst 80,
`429`) and the production admin feeds the `nginx-admin-goat` fail2ban jail. Do not run
`certbot --nginx`, `certbot install` or `certbot enhance` against these files: Certbot uses
`certonly --webroot`, as documented in the [runbook](docs/runbook.md#certbot).

## <a name="backups">💾 Backups</a>

```bash
./scripts/backup-mongodb.sh production
./scripts/restore-mongodb.sh production /home/debian/backups/goat-it/production/backup.archive.gz goat-it-restore
# Verify the scratch copy through an authenticated session (see docs/runbook.md).
```

Backups authenticate with the MongoDB root credentials from the mode-600 environment file; the
password travels through the process environment or a temporary config file, never the Docker
command line. They are private (`600`), verified with `gzip -t`, and paired with a sidecar
(`environment`, `database`, `size`, `sha256`, creation time, collection counts and the latest
migration) before pruning by age and count. A VPS-only
`/home/debian/goat-it-secrets/backup.env` (mode `600`) enables the encrypted off-site copy: the post
hook encrypts the archive with `age` using a public key only and uploads it and the plaintext
metadata sidecar to Backblaze B2 with `rclone`; a healthchecks.io dead-man's switch is pinged only
after a verified upload, and it emails the maintainer when a backup stops. A failed ping or off-site
prune is logged and does not fail the verified backup. The daily cron at 03:15/03:20 UTC writes both
environments through `backup-alert.sh`; failures are also logged and mailed to the local `debian`
mailbox, and the wrapper refuses to run while its alert address is still a placeholder. The restore
script verifies the sidecar, refuses the live `goat-it` database and the MongoDB system databases.

A monthly cron restores the newest local preproduction archive into a throwaway `--network none`
container, verifies the collection counts and migration, and writes a result the nightly audit reads.
The encrypted off-site copy still needs the age identity, so it is covered by the quarterly manual
drill instead. See the [runbook](docs/runbook.md#7-mongodb-backups) for both procedures and the
[backup reference](host/backup/README.md) for key handling.

## <a name="security">🛡️ Security</a>

This repository contains **no real secret values**. The public-repository controls are part of the
security model:

- Secret scanning runs on the full history, issues and pull requests; push protection is enabled.
- CodeQL analyses the workflows and the Python helper; private vulnerability reporting is enabled.
- Renovate owns dependency and pin updates; Dependabot alerts are a passive second signal, and
  Dependabot security updates are disabled to avoid duplicate pull requests.
- Fork pull requests require approval before workflows run, and workflows use read-only tokens.
- The `main` ruleset requires the validation checks; production config deploys are a manual dispatch
  with a typed 40-character SHA and the 10-minute wait timer, while production service deploys only
  accept release tags and are gated by the kill switch, the broker and the same timer.

The full threat model, the controls and the accepted risks are in
[docs/security-model.md](docs/security-model.md). In particular:

- `admin.goat-it.fr` is protected by Basic Auth and a per-IP rate limit.
- `admin.staging.goat-it.fr` is **intentionally unauthenticated** so contributors can explore the
  preproduction admin. It holds no production data; never restore production data into
  preproduction. It is rate-limited at the Nginx edge. See
  [accepted risks](docs/security-model.md#accepted-risks).
- MongoDB requires SCRAM authentication and is reachable only from the API over the internal
  backend network; the web containers cannot resolve it. The root credentials stay in mode-600 host
  files and mode-0400 container secret files, and the API uses a least-privilege application user.

Report a vulnerability through the private channel described in [SECURITY.md](SECURITY.md); do not
open a public issue with exploit details.

## <a name="cicd">🐙 CI/CD</a>

| Workflow | Trigger | Purpose |
|---|---|---|
| `validate.yml` | Pull request, push to `main` (paths not covered below), weekly, manual, reusable | Workflow lint and zizmor, tracked-file and env guards, ShellCheck, script tests, Compose and consistency checks, Nginx `nginx -t`, secret scan |
| `deploy-preproduction.yml` | Push to `main` (config paths), manual | Validate, then deploy that exact commit to preproduction |
| `deploy-production.yml` | Manual dispatch with a typed `sha` | Validate, then deploy that commit to production; it must be the tip of `main` |
| `deploy-service.yml` | Manual dispatch, normally triggered by an app release | Deploy one application service and image tag to one environment; production accepts only `vX.Y.Z`; records history |
| `operations-audit.yml` | Daily 04:37 UTC, manual | Read-only checks on the VPS (public endpoints, loopback health, TLS expiry and protocol versions, DNS, off-site archive age and size, disks, secret-file modes, fail2ban, firewall, public listeners, swap, memory pressure, pending reboot, nginx updates, timezone, large logs, journald, logrotate, Docker disk/prune record (72-hour warning) and Docker updates, recent restarts); keeps at most one `ops audit` failure issue and one `ops warning` issue open |

- Both config and service deploy jobs require the repository variable
  `INFRA_DEPLOY_ENABLED=true`; it is enabled (set it to `false` to pause CI deployments). The switch
  is repo-level, so it works in a job condition; it does not cover the read-only nightly audit. A
  paused service dispatch is accepted and its deploy jobs are skipped, and GitHub reports a skipped
  job as successful, so the VPS `deploy-history.log` remains the source of truth. The deploy jobs
  only run from `main`, and the VPS re-checks that the commit is on `origin/main`.
- Production is manual for config deploys: dispatch `deploy-production.yml` from `main` with the
  full 40-character tip SHA. Service deploys are release-driven and gated by the `vX.Y.Z` allow-list,
  the kill switch, `--require-tip` in the broker and the 10-minute wait timer.
- Required secrets: `PREPRODUCTION_SERVER_SSH_{PRIVATE_KEY,USER,ADDRESS,KNOWN_HOSTS}` and
  `PRODUCTION_SERVER_SSH_{PRIVATE_KEY,USER,ADDRESS,KNOWN_HOSTS}`. Use a dedicated key for this
  repository. Both CI keys are forced-command keys: the VPS runs the root-owned dispatcher
  `/home/debian/goat-it-bin/ssh-entrypoint.sh`, which accepts only `deploy`, `audit` and
  `audit-tail` (see [docs/runbook.md](docs/runbook.md) § 6).
- Deploy workflows share one concurrency group per environment (`deploy-production`,
  `deploy-preproduction`) with `cancel-in-progress: false` and `queue: max`, so a stack and a
  service dispatch queue instead of replacing each other; the VPS deploy lock is the final
  serialization.
- The `goat-it-shepherd` App secrets are `GOAT_IT_SHEPHERD_CLIENT_ID` (the App's **Client ID**, not
  the App ID) and `GOAT_IT_SHEPHERD_PRIVATE_KEY`. Each application repository uses the App to mint
  a short-lived installation token for the broker dispatch. Only this repository holds the VPS SSH
  keys. This repository also mints the same App token for the nightly operations audit, scoped to
  `issues: write` only.
- The public-repository controls and the production gate are documented in
  [docs/security-model.md](docs/security-model.md). The production wait timer is configured on the
  GitHub environment, not in this repository.

## <a name="documentation">📚 Documentation</a>

- **[Architecture](docs/architecture.md)** — runtime and change-flow diagrams, glossary and what lives where.
- **[Security model](docs/security-model.md)** — threats, controls, accepted risks and known gaps.
- **[DNS](docs/dns.md)** — zone records, the nightly verifier and the VPS replacement procedure.
- **[Runbook](docs/runbook.md)** — deploy, rollback, Nginx, secrets, backups, audit, disaster recovery and troubleshooting.
- **[Scripts guide](scripts/README.md)** — every script, its guarantees and the common commands.
- **[Host references](host/README.md)** — SSH, fail2ban, logrotate, journald, swap, firewall, Docker and cron references.
- **[Off-site backups](host/backup/README.md)** — B2, age, rclone, alerting and the restore drill.
- **[Security policy](SECURITY.md)** — supported versions, private reporting and the response target.
- **[Contributing](.github/CONTRIBUTING.md)** — branch rules, local checks and the security rules for pull requests.
- **[Code of Conduct](CODE_OF_CONDUCT.md)** — community expectations and enforcement.

## <a name="license">©️ License</a>

[![GitHub license](https://img.shields.io/github/license/antoinezanardi/goat-it-infra.svg)](https://github.com/antoinezanardi/goat-it-infra/blob/main/LICENSE)

This project is licensed under the **[MIT License](./LICENSE)**.

## <a name="maintainer">❤️ Maintainer</a>

Maintained by [Antoine Zanardi](https://github.com/antoinezanardi). Contributions are welcome: read
the [contributing guide](.github/CONTRIBUTING.md), the [security policy](SECURITY.md) and the
[Code of Conduct](CODE_OF_CONDUCT.md) first.
