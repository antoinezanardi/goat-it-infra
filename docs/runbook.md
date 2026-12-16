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
| Managed Nginx files | `/etc/nginx/sites-available/` (six vhosts) and `/etc/nginx/snippets/` (three `goat-it-*.conf` snippets) |
| Admin Basic Auth file | `/etc/nginx/.htpasswd_admin` |
| Production Compose project | `goat-it-production` |
| Preproduction Compose project | `goat-it-preproduction` |

The host Nginx is shared with another project. Never replace or delete files outside the six Goat It
vhosts listed in `nginx/sites-available/` and the three `goat-it-*.conf` snippets listed in
`nginx/snippets/`.

## 1. Deploy a configuration change

### From GitHub

- Merging to `main` runs `deploy-preproduction.yml` after validation. It deploys that exact commit.
- `deploy-production.yml` is manual: dispatch it **from `main`** and type the full 40-character SHA
  of the commit to deploy. The run refuses if it differs from the dispatched commit, and the VPS
  refuses unless it is the tip of `origin/main`. This typed-SHA gate is for **config** deploys;
  service deploys are release-driven and use the production tag allow-list (section 2).
- The `production` environment has a **10-minute wait timer**: the job waits before it starts, and
  you can cancel during the window. It applies to config deploys, service deploys and the nightly
  audit; the audit starts around 04:47 UTC.
- Config and service deploy jobs require the repository variable `INFRA_DEPLOY_ENABLED=true`; it is
  enabled. Set it to `false` to pause CI deployments. The switch is repo-level and does not cover
  the read-only nightly audit. A paused service dispatch is accepted and its deploy jobs are
  skipped; GitHub reports a skipped job as successful, so check the VPS history for the truth.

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
the checkout sync and the deploy. For production, the broker requires `--require-tip`
(`./scripts/deploy-broker.sh --require-tip <sha> production stack`); the audited break-glass is
`GOAT_IT_DEPLOY_ALLOW_NON_TIP=1`.

`sync-checkout.sh <sha>` deploys an older commit **only if it is on `origin/main`**, which is how
you roll back (see section 5). `deploy-stack.sh`:

- refuses to run when the secrets file is not `600`/`400`, not owned by you, or still contains
  placeholder values (it names the variables, never prints values, and audits the refusal);
- takes the global deploy lock, waiting up to `GOAT_IT_DEPLOY_LOCK_TIMEOUT` (default 600s) for a
  running deploy; a timeout fails before any change;
- validates the Compose model with the environment file;
- runs `scripts/check-network-subnets.sh`, which refuses a subnet overlap with any other Docker
  network (including the co-located project) and a stale Goat It network whose subnet or gateway no
  longer matches `scripts/lib/common.sh`;
- in production, refuses an app tag that is not `vX.Y.Z` and a recorded image digest that no longer
  matches the local image (`GOAT_IT_ALLOW_IMAGE_DRIFT=1` overrides the digest check);
- refuses a Compose change to the MongoDB image in either environment unless
  `GOAT_IT_ALLOW_MONGODB_CHANGE=1` is set; a planned change follows section 7;
- verifies MongoDB is healthy, takes a verified backup with `backup-mongodb.sh`, and applies
  pending API migrations before the API is created — on a first boot MongoDB is started first,
  the application user is provisioned with `ensure-mongodb-app-user.sh`, and the same
  backup/migration runs before the rest of the stack (see Database migrations); before the
  migrations, an authenticated deploy also provisions the configured application user when it is
  missing and leaves an existing user untouched; a failed backup or migration stops the deploy and
  leaves the previous API running; on a legacy unauthenticated container it verifies the configured
  user credentials, recreates MongoDB with `--auth` after the verified backup and before the
  migrations, and refuses before changing anything when a user is missing or a password does not
  match (see Enabling MongoDB authentication);
- runs `docker compose up -d --remove-orphans --wait --wait-timeout "${GOAT_IT_DEPLOY_WAIT_TIMEOUT:-180}"`
  (the first-boot MongoDB start uses `GOAT_IT_DEPLOY_FIRST_BOOT_TIMEOUT`, default 120); both
  timeouts must be positive integers;
- a failed **stack** deploy has no automatic rollback: containers created before the failure stay,
  an API migration may already be applied, and the broker records the failure. Recover with a
  forward fix, a service deploy of the previous image, or a verified restore; a failed **service**
  deploy rolls back to the previous image automatically when no migration was applied;
- prints the container status and runs the health checks;
- records who/when/which commit and the image references before and after in
  `/home/debian/goat-it-state/deploy-history.log`;
- does **not** pull images unless you pass `--pull` (only `api`, `web-admin`, `web-game`);
- does **not** run `docker compose down`, and does **not** prune images.

### Network rollout

Each stack declares two networks: `edge` (web-admin, web-game, the API and the loopback-published
ports) and an `internal: true` `backend` (the API and MongoDB only). `TRUST_PROXY` is the edge
gateway, never the backend gateway.

A host that still carries the single-network layout has the old edge names
`goat-it-production_goat-it-network-production` and
`goat-it-preproduction_goat-it-network-preproduction`. After both new stacks are verified, remove
only those two networks:

```bash
# `-edge`/`-backend` are the managed networks; remove only the legacy `*_goat-it-network_*` names.
docker network ls --format '{{.Name}}' | grep -E '^goat-it-(production|preproduction)(_|-)'
docker network rm goat-it-preproduction_goat-it-network-preproduction
docker network rm goat-it-production_goat-it-network-production
```

Never run `docker network prune` on this shared host. Verify the new layout before removing them:

```bash
docker network inspect goat-it-preproduction-edge --format '{{json .IPAM.Config}}'      # 172.22.0.0/16
docker network inspect goat-it-preproduction-backend --format '{{.Internal}}'          # true
docker exec goat-it-api-preproduction node -e "require('dns').lookup('goat-it-mongodb-preproduction',(e,a)=>console.log(e?e.code:a))"
docker exec goat-it-web-admin-preproduction node -e "require('dns').lookup('goat-it-mongodb-preproduction',(e,a)=>console.log(e?e.code:a))"  # ENOTFOUND
sudo iptables -t nat -S DOCKER | grep -E '9494|9696'   # the DNAT target is on the edge subnet
```

A rollback before the old networks are removed reuses them; after removal, redeploying the previous
commit recreates them with the same names and subnets. Compose also recreates the containers when
only the network attachment changes.

The first stack deploy after the split takes the normal verified backup, then recreates MongoDB alone
on the backend after that backup and before the migrations and the full `up`; no manual step is
needed for that direction. From the MongoDB recreation until the full `up` succeeds, the previous API
cannot reach MongoDB; if the migration fails, fix it and re-run `deploy-stack.sh`, or use the
rollback step below. Until a stack deploy has applied the layout, a service deploy is refused because
recreating one service would leave the stack split across two networks; it is also refused when the
API container is absent or its network layout cannot be read, because the same split cannot be ruled
out. Do the production stack deploy before the next production app release. Until that production
deploy, the nightly proxy-trust check fails for production; that is the expected signal to run it.

A configuration rollback to a commit that predates the edge/backend layout needs one extra step: the
old deploy script runs its migration one-off container on the legacy network before `up`, while the
running MongoDB is still on the backend. After `sync-checkout.sh <old-sha>`, take a verified backup
and recreate MongoDB on the old Compose network before the old deploy:

```bash
./scripts/backup-mongodb.sh production
STATE_ENV=/home/debian/goat-it-state/production.images.env
docker compose --env-file /home/debian/goat-it-secrets/production.env \
  $([[ -f "$STATE_ENV" ]] && printf -- '--env-file %s' "$STATE_ENV") \
  -f compose/production/docker-compose.yml -p goat-it-production \
  up -d --no-deps --wait mongodb
./scripts/deploy-stack.sh production
```

The old Compose `up` reattaches MongoDB to the legacy network; the old deploy can then back up and
migrate. The full `up` recreates the rest of the stack on the legacy network. After the rollback is
confirmed, the new `<env>-edge` and `<env>-backend` networks are empty and can be removed with
`docker network rm`; a later split deploy recreates them.

### Manually, from a workstation

```bash
ssh <vps-alias> '
  cd /home/debian/goat-it-infra &&
  ./scripts/sync-checkout.sh &&
  ./scripts/deploy-stack.sh preproduction
'
```

`<vps-alias>` is your local SSH alias for the VPS; it is intentionally not stored in this repository.
`sync-checkout.sh` refuses an `origin` remote outside the reviewed Goat It repository, sets
`GIT_TERMINAL_PROMPT=0`, uses BatchMode SSH and bounds the fetch to 120 seconds while it holds the
deploy lock. A non-default `GOAT_IT_{STATE,SECRETS,INFRA,BACKUP}_*` path is refused unless
`GOAT_IT_ALLOW_PATH_OVERRIDES=1` (the test harness sets it): a split state directory would split the
lock and the deployment history.

The checkout's SSH origin host is also pinned, by
`/home/debian/goat-it-secrets/infra-origin.host` (mode 600, one line): write the GitHub SSH alias used
by the checkout's `origin`. The alias stays host-local and is never committed; an
`https://github.com/...` origin is accepted without the file. `sync-checkout.sh` refuses an SSH origin
whose host does not match the file, so update the file before changing the alias. Create or update it
as `debian`:

```bash
install -m 600 /dev/null /home/debian/goat-it-secrets/infra-origin.host
printf '%s\n' '<github-ssh-alias>' > /home/debian/goat-it-secrets/infra-origin.host
stat -c '%a %U %n' /home/debian/goat-it-secrets/infra-origin.host
```

## 2. Deploy one application image

From an application release, the app workflow triggers `deploy-service.yml` in this repository
through a short-lived `goat-it-shepherd` installation token. Only this repository holds the VPS SSH
keys. The broker waits for the service deploy and then the app workflow runs its public health check.

A service deploy is refused when the running API is not attached to the edge network: the stack has
not applied the edge/backend layout yet, and recreating one service would leave the stack split
across two networks. It is also refused when the API container is absent or its network layout
cannot be read, because the same split cannot be ruled out. Run `deploy-stack.sh <environment>`
first.

Manual break-glass command:

```bash
cd /home/debian/goat-it-infra
./scripts/deploy-service.sh production api v1.2.3
./scripts/deploy-service.sh preproduction web-game develop
```

Production only accepts a `vX.Y.Z` release tag (`latest`, `develop` and any other mutable tag are
refused by the workflow, the broker and the script). The third argument is optional. Without it, the
tag already in effect is used. The script pulls only the target image and recreates only that
service with `--no-deps`. For `api`, it also verifies MongoDB, takes a verified backup and applies
pending migrations before recreating the container; `web-admin` and `web-game` never run
migrations. When the service is healthy, the tag and its registry digest are recorded in
`/home/debian/goat-it-state/<environment>.images.env`; later `deploy-stack.sh` runs load that file
after the secrets file, so they keep your tag instead of reverting to the one in the secrets file.
A failed deployment records nothing. The script refuses to recreate a service when it cannot resolve
the target registry digest, in both environments, so the recorded state always pins an image.

To see what ran before (and its image reference, for a rollback to a mutable tag):

```bash
grep 'service=api' /home/debian/goat-it-state/deploy-history.log | tail
```

To roll back a service, pass the previous release tag (production):

```bash
./scripts/deploy-service.sh production api v1.2.2
```

Prefer immutable release tags; a rollback to `latest` or `develop` cannot restore what ran before.
The previous digest-pinned reference is itself a valid rollback target, so a failed deploy after a
rollback still rolls back instead of giving up.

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
`sync-checkout.sh` and the deploy. CI does not call the broker directly: the restricted dispatcher
runs it after validating the `deploy` command (section 6). The wrapper copies itself to a temporary
path before syncing, because the sync resets the checkout, and deletes only that temporary copy. The
inner scripts skip the deploy lock through `GOAT_IT_DEPLOY_LOCK_HELD=1`; the per-environment backup
lock is still taken. The broker passes the deploy-lock descriptor to its direct workers, which hold
it until they exit, so the lock is not released if the broker is killed while a worker still runs;
external hooks close the descriptor. Use the same wrapper for a manual synced deploy:

```bash
./scripts/deploy-broker.sh --require-tip <sha> production stack
./scripts/deploy-broker.sh --require-tip <sha> production service api <tag>
```

Production and preproduction serialize on the same lock. There is no strict priority: a production
run can wait behind staging and fails loudly if the bounded wait expires. The deploy workflows share
one GitHub concurrency group per environment (`deploy-production`, `deploy-preproduction`) with
`cancel-in-progress: false` and `queue: max`, so a stack and a service dispatch queue instead of
replacing each other; the host lock remains the actual serialization and the final authority.

### Deployment visibility

The broker publishes a `deploy-summary` artifact on every **service** deploy: environment, service,
requested tag, deployed tag and manifest digest, health, migrations applied, rollback details, the
caller correlation ID and the matching audit lines. Config deploys do not publish it. The app
repositories consume it to create informational GitHub Deployments for the target environment
(`preproduction` / `production`), update one release PR comment on production and open one
production incident on failure or rollback. The VPS `deploy-history.log` remains the source of
truth; the artifact is a mirror. This visibility is best-effort and never changes the deploy
outcome.

The broker workflow passes the caller correlation ID to `deploy-broker.sh`; one run's audit lines are
bounded by the `deploy-broker start` and `deploy-broker ok` / `deploy-broker FAILED` lines carrying
`correlation=<id>`.

### Database migrations

The API image contains `migrate-mongo`, `configs/migrations/migrate-mongo.config.mjs` and the
versioned `migrations/` directory. `deploy-stack.sh` and an `api` service deploy run this sequence
before recreating the API:

1. verify the MongoDB container is healthy;
2. run `backup-mongodb.sh <environment>` and stop if the backup fails;
3. run `migrate-mongo status` and then `migrate-mongo up` in a one-off `api` container, holding the
   per-environment backup lock from after the backup through the migration, so a backup cannot
   sample the migration state before it and dump after it, and cannot be interrupted by the MongoDB
   reattachment;
4. only if both succeed, recreate the API and run the health checks.

A failed migration exits non-zero before the API is touched; the previous API keeps serving. A
successful migration followed by an unhealthy API still fails the deploy and records no new tag.
Migrations are not automatically rolled back with the image: prefer a forward fix. Use
`migrate-mongo down` only for the last recorded migration when its `down` is tested; for destructive
or incompatible changes, restore the verified backup (the live restore remains manual). An API image
that predates the bundled migration runner cannot be deployed through these scripts; use a forward
fix or the verified backup instead.

A first boot has no MongoDB container. `deploy-stack.sh` audits
`migrate skipped env=<environment> reason=no-mongodb-container`, starts only MongoDB, provisions
the application user, calls the migration helper again (which takes the first backup and applies
the initial migrations against the healthy database), and only then starts the rest of the stack.
An existing but unhealthy container still stops it. Before the migrations, an authenticated deploy
also provisions the configured application user when it is missing and leaves an existing user
untouched, so a retry after failed first-boot provisioning recovers before migrating. An `api`
service deploy refuses the no-MongoDB situation (`migrate refused ... reason=no-mongodb-container`)
because the API needs MongoDB: run `deploy-stack.sh` first.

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

Always preview first (the dry-run needs no sudo):

```bash
cd /home/debian/goat-it-infra
./scripts/apply-nginx.sh --dry-run
sudo ./scripts/apply-nginx.sh
```

The shared snippets in `nginx/snippets/` are part of the edge policy: `goat-it-tls.conf` owns the
TLS settings, `goat-it-security-headers.conf` owns the headers and `goat-it-proxy.conf` owns the
timeouts and upstream header pass-through. Every apply installs them to `/etc/nginx/snippets/`
before the vhosts; `--only` selects vhosts only, so a vhost can never drift from its snippets. A
shared-snippet change therefore reaches every environment at the next apply, even with `--only`;
treat it as a coordinated edge change to the whole host: review the dry-run diff, apply once, then
verify the staging and production hostnames.

A dry-run exits `1` when it finds differences, matching `diff` behavior; use the diff output to
review the change before applying it. A staged rollout uses `--only`:

```bash
./scripts/apply-nginx.sh --dry-run --only admin.staging.goat-it.fr
sudo ./scripts/apply-nginx.sh --only admin.staging.goat-it.fr
# validate the staging admin (see "Admin rate limiting and the fail2ban jail" below)
sudo ./scripts/apply-nginx.sh --only admin.goat-it.fr
```

An unknown `--only` name exits `2`; the source-file validation still checks the six vhosts and the
three snippets, the lock stays global, and the backup and rollback cover the selected vhosts plus all
snippets. `nginx -t` still parses the full loaded configuration, so a broken unselected vhost fails
the test and rolls the selected files back. A `--only` snapshot under
`/var/backups/goat-it-nginx/` contains only the selected vhosts and the snippets.

The script:

- validates that all six vhost source files and the three shared snippets exist and takes a lock;
- backs up the selected current `sites-available` files and every shared snippet under
  `/var/backups/goat-it-nginx/`;
- installs the snippets, then the selected repository vhosts;
- recreates the `sites-enabled` symlinks;
- runs `nginx -t`;
- reloads Nginx only if the test passes;
- restores the previous files with `cp -a` (mode and owner preserved), re-tests the restored
  configuration and reloads only if that test passes; a failed restore is logged and not reloaded;
- prunes old snapshots on success and after a failed apply;
- keeps the ten most recent snapshots;
- refuses to replace a non-symlink in `sites-enabled`;
- never touches vhosts outside the Goat It list.

`goat-it.fr` is the explicit `:443` default server, so unknown SNI and unknown Host land on the
public site. The directive keeps the default independent of the host's server-block order.

The edge policy is:

- Nginx owns HSTS (`max-age=63072000; includeSubDomains`, no `preload`), `X-Frame-Options`,
  `X-Content-Type-Options`, `Referrer-Policy` and `Permissions-Policy`, with `always` so the HTTPS
  `301`, `401`, `413` and `502/504` responses carry them too. `Permissions-Policy` is set per vhost
  so the applications keep their capabilities: the web and API vhosts re-use the headers the
  applications send, and the admin vhosts only disable camera, microphone and geolocation.
- The applications keep their nonce-based CSP; the admin vhosts, which do not set one, get a minimal
  `frame-ancestors 'none'; object-src 'none'; base-uri 'self'` policy.
- Every vhost overwrites `X-Forwarded-For` with `$remote_addr`, pins the upstream `Host` to its
  canonical name and asks for HTTP/1.1 with bounded connect/send/read timeouts. The API vhost caps
  request bodies at `512k`, matching the API's 524,288-byte `bodyLimit`; web and admin use `1m`.
- `server_tokens off` removes the Nginx version; the header remains `Server: nginx`.

The TLS policy lives in `goat-it-tls.conf`: TLS 1.2/1.3 only, the TLSRef 6.0 intermediate ECDSA
cipher list, `ssl_prefer_server_ciphers off`, `ssl_session_tickets off` and the `goat_it_ssl`
session cache. `ssl_session_tickets off` disables stateless tickets; resumption through the shared
session cache remains possible. DHE is absent, so there is no `ssl_dhparam` and no
`/etc/letsencrypt/ssl-dhparams.pem` dependency for these vhosts. OCSP stapling is intentionally
absent: Let's Encrypt does not run OCSP responders. The shared `:443` session cache is best effort
on this shared host: nginx 1.22.1 resumes sessions from the default server context, and the
co-located stack still uses Certbot's `le_nginx_SSL` zone.

CI parses the six vhosts and the real snippets with `nginx -t` against dummy certificates, checks
the exact `server_name` set, and fails when a vhost drops a snippet or when a vhost or shared
snippet matches the nginx 1.22.1 compatibility deny-list. The VPS Nginx version can differ from the
CI image: check `nginx -v` on the VPS when bumping the CI image.

After an apply, verify the edge on preproduction first (use the `staging` hostnames in the same
commands) and then production:

```bash
curl -sSI https://goat-it.fr/ | grep -Ei 'strict-transport|referrer|permissions|x-frame|x-content|^server:'
curl -sSI https://www.goat-it.fr/ | grep -Ei 'strict-transport|referrer|permissions|x-frame|x-content|^server:|^location:'
curl -sSI http://goat-it.fr/ | grep -Ei '^location:'
curl -sSI https://admin.goat-it.fr/ | grep -Ei '^HTTP/|strict-transport|referrer|permissions|x-frame|x-content|^server:'
for version in tls1_2 tls1_3; do
  if echo | openssl s_client -connect goat-it.fr:443 -servername goat-it.fr -"${version}" > /dev/null 2>&1; then
    echo "TLS ${version} accepted"
  else
    echo "TLS ${version} refused"
  fi
done
# TLS 1.0/1.1 must be refused; a local client that cannot offer them is inconclusive.
if output=$(echo | openssl s_client -connect goat-it.fr:443 -servername goat-it.fr \
  -min_protocol TLSv1 -max_protocol TLSv1.1 2>&1); then
  echo "LEGACY TLS ACCEPTED"
elif grep -qE 'tlsv1 alert protocol version|SSL alert number 70' <<< "${output}"; then
  echo "legacy TLS refused"
else
  echo "legacy TLS probe inconclusive"
fi
```

The headers must be present on the HTTPS `200` and `301` and on the production admin `401`, and
`Server` must be `nginx` without a version. Port-80 responses carry no security headers: HSTS is
valid only over HTTPS and the redirect is followed, so the HTTP check verifies `Location` only. The
TLS protocol check reports a refusal only when the server sends `tlsv1 alert protocol version`; a
timeout or a local `no protocols available` means the probe is inconclusive and the audit fails.

`admin.goat-it.fr` needs `/etc/nginx/.htpasswd_admin`, which is **not** in Git. Without it the
vhost answers 500. Create it with `htpasswd -B` (bcrypt) and keep it `root:www-data`, mode `640`.

### Admin rate limiting and the fail2ban jail

Both admin vhosts apply a per-IP request limit and the production admin logs Basic Auth failures for
the `nginx-admin-goat` jail. The filter and jail live in `host/fail2ban/`; `make fail2ban` validates
the filter against captured-style lines in the pinned Debian 12 image.

A cold admin page load makes 43 same-origin requests (53 with retries); `burst=80` leaves headroom,
and the sustained `1r/s` is the bot limit. Verify the staging vhost first with a normal browser load
(all assets 200) and then a burst:

```bash
seq 1 120 | xargs -P 20 -I {} curl -sS -o /dev/null -w '%{http_code}\n' \
  https://admin.staging.goat-it.fr/ | sort | uniq -c
```

The production admin needs credentials; after applying its vhost, load it once in a browser and,
from a throwaway address, run the same burst. The staging admin has no Basic Auth by design, so it
validates the rate limit, not the auth filter.

For the filter, test it against the repository fixture without touching the jail, then install and
reload:

```bash
sudo fail2ban-regex tests/fixtures/fail2ban/nginx-admin-auth.txt \
  host/fail2ban/filter.d/nginx-admin-auth.conf
sudo install -m 0644 host/fail2ban/filter.d/nginx-admin-auth.conf /etc/fail2ban/filter.d/
sudo install -m 0644 host/fail2ban/nginx-admin-goat.local /etc/fail2ban/jail.d/
sudo fail2ban-client -t
sudo systemctl reload fail2ban
sudo fail2ban-client status nginx-admin-goat
```

A wrong password for a real username from a throwaway address increments "Currently failed"; three
failures in 10 minutes ban it for an hour (`bantime.increment` doubles repeats up to a week). Keep the
probe below three failures to avoid banning the address, or unban it with
`sudo fail2ban-client set nginx-admin-goat unbanip <address>`.

### Certbot

`/etc/letsencrypt` stays on the host. The vhosts are managed in this repository and Certbot uses
`certonly --webroot` with `/var/www/certbot`; it never edits the Nginx files. Every port-80 server
block serves the ACME challenge location, and the renewal configuration reloads Nginx through a
hook.

The TLS policy comes from the repository snippet, not from
`/etc/letsencrypt/options-ssl-nginx.conf`. With `certonly --webroot` Certbot never creates or reads
`/etc/letsencrypt/ssl-dhparams.pem`; the Goat It vhosts do not reference either file. They remain on
the shared host for the co-located stack and must not be deleted.

Never select the Certbot nginx installer in any form: `certbot --nginx`, `certbot -i nginx`,
`certbot install` and `certbot enhance` rewrite the vhosts and re-add the Certbot TLS include and
`ssl_dhparam`.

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
  --deploy-hook "nginx -t && systemctl reload nginx"
sudo certbot renew --dry-run
```

Use the same `nginx -t && systemctl reload nginx` command for the existing renewal hook
(`renew_hook` in `/etc/letsencrypt/renewal/goat-it.fr.conf`). Certbot does not fail a renewal when a
hook fails, and its timer does not test nginx, so keep the test inside the hook and check the
journal.

`certbot renew --dry-run` does not run deploy hooks by default. `--run-deploy-hooks` makes it run
them on certbot 2.3.0 or newer; with an older certbot, run the hook command explicitly and check the
journal after the next renewal.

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
succeeds, and `<environment>.images.env` keeps the last successful tag and digest.

- One attempt, never recursive. A failed rollback leaves the failed container in place for manual
  intervention and audits `rollback FAILED`.
- A digest-pinned previous reference (the result of an earlier rollback) is parsed and used as the
  next rollback target, so a failed deploy after a rollback still restores the running image.
- Failures before the recreate (lock, secrets, Compose validation, pull, backup, migration, MongoDB
  health) never reach the gate, so the previous container is untouched.
- API deploys that applied a migration **skip** the automatic rollback: the new image understands
  the new schema, the old one may not. The audit says
  `rollback skipped reason=migrations-applied applied=N`; when the migration status could not be
  parsed it says `reason=migrations-status-unknown applied=-1`. Decide manually.
- `GOAT_IT_DEPLOY_WAIT_TIMEOUT` (default `180` seconds) bounds both the initial and the rollback
  `--wait`.

Audit examples:

```
rollback start env=production service=api failed=<failed-ref> previous=<previous-ref>
rollback ok env=production service=api previous=<previous-ref> health=pass
rollback FAILED env=production service=api previous=<previous-ref> reason=health
rollback skipped env=production service=api reason=migrations-applied applied=1 failed=<failed-ref>
rollback skipped env=production service=api reason=migrations-status-unknown applied=-1 failed=<failed-ref>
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

Or restore the backup manually. Each snapshot holds the selected vhosts and a `snippets/` directory
with the shared snippets installed when it was taken. Restore the vhosts and the snippet files from
the same snapshot, then test before reloading; a `snippets/` directory with no files means no shared
snippet was installed at apply time.

```bash
sudo cp /var/backups/goat-it-nginx/<timestamp>/api.goat-it.fr /etc/nginx/sites-available/api.goat-it.fr
sudo install -d -m 0755 /etc/nginx/snippets
sudo cp -a /var/backups/goat-it-nginx/<timestamp>/snippets/. /etc/nginx/snippets/
sudo nginx -t && sudo systemctl reload nginx
```

## 6. Secrets

The real files are:

```text
/home/debian/goat-it-secrets/production.env
/home/debian/goat-it-secrets/preproduction.env
```

They must be owned by `debian`, mode `600`, in a `700` directory; the deploy scripts stop
otherwise. Generate values with `openssl rand -base64 48` (HMAC secret), `openssl rand -hex 24`
(API keys) and `openssl rand -hex 32` (the two MongoDB passwords), different per environment and
per user.

The MongoDB credentials are:

- `MONGODB_ROOT_USERNAME` / `MONGODB_ROOT_PASSWORD`: administrator in the `admin` authentication
  database, with the built-in `root` role. It serves the healthcheck, backups, restores and user
  provisioning. The Compose files pass these values to environment-backed secret files mounted in
  the MongoDB container as uid/gid `999`, mode `0400`, read through
  `MONGO_INITDB_ROOT_USERNAME_FILE` / `MONGO_INITDB_ROOT_PASSWORD_FILE` on a fresh volume.
- `MONGODB_USERNAME` / `MONGODB_PASSWORD`: the API and migration user, created in `goat-it` with
  only `readWrite` on that database. The API receives these values directly; the MongoDB container
  never receives them.

The deploy scripts validate all four values before changing anything: both passwords need at
least 32 literal URI/YAML-safe characters, the usernames and the passwords must differ, and the
values must not contain `$`.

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

`MONGODB_PASSWORD` (application user): update the env file, then run
`./scripts/ensure-mongodb-app-user.sh <environment>` to change the password in MongoDB, then
`./scripts/deploy-service.sh <environment> api` to recreate the API with the new value. Existing
API connections may keep their old session until the service is recreated; do this in a controlled
window and preproduction first.

`MONGODB_ROOT_PASSWORD`: update the env file, change the password in MongoDB through an
authenticated session using the old mounted password, then force-recreate MongoDB so the new
secret file is mounted and the healthcheck resumes with the new value:

```bash
(
  set -euo pipefail
  source scripts/lib/common.sh
  load_environment production
  refuse_placeholders "${ENV_FILE}"
  validate_mongodb_credentials "${ENV_FILE}"
  export NEW_ROOT_PASSWORD="$(env_file_value "${ENV_FILE}" MONGODB_ROOT_PASSWORD)"
  docker exec -e NEW_ROOT_PASSWORD goat-it-mongodb-production sh -c '
    mongosh --username "$(cat /run/secrets/mongodb_root_username)" \
      --password "$(cat /run/secrets/mongodb_root_password)" \
      --authenticationDatabase admin --quiet \
      --eval "db.getSiblingDB(\"admin\").changeUserPassword(\"$(cat /run/secrets/mongodb_root_username)\", process[\"env\"][\"NEW_ROOT_PASSWORD\"])"
  '
  build_compose_command
  "${COMPOSE[@]}" up -d --no-deps --force-recreate --wait --wait-timeout 120 mongodb
  ./scripts/health-check.sh production
)
```

The running healthcheck uses the old mounted file until the recreate, so keep this window short.
Rotating a MongoDB username is a two-step operation: create the new user, update the env file,
recreate the affected containers, verify, then remove the old user.

Other secrets to rotate on suspicion: the CI deploy SSH keys, `/etc/nginx/.htpasswd_admin`.

### Restricted CI deploy key

Both CI deploy keys are forced-command keys. They authenticate as `debian`, but sshd runs only the
root-owned dispatcher `/home/debian/goat-it-bin/ssh-entrypoint.sh`; the client command is available
as `SSH_ORIGINAL_COMMAND`, which the dispatcher parses as data and never evaluates. It accepts only:

| Operation | Arguments |
| --- | --- |
| `deploy` | `<40-hex-sha> <production\|preproduction> stack --correlation <id>` |
| `deploy` | `<40-hex-sha> <production\|preproduction> service <api\|web-admin\|web-game> [<tag>] --correlation <id>` |
| `audit` | `[--simulate-failure\|--simulate-warning\|--simulate-abort]` |
| `audit-tail` | none; the last 400 history lines across the current log and `.1` |

Every other command is refused and recorded as `ssh-entrypoint REJECTED reason=...` (the rejected
value is never recorded). A production `deploy` always adds `--require-tip`; the broker checks it
again. The dispatcher source is `scripts/ssh-entrypoint.sh`; the key points at the stable copy
outside the mutable checkout, not at the repository path.

Install or update the stable copy when a dispatcher change is ready to deploy. Before the change
reaches `main`, the host checkout does not contain it: stage the reviewed file outside the checkout
and compare its hash before installing it.

```bash
# From the workstation: stage the reviewed file and compare its hash
# (shasum -a 256 on macOS, sha256sum on Linux).
scp scripts/ssh-entrypoint.sh <vps-alias>:/tmp/ssh-entrypoint.sh
shasum -a 256 scripts/ssh-entrypoint.sh
ssh <vps-alias> sha256sum /tmp/ssh-entrypoint.sh

# On the VPS: install the staged file as the root-owned stable copy.
sudo install -d -m 755 -o root -g root /home/debian/goat-it-bin
sudo install -m 755 -o root -g root /tmp/ssh-entrypoint.sh /home/debian/goat-it-bin/ssh-entrypoint.sh
sha256sum /home/debian/goat-it-bin/ssh-entrypoint.sh
rm /tmp/ssh-entrypoint.sh
```

After the merge, the checkout contains the merged dispatcher and the same install can read
`/home/debian/goat-it-infra/scripts/ssh-entrypoint.sh` directly; compare the checkout and
stable-copy hashes after the copy.

Restrict the two CI keys only after the merge that puts the dispatcher's accepted commands on `main`.
A dispatcher that does not accept the commands `main` currently sends refuses the deploy and audit
workflows as soon as the keys are restricted; a backward-compatible dispatcher can be installed and
the keys restricted before the merge.

The two CI keys end with `goat-it-infra-preproduction` and `goat-it-infra-production`. Keep a
timestamped copy of `~/.ssh/authorized_keys`, then add
`restrict,command="/home/debian/goat-it-bin/ssh-entrypoint.sh"` to each of those two lines. The
maintainer key and the recovery key stay unrestricted. Verify the server policy and the dispatcher
with a temporary test key:

```bash
sudo sshd -T -C user=debian,addr=127.0.0.1 \
  | grep -Ei 'permitrootlogin|passwordauthentication|pubkeyauthentication'
ssh-keygen -t ed25519 -f /tmp/goat-it-dispatcher-test -N ''
# add: restrict,command="/home/debian/goat-it-bin/ssh-entrypoint.sh" <the test public key>
ssh -i /tmp/goat-it-dispatcher-test -o IdentitiesOnly=yes debian@127.0.0.1 audit-tail
ssh -i /tmp/goat-it-dispatcher-test -o IdentitiesOnly=yes debian@127.0.0.1 id   # refused, exit 2
# remove the test line and the key files
```

After both CI keys are restricted, dispatch a manual preproduction deploy from `main` and the
nightly audit once, then wait for both runs:

```bash
gh workflow run deploy-preproduction.yml --ref main
gh workflow run operations-audit.yml --ref main
gh run list --workflow deploy-preproduction.yml --limit 1 --json databaseId,status,conclusion
gh run list --workflow operations-audit.yml --limit 1 --json databaseId,status,conclusion
```

Watch each run (`gh run watch <run-id> --exit-status`), then confirm `gh run view <run-id> --json
status,conclusion` reports `completed` and `success`. Open the preproduction run (`gh run view
<run-id> --web`) and confirm the `deploy-to-preproduction` job ran: a skipped job means
`INFRA_DEPLOY_ENABLED` is not `true` or the ref is not `main`, and the preproduction key was not
exercised. The audit run fails at its final step when the audit fails. Roll back by
restoring the `authorized_keys` copy; the stable copy can stay and is inert when no key points at it.
Changing the dispatcher requires reinstalling the stable copy and repeating the test-key check.
`debian` remains root-equivalent through the Docker group: the restriction limits a stolen CI key,
not a compromised host account.

### Adding a new variable

1. Add it to the Compose file with `${VAR:?VAR is required}`.
2. Add it to both `env/*.env.example` files with a placeholder, and to
   `scripts/check-env-examples.sh` (it fails CI until you do).
3. If it is a deploy setting, add its validation to `scripts/lib/common.sh` and call it from both
   deploy scripts; never print the value.
4. Add the real value to both server env files before the deploy that requires it.
5. Deploy and verify.

`CORS_ORIGIN` is an env-driven, non-secret setting: `https://goat-it.fr` in production and
`https://staging.goat-it.fr` in preproduction. The deploy scripts refuse `*` and the other
environment's origin. A missing value stops `docker compose config` before any container is touched.

### Enabling MongoDB authentication

This is the one-time transition from an unauthenticated MongoDB to `--auth`. The API image must
already support `MONGODB_USERNAME`/`MONGODB_PASSWORD`. The network split must already be deployed;
the authentication change can be combined with the first stack deploy that applies it.

1. Update the environment's mode-600 env file with the four MongoDB variables (`openssl rand -hex
   32` for both passwords). Do not deploy yet.
2. Pause automatic config/service deploys for preproduction (`INFRA_DEPLOY_ENABLED=false`) until the
   preparation and stack deploy are complete. Once the authentication commit is on `main`, sync the
   host checkout to that commit without deploying so the helper scripts are available:
   ```bash
   ./scripts/sync-checkout.sh <auth-commit-sha>
   ```
   The kill switch keeps the preproduction merge from deploying before the users exist. On
   production, sync the checkout to the same commit before the production preparation.
3. Take a fresh verified backup and verify the restore path on that pre-change stack:
   ```bash
   ./scripts/backup-mongodb.sh preproduction
   ./scripts/restore-test.sh preproduction
   ```
4. Create the users on the still-unauthenticated MongoDB. The helper stops the API, takes another
   verified backup, creates the root and application users, restarts the API and audits the result:
   ```bash
   ./scripts/prepare-mongodb-auth.sh preproduction
   ```
   The script refuses an already authenticated instance, a complete or foreign user set, a failed
   backup, a failed user creation or an API state that cannot be verified, and matches user
   identities per authentication database (root in `admin`, the application user in `goat-it`) so a
   misplaced configured name is refused as foreign. If creation fails after one of the two configured users exists, rerunning the helper
   completes only the missing configured user and aligns both user records with the env file; a
   foreign user set is refused without modification. If the API cannot be restarted after
   preparation, the helper exits non-zero and records `auth-prep FAILED` instead of `auth-prep ok`.
5. Deploy the authentication-enabled stack:
   ```bash
   ./scripts/deploy-stack.sh preproduction
   ```
   `deploy-stack.sh` sees the unauthenticated running container, verifies the two users and their
   configured passwords, takes the verified backup, recreates MongoDB with `--auth` and its secret
   files, then runs the migrations with the application user. If a user is missing or a password
   does not match it refuses before changing anything.
6. Verify:
   ```bash
   docker inspect --format '{{json .Config.Cmd}}' goat-it-mongodb-preproduction   # includes --auth
   docker inspect --format '{{.State.Health.Status}}' goat-it-mongodb-preproduction  # healthy
   docker exec goat-it-mongodb-preproduction mongosh --quiet --eval 'db.getSiblingDB("goat-it").getCollectionNames()'  # refused without credentials
   docker exec goat-it-web-admin-preproduction node -e "require('dns').lookup('goat-it-mongodb-preproduction',(e,a)=>console.log(e?e.code:a))"  # ENOTFOUND
   ./scripts/health-check.sh preproduction all
   ./scripts/backup-mongodb.sh preproduction
   ./scripts/restore-test.sh preproduction
   ```
7. Repeat on production in a maintenance window: update `production.env`, run
   `./scripts/prepare-mongodb-auth.sh production`, then `./scripts/deploy-stack.sh production`, and
   run the same verification against the production container names.

The deploy history records `auth-migration mongodb env=<environment> target=scram`; a refusal is
`auth-migration refused env=<environment> reason=users-missing`,
`reason=credentials-mismatch` or `reason=users-unverified`, and a failed recreate is
`auth-migration FAILED env=<environment> target=scram`.

If the authentication rollout fails, recover with the pre-change backup and the pre-authentication
commit; the procedure is in [Authentication rollback](#authentication-rollback).

## 7. MongoDB backups

### Manual backup

```bash
./scripts/backup-mongodb.sh production
./scripts/backup-mongodb.sh preproduction
```

The script reads the mode-600 env file, validates the root credentials and authenticates the
metadata query and `mongodump` with them when the running container uses `--auth`. The password is
sent through the process environment and stdin, never the Docker command line. During the
authentication transition it detects the still-unauthenticated container and dumps it without
credentials. Files are written to `/home/debian/backups/goat-it/<environment>/` (directory `700`,
files `600`), verified with `gzip -t`, then pruned by age and count after the new backup is verified:
production keeps 14 days / 50 archives, preproduction keeps 7 days / 14 archives. `GOAT_IT_BACKUP_RETENTION_DAYS` and `GOAT_IT_BACKUP_RETENTION_COUNT` are process environment
variables (for example in the cron wrapper); `backup.env` accepts only the off-site keys listed
below. Each archive has a sidecar
(`<archive>.json`) with the environment, database, size, sha256, creation time, collection counts
and the latest `migration_changelog` entry; the sidecar is pruned with its archive. The counts and
migration are sampled immediately before the dump. A plain write in between can make a restored
count slightly higher or put a newer migration in the archive than the sidecar recorded, which the
restore test reports as a warning rather than a failure. A deploy migration cannot land in that
window: `deploy-stack.sh` and an `api` service deploy hold the backup lock across `migrate-mongo up`.
An archive whose first migration appeared after a sidecar recorded none, or whose migration is older
than the sidecar, fails the restore test.

Backups on the same disk do not survive losing the VPS. The encrypted off-site copy and the
dead-man's switch are described below. A backup is not real until a restore has been rehearsed.

### Scheduled backups

The `debian` crontab runs `/home/debian/goat-it-secrets/backup-alert.sh` at 03:15 UTC for
production and 03:20 UTC for preproduction. The wrapper appends to
`/home/debian/backups/goat-it/<environment>.log`, rotates that log weekly, and also mails failures to
the local `debian` mailbox. It refuses to run while its `ALERT_EMAIL` is still the `CHANGE_ME`
placeholder. External alerting is handled by healthchecks.io; the local mailbox is a secondary record
and remote email would still need an SMTP relay.

Local retention is production 14 days / 50 archives and preproduction 7 days / 14 archives.

### Off-site encrypted copies

Each verified backup is encrypted and uploaded before the dead-man's switch is pinged:

| Item | Value |
| --- | --- |
| Destination | Backblaze B2, private bucket in the EU region, `<bucket>/<environment>/` |
| Object name | `goat-it-<timestamp>.archive.gz.age` plus the plaintext `goat-it-<timestamp>.archive.gz.json` metadata sidecar |
| Encryption | `age`, X25519; only the public key is on the VPS |
| Uploader | `rclone`, bucket-scoped application key with read/write/list/delete |
| Off-site retention | 14 days per environment |
| Alerting | healthchecks.io, one check per environment (period 1 day, grace 2 hours, email to the maintainer) |

`scripts/backup-mongodb.sh` loads `/home/debian/goat-it-secrets/backup.env` (mode `600`). The file
sets `GOAT_IT_BACKUP_POST_HOOK` to `/home/debian/goat-it-secrets/offsite-backup.sh`, the public
`AGE_RECIPIENT`, `OFFSITE_PATH` (`b2:<bucket>`), `RCLONE_CONFIG`, `OFFSITE_RETENTION_DAYS`, and one
`GOAT_IT_BACKUP_PING_URL_<ENVIRONMENT>` per environment. Because the script loads it, the
03:15/03:20 cron, deploy-triggered backups and manual runs all upload. Unknown keys, placeholder
values and a mode other than `600`/`400` stop the backup before anything is uploaded; a blank
optional URL is allowed, so a disabled ping or off-site setting does not block a local backup.

The hook encrypts into a private temporary directory, uploads with `rclone copyto`, verifies the
remote object size, uploads and verifies the plaintext metadata sidecar, and prunes objects older
than 14 days. A failed encryption or upload (including the sidecar) fails the backup, so the
dead-man's switch is not pinged and a deploy that needs the backup stops before touching the API. A
failed prune is logged as a syslog note and does not fail the backup, because both copies are
already verified.

The sidecar holds only metadata, not data. It lets a disaster-recovery host verify the environment,
size and sha256 of the decrypted archive before restoring it. A missing sidecar is tolerated for an
old archive and reported as a warning by the restore script.

The age identity is **not** on the VPS. It lives in the password manager and in an encrypted local
backup; losing it makes every off-site copy unreadable. Keep the private key out of Git and off the
server.

Reference copies of the hook, the cron wrapper, the logrotate rule and the full setup and restore
procedure are in [`host/backup/`](../host/backup/README.md) and
[`host/logrotate/`](../host/logrotate/README.md). Never restore production data into preproduction.

Verify the latest objects:

```bash
sudo -u debian rclone --config /home/debian/goat-it-secrets/rclone.conf \
  lsl b2:goat-it-backups/production
sudo -u debian rclone --config /home/debian/goat-it-secrets/rclone.conf \
  lsl b2:goat-it-backups/preproduction
```

A restore drill downloads and decrypts a copy on a trusted machine, then passes the plaintext archive
to `restore-test.sh --archive` for the isolated throwaway container; the exact steps are in
`host/backup/README.md`. Rehearse at least
once per quarter and after any key rotation. Rotating the age identity requires re-encrypting the
current copies or keeping the old identity until the old copies expire.

### Heartbeat alerting

Two healthchecks.io checks cover the daily backups:

| Check | Period | Grace | Alerts |
| --- | --- | --- | --- |
| `goat-it production backup` | 1 day | 2 hours | Email to the maintainer |
| `goat-it preproduction backup` | 1 day | 2 hours | Email to the maintainer |

`backup-mongodb.sh` pings the environment's URL only after the local archive is verified and the
off-site hook (archive and sidecar upload) returns success. A local-only backup with no hook does not
ping. A failed dump, encryption or upload fails the backup before the ping, so healthchecks.io alerts
when the ping is late or missing; a failed ping is a syslog note and does not fail the backup.
Deploy-triggered and manual backups also ping, so a successful deploy backup resets the timer.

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
sha256sum /home/debian/backups/goat-it/production/goat-it-<timestamp>.archive.gz
jq '{environment, database, size, sha256, collections: (.collection_counts | length), migration: .migration.fileName}' \
  /home/debian/backups/goat-it/production/goat-it-<timestamp>.archive.gz.json
```

The `sha256sum` output must equal the sidecar's `sha256`; its `size` must equal `stat -c '%s'` on the
archive.

### Restore into a scratch database

```bash
./scripts/restore-mongodb.sh production /home/debian/backups/goat-it/production/<backup>.archive.gz goat-it-restore
docker exec goat-it-mongodb-production sh -c 'mongosh --username "$(cat /run/secrets/mongodb_root_username)" --password "$(cat /run/secrets/mongodb_root_password)" --authenticationDatabase admin goat-it-restore --quiet --eval "db.getCollectionNames()"'
```

`restore-mongodb.sh` authenticates with the root credentials from the mode-600 env file. It writes
the root password into a temporary mode-600 config file inside the MongoDB container (never the
Docker command line) and removes it on exit.

The script refuses to target the live `goat-it` database and the MongoDB system databases (`admin`,
`config`, `local`). When a sidecar is present it verifies the sidecar's `environment`, `size` and
`sha256`, and it warns when an archive has no sidecar or is not mode `600`. A cross-environment
restore is refused unless `GOAT_IT_ALLOW_RESTORE_ENV_MISMATCH=1` is set; use that only for a verified
drill. Do not restore production data into preproduction: `admin.staging.goat-it.fr` is intentionally
open for contributor testing and is not an access boundary; see
[accepted risks](security-model.md#accepted-risks).

### Automated monthly restore test

The `debian` crontab runs `scripts/restore-test.sh preproduction` at 03:45 UTC on the first of the
month, after the daily backups and before the 04:37 UTC audit. The script:

- picks the newest local preproduction archive and requires its sidecar;
- verifies the sidecar environment, size and sha256, and `gzip -t`;
- starts a throwaway MongoDB container from the running image with `--network none`, a tmpfs data
  directory, `--user 999:999`, `--cap-drop ALL` and no published port, with mongod's 500 MB
  index-build free-space floor disabled because the sized tmpfs cannot provide it;
- restores into a scratch database with `mongorestore --archive --gzip --drop --stopOnError`;
- compares the restored collection counts and the latest migration with the sidecar (a missing
  collection, an archive migration older than the sidecar, or a first migration in an archive whose
  sidecar recorded none fails; document-count drift and a newer archive migration warn; an older
  sidecar without the fields is reported as unchecked);
- writes `/home/debian/goat-it-state/restore-test-preproduction.json` (mode 600), which the nightly
  audit reads, and removes the container; a container that survives removal fails the run.

Run it manually after a fresh backup to validate the sidecar fields:

```bash
./scripts/backup-mongodb.sh preproduction
./scripts/restore-test.sh preproduction
jq . /home/debian/goat-it-state/restore-test-preproduction.json
```

`GOAT_IT_RESTORE_TEST_MAX_ARCHIVE_AGE_HOURS` (default 72) bounds the newest local archive in the
automated mode; `GOAT_IT_RESTORE_TEST_TMPFS_MB` (default 256, maximum 320) sizes the throwaway data
tmpfs. A larger data tmpfs can make the container run out of its 768 MiB memory budget.

The audit warns when no result exists, warns at 31 days, fails at 35 days, fails a `failed` result,
and fails a `running` result older than two hours. A failed check opens or updates the single
`ops audit` issue. The script never restores into the live MongoDB.

The manual off-site drill is separate and still required: decrypt the newest off-site copy on a
trusted machine, then pass the plaintext archive to the same isolated container:

```bash
# On the trusted machine: download, decrypt and transfer with mode 600.
ssh <vps-alias> 'install -d -m 700 /home/debian/backups/goat-it/restore'
scp -p <file>.archive.gz <file>.archive.gz.json <vps-alias>:/home/debian/backups/goat-it/restore/
ssh <vps-alias> 'chmod 600 /home/debian/backups/goat-it/restore/<file>.archive.gz*'
ssh <vps-alias> '/home/debian/goat-it-infra/scripts/restore-test.sh production --archive /home/debian/backups/goat-it/restore/<file>.archive.gz'
```

`--archive` skips the 72-hour freshness limit and still verifies the sidecar. Remove the plaintext
copy from the trusted machine and the VPS after the drill. Rehearse at least once per quarter and
after any age key rotation.

### Live restore (destructive)

Only after taking a fresh backup and getting explicit approval:

```bash
docker exec -i goat-it-mongodb-production sh -c '
  mongorestore \
    --username "$(cat /run/secrets/mongodb_root_username)" \
    --password "$(cat /run/secrets/mongodb_root_password)" \
    --authenticationDatabase admin \
    --archive --gzip --drop --nsFrom="goat-it.*" --nsTo="goat-it.*"
' < /home/debian/backups/goat-it/production/<backup>.archive.gz
```

The root password is read from the mounted mode-0400 secret files inside the container; it never
appears in the host command line or shell history. `--drop` drops, before restoring, only the
collections that are present in the archive; collections absent from the archive are left untouched.

### Authentication rollback

If the authentication rollout must be reverted, use the verified pre-change backup and the last
pre-authentication commit. The old Compose definition does not pass `--auth`, so MongoDB keeps the
same data volume but accepts unauthenticated connections again; the users remain in `admin` but are
inert while authentication is disabled.

1. Sync the checkout to the last pre-authentication commit that is on `origin/main`:
   ```bash
   ./scripts/sync-checkout.sh <pre-auth-sha>
   ```
2. Recreate MongoDB with that pre-authentication Compose definition (without `--auth` and without
   the secret mounts), then restore the verified pre-change archive if the database must also be
   rewound:
   ```bash
   source scripts/lib/common.sh
   load_environment production
   build_compose_command
   "${COMPOSE[@]}" up -d --no-deps --force-recreate --wait --wait-timeout 120 mongodb
   # Explicit approval required: this is the documented live-restore exception.
   docker exec -i goat-it-mongodb-production mongorestore \
     --archive --gzip --drop --nsFrom='goat-it.*' --nsTo='goat-it.*' \
     < /home/debian/backups/goat-it/production/<pre-change-backup>.archive.gz
   ```
3. Deploy the pre-authentication stack and verify:
   ```bash
   ./scripts/deploy-stack.sh production
   ./scripts/health-check.sh production all
   ```
4. The MongoDB credential variables can stay in the mode-600 env file; the pre-authentication
   Compose files ignore them. Remove them only after the rollback is confirmed and the API no longer
   uses them.

### MongoDB version changes and FCV

MongoDB separates the binaries from the data format through `featureCompatibilityVersion` (FCV).
A newer binary can run at the previous FCV; while it does, the data stays readable by the previous
version and a single-version downgrade is still possible. Raising FCV enables the new data formats;
after that, a rollback is a restore, not a downgrade. `setFeatureCompatibilityVersion` is a separate
step from the image swap; the image swap needs the container restart.

MongoDB 9.0 only upgrades from 8.3 or 8.0; check the target version's upgrade path before starting.

Both environments run the 9.0 series at FCV 9.0. The Compose files are the source of truth for the
intended MongoDB tag and digest; a running container is compared with that pin before a deploy.

A patch release within the same series follows the procedure below without step 7: the FCV does not
change. The pre-upgrade backup is the rollback path for a same-series patch because a patch-to-patch
downgrade is not documented.

`deploy-stack.sh` refuses a Compose change to the MongoDB image unless
`GOAT_IT_ALLOW_MONGODB_CHANGE=1` is set, so an ordinary config deploy cannot apply the new image
silently. The normal path is the manual swap in step 5; set the override only for a deliberate
`deploy-stack.sh` run after the backup and maintenance steps below.

Procedure per environment:

1. Pre-pull the target image so the swap stays inside the maintenance window.
2. Check that no deploy is running or queued, then hold the deploy lock. Keep this shell open for
   the procedure; the lock is released when it exits:
   ```bash
   cd /home/debian/goat-it-infra
   source scripts/lib/common.sh
   load_environment <environment>
   acquire_lock "${STATE_DIR}/deploy.lock" "manual-mongodb-<version>"
   ```
3. Stop the API container to stop writes.
4. Take and verify the pre-upgrade backup now that writes have stopped:
   `./scripts/backup-mongodb.sh <environment>`; verify with `gzip -t`, the sidecar size and sha256,
   and a scratch restore when possible.
5. Recreate only MongoDB with a temporary Compose override kept outside the repository (mode
   `600`). The override must repeat the exact `tag@sha256:...` reference from the Compose file; a
   tag-only reference leaves the running image different from the pin and the next deploy refuses
   it:
   ```yaml
   # /home/debian/goat-it-state/mongodb-<version>.override.yml
   services:
     mongodb:
       image: "mongo:<version>@sha256:<digest>"
   ```
   ```bash
   build_compose_command
   "${COMPOSE[@]}" -f /home/debian/goat-it-state/mongodb-<version>.override.yml \
     up -d --no-deps --wait --wait-timeout 120 mongodb
   ```
6. Verify `db.version()`, the counts (`questions` 1100, `question_themes` 17,
   `migration_changelog` 3), the indexes and `db.runCommand({validate: "<collection>"})` through
   an authenticated `mongosh` session using the mounted root secret files; unauthenticated queries
   are refused once `--auth` is active.
7. Set FCV only after the burn-in (major and minor upgrades only; skip for a same-series patch):
   `db.adminCommand({setFeatureCompatibilityVersion: "9.0", confirm: true})` (or `"8.3"` at the
   intermediate step) over an authenticated session.
8. Start the API and run `./scripts/health-check.sh <environment>`.
9. Take and verify a fresh backup with `./scripts/backup-mongodb.sh <environment>`.

Never deploy a Compose file with an older MongoDB pin after FCV 9.0.

For a same-series patch, or after an FCV bump, the rollback is a restore, not an in-place downgrade:
recreate MongoDB on a clean volume with the previous image (a Compose override that sets both the
previous `tag@sha256` reference and a new named volume), restore the pre-upgrade archive with an
authenticated `mongorestore` using the mounted root secret files (`--username`/`--password` read from
`/run/secrets`, `--authenticationDatabase admin`, `--archive --gzip --nsFrom='goat-it.*'
--nsTo='goat-it.*'`), verify `db.version()`, the counts, indexes and `validate`, then start the API
against it and run
`./scripts/health-check.sh <environment>`. The scratch and live restore procedures above replace
data in the running server and do not change its binary. Keep the old volume for investigation, and
update the base Compose image pin and volume name before any retry or ordinary deploy; a retry that
reuses the base volume boots the new image on the old data.

For an adjacent major or minor downgrade before the FCV step, recreate the previous image instead.

## 8. Nightly operations audit

`.github/workflows/operations-audit.yml` triggers `scripts/operations-audit.sh` on the VPS every day
at 04:37 UTC, and on demand. The production environment wait timer starts the job around 04:47 UTC.
It is read-only: it never changes the stack. The workflow hands the report to
`scripts/report-operations-audit.sh`, which owns the `ops audit` failure issue and the `ops warning`
issue with the `goat-it-shepherd` App token (issues only).

| Check | Passes when | Warns when | Fails when |
| --- | --- | --- | --- |
| Health | `health-check.sh <environment> all` exits 0 for both environments | — | any endpoint does not answer |
| Public endpoints | the admin answers 401, the API `/health` 200, the apex and staging 200 | — | a probe cannot connect or answers another status |
| TLS | `goat-it.fr` expires in 21 days or more | — | the certificate expires sooner, is unreadable, or the handshake fails |
| TLS protocols | TLS 1.0/1.1 is refused and TLS 1.2/1.3 succeed | — | a legacy protocol is accepted, a current protocol is refused, or the local client cannot probe |
| DNS | `scripts/check-dns.sh` exits 0: the managed names agree, no AAAA is published, and DS/CAA/MX/SPF/DMARC are present | — | a query fails, a name disagrees, an AAAA appears, or a required record is missing or wrong |
| Off-site backup | the newest B2 `*.archive.gz.age` object per environment is at most 26 hours old and non-empty | — | the directory is empty, listing fails, the newest archive is empty or older |
| Restore test | the preproduction `restore-test-preproduction.json` is `ok` and younger than 31 days | no result recorded yet, 31-34 days old, or a run in progress for at most 120 minutes | a `failed` result, a `running` result older than 120 minutes, or an `ok` result 35 days or older |
| Disks | `/`, the backup root and `/var/lib/docker` are under 80% used, de-duplicated by device | 80-89% used | 90% or more used |
| Secret files | `production.env`, `preproduction.env`, `backup.env` and `rclone.conf` are regular files, mode 600/400, owned by `debian`, in a non-group/world-writable directory | — | a file is missing, symlinked, has another mode or owner, its directory is writable, or its directory mode cannot be read |
| Deploy history | `deploy-history.log` is under 10 MiB | 10-49 MiB | 50 MiB or more |
| fail2ban | the service is active and `nginx-admin-goat` and `sshd` are loaded | the runtime state cannot be read without sudo, but the configuration and jail files are valid | the service is inactive, a jail is missing, or the configuration test fails |
| Firewall | `ufw.service` is active and `/etc/ufw/ufw.conf` has `ENABLED=yes` | — | the unit is inactive, filtering is disabled, or `/etc/ufw/ufw.conf` is unreadable |
| Public listeners | only 22/80/443 and loopback/DHCP sockets listen | — | any other public socket listens |
| Proxy trust | the published API port DNAT target is inside the edge subnet for both environments | the Docker NAT rules cannot be read without sudo, or no rule is found | the target is outside the edge subnet |
| Swap | at least one swap device is active | — | no active swap device |
| Memory pressure | `some avg10` under 10% and `full avg10` under 1% | `some avg10` at least 10% or `full avg10` at least 1% | `some avg10` at least 50% or `full avg10` at least 10% |
| Pending reboot | no `/var/run/reboot-required` or younger than 7 days | pending for 7-13 days | pending for 14 days or more |
| Nginx package | no `nginx`/`libnginx-*` upgrade is pending | an upgrade is pending | — |
| Timezone | `timedatectl` reports `UTC` or `Etc/UTC` | another timezone | — |
| Large logs | every `btmp` and nginx log is under 100 MiB | 100-499 MiB | 500 MiB or more, or the nginx log directory is missing or unsearchable |
| Journald | `journalctl --disk-usage` under 600M | 600M or more | 1G or more |
| Logrotate | `logrotate.timer` active, `logrotate -d` exits 0 and the btmp override is present | the btmp override is missing | the timer is inactive or the configuration fails |
| Docker disk | under 50 dangling images and 200 dangling volumes | 50/200 or more | 150/500 or more |
| Docker prune | the last completed run is at most 72 hours old | no record or older than 72 hours | — |
| Docker updates | no Docker, containerd, compose or buildx package is upgradable | any is upgradable | — |
| Restarts | every app container has no restart recorded, or its last start is older than 24 hours | — | `RestartCount` is above zero and the container started in the last 24 hours; a deploy recreates containers with a zero count, so it stays green |

The 26-hour off-site window covers the daily 03:15/03:20 UTC backup plus the two-hour healthchecks.io
grace: a single missed backup fails the next audit instead of waiting for the dead-man's switch.

The restore-test thresholds are 31 days (warning) and 35 days (failure), with a two-hour stuck-run
limit. A missing result is a warning so the audit stays green between the deploy and the first
monthly run; a failed, stuck or stale result fails the audit and opens the `ops audit` issue.

`deploy-history.log` rotates in `scripts/lib/common.sh` before an append at 5 MiB, keeping five
generations; `audit-tail` reads the current file and `.1`. The audit row above is the backstop that
catches a rotation that stopped working.

A planned reboot gives every container a fresh `State.StartedAt`; a restart-policy restart in that
window has a non-zero `RestartCount`, so the restart check fails for up to 24 hours after a reboot
that restarted a container. A deploy recreates containers with a zero count and stays green.

A failed run creates, updates or reopens one issue labeled `ops audit` (marker
`<!-- goat-it-ops-audit -->`) with the report and the run URL. A failed run also closes an open
warning issue as superseded. The next green run comments on the failure issue and closes it.

A successful run with warnings creates, updates or reopens one issue labeled `ops warning` (marker
`<!-- goat-it-ops-audit:warning -->`), assigned to the maintainer, with the report and the run URL.
`report-operations-audit.sh` comments on creation or reopening, and retries a failed notification on
the next warning run, so the maintainer is tagged once per incident. A run whose report has a valid
`<!-- goat-it-audit-warnings:N -->` marker with zero warnings comments on the warning issue and closes
it; a report without the marker (an older audit script) leaves the warning issue unchanged and the
run logs a warning. The report shows the VPS checkout commit, so a stale script is visible.

Thresholds live at the top of `scripts/operations-audit.sh` and in the table above; change both
together. To exercise the alert paths without touching a threshold:

```bash
# From GitHub: Actions > Nightly Operations Audit > Run workflow
#   simulate_failure = true  -> failure issue
#   simulate_warning = true  -> warning issue
#   simulate_abort = true    -> early-abort report path
/home/debian/goat-it-infra/scripts/operations-audit.sh --simulate-failure
/home/debian/goat-it-infra/scripts/operations-audit.sh --simulate-warning
/home/debian/goat-it-infra/scripts/operations-audit.sh --simulate-abort
```

`--simulate-failure` adds one deterministic failed check (exit 1); `--simulate-warning` adds one
deterministic warning (exit 0); `--simulate-abort` stops the script after the report trap and before
the checks, so the "stopped early" report path is exercised (exit 1). All three leave every real
threshold unchanged and cannot be combined. When `backup.env` is missing or unsafe the audit fails
closed and reports why in the issue's details section.

Captured command output is HTML-escaped and fenced with four backticks before it reaches the issue,
so a log line cannot forge the `<!-- goat-it-audit-warnings:N -->` count the reporting script reads.

### DNS records

The zone, its records and the replacement procedure live in [dns.md](dns.md). The nightly audit runs
`scripts/check-dns.sh`; run the same check after a panel change, from a workstation and from the VPS:

```bash
./scripts/check-dns.sh
make dns
```

A restrictive CAA record that excludes Let's Encrypt breaks the next renewal, not the current
certificate; a missing CAA record does not restrict issuance, but the nightly verifier fails until
the policy is published. `_dmarc.goat-it.fr` starts at `p=none` and receives reports at
`dmarc@goat-it.fr`.

## 9. Disaster recovery

The sequence matters: start only MongoDB, restore the backup, then let `deploy-stack.sh` back up and
migrate the restored database before it creates the rest of the stack. Starting the whole stack
first would migrate an empty database and then restore an older migration changelog under a newer
API image.

### 9.1 Host prerequisites

1. Install Docker Engine and the Compose plugin; create the `debian` user, add it to the `docker`
   group, and install `git ca-certificates curl jq openssl python3 age rclone logrotate fail2ban ufw`
   plus a `mail` transport (`bsd-mailx` or `mailutils`) for the backup wrapper.
2. Install Nginx, Certbot and the host maintenance references (journald, swap, logrotate, Docker
   pruning) from `host/`; apply the SSH hardening and both fail2ban jails from `host/ssh/` and
   `host/fail2ban/`.
3. Point DNS at the new host (records and TTL procedure in [dns.md](dns.md)) and either restore
   `/etc/letsencrypt` from the off-server backup or
   issue the certificate **before** applying the vhosts. `certbot certonly --standalone` works on a
   fresh host; the webroot flow needs the vhosts, so reuse the existing lineage when possible.
4. Clone this repository to `/home/debian/goat-it-infra` with the deploy key.
5. Create the private directories:
   ```bash
   install -d -m 700 /home/debian/goat-it-state /home/debian/goat-it-secrets /home/debian/backups/goat-it
   install -d -m 700 /home/debian/backups/goat-it/restore
   sudo install -d -m 755 /var/www/certbot/.well-known/acme-challenge
   ```
6. Restore the secrets from the off-server backup: `/home/debian/goat-it-secrets/*.env`,
   `backup.env`, `rclone.conf` (all mode `600`, directory `700`) and
   `/etc/nginx/.htpasswd_admin` (`root:www-data`, mode `640`). Keep the age identity off the VPS.
   Also recreate `/home/debian/goat-it-secrets/infra-origin.host` (mode `600`, one line: the GitHub
   SSH alias used by the checkout's `origin`, section 1). It is host-local, not part of the
   off-server backup, and an SSH `origin` cannot be fetched until it exists.
7. Write the last known-good image state directly, **before** any deploy; do not use
   `deploy-service.sh` on a host with no stack:
   ```bash
   cat > /home/debian/goat-it-state/production.images.env <<'EOF'
   API_TAG=vX.Y.Z
   API_DIGEST=sha256:<digest>
   WEB_ADMIN_TAG=vX.Y.Z
   WEB_ADMIN_DIGEST=sha256:<digest>
   WEB_GAME_TAG=vX.Y.Z
   WEB_GAME_DIGEST=sha256:<digest>
   EOF
   chmod 600 /home/debian/goat-it-state/production.images.env
   ```
   The tag/digest pairs come from the history log or the password-manager record. Production only
   accepts `vX.Y.Z`; the recorded digests keep a later config deploy from following a moved tag.

### 9.2 Start MongoDB and restore the data

8. Start only MongoDB. The Compose file creates the fixed volume names; do not rename them. On the
   empty volume the image creates the root user from the two mounted secret files; the application
   user is provisioned before the stack deploy in step 12:
   ```bash
   cd /home/debian/goat-it-infra
   source scripts/lib/common.sh
   load_environment production
   build_compose_command
   "${COMPOSE[@]}" up -d --no-deps --wait --wait-timeout 120 mongodb
   ```
9. On a trusted machine, download the newest off-site pair from B2: the encrypted archive and its
   plaintext sidecar (`<archive>.json`). Verify the sidecar's `environment`, `size` and `sha256`
   against the decrypted archive, then transfer the plaintext copy with mode `600`:
   ```bash
   install -d -m 700 "$HOME/goat-it-restore"
   rclone copyto b2:goat-it-backups/production/<archive>.archive.gz.age "$HOME/goat-it-restore/<archive>.archive.gz.age"
   rclone copyto b2:goat-it-backups/production/<archive>.archive.gz.json "$HOME/goat-it-restore/<archive>.archive.gz.json"
   age --decrypt --identity goat-it-backup-age.key \
     --output "$HOME/goat-it-restore/<archive>.archive.gz" "$HOME/goat-it-restore/<archive>.archive.gz.age"
   sha256sum "$HOME/goat-it-restore/<archive>.archive.gz"   # compare with the sidecar (macOS: shasum -a 256)
   wc -c < "$HOME/goat-it-restore/<archive>.archive.gz"     # compare with the sidecar
   scp -p "$HOME/goat-it-restore/<archive>.archive.gz" "$HOME/goat-it-restore/<archive>.archive.gz.json" \
     <vps-alias>:/home/debian/backups/goat-it/restore/
   ssh <vps-alias> 'chmod 600 /home/debian/backups/goat-it/restore/<archive>.archive.gz*'
   ```
   Remove the plaintext archive and sidecar from the trusted machine after the restore. An archive
   without a sidecar has no `<archive>.json`: download and decrypt the `.age` object to
   `<archive>.archive.gz`, skip the `.json` download and its `scp` path, transfer only the decrypted
   `<archive>.archive.gz`, and skip the sidecar comparisons.
10. Live-restore the archive into the empty database. This is the documented DR exception to
    `restore-mongodb.sh`, which refuses the live `goat-it` database; get explicit approval first:
    ```bash
    docker exec -i goat-it-mongodb-production sh -c '
      mongorestore \
        --username "$(cat /run/secrets/mongodb_root_username)" \
        --password "$(cat /run/secrets/mongodb_root_password)" \
        --authenticationDatabase admin \
        --archive --gzip --drop --nsFrom="goat-it.*" --nsTo="goat-it.*"
    ' < /home/debian/backups/goat-it/restore/<archive>.archive.gz
    ```
11. Verify the restore before creating the API: compare the `questions`, `question_themes` and
    `migration_changelog` counts with the source state, check the indexes, run
    `db.runCommand({validate: "<collection>"})` for each collection, and `db.version()` through an
    authenticated session:
    ```bash
    docker exec goat-it-mongodb-production sh -c '
      mongosh --username "$(cat /run/secrets/mongodb_root_username)" \
        --password "$(cat /run/secrets/mongodb_root_password)" \
        --authenticationDatabase admin --quiet --eval "db.getSiblingDB(\"goat-it\").getCollectionNames()"
    '
    ```

### 9.3 Finish the stack

12. Provision the application user, then deploy the stack so the API migrations roll forward from
    the restored changelog. The deploy takes a fresh backup of the restored database first:
    ```bash
    ./scripts/ensure-mongodb-app-user.sh production
    ./scripts/deploy-stack.sh --pull production
    ```
13. Apply the vhosts and confirm the certificate (the dry-run needs no sudo):
    ```bash
    ./scripts/apply-nginx.sh --dry-run
    sudo ./scripts/apply-nginx.sh
    sudo certbot renew --dry-run
    ```
14. Install the cron wrapper and the crontab from `host/crontab.example`; verify
    `/home/debian/backups/goat-it/production.log` and the healthchecks.io checks.
15. Enable UFW and confirm only 22, 80 and 443 are reachable; verify `docker ps` shows only
    loopback-published ports.
16. Exercise the alert path and then run a green audit:
    ```bash
    ./scripts/operations-audit.sh --simulate-failure
    ./scripts/operations-audit.sh
    ./scripts/health-check.sh production all
    ```
17. Verify all six domains and the production admin Basic Auth.

Never recreate MongoDB data from memory; use the verified backup. A failed backup in step 12 stops
the deploy before any migration runs. A failed migration stops the deploy before the API container
is created or recreated, but migrations that already finished stay applied. Restoring the verified
backup rewinds `migration_changelog` but replaces only the collections present in the archive, so
collections that completed migrations created stay in the database: review and drop them before
replaying the migration.


## 10. Troubleshooting

| Symptom | Check |
|---|---|
| `Missing or unreadable environment file` | The secret file path |
| `has mode 644; expected 600` | `chmod 600` the file; `chmod 700` its directory |
| `still contains example placeholder values for: ...` | Replace those variables in the server env file |
| `REJECTED ... reason=weak-api-key` / `reason=equal-api-keys` | Generate a long enough key; `ADMIN_API_KEY` and `GAME_API_KEY` must differ. The audit line names only the variables |
| `REJECTED ... reason=empty-value` / `reason=placeholder` | A quoted empty value or a placeholder is still in the env file; replace it |
| `REJECTED ... reason=api-key-not-literal` | An API key is an interpolation expression such as `${GAME_API_KEY}`. Compose expands unquoted and double-quoted env-file values, so write the literal key the API should use |
| `REJECTED ... reason=invalid-cors-origin` | Set `CORS_ORIGIN` to the environment's exact `https://` origin, never `*` or the other environment's origin |
| `REJECTED ... reason=weak-mongodb-credential` / `reason=equal-mongodb-passwords` / `reason=equal-mongodb-users` / `reason=invalid-mongodb-username` / `reason=mongodb-credential-not-literal` | Fix the named MongoDB variable in the env file: use at least 32 literal URI-safe password characters, different root and application usernames and passwords, and no `$` |
| `CORS_ORIGIN is required` / `MONGODB_... is required` | Add the variable to the server env file; Compose stops before touching a container |
| `MongoDB does not contain the configured root and application users` / `auth-migration refused ... reason=users-missing` | Run `./scripts/prepare-mongodb-auth.sh <environment>` on the still-unauthenticated instance before deploying; see Enabling MongoDB authentication |
| `MongoDB credentials in ... do not match the stored users` / `auth-migration refused ... reason=credentials-mismatch` | Align `MONGODB_ROOT_PASSWORD` and `MONGODB_PASSWORD` in the env file with the users created on the still-unauthenticated instance, then redeploy; the deploy refuses before enabling `--auth` |
| `Cannot verify or provision the MongoDB application user` / `migrate FAILED ... step=app-user` | Check the root credentials and the application user in `deploy-history.log`; an authenticated deploy creates a missing application user before the backup and migrations |
| `could not restart <api-container>` / `auth-prep FAILED ... status=1` | Start the API container or run `./scripts/deploy-stack.sh <environment>`; the preparation does not report success when the API restart failed |
| `Cannot read the state of <api-container>` / `Cannot query Docker while checking <api-container>` / `detail=api-inspect-failed` or `detail=docker-unavailable` | Check the Docker daemon and `docker inspect <api-container>`; the preparation refuses before backing up or changing users when an existing API state cannot be verified |
| `MongoDB on ... is not running with authentication` | The deployment has not recreated MongoDB with `--auth` yet, or the container is still the legacy one; deploy the stack after the users exist |
| `MongoDB on ... already contains the configured users` / `already contains other users` / `already running with authentication` | The user set is complete or foreign (`detail=users-exist` / `detail=foreign-users`) or authentication is already enabled. A complete configured set needs no preparation; use `./scripts/ensure-mongodb-app-user.sh <environment>` to update the application user or rotate `MONGODB_PASSWORD`. Inspect and resolve a foreign user set before retrying |
| MongoDB authentication fails after a credential change | Verify the env file value matches the user in MongoDB (`ensure-mongodb-app-user.sh` for the application user; `changeUserPassword` then force-recreate MongoDB for the root user) and check `docker inspect --format '{{.State.Health.Status}}' <mongodb-container>` |
| `The application user provisioning ... returned an unexpected result` / `Cannot provision the MongoDB application user` | Check the root credentials in the env file and `docker logs <mongodb-container>`; the root `admin` user must be able to authenticate over `--auth` |
| `Cannot determine whether MongoDB authentication is enabled` / `Cannot read the MongoDB authentication state` | Check the Docker daemon and `docker inspect <mongodb-container>`; the backup, restore and deploy scripts refuse rather than guessing |
| `read-only file system` / `EACCES` in an app log | The process writes outside `/tmp`; make it write into `/tmp`, which is already the service's tmpfs. Do not disable `read_only` or add a second tmpfs: the stacks and `scripts/check-consistency.sh` allow exactly one sized `/tmp` tmpfs per app |
| MongoDB restarts or exits with the unprivileged user | Check that `/data/db` is owned by `999:999`; repair the named volume as described under container runtime limits |
| A container was OOM-killed | Check `docker inspect --format '{{.State.OOMKilled}}' <container>`; raise the limit in both Compose files, update the runtime table and the guard, then re-validate |
| `required variable is missing` | Add the variable to the server env file |
| `Timed out after 600s waiting for ...deploy.lock` | A deploy is holding the lock; inspect `deploy-history.log` for `lock waiting`/`lock acquired`, wait, or re-dispatch. Raise `GOAT_IT_DEPLOY_LOCK_TIMEOUT` only if the wait is expected |
| `Timed out waiting for the per-environment backup lock` | A backup is still running when the migrations start; `deploy-history.log` names `step=backup-lock`. Wait for the backup, then re-dispatch, or raise `GOAT_IT_DEPLOY_LOCK_TIMEOUT` if the wait is expected |
| `Deploy rejected: production-tag-policy` | Use a `vX.Y.Z` release tag for production (section 2) |
| `Deploy rejected: require-tip` | Dispatch production from the current `main` tip; the audited break-glass is `GOAT_IT_DEPLOY_ALLOW_NON_TIP=1` |
| `The Compose MongoDB image changed` | Follow section 7; set `GOAT_IT_ALLOW_MONGODB_CHANGE=1` only for the planned deploy |
| `Cannot read the running MongoDB image` / `Cannot inspect Docker` | Check the Docker daemon and `docker ps -a`; the deploy refuses rather than skipping the MongoDB guard |
| `image digest does not match the recorded production state` | Deploy the service explicitly with `deploy-service.sh`, or set `GOAT_IT_ALLOW_IMAGE_DRIFT=1` for a deliberate image move |
| `Cannot resolve the registry digest` / `REJECTED reason=digest-unresolved` | The local image has no registry digest or Docker inspection failed; the deploy stopped before migrating or recreating the service. Pull the image again and re-run |
| `REJECTED reason=...` in `deploy-history.log` | A security guard refused the run; the reason names the guard and the line never contains the rejected value |
| `is not on origin/main` / `is not the tip` | Merge the commit to `main`; for production, re-dispatch from the current tip |
| `The origin remote host is not the approved Goat It host` / `REJECTED reason=unexpected-origin-host` | Check `/home/debian/goat-it-secrets/infra-origin.host`: mode `600`, one line, the GitHub SSH alias used by the checkout's `origin` (section 1) |
| `permission denied` on Docker | The deploy user is in the `docker` group |
| API unhealthy | `docker logs --tail 200 goat-it-api-production`; `curl http://127.0.0.1:9696/health` |
| Nginx test fails | The script restores the previous files; inspect `/var/backups/goat-it-nginx/` |
| `admin.goat-it.fr` answers 500 | `/etc/nginx/.htpasswd_admin` is missing or unreadable by Nginx |
| Rate limits merge clients | Recheck `TRUST_PROXY` against the edge network gateway |
| Web containers show unhealthy | Check `docker inspect --format '{{json .State.Health}}' <container>`; the Compose override probes `127.0.0.1` |
| Config deploy reverted an image | Should not happen: check `/home/debian/goat-it-state/<env>.images.env` |
| `logrotate.timer` is not active | `systemctl status logrotate.timer`; install `logrotate` and enable the timer |
| `journald` usage above the cap | `journalctl --disk-usage`; `journalctl --rotate` then `journalctl --vacuum-size=500M` |
| No active swap | `sudo swapon --show`; check the `/swapfile` fstab entry and `mkswap` |
| Pending reboot in the audit | Schedule the monthly patching window; see section 12 |
| Docker prune record missing | `systemctl status goat-it-docker-prune.timer`; start the service once |
| SSH blocked after enabling UFW | Provider console or rescue mode; the timed revert disables UFW after ten minutes; `sudo ufw disable` |
| Port 5355 is listening | Reinstall `host/resolved/99-llmnr.conf` and restart `systemd-resolved` |
| `ufw.service is not active` / `ufw filtering is disabled` / `cannot read /etc/ufw/ufw.conf` in the audit | `sudo systemctl status ufw`; `sudo ufw status verbose`; `ls -l /etc/ufw/ufw.conf`; re-enable with `sudo ufw --force enable`; see section 13 |
| `unexpected public sockets` in the audit | `ss -tulnH`; bind the service to loopback or add the intended public rule; see section 13 |
| `Goat It override is missing` in the audit | Reinstall `host/logrotate/btmp`; keep it when the package reports a modified conffile |

### Check the edge network gateway

```bash
docker network inspect goat-it-production-edge --format '{{(index .IPAM.Config 0).Gateway}}'
```

The value must match `TRUST_PROXY` in `compose/production/docker-compose.yml` (CI enforces this for
the committed files). Preproduction uses `goat-it-preproduction-edge` with gateway `172.22.0.1`.
The internal backend gateways (`172.23.0.1` production, `172.24.0.1` preproduction) are never
trusted. The nightly audit also asserts that the published API port DNATs to an address inside the
edge subnet; a target in the backend fails the audit. See Network rollout for the membership and
isolation checks.

## 11. Break-glass

If GitHub Actions is unavailable:

```bash
ssh <vps-alias>
cd /home/debian/goat-it-infra
./scripts/sync-checkout.sh
./scripts/deploy-stack.sh production
```

If the checkout itself is unavailable, re-clone the repository.

If a GitHub ruleset blocks an urgent fix on `main`, follow the temporary-bypass procedure used in
`goat-it-api/docs/ci-cd.md`: add the bypass, merge, and remove it within 24 hours.

If UFW blocks SSH, the timed revert disables it after ten minutes. The provider console and rescue
mode remain available; `sudo ufw disable` is the manual recovery.

## 12. Host maintenance

### Disk and logs

The Debian nginx package owns `/etc/logrotate.d/nginx`. The `logrotate` package also ships a
`/etc/logrotate.d/btmp`; `host/logrotate/btmp` overrides it with `maxsize 100M` and `notifempty`.
Keep the override when the package reports a modified conffile. The daily `logrotate.timer` runs all
rules. `host/logrotate/goat-it-backups` rotates the backup wrapper logs weekly and keeps eight
generations, compressing each one at the next rotation (`delaycompress` leaves the most recent
rotated log uncompressed).

```bash
systemctl is-active logrotate.timer
sudo logrotate -d /etc/logrotate.conf
sudo logrotate -f /etc/logrotate.d/nginx
sudo lastb -f /var/log/btmp.1 | head
```

Rotate `btmp` before deleting history, archive `btmp.1` off the host, then remove it. Confirm nginx
reopened its logs with `sudo lsof -a -c nginx -- /var/log/nginx/access.log` (it must list the nginx
workers) and `sudo lsof -a -c nginx -- /var/log/nginx/access.log.1` (it must print nothing).
`lsof +L1` only finds unlinked files, so it cannot detect a renamed log that nginx still holds; if
the old file is still open, reload nginx.

The persistent journal is capped at 500M with a one-month retention and weekly journal files:

```bash
sudo install -d -m 0755 /etc/systemd/journald.conf.d
sudo install -m 0644 host/journald/99-goat-it.conf /etc/systemd/journald.conf.d/
sudo systemctl restart systemd-journald
sudo journalctl --rotate
sudo journalctl --vacuum-size=500M
journalctl --disk-usage
```

Docker container logs are bounded per service and by `/etc/docker/daemon.json` for containers
created after the daemon restart. The daily `goat-it-docker-prune.timer` runs at 03:45 UTC with up to
30 minutes of randomized delay. `host/docker/prune.sh` removes dangling images older than 14 days,
then targets at most the newest 30 dangling images by removing the oldest excess one at a time. The
cap is a target: an individual removal that fails is logged and skipped, so more dangling images can
remain until a later run. It runs host-wide (including the co-located project's dangling images),
never uses `--all`, never prunes volumes, and records completion in
`/home/debian/goat-it-state/docker-prune.last`; the audit warns when that record is older than 72
hours. Volumes are reviewed manually; Docker has no age filter for volumes.

```bash
systemctl is-active goat-it-docker-prune.timer
sudo cat /home/debian/goat-it-state/docker-prune.last
docker system df
docker image ls --filter dangling=true
docker volume ls --filter dangling=true
```

Never run `docker system prune -a --volumes` on the shared host. Prune only objects proven unused
and record `docker system df` before and after.

### Swap and memory pressure

A 2 GB swap file and `vm.swappiness=10` give the host an overflow buffer. The swap file is mode
`600` and persistent through `/etc/fstab`; the sysctl file is installed under `/etc/sysctl.d/`.

```bash
sudo swapon --show
free -h
cat /proc/pressure/memory
```

A non-zero `full avg10` means all tasks stalled on memory reclaim. The nightly audit warns at
`some avg10` 10% or `full avg10` 1%, and fails at 50% or 10%. Swap does not replace container
memory limits.

### Container runtime limits

Both Compose stacks declare the profile documented in
[security-model.md](security-model.md#container-runtime-limits): memory, CPU and PID limits, `init`,
a stop grace period, and for the app containers `read_only`, uid 1000, `cap_drop: [ALL]` and a 64 MiB
`/tmp` tmpfs. MongoDB runs as uid 999 with `cap_drop: [ALL]` and `--wiredTigerCacheSizeGB 0.6`.
`scripts/check-consistency.sh` refuses a stack that drops the profile.

Verify after a deploy:

```bash
docker inspect --format '{{.Name}} mem={{.HostConfig.Memory}} cpus={{.HostConfig.NanoCpus}} pids={{.HostConfig.PidsLimit}} ro={{.HostConfig.ReadonlyRootfs}} caps={{.HostConfig.CapDrop}}' \
  goat-it-api-production goat-it-web-admin-production goat-it-web-game-production goat-it-mongodb-production
docker stats --no-stream --format '{{.Name}} {{.MemUsage}} {{.CPUPerc}} {{.PIDs}}'
docker inspect --format '{{json .Config.Cmd}}' goat-it-mongodb-production    # includes --auth
docker exec goat-it-mongodb-production mongosh --quiet --eval 'db.getSiblingDB("goat-it").getCollectionNames()'  # refused without credentials
docker exec goat-it-mongodb-production sh -c 'mongosh --username "$(cat /run/secrets/mongodb_root_username)" --password "$(cat /run/secrets/mongodb_root_password)" --authenticationDatabase admin --quiet --eval "db.adminCommand({hostInfo:1}).system.memLimitMB"'
docker exec goat-it-mongodb-production sh -c 'mongosh --username "$(cat /run/secrets/mongodb_root_username)" --password "$(cat /run/secrets/mongodb_root_password)" --authenticationDatabase admin --quiet --eval "db.serverStatus().wiredTiger.cache[\"maximum bytes configured\"]"'
```

A read-only app container that exits with `EACCES` or `ENOENT` is writing outside `/tmp`: identify
the path in `docker logs` and make the process write into `/tmp`, which is already the service's
64 MiB tmpfs. Do not remove `read_only` and do not add a second tmpfs: both Compose stacks and
`scripts/check-consistency.sh` allow exactly one sized `/tmp` tmpfs per app. A path that genuinely
needs its own writable mount is a policy change: update both Compose files, the runtime table, the
guard and its negative case together.

The long-form tmpfs `mode: 0o1777` needs Compose 2.14 or newer; verify `docker compose version` on
the host during the monthly window.

Verify that the environment's named volume is owned by `999:999`. If it is not, stop the container
and repair it from a temporary root container that mounts the volume; `/data/db` is the in-container
mount point, not a host path:

```bash
# production; preproduction uses goat-it-preproduction_goat_it_mongodb_data_container_preproduction
docker stop goat-it-mongodb-production
docker run --rm --user 0 --volume \
  goat-it-production_goat_it_production_mongodb_data_container_production:/data/db \
  --entrypoint chown mongo:<version>@sha256:<digest> -R 999:999 /data/db
docker start goat-it-mongodb-production
```

Use the reference pinned in `compose/<environment>/docker-compose.yml`. The helper exits before
MongoDB restarts. The old `root:root` files under
`/data/db/.mongodb/mongosh` are harmless: the service sets `HOME=/tmp`, so new healthcheck logs stay
in the container's writable layer.

Validate preproduction for at least a day before a production config deploy: watch `docker stats`,
`cat /proc/pressure/memory`, the host's OOM messages and the container restart counts. If a limit is
too tight, raise it in both Compose files, update the runtime table and the guard together, and
repeat the validation.

### Docker, containerd and Compose updates

`apt-daily.timer` and `unattended-upgrades` cover Debian security updates. Docker's apt origin is
excluded because a package upgrade restarts the daemon; with `live-restore` disabled, every
container stops and returns through its restart policy.

Monthly window:

1. Fresh backups and `./scripts/health-check.sh <environment> all`.
2. `sudo apt-get update && apt list --upgradable`.
3. Read the Docker Engine and containerd release notes.
4. Record the installed versions and the current package versions for rollback.
5. Upgrade `docker-ce`, `docker-ce-cli`, `containerd.io`, `docker-compose-plugin` and
   `docker-buildx-plugin` with pinned versions.
6. Restart Docker, verify `docker version`, `containerd --version`, `docker compose version`,
   `docker buildx version`, `docker ps`, both health checks, nginx, certbot and fail2ban.
7. Record the result in the maintenance log.

The nightly audit warns when any of those five packages is upgradable. A failed upgrade is rolled
back by reinstalling the recorded package versions and restarting Docker; recreate Docker networks
if a cross-minor rollback leaves them inconsistent.

### Patching and reboot

Run the monthly window in low traffic. Before changing packages:

```bash
sudo apt-get update
sudo apt-get --simulate upgrade
test -e /var/run/reboot-required && echo reboot-required || echo no-reboot-required
systemctl --failed
sudo swapon --show
docker ps --format '{{.Names}}\t{{.Status}}'
```

Apply the updates, then reboot when `/var/run/reboot-required` exists or a kernel update requires
it. A reboot stops and restarts the containers through their restart policies; MongoDB performs a
normal shutdown and recovery.

After the host answers again:

```bash
uptime
docker ps --format '{{.Names}}\t{{.Status}}'
./scripts/health-check.sh production all
./scripts/health-check.sh preproduction all
systemctl is-active nginx certbot.timer fail2ban docker
sudo fail2ban-client status
tail -n 20 /home/debian/goat-it-state/deploy-history.log
```

Check the MongoDB startup lines for a clean shutdown and `mongod startup complete`. Run the nightly
audit manually after the reboot. The nightly audit fails when `/var/run/reboot-required` is 14 days
old or more and warns from 7 days.

### Recovery after an unresponsive host

If SSH and the public URLs stop answering:

1. Keep the host powered; use the provider's web console or rescue mode rather than repeated power
   cycles.
2. Reboot from the provider panel. The console login uses the `debian` password stored in the
   password manager.
3. After the host returns, run the post-reboot checks above.
4. Verify both MongoDB instances report a clean startup and no corruption.
5. Take fresh backups of both environments and confirm the off-site copies.
6. Run `scripts/operations-audit.sh`.

Bounded diagnostic commands only: a command that grows with journal or log size can consume the
host's memory.

## 13. Host firewall

The firewall goal is narrow: SSH, HTTP and HTTPS are public; every Docker port stays on loopback.
Host Nginx serves the public sites.

Inventory before changing anything:

```bash
ss --tcp --listening --numeric --processes
docker ps --format '{{.Names}}\t{{.Ports}}'
sudo ufw status verbose
sudo ufw show added
sudo iptables -S DOCKER-USER
```

Bind any published Docker port to `127.0.0.1` in its Compose file. The co-located stack's Nginx
vhosts already proxy its web and API names to `localhost`; its MongoDB ports also bind to loopback
and are reached through an SSH tunnel. Validate with `docker compose config -q` before recreating.

Add the SSH rule before enabling UFW. UFW flushes its chains on enable and can drop existing
connections.

```bash
sudo ufw --dry-run default deny incoming
sudo ufw --dry-run default allow outgoing
sudo ufw --dry-run allow 22/tcp
sudo ufw --dry-run allow 80/tcp
sudo ufw --dry-run allow 443/tcp
sudo ufw --dry-run logging low
```

Arm a timed revert, apply the rules, verify from a fresh SSH session and from every public URL, then
cancel the timer:

```bash
sudo systemd-run --on-active=600 --unit=ufw-revert --collect \
  --timer-property=AccuracySec=1s /usr/sbin/ufw disable
sudo ufw default deny incoming
sudo ufw default allow outgoing
sudo ufw allow 22/tcp
sudo ufw allow 80/tcp
sudo ufw allow 443/tcp
sudo ufw logging low
sudo ufw --force enable
# verify from a fresh SSH session and every public URL, then:
sudo systemctl stop ufw-revert.timer
sudo ufw status verbose
```

If the stop reports that the unit does not exist, the timer already fired: `sudo ufw status` must show
`active`; re-enable UFW before continuing. Never suppress the stop with `|| true`, because the armed
timer runs `ufw disable` after ten minutes.

Review the effective rules and remove the ones that must not be public. Never remove the SSH rule,
and keep any rule the co-located stack needs:

```bash
sudo ufw status numbered
sudo ufw delete allow <port>
```

Delete by expression rather than by number: numbers are positional and shift after each deletion, and
deleting a number removes only one of the IPv4/IPv6 rules. Re-run `sudo ufw status numbered` after each
change.

Do not use `ufw limit 22/tcp`: its six-connections-per-thirty-seconds threshold collides with
legitimate editor and automation bursts. The SSH fail2ban jail provides the ban: three failures in
ten minutes, a one-hour first ban, increasing to one week.

Disable LLMNR without disabling DNS:

```bash
sudo install -d -m 0755 /etc/systemd/resolved.conf.d
sudo install -m 0644 host/resolved/99-llmnr.conf /etc/systemd/resolved.conf.d/
sudo systemctl restart systemd-resolved
resolvectl status | grep -m1 'Protocols:'
ss --listening --numeric --processes | grep -E ':5355\b'
```

Verify the effective rules:

```bash
sudo ufw status verbose
sudo ufw show listening
ss --tcp --listening --numeric
ss --udp --listening --numeric
sudo iptables -S DOCKER-USER
```

Only 22, 80 and 443 accept external connections. Every Docker port shows `127.0.0.1`; no LLMNR
port 5355 listens. Run an external scan from outside the host. `sudo ufw disable` is the rollback;
restore Compose files from backup if a port binding fails.
