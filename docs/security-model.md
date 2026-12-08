# Security Model

What protects this repository and the VPS, where each control is enforced, and what is not
covered yet. The goal: no secret can leak, and nothing reaches the VPS that was not reviewed.

## Threats and controls

| Threat | Controls (where enforced) |
|---|---|
| A secret is committed | `.gitignore` deny-list; `check-tracked-env-files.sh` and `check-env-examples.sh` (CI and pre-commit); gitleaks with an extra `NAME=value` rule on every PR, push and weekly (CI) and on staged changes (pre-commit); env examples contain placeholders only (CI) |
| A secret is used while still a placeholder | The deploy scripts refuse `CHANGE_ME`-style values and report only variable names (VPS) |
| A secrets file is readable by others | Deploy scripts require mode 600/400, owner = caller, non-writable directory; they stop otherwise (VPS) |
| A secret leaks through tooling output | `docker compose config` output (which prints resolved secrets) is only used with `-q` or in a private temp directory; the audit log never contains values |
| Backups leak data | Created with `umask 077` (600/700), verified before pruning, age-encrypted off-site copy with the identity kept offline (VPS) |
| A service is exposed by mistake | CI fails unless every published port is bound to `127.0.0.1`, MongoDB publishes nothing, and no service is privileged, uses host namespaces, or mounts `/` or the Docker socket |
| Rate limits silently merge all clients | CI fails unless `TRUST_PROXY` equals the Compose network gateway |
| A broken Nginx config is applied | `nginx -t` on the real vhosts in CI; `apply-nginx.sh` tests before reload and restores the previous files on failure (covered by a regression test) |
| An unreviewed or stale commit is deployed | Deploys name an explicit commit that must be on `origin/main`; production additionally requires the tip of `main` and a typed SHA matching the dispatched commit (workflow and VPS) |
| Two deployments race | A global lock on the VPS (`deploy.lock`) with a bounded wait (`GOAT_IT_DEPLOY_LOCK_TIMEOUT`, default 600s); wait and timeout are audited |
| A supply-chain change | Actions pinned by SHA (repository setting `sha_pinning_required` is on), nginx image pinned by digest, Renovate keeps pins current, zizmor audits workflows |
| A compromised workflow token | Workflows run with `contents: read`; credentials are not persisted by checkout |

## GitHub plan limits (private repository, GitHub Pro)

- Available: protected branches / rulesets, environments with scoped secrets and a
  deployment-branch policy.
- **Not available for private repositories below GitHub Enterprise: required reviewers and wait
  timers on environments.** The production gate therefore is: PR merged to `main`, manual
  dispatch from `main` with a typed SHA, and the VPS accepting only the tip of `main`.
- **Not available: secret scanning and push protection** for private repositories. gitleaks
  (CI plus the local pre-commit hook) is the control; install the hooks with `make hooks`.
- The GitHub Pro subscription is time-limited (see Settings, Billing and plans). When a plan
  lapses, protections on private repositories can stop being enforced silently. Controls
  that live on the VPS (commit must be on `main`, tip-of-main for production, forced locks,
  checks on secrets files) keep working regardless.

## Not covered yet (tracked in the phase issues)

- The SSH deploy key gives a shell as `debian`, who is in the `docker` group (root-equivalent).
  A forced-command key restricted to the deploy entrypoints would limit a stolen key (#4, #6).
- MongoDB has no authentication and the API has no variable to authenticate; the databases
  share one Compose network with the internet-facing applications (#6).
- `admin.staging.goat-it.fr` is public; no security headers, HSTS or request limiting on the vhosts;
- `admin.staging.goat-it.fr` is intentionally public for contributor testing; production data
  must never be restored there. No security headers, HSTS or request limiting on the vhosts; the
  fail2ban filter is captured under `host/`, but jail tuning remains (#6).
- Images: preproduction uses `develop`; production uses pinned release tags; MongoDB is pinned to
  `9.0.8` on both environments. Logs are bounded and `no-new-privileges` is on. No resource limits,
  read-only root filesystems or network segmentation yet (#5, #6).

## Verifying the VPS

After the cutover (read-only checks):

```bash
ss -tlnp                                   # only 22, 80, 443 (and Docker's 127.0.0.1 ports) listen
docker ps --format '{{.Names}}  {{.Ports}}' # no 0.0.0.0 bindings
stat -c '%a %U %n' /home/debian/goat-it-secrets/*.env /home/debian/goat-it-secrets/rclone.conf /home/debian/goat-it-secrets   # 600 debian, 700
stat -c '%a %n' /home/debian/backups/goat-it /home/debian/backups/goat-it/*         # 700
tail -n 20 /home/debian/goat-it-state/deploy-history.log
```
