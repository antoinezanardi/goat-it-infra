# Scripts

All scripts assume the server layout described in the [repository README](../README.md).

| Script | Purpose |
|---|---|
| `apply-nginx.sh` | Install the three shared snippets and the six Goat It vhosts (or only the `--only` vhosts), validate with `nginx -t`, reload and roll back on failure; the rollback preserves mode/owner, re-tests before reloading and keeps the ten most recent snapshots |
| `backup-mongodb.sh` | Dump one environment's `goat-it` database to a gzip archive plus a provenance sidecar (including collection counts and the latest migration), prune by age and count, and run the encrypted off-site hook and dead-man's switch configured in the VPS-only `backup.env` |
| `restore-mongodb.sh` | Restore an archive into a scratch database on the running MongoDB; verifies its sidecar, refuses the live `goat-it` database and MongoDB system databases |
| `restore-test.sh` | Restore the newest local archive (or one passed with `--archive`) into a throwaway MongoDB container with no network, verify it against the sidecar, and write the result the nightly audit reads |
| `prepare-mongodb-auth.sh` | One-time pre-migration step on an unauthenticated MongoDB: validates the credentials, refuses if authentication is enabled, the configured users are complete or foreign or misplaced users exist (root must be in `admin`, the application user in `goat-it`), refuses an unreadable API state, stops the API, takes a verified backup, creates the root user and the least-privilege application user (completing a partial configured set on a rerun), restarts the API and audits the result; a failed API restart makes the preparation fail |
| `ensure-mongodb-app-user.sh` | Authenticate as the MongoDB root user and idempotently create or update the least-privilege application user (`readWrite` on `goat-it`); used on first boot, retry, in disaster recovery and for application password rotation |
| `deploy-stack.sh` | Apply a Compose configuration; refuses a Docker subnet collision, validates the MongoDB credentials, verifies MongoDB, takes a backup and applies API migrations before recreating the stack; enables authentication after the verified backup when the running MongoDB lacks `--auth`; provisions the application user on first boot and when an authenticated MongoDB lacks it before migrations; validates `vX.Y.Z` tags and recorded digests in production; refuses an unplanned MongoDB image change in either environment; `--pull` also pulls the three application images (never MongoDB) |
| `deploy-service.sh` | Pull and recreate one application service; production only accepts `vX.Y.Z`; API deploys also back up and migrate first; refuses a service deploy while the running API is still on a legacy network, when the API container is absent, or when its network layout cannot be read (run `deploy-stack.sh` first); a failed post-deploy gate redeploys the previous digest-pinned image once; records the healthy tag and digest |
| `deploy-broker.sh` | Hold the deploy lock across `sync-checkout.sh` and one service or stack deploy; requires `--require-tip` for production; audits the caller correlation ID and every rejection; invoked by the restricted CI dispatcher |
| `ssh-entrypoint.sh` | Forced-command dispatcher for the CI deploy keys: accepts only `deploy`, `audit` and `audit-tail`, validates every token, adds `--require-tip` for production and never evaluates `SSH_ORIGINAL_COMMAND`; installed as a root-owned stable copy outside the checkout |
| `build-deploy-summary.sh` | CI helper: build the deploy summary JSON and step summary from the current broker audit segment; reports `unknown` when no segment exists and escapes the markdown values |
| `run-remote-command.sh` | CI helper for the deploy action: run one remote command with strict host-key checking, suspend workflow-command processing for untrusted output and publish stdout as the `remote_output` step output |
| `health-check.sh` | Check the loopback health endpoints for one environment or one service |
| `check-dns.sh` | Read-only DNS verifier for the managed names: one address, no AAAA, the staging CNAME, DS, CAA (Let's Encrypt only), MX, SPF and DMARC; used by the nightly audit and `make dns` |
| `operations-audit.sh` | Nightly read-only audit: public endpoints, loopback health, certificate expiry, TLS protocol versions, DNS, off-site archives, the preproduction restore test, disks, secret-file modes, deploy-history size, fail2ban, UFW, public listeners, swap, memory pressure, reboot age, nginx updates, timezone, large logs, journald, logrotate, Docker disk/prune/updates and recent restarts; prints a markdown report and exits 1 on failure (`--simulate-failure`, `--simulate-warning` and `--simulate-abort` test the issue and early-abort paths) |
| `report-operations-audit.sh` | CI helper: maintain the `ops audit` and `ops warning` issues from one audit run (markers, reopen/close, maintainer comment and retry); called by `.github/workflows/operations-audit.yml` |
| `sync-checkout.sh` | Hard-reset the server checkout to `origin/main`, or to an explicit commit that is on `main` (`--require-tip` for production); takes the deploy lock unless called by `deploy-broker.sh`; refuses an unexpected origin repository or SSH host, disables credential prompts and bounds the fetch |
| `fetch-pr-review-threads.sh` | Developer helper: read one pull request's review threads (resolved and unresolved) through a fixed read-only GraphQL query, with pagination for a thread's comments |
| `check-tracked-env-files.sh` | CI guard: no tracked env files, keys, password files, dumps or archives |
| `check-env-examples.sh` | CI guard: env examples hold no secrets, carry the environment's public CORS origin, and match the variables Compose requires in any interpolation form or top-level secret `environment:` source |
| `check-consistency.sh` | CI guard: Compose, Nginx and `lib/common.sh` agree (ports, loopback binding, the edge/backend network names, subnets, gateways and membership, `TRUST_PROXY` as the edge gateway, the runtime limits/user/capabilities/read-only profile, MongoDB `--auth` and its environment-secret `_FILE` layout, API application credentials without root credentials, CORS, no mutable production tag, vhost/snippet lists); both stacks pin the same MongoDB image; the Gitleaks image tag and version pins match; `tests/run.sh` uses the Renovate-owned test image |
| `check-network-subnets.sh` | Read-only host preflight: refuses a deploy whose edge or backend subnet overlaps another Docker network (including the co-located project), or whose existing Goat It network has drifted from `lib/common.sh` |
| `check-guards-negative.sh` | Negative test for the two guards: mutates a temporary copy (limits and heap cap, read-only, capabilities, tmpfs target/mode, public port, privileged service, network membership/internal flag/edge gateway, Mongo user/HOME/cache/`--auth`/secret layout, MongoDB and API credential placement, CORS, per-image tag fallback including an inline comment, env forms including secret `environment:` sources) and fails when a guard stops rejecting its invariant |
| `check-nginx-security.sh` | CI guard: the shared snippets enforce the TLS/header/proxy policy, every vhost includes them, `goat-it.fr` is the only 443 default and no vhost or shared snippet matches the nginx 1.22.1 compatibility deny-list |
| `lib/common.sh` | Shared helpers, the single source of per-environment constants (ports, network names/subnets/gateways, `TRUST_PROXY`) and the managed vhost/snippet lists, the `migrate_api` helper, the deploy-history rotation, the path-override guard and the strict secret-file checks (sourced, not executed) |
| `check-workflow-run-expressions.py` | CI guard: no `${{ }}` expressions inside workflow `run:` bodies |
| `check-workflow-deploy-guards.py` | CI guard: every job that invokes `deploy-broker.sh` or sends a structured `deploy` command is gated on `vars.INFRA_DEPLOY_ENABLED == 'true'` |
| `check-shellcheck.sh` | Local and CI ShellCheck run with the pinned image and one shared file list |
| `check-actionlint.sh` | Local and CI actionlint run with the pinned image |
| `check-fail2ban.sh` | Validate the nginx admin filter with the host fail2ban 1.0.2 in a pinned Debian 12 container |
| `check-secrets.sh` | Local and CI gitleaks run with the pinned image against the working tree and history |
| `lib/images.sh` | Pinned tool images, the test-suite Debian image and the gitleaks version shared by the gate, CI and hooks (sourced, not executed) |

`fetch-pr-review-threads.sh` runs on a workstation, not on the VPS: it needs an authenticated `gh`
and is used by the `receiving-code-review` agent.

## Guarantees shared by the deploy scripts

- The secrets file must be mode `600`/`400`, owned by the caller, in a directory others cannot write; otherwise the script stops. Security refusals append a `REJECTED reason=...` line to the deploy history without the rejected value.
- Example placeholder values in the stack env files (`CHANGE_ME`, ...) are refused, including quoted values, quoted empty values, `export KEY=` and `KEY= # comment`; variable names are reported, never values.
- The API keys are validated before the deploy: `API_KEY_HMAC_SECRET` is at least 32 characters, `ADMIN_API_KEY` and `GAME_API_KEY` at least 24, and the two keys differ. The three values must not contain `$`: Compose interpolates unquoted and double-quoted env-file values, so an expression such as `${GAME_API_KEY}` is refused with `reason=api-key-not-literal`. `CORS_ORIGIN` must equal the environment's public origin (`https://goat-it.fr` production, `https://staging.goat-it.fr` preproduction); `*` and the other environment's origin are refused.
- The MongoDB credentials are validated before the deploy and before every authenticated backup or restore: both passwords are at least 32 literal characters from a URI/YAML-safe alphabet, the root and application usernames and passwords differ, and the values must not contain `$`. Messages and audit lines name only the variables, never values. Root credentials reach `docker exec` through the process environment (`-e VAR` names only), and `mongodump`/`mongorestore` never receive the password on the Docker command line.
- The MongoDB application user owns only `readWrite` on `goat-it`; the root user in `admin` handles backups, restores, the healthcheck and user provisioning. The root credentials are environment-backed Compose secrets mounted mode `0400` for uid/gid `999` and consumed through the image's `MONGO_INITDB_ROOT_*_FILE` variables on a fresh volume; the mode-600 host environment file remains their source. `prepare-mongodb-auth.sh` and `ensure-mongodb-app-user.sh` provide the one-time user creation and idempotent application-user provisioning used by first boot and rotation.
- A global lock (`$STATE_DIR/deploy.lock`) serialises deploys. A second caller waits up to `GOAT_IT_DEPLOY_LOCK_TIMEOUT` (default 600s) instead of failing at once; `lock waiting`, `lock acquired … waited=Ns` and `lock timeout` are audited. `deploy-broker.sh` holds the lock across `sync-checkout.sh` and the deploy, so the shared checkout cannot change mid-deploy; the inner scripts skip it through `GOAT_IT_DEPLOY_LOCK_HELD=1`. Only the deploy lock is bypassed: the per-environment backup lock is always taken, and the broker passes the descriptor to its direct workers so the lock survives a broker exit.
- Every run appends to `$STATE_DIR/deploy-history.log` (who, when, commit, image references before/after, refusals and correlation). The file rotates before an append at 5 MiB, keeps five generations and replaces newlines/control characters in the message; `audit_tail` reads the current file and `.1`.
- `deploy-service.sh` records a healthy deployed tag and its registry digest in `$STATE_DIR/<environment>.images.env`; later `deploy-stack.sh` runs keep them instead of reverting to the tag in the secrets file. A production config deploy refuses a recorded digest that no longer matches the local image (`GOAT_IT_ALLOW_IMAGE_DRIFT=1` overrides it), and a service deploy refuses to run when the target digest cannot be resolved (both environments).
- Production only accepts `vX.Y.Z` app tags. The workflow, the broker and both deploy scripts enforce it; preproduction keeps development tags.
- `deploy-stack.sh` and an `api` service deploy verify MongoDB health, run `backup-mongodb.sh`, then apply `migrate-mongo status/up` in a one-off API container before recreating the API. A failed backup or migration stops the deploy and leaves the previous API running. On the one-time authentication transition, the deploy verifies the configured root and application users and their passwords on the unauthenticated instance and refuses before backing up when a user is missing or a password does not match, then recreates MongoDB alone with `--auth` after the verified backup and before the migrations. `web-admin` and `web-game` deploys never run migrations. A stack deploy on a host with no MongoDB container starts MongoDB alone, audits the first-boot probe, provisions the application user, then backs up and migrates it before starting the rest of the stack; before the migrations, an authenticated deploy also provisions a missing application user and leaves an existing user untouched; an API service deploy refuses the no-MongoDB situation. `backup-mongodb.sh` detects an unauthenticated container and still dumps it without credentials during that transition; once `--auth` is active, it requires the validated root credentials.
- `deploy-stack.sh` runs `scripts/check-network-subnets.sh` before touching the stack. It refuses a subnet overlap with any other Docker network, including the co-located project, and a stale Goat It network whose subnet or gateway no longer matches `scripts/lib/common.sh`.
- `deploy-stack.sh` refuses a Compose MongoDB image change unless `GOAT_IT_ALLOW_MONGODB_CHANGE=1` is set; the planned procedure is in the runbook.
- Both deploy scripts run `docker compose up` with `--wait --wait-timeout` bounded by `GOAT_IT_DEPLOY_WAIT_TIMEOUT` (default 180; the first-boot MongoDB start uses `GOAT_IT_DEPLOY_FIRST_BOOT_TIMEOUT`, default 120). Both values must be positive integers; a container that never becomes healthy fails the deploy.
- A failed **stack** deploy has no automatic rollback: created containers stay, a migration may already be applied, and the broker records the failure. A failed **service** deploy rolls back to the previous image when no migration was applied.
- A non-default `GOAT_IT_{STATE,SECRETS,INFRA,BACKUP}_*` path is refused with an audited `reason=path-override` unless `GOAT_IT_ALLOW_PATH_OVERRIDES=1`; the test harness sets it. Splitting the state directory would split the lock and the history.
- The secrets file must resolve to a regular file inside a trusted directory; every directory from the file up to that root must be owned by the caller or root and not group/other writable. A symlinked file or an outside-root path is refused.
- `backup-mongodb.sh` prunes by age (14 days production, 7 preproduction) and count (50/14) only after the new archive is verified; a lock prevents overlapping backups for the same environment, and an API migration holds the same lock, so a deploy backup cannot sample the migration state and dump on either side of a migration. Each archive gets a `<archive>.json` sidecar (environment, database, size, sha256, creation time, collection counts and the latest migration); a sidecar is pruned with its archive. A metadata query failure fails the backup before any archive is written.
- `backup-mongodb.sh` also loads `/home/debian/goat-it-secrets/backup.env` (mode `600`/`400`, outside the repository) when it exists, so cron, deploy-triggered and manual backups share the same off-site hook and dead-man's switch. Only an allow-list of keys is accepted; unknown keys, placeholders and unsafe permissions stop the backup, while a blank optional URL is allowed. Without the file, backups stay local and do not ping.
- `restore-mongodb.sh` verifies a `<archive>.json` sidecar when present (environment, size, sha256), refuses the live `goat-it` database and the MongoDB system databases (`admin`, `config`, `local`), and warns for an archive without a sidecar or with a mode other than `600`. A cross-environment restore needs `GOAT_IT_ALLOW_RESTORE_ENV_MISMATCH=1`.
- `restore-test.sh` requires the sidecar, restores into a throwaway `--network none` container (`--user 999:999`, tmpfs data, no published port, with mongod's 500 MB index-build free-space floor disabled because the sized tmpfs cannot provide it), compares the collection counts and latest migration with the sidecar (a missing collection, an older or unreadable migration, or a first migration in an archive whose sidecar recorded none fails; count and newer-migration drift warn; older sidecars are unchecked), and writes `$STATE_DIR/restore-test-<environment>.json`. The preproduction cron runs monthly; the nightly audit warns at 31 days, fails at 35 days, and fails a failed or stuck result. A throwaway container that survives cleanup fails the run. `GOAT_IT_RESTORE_TEST_MAX_ARCHIVE_AGE_HOURS` (default 72) bounds the automated archive age; `GOAT_IT_RESTORE_TEST_TMPFS_MB` (default 256, maximum 320) sizes the data tmpfs.
- `deploy-service.sh` captures the running image before pulling. If `up --wait` or `health-check.sh` fails, it redeploys that image for the affected service only, pinned to its registry digest, re-checks health and exits non-zero; the state file is not updated. A digest-pinned previous reference is parsed and remains a valid rollback target. API deploys that applied a migration skip the rollback (`rollback skipped reason=migrations-applied`; `reason=migrations-status-unknown` when the status could not be parsed). `GOAT_IT_DEPLOY_WAIT_TIMEOUT` (default 180) bounds both waits.

`GOAT_IT_STATE_DIR` defaults to `/home/debian/goat-it-state`. A non-default
`GOAT_IT_{STATE,SECRETS,INFRA,BACKUP}_*` value requires `GOAT_IT_ALLOW_PATH_OVERRIDES=1`; the test
harness sets it.

## Nightly operations audit

`scripts/operations-audit.sh` is the read-only audit behind
`.github/workflows/operations-audit.yml`. It shares `backup.env` loading with `backup-mongodb.sh`
(allow-list in `lib/common.sh`) and checks public endpoints, per-environment loopback health, the
`goat-it.fr` certificate (21-day minimum), TLS 1.0/1.1 refusal and TLS 1.2/1.3 acceptance, the DNS
zone, the newest Backblaze B2 encrypted archive (26-hour maximum and non-zero size), the
preproduction restore-test state (31-day warning, 35-day failure, two-hour stuck-run limit), the
published API port DNAT target (edge subnet), the disk usage of `/`, the backup root and
`/var/lib/docker`, the mode and owner of the secret files, the
deploy-history size, fail2ban, UFW filtering state, public listeners, swap, memory pressure, pending
reboot age, nginx package updates, the timezone, large logs, journald usage, logrotate, dangling
Docker objects, the Docker prune record (72-hour maximum), Docker/containerd package updates and
recent application restarts. Captured output is HTML-escaped and fenced before it reaches a public
issue. A failed check
makes the script exit 1 and `report-operations-audit.sh` keeps at most one `ops audit` failure issue
open until a run passes; warnings make it keep at most one assigned `ops warning` issue open until a
run whose report has no warnings. The report ends with `<!-- goat-it-audit-warnings:N -->`; the
reporting script reads that marker, so keep it in sync. Thresholds are documented in
`docs/runbook.md`; change both together.

## Tests

`tests/run.sh` runs the whole suite in a disposable Debian container (it needs root and a fake `/etc/nginx`, and never touches the host). It uses fake `docker`/`curl`/`nginx` binaries.

## Common commands

```bash
./scripts/deploy-stack.sh preproduction
./scripts/deploy-service.sh production api v1.2.3
./scripts/health-check.sh production
./scripts/apply-nginx.sh --dry-run
sudo ./scripts/apply-nginx.sh
./scripts/backup-mongodb.sh production
./scripts/restore-test.sh preproduction
./scripts/prepare-mongodb-auth.sh preproduction
./scripts/ensure-mongodb-app-user.sh production
./scripts/check-network-subnets.sh production
./scripts/operations-audit.sh              # read-only; add --simulate-failure to test alerts
```

`deploy-stack.sh` is for configuration changes. `deploy-service.sh` is for application image
updates. Keeping them separate prevents an application release from recreating the whole stack.
