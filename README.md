# Goat It Infrastructure

Private source of truth for the Goat It runtime configuration on the `werewolves-assistant` VPS.

> **Status:** phase 2 cutover and phase 7 cleanup complete (2026-12-08). Production and
> preproduction run this configuration from `/home/debian/goat-it-infra`; the legacy
> `/home/debian/goat-it` directory was removed after the encrypted pre-cutover archive was verified.

Start with [docs/architecture.md](docs/architecture.md) (diagrams and glossary) and
[docs/security-model.md](docs/security-model.md) (what protects what, and known gaps).

## Scope

This repository owns:

- Docker Compose stacks for `production` and `preproduction`.
- The six Goat It Nginx virtual hosts.
- Deployment, health-check, Nginx apply, MongoDB backup and restore scripts, with tests.
- Host configuration references for fail2ban, cron and an optional sudoers rule.
- Validation and config-only deployment workflows.

This repository does **not** own:

- Application source code or Dockerfiles (`goat-it-api`, `goat-it-web-admin`, `goat-it-web-game`).
- Docker image builds and releases; those stay in each application repository.
- TLS certificates and private keys; `/etc/letsencrypt` stays on the VPS.
- MongoDB data.
- Real secret values.

`web-admin` is the admin UI and the server-side BFF for admin operations. If a dedicated BFF
service is introduced, add it here and to both Compose stacks.

## Environments

| Environment | Compose project | Compose file | Public domains |
|---|---|---|---|
| Production | `goat-it-production` | `compose/production/docker-compose.yml` | `goat-it.fr`, `admin.goat-it.fr`, `api.goat-it.fr` |
| Preproduction (a.k.a. staging) | `goat-it-preproduction` | `compose/preproduction/docker-compose.yml` | `staging.goat-it.fr`, `admin.staging.goat-it.fr`, `api.staging.goat-it.fr` |

## Services

| Service | Container (prod / preprod) | Loopback port | `health-check.sh` probe |
|---|---|---|---|
| `api` | `goat-it-api-production` / `goat-it-api-preproduction` | `9696` / `9494` | `GET /health` (readiness) |
| `web-admin` | `goat-it-web-admin-production` / `goat-it-web-admin-preproduction` | `3006` / `3004` | `GET /` |
| `web-game` | `goat-it-web-game-production` / `goat-it-web-game-preproduction` | `3007` / `3005` | `GET /healthz` |
| `mongodb` | `goat-it-mongodb-production` / `goat-it-mongodb-preproduction` | internal only | `mongosh` ping |

The ports, container names and vhosts above are defined once in `scripts/lib/common.sh`;
`scripts/check-consistency.sh` fails CI if Compose or Nginx disagree.

## Layout

```text
compose/                  Production and preproduction stacks
env/                      Committed example files (placeholders only); real files live on the VPS
nginx/sites-available/    The six Goat It virtual hosts
scripts/                  Deploy, health-check, Nginx, backup tooling and CI guards (lib/ = shared helpers)
tests/                    Script tests, run in a disposable container (tests/run.sh)
host/                     Host-level references (fail2ban, cron, optional sudoers)
docs/                     Architecture, security model, runbook, cutover checklist
.githooks/                Local pre-commit / pre-push guards (make hooks)
.github/                  Validation and deployment workflows, Renovate, PR template
```

## Local checks

```bash
make hooks     # once: install the pre-commit (secret scan) and pre-push guards
make check     # everything CI runs: guards, ShellCheck, actionlint, nginx -t, tests, gitleaks
```

`make check` needs Docker, `jq`, `openssl` and `python3`. See `make help` for single targets.

## Secrets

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
  placeholders are deliberately invalid for the applications and the scripts refuse to deploy
  while one remains. Use different values in production and preproduction.
- Never commit the real file, its values, TLS material, `.htpasswd` files or database dumps. The
  `.gitignore`, the CI guards and the pre-commit hook all enforce this.
- The scripts pass the file with `docker compose --env-file`; Compose uses `${VAR:?}` for every
  required value, so a missing variable stops the deployment before any container is touched.

| Variable | Purpose |
|---|---|
| `API_TAG`, `WEB_ADMIN_TAG`, `WEB_GAME_TAG` | Image tags to run (an explicit tag deployed with `deploy-service.sh` takes precedence, see below) |
| `API_KEY_HMAC_SECRET` | API key signing secret (min. 32 characters) |
| `ADMIN_API_KEY`, `GAME_API_KEY` | API authentication keys (min. 24 characters, must differ) |
| `SENTRY_DSN` | API Sentry DSN |
| `NUXT_PUBLIC_SENTRY_DSN` | Web-game Sentry DSN |

## Deploying

All commands run on the VPS as the deploy user, from `/home/debian/goat-it-infra`. Every run takes
the global deploy lock (waiting up to `GOAT_IT_DEPLOY_LOCK_TIMEOUT`, default 600s), checks the
secrets file, and appends to `/home/debian/goat-it-state/deploy-history.log`.

### Apply a configuration change

```bash
./scripts/sync-checkout.sh                      # tip of origin/main (or: <sha>, --require-tip <sha>)
./scripts/deploy-stack.sh preproduction
./scripts/deploy-stack.sh production
```

`deploy-stack.sh` validates the Compose model, verifies MongoDB, takes a verified backup, applies
pending API migrations, runs `docker compose up -d --remove-orphans`, and checks health. It does
**not** pull images (unless you pass `--pull`, which pulls only `api`, `web-admin` and `web-game`,
never MongoDB) and never runs `docker compose down`, so only changed containers are recreated. A
failed backup or migration stops the deploy before the API is recreated.

### Deploy one application image

```bash
./scripts/deploy-service.sh production api 1.2.3
./scripts/deploy-service.sh preproduction web-game develop
```

The third argument is optional; without it the tag already in effect is used. The script pulls
only the target image and recreates only that service with `--no-deps`. An `api` deploy also takes
a verified backup and applies pending migrations first; `web-admin` and `web-game` never migrate.
When the service is healthy, the tag is recorded in `/home/debian/goat-it-state/<environment>.images.env`, which
later `deploy-stack.sh` runs load after the secrets file. A rollback is therefore not undone by
the next configuration deploy.

If the post-deploy gate fails, the script redeploys the previously running image for that service,
pinned to its registry digest, re-checks health and exits non-zero; the broker stays red. An API
deploy that applied a migration skips this automatic rollback. `GOAT_IT_DEPLOY_WAIT_TIMEOUT`
(default 180) bounds the wait.

### From an application release

An app release triggers `deploy-service.yml` in this repository through an app-repository dispatch
credential: the API uses a short-lived `goat-it-shepherd` installation token; web-admin and web-game
still use `INFRA_DEPLOY_TOKEN` until Phase 3. The workflow dispatches one service and tag to the
matching environment, waits for the deploy run, and then the app workflow runs its public health
check. The broker runs `deploy-broker.sh`, which holds the deploy lock across the checkout sync and
the deploy, so concurrent releases queue instead of racing the shared checkout. Only this repository
holds the VPS SSH keys; the manual command above remains for break-glass.

The broker also publishes a `deploy-summary` artifact on every run: environment, service, requested
tag, deployed tag and manifest digest, health, migrations, rollback details and the matching audit
lines. The app repositories consume it for GitHub Deployments. The VPS `deploy-history.log` remains
the source of truth.

### Health checks

```bash
./scripts/health-check.sh production
./scripts/health-check.sh production api
```

### Nginx

```bash
sudo ./scripts/apply-nginx.sh --dry-run
sudo ./scripts/apply-nginx.sh
```

The script backs up the current files, installs the repository versions, runs `nginx -t`, reloads
Nginx only if the test passes, and restores the previous files on failure (covered by a test).
It only manages the six Goat It vhosts; `werewolves-assistant` vhosts are untouched.

### Backups

```bash
./scripts/backup-mongodb.sh production
./scripts/restore-mongodb.sh production /home/debian/backups/goat-it/production/backup.archive.gz goat-it-restore
```

Backups are private (`600`), verified with `gzip -t`, pruned by age and count after the new backup
is verified. A VPS-only `/home/debian/goat-it-secrets/backup.env` (mode `600`) enables the encrypted
off-site copy: the post hook encrypts the archive with `age` using a public key only and uploads it
to Backblaze B2 with `rclone`, and a healthchecks.io dead-man's switch is pinged only after a
verified upload, and it emails the maintainer when a backup stops. The daily cron at 03:15/03:20 UTC
writes both environments through `backup-alert.sh`; failures are also logged and mailed to the local
`debian` mailbox. The restore script refuses to target the live `goat-it` database. See the
[runbook](docs/runbook.md) for the off-site layout and the
[backup reference](host/backup/README.md) for key handling and the restore drill.

## CI/CD

| Workflow | Trigger | Purpose |
|---|---|---|
| `validate.yml` | Pull request, push to `main` (paths not covered below), weekly, manual, reusable | Workflow lint and zizmor, tracked-file and env guards, ShellCheck, script tests, Compose and consistency checks, Nginx `nginx -t`, secret scan |
| `deploy-preproduction.yml` | Push to `main` (config paths), manual | Validate, then deploy that exact commit to preproduction |
| `deploy-production.yml` | Manual dispatch with a typed `sha` | Validate, then deploy that commit to production; it must be the tip of `main` |
| `deploy-service.yml` | Manual dispatch, normally triggered by an app release | Deploy one application service and image tag to one environment; validates the tag and records history |
| `operations-audit.yml` | Daily 04:37 UTC, manual | Read-only checks on the VPS (health, TLS expiry, off-site backup age, disk, restarts); keeps one `ops audit` issue open while a check fails |

- Both deploy jobs require the repository variable `INFRA_DEPLOY_ENABLED=true`; it is enabled
  (set it to `false` to pause CI deployments). They only run from `main`, and the VPS re-checks
  that the commit is on `origin/main`.
- Required secrets: `PREPRODUCTION_SERVER_SSH_{PRIVATE_KEY,USER,ADDRESS,KNOWN_HOSTS}` and
  `PRODUCTION_SERVER_SSH_{PRIVATE_KEY,USER,ADDRESS,KNOWN_HOSTS}`. Use a dedicated key for this
  repository.
- Each application repository needs a broker dispatch credential: the API uses the
  `goat-it-shepherd` GitHub App with a short-lived installation token; web-admin and web-game still
  use an `INFRA_DEPLOY_TOKEN` secret until Phase 3. Only this repository holds the VPS SSH keys.
  This repository also mints the same App token for the nightly operations audit, scoped to
  `issues: write` only.
- GitHub environments protect **less** than you might expect on a private repository: required
  reviewers are unavailable below GitHub Enterprise, so the production gate is the PR merged to
  `main` plus the manual dispatch with a typed SHA. Details in
  [docs/security-model.md](docs/security-model.md).

## Phase tracking

| Phase | Issue |
|---|---|
| 1 — Repository bootstrap | [#1](https://github.com/antoinezanardi/goat-it-infra/issues/1) |
| 2 — VPS cutover (done 2026-12-08) | [#2](https://github.com/antoinezanardi/goat-it-infra/issues/2) |
| 3 — Nginx apply automation | [#3](https://github.com/antoinezanardi/goat-it-infra/issues/3) |
| 4 — Config-only deploy workflows (done 2026-12-08) | [#4](https://github.com/antoinezanardi/goat-it-infra/issues/4) |
| 5 — Service-scoped app deploys | [#5](https://github.com/antoinezanardi/goat-it-infra/issues/5) |
| 6 — Hardening (done 2026-12-08; follow-ups [#23](https://github.com/antoinezanardi/goat-it-infra/issues/23), [#25](https://github.com/antoinezanardi/goat-it-infra/issues/25)) | [#6](https://github.com/antoinezanardi/goat-it-infra/issues/6) |
| 7 — App repository docs and cleanup | [#7](https://github.com/antoinezanardi/goat-it-infra/issues/7) |

## Security notes

The full model is in [docs/security-model.md](docs/security-model.md). Things to keep in mind:

- Host Nginx is shared with `werewolves-assistant`; never replace or delete unrelated vhosts.
- `TRUST_PROXY` is coupled to the Docker network gateway: `172.19.0.1` for production and
  `172.18.0.1` for preproduction. CI fails if they diverge; changing a Compose subnet requires
  updating the API value.
- The API vhost overwrites `X-Forwarded-For` with `$remote_addr`; keep that behavior.
- `admin.staging.goat-it.fr` is intentionally public so contributors can test it. Never restore
  production data into preproduction; the vhost is not an access boundary.
- The web-admin and web-game image healthchecks resolve `localhost` to IPv6 while the applications
  listen on IPv4; the Compose files override them with `127.0.0.1` probes. The deploy scripts use
  `docker compose up --wait --wait-timeout 180`, so a container that never becomes healthy fails
  the deploy.
- MongoDB has no authentication and the API has no variable to authenticate with; it is reachable
  only from the Compose network. Adding credentials needs an API change first (phase 6).
- MongoDB runs `mongo:9.0.8` (tag and digest) on both environments, upgraded from `8.2.9` through
  `8.3.17` because MongoDB 9.0 only upgrades from 8.3 or 8.0. FCV is `9.0` on both; the rehearsal,
  FCV steps and rollback are in the
  [runbook](docs/runbook.md#major-version-upgrades-and-fcv) and tracked in
  [#15](https://github.com/antoinezanardi/goat-it-infra/issues/15).
- Container logs are bounded (10 MB x 3 per container) and containers run with `no-new-privileges`.
  Memory/CPU limits, read-only root filesystems and network segmentation are phase 6 items.

## Related repositories

- [`goat-it-api`](https://github.com/antoinezanardi/goat-it-api)
- [`goat-it-web-admin`](https://github.com/antoinezanardi/goat-it-web-admin)
- [`goat-it-web-game`](https://github.com/antoinezanardi/goat-it-web-game)
