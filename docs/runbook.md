# Goat It Infrastructure Runbook

Operational procedures for the Goat It stack on the shared VPS. See
[architecture.md](architecture.md) for the big picture and [security-model.md](security-model.md)
for what each control protects.

## Paths and prerequisites

| Item | Value |
|---|---|
| Deploy user | `debian` |
| Repository checkout | `/home/debian/goat-it-infra` |
| Secrets | `/home/debian/goat-it-secrets/{production,preproduction}.env` (file `600`, directory `700`) |
| State (tags, history, lock) | `/home/debian/goat-it-state/` (`700`, no secrets) |
| MongoDB backups | `/home/debian/backups/goat-it/<environment>` (`700`, files `600`) |
| Nginx backups | `/var/backups/goat-it-nginx/<timestamp>` |
| Admin Basic Auth file | `/etc/nginx/.htpasswd_admin` |
| Production Compose project | `goat-it-production` |
| Preproduction Compose project | `goat-it-preproduction` |

The host Nginx is shared with another project. Never replace or delete files outside the
six Goat It vhosts listed in `nginx/sites-available/`.

## 1. Deploy a configuration change

### From GitHub

- Merging to `main` runs `deploy-preproduction.yml` after validation. It deploys that exact commit.
- `deploy-production.yml` is manual: dispatch it **from `main`** and type the full 40-character SHA
  of the commit to deploy. The run refuses if it differs from the dispatched commit, and the VPS
  refuses unless it is the tip of `origin/main`.
- The `production` environment has a **10-minute wait timer**: the job waits before it starts, and
  you can cancel during the window. It applies to config deploys, service deploys and the nightly
  audit; the audit starts around 04:47 UTC.
- Both deploy jobs require the repository variable `INFRA_DEPLOY_ENABLED=true`; it is enabled. Set
  it to `false` to pause CI deployments.

### Manually, from the VPS

```bash
cd /home/debian/goat-it-infra
./scripts/sync-checkout.sh            # tip of origin/main
./scripts/deploy-stack.sh preproduction
```

Then, when preproduction is verified:

```bash
./scripts/sync-checkout.sh --require-tip "$(git rev-parse HEAD)"   # fails if main moved
./scripts/deploy-stack.sh production
```

The two-command form takes and releases the lock twice. When another deploy may be running, use
`./scripts/deploy-broker.sh <sha> <environment> stack` instead: the wrapper holds the lock across
the checkout sync and the deploy.

`sync-checkout.sh <sha>` deploys an older commit **only if it is on `origin/main`**, which is how
you roll back (see section 5). `deploy-stack.sh`:

- refuses to run when the secrets file is not `600`/`400`, not owned by you, or still contains
  placeholder values (it names the variables, never prints values);
- takes the global deploy lock, waiting up to `GOAT_IT_DEPLOY_LOCK_TIMEOUT` (default 600s) for a
  running deploy; a timeout fails before any change;
- validates the Compose model with the environment file;
- verifies MongoDB is healthy, takes a verified backup with `backup-mongodb.sh`, and applies
  pending API migrations before any container is recreated — a failed backup or migration stops
  the deploy and leaves the previous API running;
- runs `docker compose up -d --remove-orphans --wait --wait-timeout 180`;
- prints the container status and runs the health checks;
- records who/when/which commit and the image IDs before and after in
  `/home/debian/goat-it-state/deploy-history.log`;
- does **not** pull images unless you pass `--pull` (only `api`, `web-admin`, `web-game`);
- does **not** run `docker compose down`, and does **not** prune images.

### Manually, from a workstation

```bash
ssh <vps-alias> '
  cd /home/debian/goat-it-infra &&
  ./scripts/sync-checkout.sh &&
  ./scripts/deploy-stack.sh preproduction
'
```

`<vps-alias>` is your local SSH alias for the VPS; it is intentionally not stored in this repository.

## 2. Deploy one application image

From an application release, the app workflow triggers `deploy-service.yml` in this repository
through an app-repository dispatch credential: the API uses a short-lived `goat-it-shepherd`
installation token; web-admin and web-game still use `INFRA_DEPLOY_TOKEN` until Phase 3. Only this
repository holds the VPS SSH keys. The broker waits for the service deploy and then the app
workflow runs its public health check.

Manual break-glass command:

```bash
cd /home/debian/goat-it-infra
./scripts/deploy-service.sh production api 1.2.3
./scripts/deploy-service.sh preproduction web-game develop
```

The third argument is optional. Without it, the tag already in effect is used. The script pulls
only the target image and recreates only that service with `--no-deps`. For `api`, it also verifies
MongoDB, takes a verified backup and applies pending migrations before recreating the container;
`web-admin` and `web-game` never run migrations. When the service is
healthy, the tag is recorded in `/home/debian/goat-it-state/<environment>.images.env`; later
`deploy-stack.sh` runs load that file after the secrets file, so they keep your tag instead of
reverting to the one in the secrets file. A failed deployment records nothing.

To see what ran before (and its image ID, for a rollback to a mutable tag):

```bash
grep 'service=api' /home/debian/goat-it-state/deploy-history.log | tail
```

To roll back a service, pass the previous tag:

```bash
./scripts/deploy-service.sh production api 1.2.2
```

Prefer immutable release tags; a rollback to `latest` or `develop` cannot restore what ran before.

### Concurrent deploys and the lock

Every deploy takes one global lock, `$STATE_DIR/deploy.lock`, shared by production and
preproduction. A second run waits up to `GOAT_IT_DEPLOY_LOCK_TIMEOUT` seconds (default 600)
instead of failing immediately. The wait and timeout are written to the deploy history:

```
lock waiting context=deploy-broker lock=... timeout=600s
lock acquired context=deploy-broker lock=... waited=312s
lock timeout context=deploy-broker lock=... waited=600s
```

A timeout fails before any pull or recreate, so containers and `<environment>.images.env` are
untouched.

The broker workflows call `scripts/deploy-broker.sh`, which holds the lock across
`sync-checkout.sh` and the deploy. The wrapper copies itself to a temporary path before syncing,
because the sync resets the checkout. The inner scripts skip the lock through
`GOAT_IT_DEPLOY_LOCK_HELD=1`. Use the same wrapper for a manual synced deploy:

```bash
./scripts/deploy-broker.sh <sha> production stack
./scripts/deploy-broker.sh <sha> production service api <tag>
```

Production and preproduction serialize on the same lock. There is no strict priority: a production
run can wait behind staging and fails loudly if the bounded wait expires. The broker per-service
concurrency groups are unchanged; the host lock is the actual queue.

### Deployment visibility

The broker publishes a `deploy-summary` artifact on every run: environment, service, requested tag,
deployed tag and manifest digest, health, migrations applied, rollback details, the caller
correlation ID and the matching audit lines. The app repositories consume it to create informational
GitHub Deployments (`Live Staging` / `Live Production`), update one release PR comment on production
and open one production incident on failure or rollback. The VPS `deploy-history.log` remains the
source of truth; the artifact is a mirror. This visibility is best-effort and never changes the
deploy outcome.

The broker workflow passes the caller correlation ID to `deploy-broker.sh`; one run's audit lines are
bounded by the `deploy-broker start` and `deploy-broker ok` / `deploy-broker FAILED` lines carrying
`correlation=<id>`.

### Database migrations

The API image contains `migrate-mongo`, `configs/migrations/migrate-mongo.config.mjs` and the
versioned `migrations/` directory. `deploy-stack.sh` and an `api` service deploy run this sequence
before recreating the API:

1. verify the MongoDB container is healthy;
2. run `backup-mongodb.sh <environment>` and stop if the backup fails;
3. run `migrate-mongo status` and then `migrate-mongo up` in a one-off `api` container;
4. only if both succeed, recreate the API and run the health checks.

A failed migration exits non-zero before the API is touched; the previous API keeps serving. A
successful migration followed by an unhealthy API still fails the deploy and records no new tag.
Migrations are not automatically rolled back with the image: prefer a forward fix. Use
`migrate-mongo down` only for the last recorded migration when its `down` is tested; for destructive
or incompatible changes, restore the verified backup (the live restore remains manual). An API image
that predates the bundled migration runner cannot be deployed through these scripts; use a forward
fix or the verified backup instead.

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

`/health` is the API's **readiness** probe (it also checks MongoDB). The API container's own
Docker healthcheck deliberately uses the **liveness** endpoint `GET /`, so a database outage does
not mark it unhealthy; do not "fix" it to `/health`.

The web-admin and web-game images probe `localhost`, which resolves to IPv6 while the applications
listen on IPv4; the Compose files override those healthchecks with `127.0.0.1` probes. The deploy
scripts use `docker compose up --wait --wait-timeout 180`, so an unhealthy container fails the
deploy instead of being reported as success.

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

- validates that all six source files exist and takes a lock;
- backs up the current `sites-available` files under `/var/backups/goat-it-nginx/`;
- installs the repository versions;
- recreates the `sites-enabled` symlinks;
- runs `nginx -t`;
- reloads Nginx only if the test passes;
- restores the previous files and reloads on failure (a regression test covers this);
- refuses to replace a non-symlink in `sites-enabled`;
- never touches vhosts outside the Goat It list.

CI parses the six vhosts with `nginx -t` against dummy TLS material, but the VPS Nginx version
can differ from the CI image: check `nginx -v` on the VPS when bumping the CI image.

`admin.goat-it.fr` needs `/etc/nginx/.htpasswd_admin`, which is **not** in Git. Without it the
vhost answers 500. Create it with `htpasswd -B` (bcrypt) and keep it `root:www-data`, mode `640`.

### Certbot

`/etc/letsencrypt` stays on the host. The vhosts are managed in this repository and Certbot uses
`certonly --webroot` with `/var/www/certbot`; it never edits the Nginx files. Every port-80 server
block serves the ACME challenge location, and the renewal configuration reloads Nginx through a
deploy hook.

The certificate lineage `goat-it.fr` covers all twelve names: the site, admin and API hosts in both
environments plus their `www` aliases (`www.goat-it.fr`, `www.admin.goat-it.fr`,
`www.api.goat-it.fr`, `www.staging.goat-it.fr`, `www.admin.staging.goat-it.fr`,
`www.api.staging.goat-it.fr`). HTTP redirects are: every host to its canonical HTTPS host (301 for
the site and admin hosts, 308 for the API hosts), with the `www` aliases canonicalised to the
non-`www` names.

To add a domain, add it to the vhost and to the renewal domains, then run:

```bash
sudo mkdir -p /var/www/certbot/.well-known/acme-challenge
sudo certbot certonly --webroot -w /var/www/certbot --cert-name goat-it.fr --expand \
  -d goat-it.fr -d www.goat-it.fr -d admin.goat-it.fr -d admin.staging.goat-it.fr \
  -d api.goat-it.fr -d api.staging.goat-it.fr -d staging.goat-it.fr \
  -d www.staging.goat-it.fr -d www.admin.staging.goat-it.fr -d www.api.staging.goat-it.fr \
  -d www.admin.goat-it.fr -d www.api.goat-it.fr \
  --deploy-hook "systemctl reload nginx"
sudo certbot renew --dry-run
```

Do not use `certbot --nginx` against these vhosts: it rewrites files owned by the repository.

## 5. Rollback

### Configuration rollback

Preferred: revert the change in Git, merge to `main`, and deploy the new tip.

Emergency, on the VPS (the target must be an earlier commit already on `main`):

```bash
cd /home/debian/goat-it-infra
git log --oneline -5
./scripts/sync-checkout.sh <previous-sha>
./scripts/deploy-stack.sh production
```

The next preproduction deployment moves the checkout back to the tip of `main`, so commit the
revert promptly; the history log shows what was deployed when.

### Automatic rollback

`deploy-service.sh` captures the image running before the pull and treats both a Compose `--wait`
failure and a `health-check.sh` failure as a failed post-deploy gate. On failure it redeploys that
image for the affected service only, pinned to its registry digest (`<tag>@sha256:<manifest>`),
re-runs the same health check, and exits non-zero. The broker run stays red even when the rollback
succeeds, and `<environment>.images.env` keeps the last successful tag.

- One attempt, never recursive. A failed rollback leaves the failed container in place for manual
  intervention and audits `rollback FAILED`.
- Failures before the recreate (lock, secrets, Compose validation, pull, backup, migration, MongoDB
  health) never reach the gate, so the previous container is untouched.
- API deploys that applied a migration **skip** the automatic rollback: the new image understands
  the new schema, the old one may not. The audit says
  `rollback skipped reason=migrations-applied applied=N`; decide manually.
- `GOAT_IT_DEPLOY_WAIT_TIMEOUT` (default `180` seconds) bounds both the initial and the rollback
  `--wait`.

Audit examples:

```
rollback start env=production service=api failed=<failed-ref> previous=<previous-ref>
rollback ok env=production service=api previous=<previous-ref> health=pass
rollback FAILED env=production service=api previous=<previous-ref> reason=health
rollback skipped env=production service=api reason=migrations-applied applied=1 failed=<failed-ref>
```

**Rehearsal (staging only):** deploy a distinct valid tag, pause the new container while `--wait`
runs, let the gate fail, and verify the audit restores the previous digest. Use a short
`GOAT_IT_DEPLOY_WAIT_TIMEOUT=30` to bound the interruption. Never pause production.

### Manual image rollback

If the automatic rollback was skipped (migrations) or failed, redeploy the previous tag manually:

```bash
./scripts/deploy-service.sh production api <previous-tag>
```

The audit log records the exact previous digest. Data migrations are not reverted by an image
rollback; see [Database migrations](#database-migrations) for the forward-fix and restore rules.
Do not use a global `docker image prune -a --force`; keep previous images available for rollback.

### Nginx rollback

Re-run the script from the previous commit:

```bash
./scripts/sync-checkout.sh <previous-sha>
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

They must be owned by `debian`, mode `600`, in a `700` directory; the deploy scripts stop
otherwise. Generate values with `openssl rand -base64 48` (HMAC secret) and `openssl rand -hex 24`
(API keys), different per environment.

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
so update the env file and recreate both services in the same deployment
(`./scripts/deploy-stack.sh <environment>`).

Other secrets to rotate on suspicion: the CI deploy SSH keys, `/etc/nginx/.htpasswd_admin`.

### Adding a new variable

1. Add it to the Compose file with `${VAR:?VAR is required}`.
2. Add it to both `env/*.env.example` files with a placeholder, and to
   `scripts/check-env-examples.sh` (it fails CI until you do).
3. Add the real value to both server env files.
4. Deploy and verify.

## 7. MongoDB backups

### Manual backup

```bash
./scripts/backup-mongodb.sh production
./scripts/backup-mongodb.sh preproduction
```

Files are written to `/home/debian/backups/goat-it/<environment>/` (directory `700`, files `600`),
verified with `gzip -t`, then pruned by age and count after the new backup is verified:
production keeps 14 days / 50 archives, preproduction keeps 7 days / 14 archives. Override with
`GOAT_IT_BACKUP_RETENTION_DAYS` and `GOAT_IT_BACKUP_RETENTION_COUNT`.

Backups on the same disk do not survive losing the VPS. The encrypted off-site copy and the
dead-man's switch are described below. A backup is not real until a restore has been rehearsed.

### Scheduled backups

The `debian` crontab runs `/home/debian/goat-it-secrets/backup-alert.sh` at 03:15 UTC for
production and 03:20 UTC for preproduction. The wrapper appends to
`/home/debian/backups/goat-it/<environment>.log` and also mails failures to the local `debian`
mailbox. External alerting is handled by healthchecks.io; the local mailbox is a secondary record
and remote email would still need an SMTP relay.

Local retention is production 14 days / 50 archives and preproduction 7 days / 14 archives.

### Off-site encrypted copies

Each verified backup is encrypted and uploaded before the dead-man's switch is pinged:

| Item | Value |
| --- | --- |
| Destination | Backblaze B2, private bucket in the EU region, `<bucket>/<environment>/` |
| Object name | `goat-it-<timestamp>.archive.gz.age` |
| Encryption | `age`, X25519; only the public key is on the VPS |
| Uploader | `rclone`, bucket-scoped application key with read/write/list/delete |
| Off-site retention | 14 days per environment |
| Alerting | healthchecks.io, one check per environment (period 1 day, grace 2 hours, email to the maintainer) |

`scripts/backup-mongodb.sh` loads `/home/debian/goat-it-secrets/backup.env` (mode `600`). The file
sets `GOAT_IT_BACKUP_POST_HOOK` to `/home/debian/goat-it-secrets/offsite-backup.sh`, the public
`AGE_RECIPIENT`, `OFFSITE_PATH` (`b2:<bucket>`), `RCLONE_CONFIG`, `OFFSITE_RETENTION_DAYS`, and one
`GOAT_IT_BACKUP_PING_URL_<ENVIRONMENT>` per environment. Because the script loads it, the
03:15/03:20 cron, deploy-triggered backups and manual runs all upload. Unknown keys, placeholder
values and a mode other than `600`/`400` stop the backup before anything is uploaded.

The hook encrypts into a private temporary directory, uploads with `rclone copyto`, verifies the
remote object size, prunes objects older than 14 days, and exits non-zero on any failure. A failed
encryption or upload fails the backup, so the dead-man's switch is not pinged and a deploy that
needs the backup stops before touching the API.

The age identity is **not** on the VPS. It lives in the password manager and in an encrypted local
backup; losing it makes every off-site copy unreadable. Keep the private key out of Git and off the
server.

Reference copies of the hook, the cron wrapper and the full setup and restore procedure are in
[`host/backup/`](../host/backup/README.md). Never restore production data into preproduction.

Verify the latest objects:

```bash
sudo -u debian rclone --config /home/debian/goat-it-secrets/rclone.conf \
  lsl b2:goat-it-backups/production
sudo -u debian rclone --config /home/debian/goat-it-secrets/rclone.conf \
  lsl b2:goat-it-backups/preproduction
```

A restore drill downloads and decrypts a copy on a trusted machine, then restores it into a scratch
database with `restore-mongodb.sh`; the exact steps are in `host/backup/README.md`. Rehearse at least
once per quarter and after any key rotation. Rotating the age identity requires re-encrypting the
current copies or keeping the old identity until the old copies expire.

### Heartbeat alerting

Two healthchecks.io checks cover the daily backups:

| Check | Period | Grace | Alerts |
| --- | --- | --- | --- |
| `goat-it production backup` | 1 day | 2 hours | Email to the maintainer |
| `goat-it preproduction backup` | 1 day | 2 hours | Email to the maintainer |

`backup-mongodb.sh` pings the environment's URL only after the local archive is verified and the
off-site hook returns success. A failed dump, encryption or upload fails the backup before the ping,
so healthchecks.io alerts when the ping is late or missing. Deploy-triggered and manual backups
also ping, so a successful deploy backup resets the timer.

The ping URLs live only in `/home/debian/goat-it-secrets/backup.env` (mode `600`, variables
`GOAT_IT_BACKUP_PING_URL_PRODUCTION` and `GOAT_IT_BACKUP_PING_URL_PREPRODUCTION`). They are not in
Git, the crontab or the Compose env files. The healthchecks.io account and the alert mailbox belong
to the maintainer (Antoine Zanardi).

Test the alert path without waiting a day by sending a failure signal, then recover with a
successful backup:

```bash
sudo -u debian bash -c 'set -a; . /home/debian/goat-it-secrets/backup.env; set +a
  curl -fsS --max-time 10 "${GOAT_IT_BACKUP_PING_URL_PRODUCTION%/}/fail"'
./scripts/backup-mongodb.sh production
```

An explicit failure produces a `DOWN` email immediately; a missing ping produces one after the
period plus the grace. The next successful backup produces the `UP` email. To rotate a leaked ping
URL, recreate the check in healthchecks.io, update the matching variable in `backup.env`, and run a
backup to confirm the new URL.

### Verify a backup

```bash
gzip -t /home/debian/backups/goat-it/production/goat-it-<timestamp>.archive.gz
```

### Restore into a scratch database

```bash
./scripts/restore-mongodb.sh production /home/debian/backups/goat-it/production/<backup>.archive.gz goat-it-restore
docker exec goat-it-mongodb-production mongosh goat-it-restore --quiet --eval 'db.getCollectionNames()'
```

The script refuses to target the live `goat-it` database. This is deliberate. Do not restore
production data into preproduction: `admin.staging.goat-it.fr` is intentionally open for
contributor testing and is not an access boundary; see
[accepted risks](security-model.md#accepted-risks).

### Live restore (destructive)

Only after taking a fresh backup and getting explicit approval:

```bash
docker exec -i goat-it-mongodb-production mongorestore \
  --archive \
  --gzip \
  --drop \
  --nsFrom='goat-it.*' \
  --nsTo='goat-it.*' \
  < /home/debian/backups/goat-it/production/<backup>.archive.gz
```

`--drop` removes the existing collections in the target database before restoring them.

### Major version upgrades and FCV

MongoDB separates the binaries from the data format through `featureCompatibilityVersion` (FCV).
A newer binary can run at the previous FCV; while it does, the data stays readable by the previous
version and a single-version downgrade is still possible. Raising FCV enables the new data formats;
after that, a rollback is a restore, not a downgrade. `setFeatureCompatibilityVersion` is online;
only the image swap needs downtime.

MongoDB 9.0 only upgrades from 8.3 or 8.0, so the 8.2 deployment went through 8.3.17:

| Step | Image | FCV before | FCV after |
| --- | --- | --- | --- |
| 1 | `mongo:8.3.17@sha256:a387ca714af4a646dc05ae2006998315875726f93be45fe83be5f7076b636afa` | 8.2 | 8.3 |
| 2 | `mongo:9.0.8@sha256:f3ab7aaf2a3e69494655e418eb450569a0bb6a1a913c3dc624245a0000bfaf4b` | 8.3 | 9.0 |

Both environments are on 9.0.8 / FCV 9.0 (upgraded 2026-12-08; production outage 34s).

Procedure per environment:

1. `./scripts/backup-mongodb.sh <environment>`; verify the archive with `gzip -t` and, when
   possible, a scratch restore.
2. Pre-pull the target image so the swap stays inside the maintenance window.
3. Stop the API container to stop writes.
4. Recreate only MongoDB with a temporary Compose override kept outside the repository (mode `600`):
   ```bash
   cd /home/debian/goat-it-infra
   source scripts/lib/common.sh
   load_environment <environment>
   build_compose_command
   "${COMPOSE[@]}" -f /home/debian/goat-it-state/mongodb-<version>.override.yml \
     up -d --no-deps --wait --wait-timeout 120 mongodb
   ```
5. Verify `db.version()`, the counts (`questions` 1100, `question_themes` 17,
   `migration_changelog` 3), the indexes and `db.runCommand({validate: "<collection>"})`.
6. Set FCV only after the burn-in:
   `db.adminCommand({setFeatureCompatibilityVersion: "9.0", confirm: true})` (or `"8.3"` at the
   intermediate step).
7. Start the API and run `./scripts/health-check.sh <environment>`.

Never deploy a Compose file with an older MongoDB pin after FCV 9.0. To roll back before the FCV
step, recreate the previous image; after FCV 9.0, restore the verified backup into a scratch
database, then follow the live restore procedure.

## 8. Nightly operations audit

`.github/workflows/operations-audit.yml` triggers `scripts/operations-audit.sh` on the VPS every day
at 04:37 UTC, and on demand. The production environment wait timer starts the job around 04:47 UTC.
It is read-only: it never changes the stack, and it uses the
`goat-it-shepherd` App token only to open and close one `ops audit` issue.

| Check | Passes when | Fails when |
| --- | --- | --- |
| Health | `health-check.sh <environment> all` exits 0 for both environments | any endpoint does not answer |
| TLS | `goat-it.fr` expires in 21 days or more | the certificate expires sooner, is unreadable, or the handshake fails |
| Off-site backup | the newest B2 object per environment is at most 26 hours old | the directory is empty, listing fails, or the newest object is older |
| Disk | `/` is under 80% used | 90% or more used (80-89% is a warning) |
| Restarts | the six app containers restarted 5 times or fewer | more than 5 (usually a crash loop) |

The 26-hour off-site window covers the daily 03:15/03:20 UTC backup plus the two-hour healthchecks.io
grace: a single missed backup fails the next audit instead of waiting for the dead-man's switch.

A failed run creates, updates or reopens exactly one issue labeled `ops audit` (marker
`<!-- goat-it-ops-audit -->`) with the report and the run URL; the next green run comments on it and
closes it. The report also shows the VPS checkout commit, so a stale script is visible.

Thresholds live at the top of `scripts/operations-audit.sh` and in the table above; change both
together. To exercise the alert path without touching a threshold:

```bash
# From GitHub: Actions > Nightly Operations Audit > Run workflow, simulate_failure = true
/home/debian/goat-it-infra/scripts/operations-audit.sh --simulate-failure
```

`--simulate-failure` adds one deterministic failed check (exit 1) and leaves every real threshold
unchanged. When `backup.env` is missing or unsafe the audit fails closed and reports why in the
issue's details section.

## 9. Disaster recovery

For a new VPS:

1. Install Docker Engine and the Compose plugin.
2. Install Nginx, Certbot and fail2ban.
3. Restore DNS and issue/reuse TLS certificates under `/etc/letsencrypt`.
4. Clone this repository to `/home/debian/goat-it-infra` with the deploy key.
5. Recreate `/home/debian/goat-it-secrets/*.env` from the off-server secret backup (mode `600`,
   directory `700`) and `/etc/nginx/.htpasswd_admin`.
6. Create `/home/debian/goat-it-state/` (`700`) and set the image tags that were running (the
   history log or password-manager notes) with `deploy-service.sh`; pin them, do not rely on `latest`.
7. Create the MongoDB volumes (their names are legacy and must not be renamed: renaming creates
   an empty database) and start the stack: `./scripts/deploy-stack.sh --pull production`.
8. Apply the vhosts: `sudo ./scripts/apply-nginx.sh`.
9. Restore the latest off-site MongoDB backup.
10. Run the health checks and verify all six domains.

Never recreate MongoDB data from memory; use the backup and verify it before declaring recovery
complete.

## 10. Troubleshooting

| Symptom | Check |
|---|---|
| `Missing or unreadable environment file` | The secret file path |
| `has mode 644; expected 600` | `chmod 600` the file; `chmod 700` its directory |
| `still contains example placeholder values for: ...` | Replace those variables in the server env file |
| `required variable is missing` | Add the variable to the server env file |
| `Timed out after 600s waiting for ...deploy.lock` | A deploy is holding the lock; inspect `deploy-history.log` for `lock waiting`/`lock acquired`, wait, or re-dispatch. Raise `GOAT_IT_DEPLOY_LOCK_TIMEOUT` only if the wait is expected |
| `is not on origin/main` / `is not the tip` | Merge the commit to `main`; for production, re-dispatch from the current tip |
| `permission denied` on Docker | The deploy user is in the `docker` group |
| API unhealthy | `docker logs --tail 200 goat-it-api-production`; `curl http://127.0.0.1:9696/health` |
| Nginx test fails | The script restores the previous files; inspect `/var/backups/goat-it-nginx/` |
| `admin.goat-it.fr` answers 500 | `/etc/nginx/.htpasswd_admin` is missing or unreadable by Nginx |
| Rate limits merge clients | Recheck `TRUST_PROXY` against the Compose network gateway |
| Web containers show unhealthy | Check `docker inspect --format '{{json .State.Health}}' <container>`; the Compose override probes `127.0.0.1` |
| Config deploy reverted an image | Should not happen: check `/home/debian/goat-it-state/<env>.images.env` |

### Check the Compose network gateway

```bash
docker network inspect goat-it-production_goat-it-network-production \
  --format '{{(index .IPAM.Config 0).Gateway}}'
```

The value must match `TRUST_PROXY` in `compose/production/docker-compose.yml` (CI enforces this
for the committed files). The preproduction equivalent is `172.18.0.1`.

## 11. Break-glass

If GitHub Actions is unavailable:

```bash
ssh <vps-alias>
cd /home/debian/goat-it-infra
./scripts/sync-checkout.sh
./scripts/deploy-stack.sh production
```

If the checkout itself is unavailable, restore from the encrypted pre-cutover archive (off-server) or
re-clone the repository; the legacy `/home/debian/goat-it` directory was removed.

If a GitHub ruleset blocks an urgent fix on `main`, follow the temporary-bypass procedure used in
`goat-it-api/docs/ci-cd.md`: add the bypass, merge, and remove it within 24 hours.
