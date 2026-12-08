# Fail2ban

`jail.local` is the Goat It admin jail. It references the custom filter `nginx-admin-auth`,
captured verbatim from the VPS at `filter.d/nginx-admin-auth.conf`.

Install or compare both files with:

```bash
sudo install -m 0644 host/fail2ban/filter.d/nginx-admin-auth.conf /etc/fail2ban/filter.d/
sudo install -m 0644 host/fail2ban/jail.local /etc/fail2ban/jail.d/
sudo fail2ban-client -t
sudo systemctl reload fail2ban
sudo fail2ban-client status nginx-admin-goat
```

Do not guess or edit the filter regex; re-capture the live file exactly if it changes.

## Review before installing

`jail.local` uses `maxretry = 1` with a ban of `360000` seconds (about 4 days) on `http,https`.
A single mistyped Basic Auth password therefore bans the administrator from the game site and
the API too. Consider `maxretry = 3`, a shorter first ban with `bantime.increment = true`, and
`ignoreip` for your own address. Nginx logs a failed password at `error` level, which is what
`/var/log/nginx/admin_goat_error.log` captures; an unauthenticated first request is not logged
there at the default level.
