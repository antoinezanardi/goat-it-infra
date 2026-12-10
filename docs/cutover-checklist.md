# VPS Cutover Checklist

> **Status:** executed on 2026-12-08 for preproduction and production. Keep this checklist as the
> historical record; the checkboxes below record the original plan. The legacy
> `/home/debian/goat-it/` directory was removed on 2026-12-08 after the encrypted archive was
> verified.
>
> **Result:** production uses the pinned `v1.27.0` / `v1.11.0` / `v1.11.0` images, preproduction
> uses `develop`, and both MongoDB instances were cut over on `8.2.9` (later upgraded through
> `8.3.17` to `9.0.8` in [#15](https://github.com/antoinezanardi/goat-it-infra/issues/15)). The new
> secret files are mode `600` in `700` directories. The compatibility wrappers call
> `deploy-stack.sh --pull`, and a config-only deploy recreated no containers. A preproduction
> rollback to the old Compose file was rehearsed and then reversed. See the 2026-12-08 comment on
> [#2](https://github.com/antoinezanardi/goat-it-infra/issues/2)
> for the detailed state; the encrypted pre-cutover archive is stored off-server.

> **Historical note:** the repository was private at cutover time. It is public now; this checklist
> is kept for audit and must not be re-run. The current runbook is the operational source of truth.

Tracked in [#2](https://github.com/antoinezanardi/goat-it-infra/issues/2).

Every command below that handles secrets runs with `umask 077` and writes only to a private
temporary directory that is deleted afterwards. Never paste secret values into a ticket, chat or
shell history.

## Preconditions

- [ ] Phase 1 merged (the repository was private at the time); `make check` is green on `main`.
- [ ] The old update scripts (`/home/debian/goat-it/update-*-containers.sh`) have been **read**
      and their behavior recorded in #2: do they `docker compose pull`, `down`, `prune -a`?
      The application release workflows only publish an image and then run that script, so it
      is what makes a release reach the VPS.
- [ ] A fresh archive of `/home/debian/goat-it`, the six Nginx vhosts, the fail2ban jail/filter,
      `/etc/nginx/.htpasswd_admin` and the crontab exists off-server (encrypted).
- [ ] New secret values are generated and stored in a password manager or encrypted store.
- [ ] A dedicated **read-only** deploy key for this repository exists (GitHub deploy keys are
      per-repository, so use an SSH host alias, see step 3).
- [ ] The preproduction cutover window is approved.
- [ ] The production cutover window is approved separately.

## 0. Capture the current state (read-only)

Record the output in #2 (it contains no secrets):

```bash
ssh <vps-alias> '
  cat /etc/os-release | head -2; nginx -v 2>&1; docker --version; docker compose version
  docker ps --format "{{.Names}}  {{.Image}}  {{.Ports}}"
  for c in $(docker ps --format "{{.Names}}" | grep "^goat-it-"); do
    echo "$c  $(docker inspect --format "{{.Config.Image}}  {{.Image}}" "$c")"
  done
  docker exec goat-it-mongodb-production mongod --version | head -1
  docker exec goat-it-mongodb-preproduction mongod --version | head -1
  docker inspect goat-it-mongodb-production goat-it-mongodb-preproduction \
    --format "{{.Name}} {{range .Mounts}}{{.Name}} {{end}}"
  docker network ls --format "{{.Name}}" | grep goat-it
  ss -tlnp
  stat -c "%a %U %n" /home/debian/goat-it /home/debian/goat-it/* 2>/dev/null
'
```

Use it to:

- Pin the **tags actually running** (the environment files must not say `latest`/`develop` for
  production). The database image was `mongo:8`, resolving to 8.2.9 at cutover and pinned to
  `mongo:8.2.9` at that time. It was later upgraded through `8.3.17` to `mongo:9.0.8` in
  [#15](https://github.com/antoinezanardi/goat-it-infra/issues/15); the API tests run on `mongo:9`.
- Confirm the MongoDB **volume names currently mounted**. They must match the ones the new
  Compose files will use (`goat-it-<env>_<volume>`), otherwise the new stack starts on an
  **empty** database. Step 4 checks this again.
- Set the CI Nginx image (`scripts/check-nginx.sh`) close to the VPS Nginx version.
- Certbot uses `certonly --webroot` with `/var/www/certbot`; every port-80 vhost exposes the ACME
  location and the `goat-it.fr` certificate covers the `www` aliases for all app hosts in both
  environments. Do not use `certbot --nginx` against these vhosts (see
  [runbook §4](runbook.md#certbot)).

## 1. Archive the current state

```bash
ssh <vps-alias> '
  umask 077
  tar -czf /home/debian/goat-it-pre-cutover-$(date -u +%Y%m%dT%H%M%SZ).tar.gz \
    /home/debian/goat-it \
    /etc/nginx/sites-available/goat-it.fr \
    /etc/nginx/sites-available/staging.goat-it.fr \
    /etc/nginx/sites-available/admin.goat-it.fr \
    /etc/nginx/sites-available/admin.staging.goat-it.fr \
    /etc/nginx/sites-available/api.goat-it.fr \
    /etc/nginx/sites-available/api.staging.goat-it.fr \
    /etc/fail2ban/jail.d/jail.local
'
```

The archive contains the old secrets. Copy it (and the crontab dump) off-server **encrypted**, then
delete it from the VPS once the cutover is stable. Do not commit it.

## 2. Create the secret files with NEW values

The old values lived in files that were readable by other users (see #7). Do not carry them over:
rotate them now, preproduction first.

```bash
ssh <vps-alias> '
  umask 077
  install -d -m 700 /home/debian/goat-it-secrets /home/debian/goat-it-state
  install -m 600 /dev/null /home/debian/goat-it-secrets/production.env
  install -m 600 /dev/null /home/debian/goat-it-secrets/preproduction.env
'
```

Fill them from `env/*.env.example` with freshly generated values (different per environment) and
the image tags recorded in step 0. Rotation notes:

- `ADMIN_API_KEY` / `GAME_API_KEY` are used by the API and the matching web application only; the
  deployment recreates both together.
- `API_KEY_HMAC_SECRET` signs API keys: follow the API repository's key semantics before rotating
  it in production.
- The deploy scripts refuse placeholder values and any mode other than `600`.

## 3. Clone the repository

Add an SSH alias so the dedicated deploy key is the only identity offered:

```bash
ssh <vps-alias> '
  umask 077
  cat >> /home/debian/.ssh/config <<"EOF"
Host github-goat-it-infra
  HostName github.com
  User git
  IdentityFile /home/debian/.ssh/goat_it_infra_readonly
  IdentitiesOnly yes
EOF
  git clone git@github-goat-it-infra:antoinezanardi/goat-it-infra.git /home/debian/goat-it-infra
'
```

The key must be **read-only** (a GitHub deploy key without write access). The checkout must be
owned by `debian`.

## 4. Prove there is no configuration drift

Compare the rendered old and new configuration. The output contains resolved secrets, so keep it
in a private temporary directory and compare with secret values masked:

```bash
ssh <vps-alias> '
  umask 077
  tmp="$(mktemp -d)"; trap "rm -rf \"$tmp\"" EXIT
  mask() { sed -E "s/^( *(API_KEY_HMAC_SECRET|ADMIN_API_KEY|GAME_API_KEY|SENTRY_DSN|NUXT_PUBLIC_SENTRY_DSN|NUXT_GOAT_IT_API_ADMIN_KEY|NUXT_GOAT_IT_API_GAME_KEY): ).*/\1<masked>/"; }

  cd /home/debian/goat-it/production
  docker compose -p goat-it-production config | mask > "$tmp/old-production.yml"

  cd /home/debian/goat-it-infra
  docker compose \
    --env-file /home/debian/goat-it-secrets/production.env \
    -f compose/production/docker-compose.yml \
    -p goat-it-production config | mask > "$tmp/new-production.yml"

  diff -u "$tmp/old-production.yml" "$tmp/new-production.yml"
'
```

Repeat for preproduction. Expected differences are limited to the source path and the masked
values. Service names, networks, volumes, ports and image references must match.

Then verify **MongoDB volume continuity** explicitly (a rendered diff can hide a project-name
mistake):

```bash
ssh <vps-alias> '
  docker inspect goat-it-mongodb-production --format "{{range .Mounts}}{{.Name}}{{end}}"
  cd /home/debian/goat-it-infra && docker compose \
    --env-file /home/debian/goat-it-secrets/production.env \
    -f compose/production/docker-compose.yml -p goat-it-production \
    config --format json | jq -r ".volumes[].name"
'
```

The two names must be identical.

## 5. Install compatibility wrappers

Replace the old update scripts with wrappers so the existing application workflows keep working.
The wrappers **must pull**, otherwise a release publishes a new image that never reaches the VPS
while the application's post-deploy probe (liveness only) stays green:

```bash
ssh <vps-alias> '
  umask 022
  cat > /home/debian/goat-it/update-production-containers.sh <<"EOF"
#!/bin/bash
set -euo pipefail
exec /home/debian/goat-it-infra/scripts/deploy-stack.sh --pull production
EOF
  cat > /home/debian/goat-it/update-preproduction-containers.sh <<"EOF"
#!/bin/bash
set -euo pipefail
exec /home/debian/goat-it-infra/scripts/deploy-stack.sh --pull preproduction
EOF
  chmod 755 /home/debian/goat-it/update-production-containers.sh
  chmod 755 /home/debian/goat-it/update-preproduction-containers.sh
'
```

Adapt them to whatever else the old scripts did (read in the preconditions). Do **not** add a global
`docker image prune -a --force`. The original scripts remain in the archive.

## 6. Preproduction cutover

- [ ] Confirm the preproduction secret file is complete and mode `600`.
- [ ] Run `./scripts/deploy-stack.sh preproduction`.
- [ ] Confirm only containers affected by the rotated secrets were recreated.
- [ ] Run `./scripts/health-check.sh preproduction`.
- [ ] Trigger a deployment from one application repository and confirm the new image is the one
      running (`docker inspect` image ID or the history log), not just that the URL answers.
- [ ] Verify `https://staging.goat-it.fr/`, `https://admin.staging.goat-it.fr/` and
      `https://api.staging.goat-it.fr/health`.

## 7. Production cutover

- [ ] Confirm the production secret file is complete and mode `600`.
- [ ] Run `./scripts/deploy-stack.sh production`.
- [ ] Confirm only containers affected by the rotated secrets were recreated.
- [ ] Run `./scripts/health-check.sh production`.
- [ ] Trigger a deployment from one application repository and confirm the new image is running.
- [ ] Verify `https://goat-it.fr/`, `https://admin.goat-it.fr/` and
      `https://api.goat-it.fr/health`.
- [ ] Verify MongoDB data is still present.
- [ ] Run the read-only checks in [security-model.md](security-model.md#verifying-the-vps).

## 8. Rollback rehearsal

- [ ] Stop before changing Nginx.
- [ ] Re-run the archived update script in a test window and confirm it still deploys the old stack.
- [ ] Restore the archived Compose file and confirm the stack returns to the previous state.
- [ ] Document the observed downtime.

## 9. Close-out

- [ ] Remove or archive the old Compose files only after a stable period.
- [ ] Keep the `.bak` files until the production cutover has been stable for at least one release,
      then delete them and the pre-cutover archive from the VPS (they contain the old secrets).
- [ ] Confirm the old secrets are revoked everywhere they were used.
- [ ] Update the application repositories to point at this repository.
- [ ] Record the cutover result on issue #2.
