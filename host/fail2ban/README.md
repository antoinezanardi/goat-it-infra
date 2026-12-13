# Fail2ban

The host runs two jails: `nginx-admin-goat` for failed Basic Auth on the production admin, and the
stock `sshd` jail. The admin jail is a reference copy in this directory; the SSH jail is
`sshd-hardening.local`.

## The admin jail

`nginx-admin-goat.local` references `filter.d/nginx-admin-auth.conf` and reads
`/var/log/nginx/admin_goat_error.log`. The filter matches the two error-level Basic Auth messages
nginx emits:

- `user "x" was not found in "<htpasswd file>"`;
- `user "x": password mismatch`.

The info-level `no user/password was provided for basic authentication` message is deliberately not
matched: the admin vhost logs at the default `error` level, and an unauthenticated first request from
a normal browser must not count toward a ban.

The jail bans after 3 failures in 10 minutes for 1 hour. `bantime.increment` doubles the ban for a
repeated offender up to `bantime.maxtime` (one week), and loopback is never banned. `backend = auto`
is correct for a file-backed jail; the `systemd` backend ignores `logpath`.

The action bans on `http,https` for the whole host, so an address banned here also cannot reach the
co-located project; the filter itself only reads the Goat It admin error log.

Install or compare the filter and the jail with:

```bash
sudo install -m 0644 host/fail2ban/filter.d/nginx-admin-auth.conf /etc/fail2ban/filter.d/
sudo install -m 0644 host/fail2ban/nginx-admin-goat.local /etc/fail2ban/jail.d/
sudo fail2ban-client -t
sudo systemctl reload fail2ban
sudo fail2ban-client status nginx-admin-goat
```

Change the filter and the fixture together. CI and `make fail2ban` run
`scripts/check-fail2ban.sh` in a pinned Debian 12 container (fail2ban 1.0.2, the host version) against
`tests/fixtures/fail2ban/nginx-admin-auth.txt`; the script asserts the matched/missed summary and,
with `fail2ban-regex -o ip`, the exact address extracted from every matched line. A regex regression,
or a `client:` string injected through the `Referer` field, therefore fails the gate.
`fail2ban-regex` exits 0 even when nothing matches, so the script asserts its output explicitly.

To compare the filter against the repository fixture without touching the running jail:

```bash
sudo fail2ban-regex \
  tests/fixtures/fail2ban/nginx-admin-auth.txt \
  host/fail2ban/filter.d/nginx-admin-auth.conf
```

Never run `fail2ban-regex` against the whole journal: it can exhaust a small host's memory.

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

Validate in three separate steps instead of scanning the whole journal:

1. The regex, on one sample line:
   `fail2ban-regex 'Jan  1 00:00:00 host sshd[1]: Failed password for invalid user x from 192.0.2.1 port 22 ssh2' sshd`.
2. The journal ingestion: `sudo fail2ban-client status sshd` shows the "Currently failed" and "Total
   failed" counters moving as failed logins arrive.
3. The firewall action: after `sudo fail2ban-client set sshd banip 192.0.2.1`, check that the
   address is in the chain with `sudo iptables -S f2b-sshd | grep 192.0.2.1` and that
   `sudo journalctl -u fail2ban -n 20` shows no action error, then run
   `sudo fail2ban-client set sshd unbanip 192.0.2.1`. A successful `banip` alone does not prove the
   firewall rule exists.

## Admin rate limiting

Both admin vhosts use `limit_req_zone $binary_remote_addr ... rate=1r/s` and
`limit_req ... burst=80 nodelay` with `limit_req_status 429`. A cold admin page load makes 43
same-origin requests (53 with retries), so the burst keeps a normal browser working; after it, each
IP is limited to one request per second. The production admin is also behind Basic Auth and this
jail; the staging admin is intentionally unauthenticated and relies on the rate limit.

A controlled check from one address returns some 200/302s and then 429s:

```bash
seq 1 120 | xargs -P 20 -I {} curl -sS -o /dev/null -w '%{http_code}\n' \
  https://admin.staging.goat-it.fr/ | sort | uniq -c
```

The 429 is produced before the proxy, so it never reaches the web-admin container. A rate-limited
request does not feed this jail (the filter only matches the Basic Auth lines).
