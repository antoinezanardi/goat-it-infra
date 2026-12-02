# Goat It Infrastructure

Private source of truth for the Goat It runtime configuration on the `werewolves-assistant` VPS.

> **Status:** initial import complete. The VPS has **not** been modified by this repository yet.
> The first VPS-touching phase is [#2](https://github.com/antoinezanardi/goat-it-infra/issues/2).

## Scope

This repository owns:

- Docker Compose stacks for `production` and `preproduction`.
- The six Goat It Nginx virtual hosts.
- Deployment, health-check, Nginx apply, MongoDB backup and restore scripts.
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
| Preproduction | `goat-it-preproduction` | `compose/preproduction/docker-compose.yml` | `staging.goat-it.fr`, `admin.staging.goat-it.fr`, `api.staging.goat-it.fr` |

## Services

| Service | Container (prod / preprod) | Loopback port | Health check |
|---|---|---|---|
| `api` | `goat-it-api-production` / `goat-it-api-preproduction` | `9696` / `9494` | `GET /health` |
| `web-admin` | `goat-it-web-admin-production` / `goat-it-web-admin-preproduction` | `3006` / `3004` | `GET /` |
| `web-game` | `goat-it-web-game-production` / `goat-it-web-game-preproduction` | `3007` / `3005` | `GET /healthz` |
| `mongodb` | `goat-it-mongodb-production` / `goat-it-mongodb-preproduction` | internal only | `mongosh` ping |

## Layout

```text
compose/                  Production and preproduction stacks
env/                      Committed example files; real files live on the VPS
nginx/sites-available/    The six Goat It virtual hosts
scripts/                  Deploy, health-check, Nginx and backup tooling
host/                     Host-level references (fail2ban, cron, optional sudoers)
docs/                     Runbook, cutover checklist and operational notes
.github/                  Validation and deployment workflows
```

## Secrets

Real values live only on the VPS:

| Environment | File |
|---|---|
| Production | `/home/debian/goat-it-secrets/production.env` |
| Preproduction | `/home/debian/goat-it-secrets/preproduction.env` |

- Files are owned by the deploy user and use mode `600`.
- Copy the matching `env/*.env.example`, fill in the values, then run `chmod 600`.
- Never commit the real file, its values, TLS material or database dumps.
- `deploy-stack.sh` and `deploy-service.sh` load the file with `docker compose --env-file`.
- Compose uses `${VAR:?}` for every required value, so a missing variable stops the deployment
  before any container is touched.

The example files document these variables:

| Variable | Purpose |
|---|---|
| `API_TAG`, `WEB_ADMIN_TAG`, `WEB_GAME_TAG` | Image tags to run |
| `API_KEY_HMAC_SECRET` | API key signing secret |
| `ADMIN_API_KEY`, `GAME_API_KEY` | API authentication keys |
| `SENTRY_DSN` | API Sentry DSN |
| `NUXT_PUBLIC_SENTRY_DSN` | Web-game Sentry DSN |

## Deploying

All commands run on the VPS as the deploy user, from `/home/debian/goat-it-infra`.

### Apply a configuration change

```bash
./scripts/sync-checkout.sh          # only when running manually
./scripts/deploy-stack.sh preproduction
./scripts/deploy-stack.sh production
```

`deploy-stack.sh` validates the Compose model, runs
`docker compose up -d --remove-orphans`, and checks health. It deliberately does **not** pull
images and does **not** run `docker compose down`, so only changed containers are recreated.

### Deploy one application image

```bash
./scripts/deploy-service.sh production api 1.2.3
./scripts/deploy-service.sh preproduction web-game develop
```

The third argument is optional; without it the tag from the environment file is used. The script
pulls only the target image and recreates only that service with `--no-deps`.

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
Nginx only if the test passes, and restores the previous files on failure. It only manages the six
Goat It vhosts; `werewolves-assistant` vhosts are untouched.

### Backups

```bash
./scripts/backup-mongodb.sh production
./scripts/restore-mongodb.sh production /home/debian/backups/goat-it/production/backup.archive.gz goat-it-restore
```

The restore script refuses to target the live `goat-it` database by default. See the
[runbook](docs/runbook.md) for the manual production restore procedure.

## CI/CD

| Workflow | Trigger | Purpose |
|---|---|---|
| `validate.yml` | Pull request, manual, reusable | Compose, ShellCheck, Nginx syntax and secret scan |
| `deploy-preproduction.yml` | Push to `main` (config paths) | Validate, sync the VPS checkout, deploy preproduction |
| `deploy-production.yml` | Manual dispatch | Validate, sync the VPS checkout, deploy production |

Both deploy jobs are guarded by the repository variable `INFRA_DEPLOY_ENABLED`. It must be
`true` before any workflow is allowed to touch the VPS. Keep it unset until the phase 4
environment and SSH secrets are configured.

Required repository/environment secrets:

| Secret | Used by |
|---|---|
| `PREPRODUCTION_SERVER_SSH_PRIVATE_KEY` | Preproduction deploy |
| `PREPRODUCTION_SERVER_SSH_USER` | Preproduction deploy |
| `PREPRODUCTION_SERVER_SSH_ADDRESS` | Preproduction deploy |
| `PREPRODUCTION_SERVER_SSH_KNOWN_HOSTS` | Preproduction deploy |
| `PRODUCTION_SERVER_SSH_PRIVATE_KEY` | Production deploy |
| `PRODUCTION_SERVER_SSH_USER` | Production deploy |
| `PRODUCTION_SERVER_SSH_ADDRESS` | Production deploy |
| `PRODUCTION_SERVER_SSH_KNOWN_HOSTS` | Production deploy |

Use a dedicated key for this repository. The production workflow declares the `production`
GitHub environment; configure a required reviewer there.

## Phase tracking

| Phase | Issue |
|---|---|
| 1 — Repository bootstrap | [#1](https://github.com/antoinezanardi/goat-it-infra/issues/1) |
| 2 — VPS cutover | [#2](https://github.com/antoinezanardi/goat-it-infra/issues/2) |
| 3 — Nginx apply automation | [#3](https://github.com/antoinezanardi/goat-it-infra/issues/3) |
| 4 — Config-only deploy workflows | [#4](https://github.com/antoinezanardi/goat-it-infra/issues/4) |
| 5 — Service-scoped app deploys | [#5](https://github.com/antoinezanardi/goat-it-infra/issues/5) |
| 6 — Hardening | [#6](https://github.com/antoinezanardi/goat-it-infra/issues/6) |
| 7 — App repository docs and cleanup | [#7](https://github.com/antoinezanardi/goat-it-infra/issues/7) |

## Security notes

- Host Nginx is shared with `werewolves-assistant`; never replace or delete unrelated vhosts.
- `TRUST_PROXY` is coupled to the Docker network gateway: `172.19.0.1` for production and
  `172.18.0.1` for preproduction. Changing the Compose subnet requires updating the API value.
- The API vhost overwrites `X-Forwarded-For` with `$remote_addr`; keep that behavior.
- `admin.staging.goat-it.fr` is currently unprotected. This is tracked in phase 6.
- The web-admin and web-game healthchecks currently resolve `localhost` to IPv6 while the
  applications listen on IPv4. The deploy scripts do not use `--wait` yet; phase 6 fixes this.
- MongoDB has no authentication and is reachable only from the Compose network. Phase 6 covers
  whether to add credentials.
- Container log rotation is not configured yet. Phase 6 adds it.

## Related repositories

- [`goat-it-api`](https://github.com/antoinezanardi/goat-it-api)
- [`goat-it-web-admin`](https://github.com/antoinezanardi/goat-it-web-admin)
- [`goat-it-web-game`](https://github.com/antoinezanardi/goat-it-web-game)
