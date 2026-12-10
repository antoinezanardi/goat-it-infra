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
    game --> api
    admin --> api
    api --> mongo[(mongodb<br/>no published port)]
  end
```

- Two independent stacks share the host: `production` and `preproduction` (ports are
  production / preproduction). Each has its own Docker network, subnet and MongoDB volume.
- Only Nginx is exposed. Every container port is published on `127.0.0.1` only, and MongoDB
  publishes nothing. `scripts/check-consistency.sh` enforces this in CI.
- `web-admin` and `web-game` run server-side (Nuxt/Nitro) and call the API over the internal
  network; their API keys never reach a browser.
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
  pre -->|SSH| vps[(VPS)]
  prod -->|SSH| vps
  vps --> sync[sync-checkout.sh<br/>commit must be on main]
  sync --> stack[deploy-stack.sh<br/>checks, lock, audit log]
```

- Application images are built and released in the application repositories. This repository
  only decides how they run.
- An application release triggers `deploy-service.yml` in this repository through an app-repository
  dispatch credential: the API uses a short-lived `goat-it-shepherd` installation token; web-admin
  and web-game still use `INFRA_DEPLOY_TOKEN` until Phase 3. Only this repository holds the VPS SSH
  keys. The broker syncs the checkout and runs `deploy-service.sh` for one service.
- `deploy-stack.sh` and an `api` service deploy verify MongoDB, take a verified backup and apply
  pending API migrations before recreating the API. A failed backup or migration stops before the
  old API container is replaced.
- A service deploy captures the running image before pulling. If `up --wait` or `health-check.sh`
  fails, it redeploys that image for the affected service only, pinned to
  `<tag>@sha256:<registry-manifest>`, re-asserts health and exits non-zero. The broker stays red.
  API deploys that applied a migration skip the automatic rollback and escalate instead.
- The broker runs `deploy-broker.sh`, which holds the global deploy lock across `sync-checkout.sh`
  and the deploy. A second run waits up to `GOAT_IT_DEPLOY_LOCK_TIMEOUT` (default 600s) and is
  audited; the shared checkout cannot change under a running deploy. Production and preproduction
  serialize.
- The broker audits the caller correlation ID and publishes a `deploy-summary` artifact
  (`deploy-summary.json`) on every run: environment, service, requested tag, deployed digest,
  health, migrations, rollback and the matching audit lines. `deploy-service.sh` audits the target
  digest on success. The app repositories consume the artifact for informational GitHub Deployments;
  the VPS `deploy-history.log` remains the source of truth.
- The deploy jobs require the repository variable `INFRA_DEPLOY_ENABLED=true`; production is
  always manual.
- The `production` GitHub environment has a 10-minute wait timer: the job waits before it starts,
  then deploys. The nightly operations audit shares the environment and starts around 04:47 UTC.

## What lives where

| Thing | Location | In Git? |
|---|---|---|
| Compose stacks, Nginx vhosts, scripts, workflows | this repository | yes |
| Secrets (`production.env`, `preproduction.env`) | `/home/debian/goat-it-secrets/` | never |
| Deployed image tags, deployment history, lock | `/home/debian/goat-it-state/` | never |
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
