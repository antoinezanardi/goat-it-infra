# Host References

These files document host-level configuration that belongs to the Goat It deployment but is not
applied automatically by this repository.

| Path | Purpose |
|---|---|
| `fail2ban/jail.local` | Goat It admin authentication jail |
| `fail2ban/filter.d/nginx-admin-auth.conf` | Goat It admin authentication filter, captured from the VPS |
| `fail2ban/sshd-hardening.local` | SSH jail (journal backend, `ssh.service` match override) |
| `fail2ban/README.md` | Status of the custom filter and the SSH jail |
| `ssh/sshd_config.d/00-hardening.conf` | SSH hardening drop-in (no passwords, no root login, no X11) |
| `ssh/README.md` | Install steps with an automatic revert, key policy and break-glass access |
| `backup/offsite-backup.sh` | Encrypted Backblaze B2 upload hook (`GOAT_IT_BACKUP_POST_HOOK`) |
| `backup/backup-alert.sh` | Cron wrapper that logs and mails backup failures |
| `backup/README.md` | Off-site setup, key handling, alerting and restore drill |
| `crontab.example` | MongoDB backup schedule |
| `sudoers/goat-it-nginx` | Optional Nginx apply permission (read its warning first) |
| `docker/daemon.json.example` | Container log rotation for the Docker daemon |

Do not install any of these without reviewing the matching procedure and its impact on the shared
host.

`docker/daemon.json.example` applies to containers created after the Docker daemon restarts, on a
host shared with another project: merge it into the existing `/etc/docker/daemon.json`
rather than replacing the file, and schedule the restart. Per-service `logging:` limits in the
Compose files are the alternative that does not touch the other project.
