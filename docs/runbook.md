# Goat It Infrastructure Runbook

Operational procedures for the Goat It stack on the `werewolves-assistant` VPS.

## Paths and prerequisites

| Item | Value |
|---|---|
| Deploy user | `debian` |
| Repository checkout | `/home/debian/goat-it-infra` |
| Secrets | `/home/debian/goat-it-secrets/{production,preproduction}.env` |
| MongoDB backups | `/home/debian/backups/goat-it/<environment>` |
| Nginx backups | `/var/backups/goat-it-nginx/<timestamp>` |
| Production Compose project | `goat-it-production` |
| Preproduction Compose project | `goat-it-preproduction` |

The host Nginx is shared with `werewolves-assistant`. Never replace or delete files outside the
six Goat It vhosts listed in `nginx/sites-available/`.

## 1. Deploy a configuration change

### From GitHub

- Merging to `main` runs `deploy-preproduction.yml` after validation.
- `deploy-production.yml` is manual and uses the `production` environment.
- Both deploy jobs are disabled until the repository variable `INFRA_DEPLOY_ENABLED` is `true`.

### Manually, from the VPS

```bash
cd /home/debian/goat-it-infra
./scripts/sync-checkout.sh
./scripts/deploy-stack.sh preproduction
```

Then, when preproduction is verified:

```bash
./scripts/deploy-stack.sh production
```

`deploy-stack.sh`:

- validates the Compose model with the environment file;
- runs `docker compose up -d --remove-orphans`;
- prints the container status;
- runs the health checks;
- does **not** pull images;
- does **not** run `docker compose down`;
- does **not** prune images.

### Manually, from a workstation

```bash
ssh werewolves-assistant '
  cd /home/debian/goat-it-infra &&
  ./scripts/sync-checkout.sh &&
  ./scripts/deploy-stack.sh preproduction
'
```

## 2. Deploy one application image

```bash
cd /home/debian/goat-it-infra
./scripts/deploy-service.sh production api 1.2.3
./scripts/deploy-service.sh preproduction web-game develop
```

The third argument is optional. Without it, the tag from the matching environment file is used.
The script pulls only the target image and recreates only that service with `--no-deps`.

To roll back a service, pass the previous tag:

```bash
./scripts/deploy-service.sh production api 1.2.2
```

## 3. Health checks

```bash
./scripts/health-check.sh production
./scripts/health-check.sh production api
./scripts/health-check.sh preproduction web-admin
```

The checks hit loopback ports, not the public domains:

| Service | Production | Preproduction |
|---|---|---|
| `api` | `http://127.0.0.1:9696/health` | `http://127.0.0.1:9494/health` |
| `web-admin` | `http://127.0.0.1:3006/` | `http://127.0.0.1:3004/` |
| `web-game` | `http://127.0.0.1:3007/healthz` | `http://127.0.0.1:3005/healthz` |

The web-admin and web-game image healthchecks currently resolve `localhost` to IPv6 while the
applications listen on IPv4. The loopback HTTP checks above still prove that the apps answer.
Phase 6 fixes the image healthchecks before `--wait` is enabled.

## 4. Apply Nginx configuration

Always preview first:

```bash
cd /home/debian/goat-it-infra
sudo ./scripts/apply-nginx.sh --dry-run
sudo ./scripts/apply-nginx.sh
```

A dry-run exits `1` when it finds differences, matching `diff` behavior; use the diff output to
review the change before applying it.

The script:

- validates that all six source files exist;
- backs up the current `sites-available` files under `/var/backups/goat-it-nginx/`;
- installs the repository versions;
- recreates the `sites-enabled` symlinks;
- runs `nginx -t`;
- reloads Nginx only if the test passes;
- restores the previous files and reloads on failure;
- refuses to replace a non-symlink in `sites-enabled`;
- never touches vhosts outside the Goat It list.

### Certbot

`/etc/letsencrypt` stays on the host. The current vhosts contain Certbot-managed comments. If a
new domain is issued with `certbot --nginx`, Certbot may rewrite the vhost; review and commit that
diff. Phase 3 covers switching to `certbot certonly --webroot` so Certbot stops editing vhosts.

## 5. Rollback

### Configuration rollback

Preferred: revert the change in Git, merge, and deploy the previous commit.

Emergency, on the VPS:

```bash
cd /home/debian/goat-it-infra
git log --oneline -5
git reset --hard <previous-commit>
./scripts/deploy-stack.sh production
```

After the emergency, restore the checkout to `main` with `./scripts/sync-checkout.sh`.

### Image rollback

```bash
./scripts/deploy-service.sh production api <previous-tag>
```

Do not use a global `docker image prune -a --force`; keep previous images available for rollback.

### Nginx rollback

Re-run the script from the previous commit:

```bash
git reset --hard <previous-commit>
sudo ./scripts/apply-nginx.sh
```

Or restore the backup manually:

```bash
sudo cp /var/backups/goat-it-nginx/<timestamp>/api.goat-it.fr /etc/nginx/sites-available/api.goat-it.fr
sudo nginx -t
sudo systemctl reload nginx
```

## 6. Secrets

The real files are:

```text
/home/debian/goat-it-secrets/production.env
/home/debian/goat-it-secrets/preproduction.env
```

They must be owned by `debian` and use mode `600`.

### Rotating a secret

1. Update the value in the preproduction env file.
2. Deploy the affected services: `./scripts/deploy-stack.sh preproduction`.
3. Verify authentication and health.
4. Update production during a controlled window.
5. Deploy production and verify.
6. Update the password manager/off-server backup.

`API_KEY_HMAC_SECRET` affects API key signing. Test its rotation in preproduction first and follow
the API repository's key semantics; do not rotate it blindly in production.

`ADMIN_API_KEY` and `GAME_API_KEY` are used by both the API and the corresponding web application,
so update the env file and recreate both services in the same deployment.

### Adding a new variable

1. Add it to the Compose file with `${VAR:?VAR is required}`.
2. Add it to both `env/*.env.example` files with a placeholder.
3. Add the real value to both server env files.
4. Deploy and verify.

## 7. MongoDB backups

### Manual backup

```bash
./scripts/backup-mongodb.sh production
./scripts/backup-mongodb.sh preproduction
```

Files are written to `/home/debian/backups/goat-it/<environment>/` and pruned after 14 days by
default. Override with `GOAT_IT_BACKUP_RETENTION_DAYS`.

### Verify a backup

```bash
gzip -t /home/debian/backups/goat-it/production/goat-it-<timestamp>.archive.gz
```

### Restore into a scratch database

```bash
./scripts/restore-mongodb.sh production /home/debian/backups/goat-it/production/<backup>.archive.gz goat-it-restore
docker exec goat-it-mongodb-production mongosh goat-it-restore --quiet --eval 'db.getCollectionNames()'
```

The script refuses to target the live `goat-it` database. This is deliberate.

### Live restore (destructive)

Only after taking a fresh backup and getting explicit approval:

```bash
docker cp /home/debian/backups/goat-it/production/<backup>.archive.gz \
  goat-it-mongodb-production:/tmp/goat-it-restore.archive.gz
docker exec goat-it-mongodb-production mongorestore \
  --archive=/tmp/goat-it-restore.archive.gz \
  --gzip \
  --drop \
  --nsFrom='goat-it.*' \
  --nsTo='goat-it.*'
docker exec goat-it-mongodb-production rm -f /tmp/goat-it-restore.archive.gz
```

`--drop` removes the existing collections in the target database before restoring them.

## 8. Disaster recovery

For a new VPS:

1. Install Docker Engine and the Compose plugin.
2. Install Nginx, Certbot and fail2ban.
3. Restore DNS and issue/reuse TLS certificates under `/etc/letsencrypt`.
4. Clone this repository to `/home/debian/goat-it-infra` with the deploy key.
5. Recreate `/home/debian/goat-it-secrets/*.env` from the off-server secret backup, mode `600`.
6. Start the stack: `./scripts/deploy-stack.sh production`.
7. Apply the vhosts: `sudo ./scripts/apply-nginx.sh`.
8. Restore the latest MongoDB backup.
9. Run the health checks and verify all six domains.

Never recreate MongoDB data from memory; use the backup and verify it before declaring recovery
complete.

## 9. Troubleshooting

| Symptom | Check |
|---|---|
| `Missing or unreadable environment file` | The secret file path and `chmod 600` |
| `required variable is missing` | Add the variable to the server env file |
| `permission denied` on Docker | The deploy user is in the `docker` group |
| API unhealthy | `docker logs --tail 200 goat-it-api-production`; `curl http://127.0.0.1:9696/health` |
| Nginx test fails | The script restores the previous files; inspect `/var/backups/goat-it-nginx/` |
| Rate limits merge clients | Recheck `TRUST_PROXY` against the Compose network gateway |
| Web containers show unhealthy | Known IPv6 `localhost` healthcheck issue; phase 6 |

### Check the Compose network gateway

```bash
docker network inspect goat-it-production_goat-it-network-production \
  --format '{{(index .IPAM.Config 0).Gateway}}'
```

The value must match `TRUST_PROXY` in `compose/production/docker-compose.yml`. The preproduction
equivalent is `172.18.0.1`.

## 10. Break-glass

If GitHub Actions is unavailable:

```bash
ssh werewolves-assistant
cd /home/debian/goat-it-infra
./scripts/sync-checkout.sh
./scripts/deploy-stack.sh production
```

If the checkout itself is unavailable, the previous `/home/debian/goat-it` directory is kept as a
compatibility wrapper until phase 2 is complete.
