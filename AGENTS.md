# AGENTS.md

## What this repository is

- Infrastructure-as-code for the Goat It stack on a shared VPS: two Docker Compose stacks
  (`production`, `preproduction`), six host-Nginx vhosts, deployment/backup Bash scripts and CI.
- This repository is public: never commit secrets, real environment values, host addresses or
  production data. The preproduction admin is intentionally open; see
  `docs/security-model.md#accepted-risks`.
- App source, Dockerfiles and image releases stay in `goat-it-api`, `goat-it-web-admin` and
  `goat-it-web-game`; this repo only decides how those images run.
- Both stacks run from `/home/debian/goat-it-infra`. Editing files here still changes nothing on the
  host until a deploy. Read `README.md`, `docs/architecture.md`, `docs/security-model.md` and
  `docs/runbook.md` before infrastructure changes.
- The VPS is reachable over SSH as the `debian` user; use your local alias
  (`ssh <vps-alias>`). Treat it as production: read-only checks
  unless the user explicitly asks for a deploy. The host is shared with another project; never
  prune Docker, restart the daemon, or make other host-wide changes without accounting for the
  other project.

## Commands

```bash
make hooks   # once per clone: installs pre-commit secret scan + pre-push guards
make check   # local checks: guards, ShellCheck, actionlint, edge policy + nginx -t, tests, fail2ban, gitleaks
make guards  # repository guards + Compose validation
make lint    # ShellCheck + actionlint
make nginx   # check the edge policy and parse the vhosts and snippets with nginx -t
make dns     # verify the public DNS records (read-only, needs network access)
make test    # Bash test suite
make secrets # gitleaks working tree + history
```

- Needs a running Docker daemon with Compose v2, plus `jq`, `openssl`, `python3` and `git`.
  ShellCheck, actionlint, gitleaks, fail2ban and nginx run from versions pinned in
  `scripts/lib/images.sh` and `scripts/check-nginx.sh`; don't rely on local installs. `make check`
  does not run `zizmor` — that check exists only in CI.
- Tests need root and a fake `/etc/nginx`, so `tests/run.sh` runs them in a disposable Debian
  container. `tests/lib.sh` refuses to run outside it; never execute `tests/test_*.sh` directly
  on the host.
- Run one test file with the same wrapper:
  ```bash
  docker run --rm -v "$PWD:/repo:ro" -e GOAT_IT_TESTS_IN_CONTAINER=1 debian:stable \
    bash -c 'apt-get update -qq && apt-get install -y -qq --no-install-recommends git ca-certificates && bash /repo/tests/test_deploy.sh'
  ```
- Fixtures must not look like real secrets: gitleaks has an extra `NAME=value` rule and no
  allow-list for real-looking values. Use `CHANGE_ME` / `*.invalid` or values generated at runtime,
  as `tests/lib.sh` does. Never add a gitleaks allow-list to silence a finding; fix the fixture.

## OpenCode agents

- `.opencode/agents/docs-fetcher.md` — fetches current, version-aware documentation for one library
  or tool per dispatch (Context7 first, `webfetch` fallback); it never writes.
- `.opencode/agents/gatekeeper.md` — runs the local gate (`make guards`, `make lint`, `make nginx`,
  `make test`, `make secrets`) and auto-fixes inside the invariants below; it never deploys.
- `.opencode/agents/final-reviewer.md` — read-only holistic review of a branch; it never runs the
  gate and never touches the VPS.
- `.opencode/agents/receiving-code-review.md` — triages PR review feedback (including CodeRabbit),
  verifies each claim, and applies approved fixes before running the gatekeeper.
- `opencode.json` — shared model, permission guardrails and compaction for the project.
- Only the `build` agent and the `receiving-code-review` agent (at the end of its review cycle)
  commit. `opencode.json` denies `git add`/`git commit`/`git push` for every agent and re-allows
  them for `build`; `receiving-code-review` re-allows them in its own definition to close its
  cycle. File writes stay denied elsewhere; `receiving-code-review` may only add `chmod +x` to set
  the mode bit before committing. It owns the PR body's accuracy for the reviewed change —
  description, prerequisites, checklist, test notes, known limitations and post-merge steps — and
  updates it only when the change requires it.
- Permission rules are a best-effort guardrail, not a sandbox: OpenCode has no cross-file include,
  so every agent file repeats its own rules. Keep agent-specific rules in the agent file and place
  an allow after a broader deny it must override.
- **Never answer a library, tool, CLI, directive or version question from training data.** Dispatch
  `docs-fetcher` for that one library/tool and cite its summary. If it could not fetch, mark the
  claim unverified. This rule applies to every agent except `docs-fetcher` itself, which fetches
  rather than dispatches.

## Cross-file invariants

- `scripts/lib/common.sh` is the single source of per-environment constants: ports (`9696`/`9494`
  API, `3006`/`3004` web-admin, `3007`/`3005` web-game), container/project names, the edge and
  backend network names, subnets and gateways, `TRUST_PROXY`, vhosts, and the managed Nginx
  vhost/snippet file lists. `scripts/check-consistency.sh` cross-checks Compose, Nginx and this
  file; change all of them together.
- `scripts/check-dns.sh` takes its A names from `NGINX_VHOST_FILES` plus `www.goat-it.fr`; a vhost
  rename or addition must update `docs/dns.md` and the OVH zone. The verifier never prints a
  resolved address, because the nightly audit posts failures to a public issue. The CAA policy
  allows only Let's Encrypt for `issue` and `issuewild`; adopting another CA updates the verifier
  and `docs/dns.md` together.
- In both Compose stacks, every published port must bind `127.0.0.1`; MongoDB publishes none; no
  privileged, host-network or Docker-socket access. Both stacks pin the same MongoDB tag and digest.
  `check-consistency.sh` fails otherwise.
- Every service declares `mem_limit`, `cpus`, `pids_limit`, `init` and a `stop_grace_period`. App
  services are `read_only`, `user: "1000:1000"`, `cap_drop: [ALL]` and only mount one sized `/tmp`
  tmpfs; MongoDB is `user: "999:999"`, `cap_drop: [ALL]`, has no `cap_add` and runs with
  `--wiredTigerCacheSizeGB 0.6 --auth`. `check-consistency.sh` and `scripts/check-guards-negative.sh`
  enforce the profile.
- MongoDB authenticates with SCRAM. The root credentials are environment-backed Compose secrets
  (`MONGODB_ROOT_USERNAME` / `MONGODB_ROOT_PASSWORD`) mounted in the MongoDB container as uid/gid
  `999`, mode `0400`, and read through `MONGO_INITDB_ROOT_USERNAME_FILE` /
  `MONGO_INITDB_ROOT_PASSWORD_FILE`. The API and migrations use the least-privilege application user
  (`MONGODB_USERNAME` / `MONGODB_PASSWORD`, `readWrite` on `goat-it`). The deploy scripts validate
  all four credentials (`validate_mongodb_credentials`), and backup, restore, user provisioning and
  the one-time authentication transition use the root user without putting passwords in Docker
  command arguments. `check-consistency.sh` enforces the secret layout and forbids root credentials
  on the API; keep `env/*.env.example`, Compose and `scripts/check-env-examples.sh` in step.
- Production Compose requires the three image tag variables with `${VAR:?}`; it has no `latest`
  fallback. `CORS_ORIGIN` is the public website origin of the environment (`https://goat-it.fr`
  production, `https://staging.goat-it.fr` preproduction), never `*`; the deploy scripts validate the
  key lengths, the key difference and the CORS origin before changing anything.
- `TRUST_PROXY` must equal the **edge** network gateway: `172.21.0.1` production, `172.22.0.1`
  preproduction. The backend network (`172.23.0.0/24` production, `172.24.0.0/24` preproduction) is
  `internal: true` and carries only the API and MongoDB; its gateway is never trusted. Web-admin and
  web-game attach to the edge only, MongoDB attaches to the backend only. Changing a subnet requires
  updating the API value, and the two environments must keep different subnets.
- `scripts/check-network-subnets.sh` runs before `deploy-stack.sh` changes a stack: it refuses a
  subnet overlap with any other Docker network (including the co-located project) and a stale Goat
  It network whose subnet or gateway no longer matches `scripts/lib/common.sh`. Never use
  `docker network prune` on this shared host; remove only the two named old edge networks after both
  environments are verified. `migrate_api` takes the verified backup, then
  `ensure_mongodb_backend_network` recreates MongoDB alone on the backend before the migrations;
  `deploy-service.sh` refuses a service deploy while the running API is still on a legacy network,
  when the API container is absent, and when its network layout cannot be read.
- Every managed vhost deliberately overwrites `X-Forwarded-For` with `$remote_addr` and pins the
  upstream `Host` to its canonical name; don't "fix" them to trust client-supplied values.
- The API has two probes: Compose healthchecks hit `GET /` (liveness), while
  `scripts/health-check.sh` hits `GET /health` (readiness, includes MongoDB). Keep them distinct.
- Only the six Goat It files in `nginx/sites-available/` are managed. Host Nginx is shared with
  another project; never replace or delete other vhosts. Vhost files intentionally have no
  `.conf` suffix (CI copies them with one). `NGINX_VHOST_FILES` and `NGINX_SNIPPET_FILES` in
  `scripts/lib/common.sh` are the managed lists: adding or renaming a vhost means updating the
  vhost list, the per-environment vhost constants and the file. `apply-nginx.sh` always installs
  the three shared snippets from `nginx/snippets/`; `--only` selects a subset of the **vhost**
  list and never adds a file.
- Every managed vhost includes the three shared snippets. `goat-it.fr` is the explicit `:443`
  default server, so unknown SNI and unknown Host reach the public site. The header, TLS and proxy
  policy lives in `nginx/snippets/`, never in the vhosts (no `add_header` in a location, no Certbot
  include, no `ssl_dhparam`). The CSP, Referrer-Policy and Permissions-Policy headers are emitted
  from per-vhost variables so each application keeps its capabilities; keep the variable values in
  step with the applications.
- The TLS policy is `nginx/snippets/goat-it-tls.conf`: TLS 1.2/1.3 only, the TLSRef intermediate
  ECDSA cipher list, `ssl_session_tickets off`, the `goat_it_ssl` cache and no OCSP stapling or DHE.
  `ssl-dhparams.pem` and `options-ssl-nginx.conf` remain on the host for the co-located stack but
  are not dependencies of the Goat It vhosts; never delete them.
- `scripts/check-nginx-security.sh` enforces the edge policy and the host's nginx 1.22.1
  compatibility. A directive that only the 1.31.10 CI image understands must not be added to a
  vhost or a shared snippet.
- The CI deploy keys are forced-command keys: `authorized_keys` runs the root-owned stable copy
  `/home/debian/goat-it-bin/ssh-entrypoint.sh`, and `scripts/ssh-entrypoint.sh` is its reviewed
  source. The dispatcher accepts only `deploy`, `audit` and `audit-tail`, validates every token and
  never evaluates `SSH_ORIGINAL_COMMAND`. `scripts/check-workflow-deploy-guards.py` treats the
  structured `deploy` command like `deploy-broker.sh` for the `INFRA_DEPLOY_ENABLED` gate. Changing
  the dispatcher requires reinstalling the stable copy (runbook).
- `scripts/lib/common.sh` rotates `deploy-history.log` at 5 MB, keeps five generations and reads
  `.1` plus the current file in `audit_tail`; the nightly audit warns at 10 MB and fails at 50 MB.
  Non-default `GOAT_IT_{STATE,SECRETS,INFRA,BACKUP}_*` paths are refused unless
  `GOAT_IT_ALLOW_PATH_OVERRIDES=1` (the test harness sets it), because a split state directory
  splits the lock and the audit trail.
- `scripts/sync-checkout.sh` fetches only the reviewed Goat It origin: the repository path, and for an
  SSH origin the host recorded in `/home/debian/goat-it-secrets/infra-origin.host` (host-local, never
  committed; an `https://github.com/...` origin needs no file), with `GIT_TERMINAL_PROMPT=0`,
  `BatchMode` SSH and a 120-second `timeout`, while it holds the deploy lock.
  `scripts/check-consistency.sh` covers the Renovate-owned test image.
- `env/*.env.example` must contain exactly the union of variables referenced by
  `compose/*/docker-compose.yml`; secret variables are placeholders only, and `CORS_ORIGIN` carries
  the environment's public origin. Real env files are never tracked. Adding
  a variable means updating both examples, the Compose files and `scripts/check-env-examples.sh`
  for a new secret placeholder.
- The Gitleaks CLI version and its image tag are pinned in `scripts/lib/images.sh`, and the CLI
  version is pinned again in `.github/workflows/validate.yml`. Renovate can advance one pin without
  the other; `scripts/check-consistency.sh` fails when the image tag is not `v${GITLEAKS_VERSION}`
  or the CI pin differs.

## Deploy model

- All deploy commands run on the VPS as `debian`, from `/home/debian/goat-it-infra` — not from a
  workstation.
- CI never gets a shell: both deploy keys are forced-command keys that run the root-owned stable copy
  `/home/debian/goat-it-bin/ssh-entrypoint.sh`. It accepts only `deploy`, `audit` and `audit-tail`,
  validates the same arguments as the broker, adds `--require-tip` for production, and execs the
  broker or the audit script. The stable copy is installed from `scripts/ssh-entrypoint.sh` by the
  runbook.
- `scripts/deploy-stack.sh <env>` applies configuration with
  `up -d --remove-orphans --wait --wait-timeout 180` (the first-boot MongoDB start alone uses 120);
  it never runs `down`. It does not pull images
  unless `--pull`, and `--pull` never pulls MongoDB. In production it also refuses a non-`vX.Y.Z`
  app tag and a recorded digest that no longer matches the local image
  (`GOAT_IT_ALLOW_IMAGE_DRIFT=1` overrides). In both environments it refuses an unplanned MongoDB
  image change (`GOAT_IT_ALLOW_MONGODB_CHANGE=1` overrides).
- `scripts/deploy-service.sh <env> <api|web-admin|web-game> [tag]` deploys one application image
  with `up -d --no-deps --wait --wait-timeout 180` and records the healthy tag and its registry
  digest in `/home/debian/goat-it-state/<env>.images.env`; later config deploys load that state so a
  rollback is not silently reverted. A production config deploy also refuses a recorded digest that
  no longer matches the local image, so a moved tag cannot change a production image; preproduction
  keeps development tags and does not check the recorded digest. Production only accepts `vX.Y.Z`.
- A failed service-deploy gate (`up --wait` or `health-check.sh`) redeploys the previously running
  image for that service only, pinned to its registry digest, once, then re-checks health. A
  digest-pinned previous reference is parsed, so a failed deploy after a rollback still rolls back.
  The broker run stays red and `<env>.images.env` is not updated. API deploys that applied a
  migration skip the automatic rollback and audit `rollback skipped reason=migrations-applied` (or
  `reason=migrations-status-unknown` when the status could not be parsed).
- The broker runs `scripts/deploy-broker.sh`, which holds the deploy lock across
  `sync-checkout.sh` and the deploy so the shared checkout cannot change mid-deploy. A second run
  waits up to `GOAT_IT_DEPLOY_LOCK_TIMEOUT` (default 600s); the wait/timeout is audited. Production
  and preproduction serialize; there is no strict priority. Only the deploy lock is bypassed for
  descendants, the per-environment backup lock is always taken, and the broker passes the deploy-lock
  descriptor to its direct workers, which hold it until they exit, while external hooks close it.
  Production requires `--require-tip`; the audited break-glass is `GOAT_IT_DEPLOY_ALLOW_NON_TIP=1`.
- The broker audits the caller correlation ID (`GOAT_IT_DEPLOY_CORRELATION_ID`) and publishes a
  `deploy-summary` artifact (`deploy-summary.json`) on every service deploy: environment, service,
  requested tag, deployed digest, health, migrations, rollback and the matching audit lines.
  Config deploys do not publish it. `deploy-service.sh` audits the target digest on success and
  records the state. The VPS `deploy-history.log` remains the source of truth; the artifact is a
  best-effort mirror consumed by the app repositories. Security refusals are audited as
  `REJECTED reason=...` without the rejected value.
- Config deploys and API service deploys verify MongoDB, run `backup-mongodb.sh`, then
  `migrate-mongo status/up` before recreating the API. The migration holds the per-environment
  backup lock from after the backup through the migration, so a backup cannot sample the migration
  state and dump on either side of it, and cannot be interrupted by the MongoDB reattachment. A failed
  backup or migration stops the deploy and leaves the old API running; the exception is the one-time
  network-layout deploy, which reattaches MongoDB to the new backend after the verified backup, so a
  failed migration there leaves the old API without a MongoDB route until the deploy is fixed or
  rolled back. On the one-time authentication transition (`ensure_mongodb_auth`), the deploy
  verifies the configured root and application user credentials on the unauthenticated instance
  before the backup, refuses when a user is missing or a password does not match, then recreates
  MongoDB with `--auth` after the verified backup and before the migrations. `web-admin`/`web-game`
  deploys never migrate. A stack deploy with no MongoDB container starts MongoDB alone, audits the
  first-boot probe, provisions the application user with `ensure-mongodb-app-user.sh`, then backs up
  and migrates it before the rest of the stack; before the migrations, an authenticated deploy also
  provisions the configured application user when it is missing and leaves an existing user
  untouched; an API service deploy refuses the no-MongoDB situation. `prepare-mongodb-auth.sh`
  performs the one-time user creation on an unauthenticated instance, checks user identities per
  authentication database and refuses a misplaced or foreign user set, and reports an API restart
  failure as a failed preparation; `ensure-mongodb-app-user.sh` creates or updates the application
  user for first boot, retry, disaster recovery and password rotation.
- `scripts/sync-checkout.sh` accepts only commits on `origin/main`; the broker requires
  `--require-tip` for production and refuses each guard with an audited reason. Don't bypass them.
- `.github/workflows/operations-audit.yml` runs `scripts/operations-audit.sh` on the VPS nightly
  (04:37 UTC; the production wait timer starts the job around 04:47 UTC) and on demand. It is
  read-only, uses the `goat-it-shepherd` token only for `issues: write`, and keeps at most one open
  `ops audit` failure issue and one open `ops warning` issue. The warning issue is assigned to the
  maintainer and tagged in a comment. Thresholds live at the top of the script and in
  `docs/runbook.md`; change both together, and keep `--simulate-failure` and `--simulate-warning`
  working.
- Deploy scripts require the secrets file to be mode `600`/`400`, owned by the caller, in a
  non-writable directory; they refuse `CHANGE_ME` placeholders, take a lock and audit to
  `/home/debian/goat-it-state/deploy-history.log`. Preserve those checks.
- `scripts/apply-nginx.sh` is root-only (`--dry-run` works without sudo; `--only` selects vhosts).
  It applies the shared snippets before the vhosts, backs up the selected vhosts and all snippets,
  runs `nginx -t`, and reloads only on success. On failure it restores with `cp -a`, re-tests the
  restored configuration and reloads only if that test passes.
- `scripts/restore-mongodb.sh` refuses the live `goat-it` database, the MongoDB system databases and
  an environment mismatch unless `GOAT_IT_ALLOW_RESTORE_ENV_MISMATCH=1`; when a sidecar is present it
  verifies the archive size and sha256. Backups and scratch restores detect whether the running
  MongoDB uses `--auth`, require the validated root credentials when it does, and use the process
  environment or a temporary config file instead of Docker command arguments. `scripts/restore-test.sh` restores into a throwaway
  `--network none` container and writes `restore-test-<environment>.json` in the state directory;
  the nightly audit reads the preproduction result. The sidecar records collection counts and the
  latest `migration_changelog` entry; old sidecars without them are reported, not failed.
  `admin.staging.goat-it.fr` is intentionally public for contributor testing: never restore
  production data into preproduction.

## CI and workflow rules

- `${{ }}` must stay out of `run:` bodies; `scripts/check-workflow-run-expressions.py` fails
  otherwise. Pass expressions through `env:` or `with:`. Every job that invokes `deploy-broker.sh`
  or sends a structured `deploy` command must gate on `vars.INFRA_DEPLOY_ENABLED == 'true'` in its
  job-level `if:`; `scripts/check-workflow-deploy-guards.py` enforces it, and the read-only
  operations audit is exempt because it does not deploy.
- Deploy workflows share one concurrency group per environment (`deploy-production`,
  `deploy-preproduction`) with `cancel-in-progress: false` and `queue: max`, so a stack and a
  service deploy queue instead of replacing each other; the VPS deploy lock remains the final
  serialization.
- Pin GitHub Actions by full commit SHA (repository setting `sha_pinning_required` is on); Renovate
  updates pins. `zizmor` audits workflows at medium severity.
- Deploys only run from `main` and only when the repository variable `INFRA_DEPLOY_ENABLED` is
  `true` (it is currently enabled; set it to `false` to pause config and service deploys; the
  nightly audit keeps running). A paused service dispatch is accepted and its deploy jobs are
  skipped, and GitHub reports a skipped job as successful, so the VPS history is the source of
  truth. Production config deploys are a manual dispatch requiring the full 40-character tip SHA;
  production service deploys are release-driven and only accept `vX.Y.Z`. Never add an automatic
  production config deploy. The production environment also has a 10-minute wait timer that applies
  to config deploys, service deploys and the nightly audit.
- App releases trigger `deploy-service.yml`; app repositories dispatch it with a short-lived
  `goat-it-shepherd` installation token and never receive VPS SSH keys. Only this repository holds
  the VPS key.
- A push to `main` triggers preproduction deployment when it touches
  `compose/preproduction/**`, `scripts/**`, `.github/actions/deploy/**`,
  `.github/workflows/deploy-preproduction.yml` or `.github/workflows/validate.yml`. Other paths
  are validated but not deployed.
- The VPS runs nginx 1.22.1; `scripts/check-nginx.sh` runs the edge-policy guard, parses the vhosts
  and the real snippets with a pinned nginx image that Renovate updates and that can differ from
  the host package, and checks the exact loaded `server_name` set. The container is only for syntax
  validation; check `nginx -v` on the VPS when bumping the image.

## MemPalace (persistent project memory)

The `mempalace` MCP server (`mempalace-mcp`, configured globally in
`~/.config/opencode/opencode.json`) stores project context locally. It is optional machine-local
tooling, not a project dependency: it needs the `mempalace-mcp` executable on `PATH` and an
`mcp.servers.mempalace` entry (`{"type": "local", "command": ["mempalace-mcp"]}`) in the global
OpenCode config.

OpenCode exposes each MCP tool as `<server>_<tool>`. The server is registered as `mempalace` and
its tools already carry the `mempalace_` prefix, so a server-side tool such as `mempalace_search` is
called as `mempalace_mempalace_search` when OpenCode lists it as a direct tool, and as
`tools.mempalace.mempalace_search` in Code Mode (the default). The protocol below uses the
server-side names.

### Session protocol

Every agent follows this protocol when the MemPalace tools are available. This section is the only
source of the protocol; agent files reference it instead of restating the tools.

- **Start**: call `mempalace_status` for the palace overview and a targeted `mempalace_search` on
  wing `wing_project_goat-it-infra` for the task; use the relevant results. A single narrow lookup
  may skip the status call.
- **During**: persist a durable decision, incident, convention or setup fact with
  `mempalace_add_drawer` (verbatim content); use `mempalace_kg_add` (subject, predicate, object)
  for structured relationships, but the session-start search covers drawers only, so also file a
  drawer copy of any fact the next session must recall. Do not file transient status or
  speculation. `docs-fetcher` is exempt from drawer writes; it writes only its diary entry.
- **End**: call `mempalace_diary_write` with `agent_name` set to the agent, `wing` set to
  `wing_project_goat-it-infra`, and `entry` set to a short summary of what was done, learned and
  left open. Required for every primary agent and for `final-reviewer` and
  `receiving-code-review`; `gatekeeper` and `docs-fetcher` write only when the session produced a
  durable learning.
- **Availability**: when the tools are unavailable, skip the protocol silently and continue. Never
  block work, tests or gates, and never claim a write that was not made.
- **Safety**: never store secrets, credentials, personal data or customer data; file project facts
  only.
- **Wing**: `wing_project_goat-it-infra` is the only canonical wing. Agent rooms are
  `architecture`, `deploy`, `security`, `workflow`, `decisions`, `bugs`, `setup` and `diary`.
- **Writes are allowed for read-only agents**: a MemPalace drawer or diary write goes to the memory
  service, never to the repository. `final-reviewer` may write drawers and its diary;
  `docs-fetcher` may write only its diary.
- **Tools** (server-side names): `mempalace_status`; `mempalace_search` (`wing`, optional `room`,
  `query`); `mempalace_add_drawer` (`wing`, `room`, verbatim `content`); `mempalace_kg_add`;
  `mempalace_diary_write` (`agent_name`, `wing`, `entry`).

## Conventions

- Bash: `set -euo pipefail`, source `scripts/lib/common.sh`, keep ShellCheck clean.
- EditorConfig: 2-space indent, LF, final newline; Nginx vhosts keep their imported 4-space
  formatting; `Makefile` uses tabs.
- Commit messages follow Conventional Commits (`feat(scripts): ...`, `fix(scripts): ...`,
  `ci: ...`, `docs: ...`), consistent with the existing log.
- Docs and reference files are stateless: they describe how the system works now. Do not put issue
  or PR numbers, incident narratives, audit findings, dates, or words such as "now", "previously"
  and "after the change" in them. State facts, constraints and procedures; the reason for a past
  change belongs in the commit message, the PR or the issue.
- A PR must not touch the VPS itself; VPS-touching steps stay in the runbook. Update
  `README.md`, `docs/runbook.md` and `scripts/README.md` when behavior changes.
- `host/` files are references only; no script or workflow applies them. Don't install them
  speculatively. The fail2ban jails and filter live under `host/fail2ban/`; `make fail2ban` validates
  the admin filter and the jail bans after 3 failures in 10 minutes.
