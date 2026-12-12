# Log rotation

Debian 12 ships `logrotate` with a daily `logrotate.timer`. The Debian nginx package installs
`/etc/logrotate.d/nginx`, which rotates `/var/log/nginx/*.log` daily, keeps 14 compressed generations
and sends `USR1` to nginx through `invoke-rc.d nginx rotate`.

Do not replace the package-owned nginx rule.

The Debian `logrotate` package also ships a `/etc/logrotate.d/btmp` rule. The `btmp` file in this
directory overrides it to add `maxsize 100M` and `notifempty`. Keep the override when the package
reports a modified conffile during an upgrade; the package rule still rotates monthly but loses the
size cap and the empty-file guard.

The backup cron wrapper appends to `/home/debian/backups/goat-it/<environment>.log`. `goat-it-backups`
rotates those logs weekly, keeps eight generations, compresses each one at the next rotation
(`delaycompress` leaves the most recent rotated log uncompressed) and creates them
`0600 debian:debian`.

## Install

```bash
sudo apt-get install -y logrotate
sudo systemctl enable --now logrotate.timer
sudo install -m 0644 host/logrotate/btmp /etc/logrotate.d/btmp
sudo install -m 0644 host/logrotate/goat-it-backups /etc/logrotate.d/goat-it-backups
```

`logrotate` refuses configuration files that are group- or world-writable.

## Validate

`-d` parses the whole configuration, applies the global options from `/etc/logrotate.conf`, makes no
changes and leaves the state file untouched:

```bash
sudo logrotate -d /etc/logrotate.conf
```

## Rotate the current logs once

The first `btmp` rotation moves the existing file to `btmp.1`; it does not copy the data. Keep the
history before deleting it:

```bash
sudo logrotate -f /etc/logrotate.d/btmp
sudo lastb -f /var/log/btmp.1 | head
# Archive /var/log/btmp.1 off the host, then:
sudo rm -f /var/log/btmp.1
```

`lastb` reads the uncompressed file. Do not compress `btmp`; use an uncompressed archive while the
history is needed.

Rotate the nginx logs once and confirm nginx reopened them:

```bash
sudo logrotate -f /etc/logrotate.d/nginx
sudo lsof -a -c nginx -- /var/log/nginx/access.log
sudo lsof -a -c nginx -- /var/log/nginx/access.log.1
```

The first command must list the nginx worker processes writing to the new file; the second must print
nothing. `lsof +L1` only finds unlinked files, so it cannot prove that nginx reopened a renamed log.
If `invoke-rc.d nginx rotate` fails, reload nginx with `sudo systemctl reload nginx`.

## Retention

- nginx: package default, daily, 14 rotations, compressed after the first rotation.
- btmp: monthly, one rotation, `maxsize 100M` to bound failed-login floods between monthly runs.
- backup logs: weekly, eight rotations, compressed after the first rotation (`delaycompress`);
  `create 0600 debian debian` keeps them private.
- `create 0660 root utmp` keeps the file readable by `lastb` and the `utmp` group.
- `notifempty` avoids a rotate/create cycle on an empty file.
