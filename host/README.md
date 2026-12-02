# Host References

These files document host-level configuration that belongs to the Goat It deployment but is not
applied automatically by this repository.

| Path | Purpose |
|---|---|
| `fail2ban/jail.local` | Goat It admin authentication jail |
| `fail2ban/README.md` | Status of the custom filter |
| `crontab.example` | MongoDB backup schedule |
| `sudoers/goat-it-nginx` | Optional Nginx apply permission |

Do not install any of these until the matching phase issue is approved. The VPS has not been
modified by the initial repository import.
