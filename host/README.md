# Host References

These files document host-level configuration that belongs to the Goat It deployment but is not
applied automatically by this repository.

| Path | Purpose |
|---|---|
| `fail2ban/jail.local` | Goat It admin authentication jail |
| `fail2ban/filter.d/nginx-admin-auth.conf` | Goat It admin authentication filter, captured from the VPS |
| `fail2ban/README.md` | Status of the custom filter |
| `backup/offsite-backup.sh` | Encrypted Backblaze B2 upload hook (`GOAT_IT_BACKUP_POST_HOOK`) |
| `backup/backup-alert.sh` | Cron wrapper that logs and mails backup failures |
| `backup/README.md` | Off-site setup, key handling, alerting and restore drill |
| `crontab.example` | MongoDB backup schedule |
| `sudoers/goat-it-nginx` | Optional Nginx apply permission (read its warning first) |
| `docker/daemon.json.example` | Container log rotation for the Docker daemon (phase 6) |

Do not install any of these until the matching phase issue is approved. The VPS has not been
modified by the initial repository import.

`docker/daemon.json.example` applies to containers created after the Docker daemon restarts, on a
host shared with `werewolves-assistant`: merge it into the existing `/etc/docker/daemon.json`
rather than replacing the file, and schedule the restart. Per-service `logging:` limits in the
Compose files (phase 6) are the alternative that does not touch the other project.
