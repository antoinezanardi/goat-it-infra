# Host References

These files document host-level configuration that belongs to the Goat It deployment but is not
applied automatically by this repository.

The host timezone is UTC; the cron entries in `crontab.example` use it.

| Path | Purpose |
|---|---|
| `fail2ban/nginx-admin-goat.local` | Goat It admin authentication jail (dedicated filename) |
| `fail2ban/filter.d/nginx-admin-auth.conf` | Goat It admin authentication filter, maintained here and installed from `fail2ban/README.md` |
| `fail2ban/sshd-hardening.local` | SSH jail (journal backend, `ssh.service` match override) |
| `fail2ban/README.md` | Status of the custom filter and the SSH jail |
| `ssh/sshd_config.d/00-hardening.conf` | SSH hardening drop-in (no passwords, no root login, no X11) |
| `ssh/README.md` | Install steps with an automatic revert, key policy and break-glass access |
| `backup/offsite-backup.sh` | Encrypted Backblaze B2 upload hook (`GOAT_IT_BACKUP_POST_HOOK`) |
| `backup/backup-alert.sh` | Cron wrapper that logs and mails backup failures |
| `backup/README.md` | Off-site setup, key handling, alerting and restore drill |
| `crontab.example` | MongoDB backup and monthly restore-test schedule |
| `sudoers/goat-it-nginx` | Optional Nginx apply permission (read its warning first) |
| `docker/daemon.json.example` | Bounded container logs for the Docker daemon |
| `docker/README.md` | Docker log limits, image pruning and the weekly prune timer |
| `docker/prune.sh` | Dangling-image prune used by `goat-it-docker-prune.timer` |
| `docker/goat-it-docker-prune.service` | Prune oneshot service |
| `docker/goat-it-docker-prune.timer` | Weekly prune schedule |
| `journald/99-goat-it.conf` | Persistent journal cap and retention |
| `journald/README.md` | Journald install, vacuum and verification |
| `logrotate/btmp` | Failed-login log rotation override; keep it when the package reports a modified conffile |
| `logrotate/README.md` | Logrotate validation, nginx rotation and btmp archival |
| `swap/README.md` | 2 GB swap file procedure |
| `sysctl/99-goat-it.conf` | `vm.swappiness=10` |
| `resolved/99-llmnr.conf` | LLMNR disabled, DNS stub kept |
| `resolved/README.md` | Resolved install and port 5355 verification |
| `firewall/README.md` | UFW, loopback bindings, safe enable/revert and verification |

Do not install any of these without reviewing the matching procedure and its impact on the shared
host.

Scripts copied out of this directory (for example `docker/prune.sh` to `/usr/local/sbin`) run
standalone as their service user: they never source `scripts/lib/common.sh` from the checkout, which
the deploy user can write, and keep their own defaults.

`docker/daemon.json.example` applies to containers created after the Docker daemon restarts, on a
shared host: merge it into the existing `/etc/docker/daemon.json` rather than replacing the file,
and schedule the restart. Per-service `logging:` limits are the alternative that does not touch the
daemon configuration.
