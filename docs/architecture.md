# Architecture

How a request reaches Goat It, and how a change reaches the VPS. Everything runs on a shared VPS
that also hosts another project.

## Runtime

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

- Two independent stacks share the host: `production` and `preproduction` (ports are
  production / preproduction). Each has its own edge bridge, internal backend bridge, subnets and
  MongoDB volume.
- Only Nginx is exposed. Every container port is published on `127.0.0.1` only, and MongoDB
  publishes nothing. `scripts/check-consistency.sh` enforces this in CI.
- `web-admin` and `web-game` run server-side (Nuxt/Nitro) and call the API over the **edge**
  network; their API keys never reach a browser. MongoDB is attached to the **backend** network
  only, and the web containers cannot resolve or reach it. The backend is `internal: true`: it has
  no default route, so the API keeps its outbound path through the edge. MongoDB requires SCRAM
  authentication; its root credentials are delivered through mode-0400 environment-backed secret
  files and the API connects as a `readWrite` user on `goat-it`.
- `scripts/check-network-subnets.sh` runs before a stack deploy and refuses a subnet overlap with
  the co-located project. `TRUST_PROXY` is the edge gateway, never the backend gateway.
- Every service has explicit memory, CPU and PID limits, `init: true` and a stop grace period. The
  app containers run as `1000:1000` with a read-only root, `cap_drop: [ALL]` and a 64 MiB `/tmp`
  tmpfs; MongoDB runs as `999:999` with `cap_drop: [ALL]` and a 0.6 GiB WiredTiger cache.
  `scripts/check-consistency.sh` enforces the profile. See
  [container runtime limits](security-model.md#container-runtime-limits).
- `admin.staging.goat-it.fr` is intentionally unauthenticated for contributor testing; it is
  preproduction only and must never hold production data. See
  [accepted risks](security-model.md#accepted-risks).

## Change flow

```mermaid
flowchart LR
  dev[Local commit<br/>pre-commit: secret scan] --> pr[Pull request]
  pr --> ci[validate.yml<br/>lint, tests, nginx -t, gitleaks]
  ci --> main[main]
  main -->|push| pre[deploy-preproduction.yml]
  main -.->|manual dispatch + typed SHA| prod[deploy-production.yml]
  main -.->|app release + vX.Y.Z tag| svc[deploy-service.yml]
  pre -->|SSH forced command| vps[(VPS)]
  prod -->|SSH forced command| vps
  svc -->|SSH through the restricted dispatcher| vps
  vps --> sync[sync-checkout.sh<br/>commit must be on main]
  sync --> stack[deploy-stack.sh<br/>checks, lock, audit log]
```

- Application images are built and released in the application repositories. This repository
  only decides how they run. Production app images only accept `vX.Y.Z` release tags; preproduction
  keeps development tags.
- An application release triggers `deploy-service.yml` in this repository through a short-lived
  `goat-it-shepherd` installation token minted by the application workflow. Only this repository
  holds the VPS SSH keys. The kill switch and the production tag allow-list are checked by the
  workflow; the broker repeats the tag check and requires `--require-tip` for production. The broker
  syncs the checkout and runs `deploy-service.sh` for one service.
- `deploy-stack.sh` and an `api` service deploy verify MongoDB, take a verified backup and apply
  pending API migrations before recreating the API. The migration holds the per-environment backup
  lock from after the backup through the migration, so a backup cannot sample the migration state
  and dump on either side of it, and cannot be interrupted by the MongoDB reattachment. A failed
  backup or migration stops before the old API container is replaced. On the one-time authentication
  transition, the deploy verifies the configured user credentials on the running instance, recreates
  MongoDB with `--auth` after the verified backup and before the migrations, and refuses when a user
  is missing or a password does not match. A stack deploy with no MongoDB container starts MongoDB
  alone, audits the first-boot probe, provisions the application user with the root credentials
  created by the image, then backs up and migrates the healthy database before starting the rest of
  the stack. Before migrations, an authenticated deploy also provisions the configured application
  user when it is missing and leaves an existing user untouched. A production config deploy also
  refuses a recorded app digest that no longer matches the local image; a config deploy in either
  environment refuses an unplanned MongoDB image change.
- A service deploy captures the running image before pulling. If `up --wait` or `health-check.sh`
  fails, it redeploys that image for the affected service only, pinned to
  `<tag>@sha256:<registry-manifest>`, re-asserts health and exits non-zero. The broker stays red.
  A previous rollback is digest-pinned and remains a valid rollback target. API deploys that applied
  a migration skip the automatic rollback and escalate instead.
- Both CI deploy keys are forced-command keys. sshd runs only the root-owned
  `/home/debian/goat-it-bin/ssh-entrypoint.sh`, which accepts `deploy`, `audit` and `audit-tail`,
  validates the arguments, adds `--require-tip` for production and execs the broker or the audit
  script. A stolen CI key cannot get a shell. The dispatcher is installed from
  `scripts/ssh-entrypoint.sh`; see the runbook.
- The broker runs `deploy-broker.sh`, which holds the global deploy lock across `sync-checkout.sh`
  and the deploy. A second run waits up to `GOAT_IT_DEPLOY_LOCK_TIMEOUT` (default 600s) and is
  audited; the shared checkout cannot change under a running deploy. Production and preproduction
  serialize. The broker passes the deploy-lock descriptor to its direct workers so the lock outlives
  a broker exit; the per-environment backup lock stays effective.
- The broker audits the caller correlation ID and publishes a `deploy-summary` artifact
  (`deploy-summary.json`) on every service deploy: environment, service, requested tag, deployed
  digest, health, migrations, rollback and the matching audit lines. Config deploys do not publish
  it. `deploy-service.sh` records the healthy tag and digest, and audits the target digest on
  success. The app repositories consume the artifact for informational GitHub Deployments; the VPS
  `deploy-history.log` remains the source of truth. Security refusals are audited with
  `REJECTED reason=...` and never include the rejected value.
- The deploy jobs require the repository variable `INFRA_DEPLOY_ENABLED=true`; the read-only nightly
  audit is exempt. Production config deploys are always manual with a typed 40-character SHA;
  production service deploys are release-driven with a `vX.Y.Z` tag and `--require-tip`.
- The `production` GitHub environment has a 10-minute wait timer: the job waits before it starts,
  then deploys. The nightly operations audit shares the environment and starts around 04:47 UTC.

## What lives where

| Thing | Location | In Git? |
|---|---|---|
| Compose stacks, Nginx vhosts and shared snippets, scripts, workflows | this repository | yes |
| Secrets (`production.env`, `preproduction.env`, including the MongoDB credentials) | `/home/debian/goat-it-secrets/` | never |
| Deployed image tags, deployment history, lock, restore-test result | `/home/debian/goat-it-state/` | never |
| TLS certificates and keys | `/etc/letsencrypt/` | never |
| Basic Auth file for the admin vhost | `/etc/nginx/.htpasswd_admin` | never |
| MongoDB data | Docker volumes | never |
| MongoDB backups | `/home/debian/backups/goat-it/<environment>/` | never |

## Glossary

- **preproduction** and **staging** are the same environment: the Compose project, secrets and
  scripts say `preproduction`; the domains, Sentry environment and `NUXT_SITE_ENV` say `staging`.
- **Liveness vs readiness**: the container healthchecks (and `depends_on`) use the API's
  liveness endpoint `GET /`. `scripts/health-check.sh` uses the readiness endpoint `GET /health`
  (which also checks MongoDB). The API documents why the two must stay separate.
- **Config deploy** (`deploy-stack.sh`) applies this repository's configuration.
  **Service deploy** (`deploy-service.sh`) rolls out one application image.
