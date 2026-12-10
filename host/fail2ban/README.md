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

## SSH jail

`sshd-hardening.local` enables the stock `sshd` jail for SSH. Password logins are disabled (see
`../ssh/README.md`), so guessing cannot succeed; the jail reduces log noise and the `MaxStartups`
pressure that scanner traffic causes.

Debian records sshd in the journal as `ssh.service`, while the stock filter matches `sshd.service`;
without the `journalmatch` override the jail sees no failure. The host has no `auth.log`, hence
`backend = systemd`.

```bash
sudo install -m 0644 host/fail2ban/sshd-hardening.local /etc/fail2ban/jail.d/
sudo fail2ban-client -t
sudo fail2ban-client reload
sudo fail2ban-client status sshd
```

Validate without scanning the whole journal: an unbounded `fail2ban-regex` run against the journal
exhausted the 3.7 GiB host and caused an outage. Test the regex with one sample line instead, for
example `fail2ban-regex 'Dec 10 16:30:00 host sshd[1]: Failed password for invalid user x from
192.0.2.1 port 22 ssh2' sshd`, then check that the "Currently failed" counter of
`fail2ban-client status sshd` moves. `fail2ban-client set sshd banip 192.0.2.1` followed by `unbanip`
proves the firewall action.

## Review before installing

`jail.local` uses `maxretry = 1` with a ban of `360000` seconds (about 4 days) on `http,https`.
A single mistyped Basic Auth password therefore bans the administrator from the game site and
the API too. Consider `maxretry = 3`, a shorter first ban with `bantime.increment = true`, and
`ignoreip` for your own address. Nginx logs a failed password at `error` level, which is what
`/var/log/nginx/admin_goat_error.log` captures; an unauthenticated first request is not logged
there at the default level.
