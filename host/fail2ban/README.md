# Fail2ban

`jail.local` is the Goat It admin jail. It references the custom filter `nginx-admin-auth`, which
lives in `/etc/fail2ban/filter.d/` on the VPS.

The filter file has not been captured yet. Capture it during the phase 2 cutover, add it as
`host/fail2ban/filter.d/nginx-admin-auth.conf`, and verify it with:

```bash
sudo fail2ban-client -t
sudo fail2ban-client status nginx-admin-goat
```

Do not guess the filter regex; copy the live file exactly.

## Review before installing

`jail.local` uses `maxretry = 1` with a ban of `360000` seconds (about 4 days) on `http,https`.
A single mistyped Basic Auth password therefore bans the administrator from the game site and
the API too. Consider `maxretry = 3`, a shorter first ban with `bantime.increment = true`, and
`ignoreip` for your own address. Nginx logs a failed password at `error` level, which is what
`/var/log/nginx/admin_goat_error.log` captures; an unauthenticated first request is not logged
there at the default level.
