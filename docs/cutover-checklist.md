# VPS Cutover Checklist

> **Do not execute this checklist yet.** It is the phase 2 plan. The initial repository import has
> not touched the VPS.

Tracked in [#2](https://github.com/antoinezanardi/goat-it-infra/issues/2).

## Preconditions

- [ ] Phase 1 merged and the repository is private.
- [ ] A fresh archive of `/home/debian/goat-it`, the six Nginx vhosts, the fail2ban jail/filter and
      the crontab exists off-server.
- [ ] Real secret values are stored in a password manager or encrypted store.
- [ ] A dedicated SSH key for this repository is authorized on the VPS.
- [ ] The preproduction cutover window is approved.
- [ ] The production cutover window is approved separately.

## 1. Archive the current state

```bash
ssh werewolves-assistant '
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

Copy the archive and a dump of the crontab off-server. Do not commit it.

## 2. Create the secret files

```bash
ssh werewolves-assistant '
  install -d -m 700 /home/debian/goat-it-secrets
  install -m 600 /dev/null /home/debian/goat-it-secrets/production.env
  install -m 600 /dev/null /home/debian/goat-it-secrets/preproduction.env
'
```

Populate them from the current Compose files and the off-server secret store. The variable names are
listed in `env/production.env.example` and `env/preproduction.env.example`.

## 3. Clone the repository

```bash
ssh werewolves-assistant '
  git clone git@github.com:antoinezanardi/goat-it-infra.git /home/debian/goat-it-infra
'
```

Use a read-only deploy key. The checkout must be owned by `debian`.

## 4. Prove there is no configuration drift

On the VPS, compare the rendered old and new configuration:

```bash
cd /home/debian/goat-it/production
docker compose -p goat-it-production config > /tmp/old-production.yml

cd /home/debian/goat-it-infra
docker compose \
  --env-file /home/debian/goat-it-secrets/production.env \
  -f compose/production/docker-compose.yml \
  -p goat-it-production config > /tmp/new-production.yml

diff -u /tmp/old-production.yml /tmp/new-production.yml
```

Repeat for preproduction. Expected differences are limited to the source path and, if the old file
still has secrets inline, the way the values are supplied. Service names, networks, volumes, ports
and resolved values must match.

## 5. Install compatibility wrappers

Replace the old update scripts with wrappers so the existing application workflows keep working:

```bash
ssh werewolves-assistant '
  cat > /home/debian/goat-it/update-production-containers.sh <<"EOF"
#!/bin/bash
set -euo pipefail
exec /home/debian/goat-it-infra/scripts/deploy-stack.sh production
EOF
  cat > /home/debian/goat-it/update-preproduction-containers.sh <<"EOF"
#!/bin/bash
set -euo pipefail
exec /home/debian/goat-it-infra/scripts/deploy-stack.sh preproduction
EOF
  chmod +x /home/debian/goat-it/update-production-containers.sh
  chmod +x /home/debian/goat-it/update-preproduction-containers.sh
'
```

The original scripts remain in the archive.

## 6. Preproduction cutover

- [ ] Confirm the preproduction secret file is complete.
- [ ] Run `./scripts/deploy-stack.sh preproduction`.
- [ ] Confirm no container was recreated if the rendered configuration is unchanged.
- [ ] Run `./scripts/health-check.sh preproduction`.
- [ ] Trigger a no-op deployment from one application repository and confirm it still works.
- [ ] Verify `https://staging.goat-it.fr/`, `https://admin.staging.goat-it.fr/` and
      `https://api.staging.goat-it.fr/health`.

## 7. Production cutover

- [ ] Confirm the production secret file is complete.
- [ ] Run `./scripts/deploy-stack.sh production`.
- [ ] Confirm no container was recreated if the rendered configuration is unchanged.
- [ ] Run `./scripts/health-check.sh production`.
- [ ] Trigger a no-op deployment from one application repository and confirm it still works.
- [ ] Verify `https://goat-it.fr/`, `https://admin.goat-it.fr/` and
      `https://api.goat-it.fr/health`.
- [ ] Verify MongoDB data is still present.

## 8. Rollback rehearsal

- [ ] Stop before changing Nginx.
- [ ] Re-run the archived update script in a test window and confirm it still deploys the old stack.
- [ ] Restore the archived Compose file and confirm the stack returns to the previous state.
- [ ] Document the observed downtime.

## 9. Close-out

- [ ] Remove or archive the old Compose files only after a stable period.
- [ ] Keep the `.bak` files until the production cutover has been stable for at least one release.
- [ ] Update the application repositories to point at this repository.
- [ ] Record the cutover result on issue #2.
