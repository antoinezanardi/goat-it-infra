# Fail2ban

`jail.local` is the Goat It admin jail. It references the custom filter `nginx-admin-auth`,
captured verbatim from the VPS at `filter.d/nginx-admin-auth.conf`.

Install or compare the filter and the jail with:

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

The host has no `auth.log`, hence `backend = systemd`. Debian names the unit `ssh.service`. The stock
filter's `journalmatch` (`_SYSTEMD_UNIT=sshd.service + _COMM=sshd`) joins its two matches with `+`,
which is an OR, so it already matches sshd records through `_COMM=sshd`; the local file names the
unit explicitly.

The journal is capped at 500M with a one-month retention, far beyond this jail's 10-minute
`findtime`. Bans live in fail2ban's database; `journalctl -u ssh.service` remains the source for
recent authentication evidence.

```bash
sudo install -m 0644 host/fail2ban/sshd-hardening.local /etc/fail2ban/jail.d/
sudo fail2ban-client -t
sudo fail2ban-client reload
sudo fail2ban-client status sshd
```

Never run `fail2ban-regex` against the whole journal: it can exhaust a small host's memory. Validate in
three separate steps instead:

1. The regex. Test it on one sample line and read the matched-line count of the result (for example
   `1 matched`). This runs in its own process and never reaches the running jail:
   `fail2ban-regex 'Jan  1 00:00:00 host sshd[1]: Failed password for invalid user x from 192.0.2.1 port 22 ssh2' sshd`.
2. The journal ingestion. `fail2ban-client status sshd` shows the "Currently failed" and "Total failed"
   counters moving as failed logins arrive. Scanner traffic produces them within minutes; a single
   controlled failed login from another machine (below `maxretry`) also does.
3. The firewall action. After `fail2ban-client set sshd banip 192.0.2.1`, check that the address is in
   the chain with `sudo iptables -S f2b-sshd | grep 192.0.2.1` and that `sudo journalctl -u fail2ban -n 20`
   shows no action error, then run `fail2ban-client set sshd unbanip 192.0.2.1`. A successful `banip`
   alone does not prove the firewall rule exists.

## Review before installing

`jail.local` uses `maxretry = 1` with a ban of `360000` seconds (about 4 days) on `http,https`.
A single mistyped Basic Auth password therefore bans the administrator from the game site and
the API too. Consider `maxretry = 3`, a shorter first ban with `bantime.increment = true`, and
`ignoreip` for your own address. Nginx logs a failed password at `error` level, which is what
`/var/log/nginx/admin_goat_error.log` captures; an unauthenticated first request is not logged
there at the default level.
