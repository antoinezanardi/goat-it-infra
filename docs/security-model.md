# Security Model

What protects this repository and the VPS, where each control is enforced, and what is not
covered yet. The goal: no secret can leak, and nothing reaches the VPS that was not reviewed.

## Threats and controls

| Threat | Controls (where enforced) |
|---|---|
| A secret is committed | `.gitignore` deny-list; `check-tracked-env-files.sh` and `check-env-examples.sh` (CI and pre-commit); gitleaks on every PR, push and weekly (CI) and on staged changes (pre-commit); GitHub secret scanning on the public repository (history, issues and PRs); env examples contain no secrets (secret variables are placeholders and `CORS_ORIGIN` is the public origin) |
| A secret is used while still a placeholder | The deploy scripts refuse `CHANGE_ME`-style values and report only variable names (VPS) |
| A weak or interpolated MongoDB credential | The deploy scripts require at least 32 literal URI/YAML-safe characters, distinct root/application usernames and passwords, and no `$`; audit lines name only the variable. Root credentials reach `docker exec` through the process environment, and Database Tools receive them through stdin or a temporary mode-600 config file, never the Docker command line (VPS) |
| A secrets file is readable by others | Deploy scripts require mode 600/400, owner = caller, non-writable directory; they stop otherwise (VPS) |
| A secret leaks through tooling output | `docker compose config` output (which prints resolved secrets) is only used with `-q` or in a private temp directory; the audit log never contains values; public Actions logs and artifacts contain no secret values by design |
| Backups leak data | Created with `umask 077` (600/700), verified before pruning, age-encrypted off-site copy with the identity kept offline; the plaintext sidecar holds metadata only (VPS) |
| A restore crosses environments or targets a system database | `restore-mongodb.sh` always refuses the live `goat-it` database and `admin`/`config`/`local`; when a sidecar is present it refuses an environment mismatch unless `GOAT_IT_ALLOW_RESTORE_ENV_MISMATCH=1` and verifies size and sha256, and it warns for an archive without a sidecar (VPS). `restore-test.sh` restores into a disposable `--network none` container and never points at the live MongoDB |
| A service is exposed by mistake | CI fails unless every published port is bound to `127.0.0.1`, MongoDB publishes nothing, and no service is privileged, uses host namespaces, or mounts `/` or the Docker socket |
| A compromised web container reads or drops MongoDB | Web-admin and web-game attach to the edge network only; MongoDB attaches to an `internal: true` backend network with only the API; the web containers cannot resolve or reach it. MongoDB requires SCRAM authentication: root credentials arrive as environment-backed secret files mounted mode `0400` for uid/gid 999, and the API uses a `readWrite`-only application user. `check-consistency.sh` enforces the membership, the `--auth` flag and the secret layout, and `check-network-subnets.sh` refuses an overlapping subnet on the shared host |
| Admin brute force or a single-source request flood | The production admin is behind Basic Auth; the `nginx-admin-goat` fail2ban jail bans after 3 failures in 10 minutes for 1 hour and doubles repeats up to a week; both admin vhosts apply `limit_req` at 1 request/second per IP with an 80-request burst and `429` (VPS) |
| A Docker port is published publicly | Compose binds every published port to `127.0.0.1`; UFW defaults to deny incoming; LLMNR is disabled; the VPS verification checks listeners and the Docker bindings |
| Rate limits silently merge all clients | CI fails unless `TRUST_PROXY` equals the **edge** network gateway; the API does not trust the internal backend gateway |
| A third-party site calls the API from a browser | `CORS_ORIGIN` is the environment's public website origin; the API accepts one origin, and the deploy scripts refuse `*` and the other environment's origin |
| A deployed container receives an unintended environment value | The deploy scripts pass the secrets file with `--env-file` and clear every variable it defines from the caller's environment before Compose interpolates; API keys must not contain `$`, so a Compose expression cannot stand in for a key (VPS) |
| The host disk fills | logrotate rotates nginx and btmp, journald is capped at 500M, Docker logs are bounded, dangling images are pruned daily by age and count, and the nightly audit checks disk, journald and Docker debt |
| The host runs out of memory | A 2 GB swap file and `vm.swappiness=10` absorb spikes; each service has a memory limit, the WiredTiger cache is capped below its container limit, and the nightly audit reports memory-pressure stalls |
| A container process is compromised | App processes run as `1000:1000` on a read-only root with `cap_drop: [ALL]`, `no-new-privileges` and only a `/tmp` tmpfs; MongoDB runs as `999:999` with `cap_drop: [ALL]` |
| A broken Nginx config is applied | `nginx -t` on the real vhosts and shared snippets in CI; `apply-nginx.sh` installs the snippets before the vhosts, tests before reload, restores with `cp -a` and reloads only if the restored configuration passes `nginx -t` (covered by a regression test) |
| A client spoofs its address or Host, or an nginx-generated response lacks security headers | Every managed vhost overwrites `X-Forwarded-For` with `$remote_addr`, pins the upstream `Host` and includes the shared header snippet with `always`; `Permissions-Policy` is set per vhost so the applications keep their capabilities; `server_tokens off` removes the version; `goat-it.fr` is the explicit `:443` default server, enforced by the guard |
| TLS policy drifts or is silently weakened | `nginx/snippets/goat-it-tls.conf` owns TLS 1.2/1.3, the ECDSA cipher list, session tickets off and no OCSP/DHE; CI parses the real snippet and the nightly audit probes TLS 1.0/1.1 refusal and TLS 1.2/1.3 acceptance |
| DNS points elsewhere, a CA issues without authorisation, or mail is spoofed | `scripts/check-dns.sh` (nightly audit) requires the managed names to resolve to one address, no AAAA, a DNSSEC DS record, a CAA record that allows only Let's Encrypt, and MX/SPF/DMARC on the zone; [dns.md](dns.md) records the zone and the replacement procedure |
| An unreviewed or stale commit is deployed | Every deploy names an explicit commit that must be on `origin/main`; config deploys to production additionally require the tip of `main` and a typed SHA matching the dispatched commit (workflow and VPS); service deploys require `--require-tip` in the broker |
| The checkout fetches from a different host | `sync-checkout.sh` accepts only the reviewed repository path and, for SSH origins, the host recorded in `/home/debian/goat-it-secrets/infra-origin.host`; the host-local file is never committed, and an HTTPS origin is pinned to `github.com` (VPS) |
| A bad merge runs on the VPS with root-equivalent access | The `main` ruleset requires validation; the maintainer reviews `scripts/`, `.github/`, `compose/` and `nginx/`; production config deploys are a manual dispatch with a typed SHA, production service deploys are release-driven and only accept `vX.Y.Z`, and both use the 10-minute wait timer; the VPS re-checks the commit (review + workflow + VPS) |
| Two deployments race | A global lock on the VPS (`deploy.lock`) with a bounded wait (`GOAT_IT_DEPLOY_LOCK_TIMEOUT`, default 600s); wait and timeout are audited. The broker passes the deploy-lock descriptor to its direct workers so the lock survives a broker exit; only the deploy lock is bypassed, so the per-environment backup lock still serialises backups and the API migrations that hold it |
| A fork pull request runs unreviewed code | Outside-collaborator workflow approval; read-only `GITHUB_TOKEN`; the validation workflow holds no secrets; deploy workflows only run from `main` or a manual dispatch |
| A compromised workflow token | Workflows run with `contents: read`; credentials are not persisted by checkout; the App token is short-lived and scoped per job |
| A supply-chain change | Actions pinned by SHA (repository setting `sha_pinning_required` is on), nginx image pinned by digest, Renovate keeps pins current, zizmor audits workflows, CodeQL analyses the workflows and the Python helper |
| Public Actions logs or artifacts leak data | Logs never echo secret values (registered secrets are masked), the deploy summary holds tags/digests/health only, and the SSH address is a registered secret that the composite action never prints |

## Container runtime limits

Every service declares `mem_limit`, `cpus`, `pids_limit`, `init: true` and a `stop_grace_period`.
The app containers also run as `1000:1000` with `read_only: true`, `cap_drop: [ALL]`,
`no-new-privileges` and one 64 MiB `/tmp` tmpfs. MongoDB runs as `999:999` with `cap_drop: [ALL]`,
no `cap_add`, the named `/data/db` volume, `--wiredTigerCacheSizeGB 0.6` and `--auth`; its root
credentials are read from two environment-backed secret files mounted as uid/gid 999, mode `0400`.
`scripts/check-consistency.sh` refuses a stack that drops the profile, and
`scripts/check-guards-negative.sh` proves the guard fails on each mutation.

| Service | Memory limit | CPU limit | PID limit | Other |
|---|---|---|---|---|
| `api` | 1 GiB | 1.0 | 256 | `NODE_OPTIONS=--max-old-space-size=768` |
| `web-admin` | 512 MiB | 0.5 | 256 | read-only root, uid 1000 |
| `web-game` | 768 MiB | 0.5 | 256 | read-only root, uid 1000 |
| `mongodb` | 1.5 GiB | 1.0 | 512 | uid 999, 0.6 GiB WiredTiger cache |

Without a container limit WiredTiger sizes its cache as the larger of 50% of (RAM − 1 GB) or
0.256 GB; the current unbounded container reports about 1.37 GiB. With the 1.5 GiB limit MongoDB bases
the default on the cgroup limit, where the formula can fall to the 0.256 GB floor, so the explicit
0.6 GiB is a deliberate budget. Node sizes its default old-space from host RAM rather than the
cgroup limit; the API's 768 MiB cap is explicit. The limits are ceilings, not reservations: actual
usage is well below them. Their sum, 3.75 GiB, leaves almost nothing for the host and the co-located
project, so the 2 GB swap and the nightly memory-pressure check remain the backstop. `pids_limit`
counts threads as well as processes, and the 64 MiB `/tmp` tmpfs counts against the app's memory
limit.

## Network isolation

Each environment has an edge bridge and an internal backend bridge:

| Environment | Edge | Backend |
| --- | --- | --- |
| production | `goat-it-production-edge`, `172.21.0.0/16`, gateway `172.21.0.1` | `goat-it-production-backend`, `172.23.0.0/24`, `internal: true` |
| preproduction | `goat-it-preproduction-edge`, `172.22.0.0/16`, gateway `172.22.0.1` | `goat-it-preproduction-backend`, `172.24.0.0/24`, `internal: true` |

The edge carries web-admin, web-game, the API and the loopback-published ports; its gateway is
`TRUST_PROXY`, never the backend gateway. The backend carries only the API and MongoDB: it has no
default route, and the web containers cannot resolve or reach MongoDB. MongoDB requires SCRAM
authentication: the root credentials are environment-backed secret files mounted mode `0400` for
uid/gid 999 and read through the image's `_FILE` variables, while the API and migrations use a
`readWrite`-only application user; no plaintext root credential appears in a Compose environment or
the API. `scripts/check-consistency.sh` enforces the network names, subnets, gateways, membership,
`--auth` flag, secret layout and credential placement; `scripts/check-network-subnets.sh` refuses a
subnet overlap with the co-located project before a stack deploy. The nightly audit also
asserts that the published API port DNATs to an address inside the edge subnet: Docker does not
document which endpoint of a multi-network container receives a published port, so this runtime
check backs the static `TRUST_PROXY` guard.

## GitHub controls (public repository)

- **Secret scanning** runs automatically on public repositories and scans the full history, issues
  and pull requests. **Push protection** is enabled at the repository level and blocks pushes
  containing secrets.
- **CodeQL** default setup covers the GitHub Actions workflows and the Python helper. It is free for
  public repositories.
- **Private vulnerability reporting** is enabled and is the channel in [SECURITY.md](../SECURITY.md).
- **Environments**: `production` has scoped secrets, a `main` branch policy and a **10-minute wait
  timer**. Required reviewers are available on public repositories but are not configured: with a
  solo maintainer they would block the nightly audit, which shares the environment. The wait timer is
  the solo-friendly gate and also gives a cancellable window for a wrong SHA or tag.
- **Fork pull requests** require approval for all outside collaborators before workflows run.
  Workflows use read-only tokens, and the validation workflow holds no secrets. Deploys only run from
  `main` or a manual dispatch by someone with write access.
- **Actions logs and artifacts are public.** They contain no secret values: the only uploaded
  artifact is the non-secret `deploy-summary` for service deploys (environment, service, tags,
  digest, health, migrations, rollback and audit lines). Config deploys do not publish it.
- **Renovate** owns dependency and pin updates and OSV vulnerability alerts. Dependabot alerts are a
  passive second signal; Dependabot security updates are disabled to avoid duplicate pull requests.
- **Ruleset**: `main` requires the validation checks, blocks force pushes and deletion, and has no
  bypass actor.
- Plan note: required reviewers and wait timers are available on public repositories for GitHub
  Free, Pro and Team, so a plan lapse does not silently remove this repository's protections.

## SSH access

SSH accepts public keys only: password and keyboard-interactive authentication and root login are
disabled by a drop-in that sorts before the cloud-init one (`host/ssh/`), and an `sshd` fail2ban jail
bans repeated failures. The authorized keys are the maintainer key, a recovery key kept in the
maintainer's password manager, and two deploy keys restricted to the deploy dispatcher. The deploy
keys carry `restrict,command="/home/debian/goat-it-bin/ssh-entrypoint.sh"`: no PTY, no agent, port
or X11 forwarding, no `~/.ssh/rc`, and the root-owned dispatcher accepts only `deploy`, `audit` and
`audit-tail`. A stolen CI key cannot run an arbitrary command. It remains a shell as `debian`, who
is in the `docker` group (root-equivalent), so the key restriction limits a stolen key and does not
contain a compromised host account. If SSH is lost, the provider's web console accepts the `debian`
password, and the provider's rescue mode is the last resort. cloud-init writes its drop-in once per
instance, so re-check `sshd -T` after any VPS reinstall.

## Accepted risks

### The preproduction admin is intentionally unauthenticated

`admin.staging.goat-it.fr` has no Basic Auth, unlike `admin.goat-it.fr`. This is deliberate: the
preproduction admin is a public sandbox so contributors and curious visitors can explore the admin UI.
The safeguards are:

- it is **preproduction only** and must never hold production data;
- the production admin is protected by Basic Auth (`/etc/nginx/.htpasswd_admin`) and an Nginx rate
  limit; the staging admin is intentionally unauthenticated and rate-limited at the Nginx edge;
- the web-admin BFF holds the preproduction admin API key, not the production one;
- `restore-mongodb.sh` refuses the live `goat-it` database, and the runbook forbids restoring
  production data into preproduction.

The public documentation states this explicitly. A report that only confirms the staging admin is
open is out of scope; a report that demonstrates production data in preproduction is in scope.

### The public repository reveals the operational map

The repository documents host paths, loopback ports, the deploy user, the backup architecture, the
fail2ban tuning and the known gaps. That is accepted: the boundary is Nginx, the VPS SSH key and the
reviewed `main` branch, not repository obscurity. No real IP address, SSH key, secret value or
database dump is in the repository or its history.

### The host is shared

The host Nginx and Docker daemon are shared with a co-located stack. Other vhosts are never replaced
or deleted, and the daemon is never restarted without accounting for the co-located stack. The
scheduled dangling-image prune is host-wide: the co-located project's dangling images are eligible,
but tagged images and volumes are never pruned and the script never uses `--all`.

## Not covered yet

- Request limiting covers the two admin vhosts (`1r/s`, burst 80, `429`); the game and API vhosts
  are not rate-limited yet. The `nginx-admin-goat` fail2ban jail bans after 3 failures in 10 minutes
  for an hour and doubles repeats up to a week (see `host/fail2ban/README.md`).
- Images: preproduction uses development tags; production only accepts `vX.Y.Z` release tags,
  enforced by the workflow, the broker and the deploy scripts. The state file records each healthy
  tag with its registry digest. MongoDB is pinned by tag and digest in both Compose files, which are
  the source of truth for the intended patch version. Logs are bounded, `no-new-privileges` is on,
  and the runtime profile is enforced. Network segmentation and MongoDB SCRAM authentication are in
  place.
- Docker Engine, containerd, Compose and Buildx are host packages updated manually in the monthly
  maintenance window; `unattended-upgrades` does not cover the Docker apt origin because a package
  upgrade restarts the daemon.
- The deploy user is root-equivalent through Docker. The review of `scripts/`, `.github/`, `compose/`
  and `nginx/` is therefore a security control, not a style preference.

## Verifying the VPS

Read-only checks:

```bash
ss -tlnp                                   # only 22, 80, 443 (and Docker's 127.0.0.1 ports) listen
ss -lunp | grep -E ':5355\b'               # no LLMNR listener
docker ps --format '{{.Names}}  {{.Ports}}' # no 0.0.0.0 bindings
docker inspect --format '{{.Name}} mem={{.HostConfig.Memory}} cpus={{.HostConfig.NanoCpus}} pids={{.HostConfig.PidsLimit}} ro={{.HostConfig.ReadonlyRootfs}} caps={{.HostConfig.CapDrop}}' goat-it-api-production goat-it-web-admin-production goat-it-web-game-production goat-it-mongodb-production
docker stats --no-stream --format '{{.Name}} {{.MemUsage}} {{.CPUPerc}} {{.PIDs}}'
docker network inspect goat-it-production-edge --format '{{json .IPAM.Config}}'      # 172.21.0.0/16, gateway 172.21.0.1
docker network inspect goat-it-production-backend --format '{{.Internal}}'          # true
docker exec goat-it-api-production node -e "require('dns').lookup('goat-it-mongodb-production',(e,a)=>console.log(e?e.code:a))"          # an address
docker exec goat-it-web-admin-production node -e "require('dns').lookup('goat-it-mongodb-production',(e,a)=>console.log(e?e.code:a))"    # ENOTFOUND
jq . /home/debian/goat-it-state/restore-test-preproduction.json                    # status ok, counts, migration
docker inspect --format '{{json .Config.Cmd}}' goat-it-mongodb-production             # includes --auth
docker exec goat-it-mongodb-production mongosh --quiet --eval 'db.getSiblingDB("goat-it").getCollectionNames()'  # refused without credentials
docker exec goat-it-mongodb-production sh -c 'mongosh --username "$(cat /run/secrets/mongodb_root_username)" --password "$(cat /run/secrets/mongodb_root_password)" --authenticationDatabase admin --quiet --eval "db.adminCommand({hostInfo:1}).system.memLimitMB"'
docker exec goat-it-mongodb-production sh -c 'mongosh --username "$(cat /run/secrets/mongodb_root_username)" --password "$(cat /run/secrets/mongodb_root_password)" --authenticationDatabase admin --quiet --eval "db.serverStatus().wiredTiger.cache[\"maximum bytes configured\"]"'
sudo ufw status verbose                    # default deny incoming; 22, 80, 443 allowed
sudo sshd -T -C user=root,host=localhost,addr=127.0.0.1 | grep -E '^(passwordauthentication|permitrootlogin)'     # both "no"; -C applies Match blocks
sudo sshd -T -C user=debian,host=localhost,addr=127.0.0.1 | grep -E '^(passwordauthentication|permitrootlogin)'   # both "no"
sudo fail2ban-client status                # nginx-admin-goat and sshd jails
stat -c '%a %U %n' /home/debian/goat-it-secrets/*.env /home/debian/goat-it-secrets/rclone.conf /home/debian/goat-it-secrets   # 600 debian, 700
stat -c '%a %n' /home/debian/backups/goat-it /home/debian/backups/goat-it/*         # 700
sudo swapon --show                         # the swap file is active
cat /proc/pressure/memory                  # no sustained memory pressure
journalctl --disk-usage                    # at or near the 500M cap, not 2G+
systemctl is-active logrotate.timer goat-it-docker-prune.timer
sudo logrotate -d /etc/logrotate.conf      # parses without errors
docker system df                           # no runaway image or volume debt
apt list --upgradable | grep -E '^(docker-ce|docker-ce-cli|containerd\.io|docker-compose-plugin|docker-buildx-plugin)/'
test -e /var/run/reboot-required && echo pending-reboot || echo no-pending-reboot
tail -n 20 /home/debian/goat-it-state/deploy-history.log
curl -sS -o /dev/null -w '%{http_code}\n' https://admin.goat-it.fr/          # 401 without credentials
curl -sS -o /dev/null -w '%{http_code}\n' https://admin.staging.goat-it.fr/  # 200/302; accepted risk
curl -sSI https://goat-it.fr/ | grep -Ei 'strict-transport|referrer|permissions|x-frame|x-content|^server:'  # headers, Server: nginx without a version
curl -sSI https://admin.goat-it.fr/ | grep -Ei '^HTTP/|strict-transport|referrer|permissions|x-frame|x-content|^server:'   # status and headers on the 401
for version in tls1_2 tls1_3; do echo | openssl s_client -connect goat-it.fr:443 -servername goat-it.fr -"${version}" > /dev/null 2>&1 && echo "TLS ${version} accepted"; done
if output=$(echo | openssl s_client -connect goat-it.fr:443 -servername goat-it.fr -min_protocol TLSv1 -max_protocol TLSv1.1 2>&1); then
  echo LEGACY-TLS-ACCEPTED
elif grep -qE 'tlsv1 alert protocol version|SSL alert number 70' <<< "${output}"; then
  echo legacy-tls-refused
else
  echo legacy-tls-probe-inconclusive
fi
./scripts/check-dns.sh                     # names agree; DS, CAA, MX, SPF and DMARC present
```

The production wait timer and the fork-PR approval setting live in GitHub, not on the VPS; verify
them in the repository settings.
