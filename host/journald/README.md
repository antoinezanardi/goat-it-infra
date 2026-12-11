# Journald retention

`/etc/systemd/journald.conf.d/99-goat-it.conf` caps the persistent journal and keeps a time-based
retention window. `SystemMaxUse` applies only while `/var/log/journal` exists; that directory makes
the default `Storage=auto` persistent.

| Setting | Value | Effect |
|---|---|---|
| `SystemMaxUse` | `500M` | Upper bound for the persistent journal |
| `MaxRetentionSec` | `1month` | Deletes entries older than one month |
| `MaxFileSec` | `1week` | Rotates journal files weekly, so a whole month is not deleted at once |

The two deletion mechanisms are independent; the first limit reached applies. The active journal
file can push `journalctl --disk-usage` slightly above the cap until it rotates.

## Install

```bash
sudo install -d -m 0755 /etc/systemd/journald.conf.d
sudo install -m 0644 host/journald/99-goat-it.conf /etc/systemd/journald.conf.d/
sudo systemctl restart systemd-journald
sudo journalctl --rotate
sudo journalctl --vacuum-size=500M
```

A restart is required; there is no reload path. Active log streams survive the restart.

## Verify

```bash
journalctl --disk-usage
journalctl --list-boots
```

`/var/log/journal` must exist and contain more than the current boot for persistent storage.

## Authentication evidence

The SSH `fail2ban` jail reads the journal with `backend = systemd`, a 10-minute `findtime` and a
1-hour first ban that increases to one week. The 500M cap retains much more than that window. Bans
are stored in fail2ban's database, not in the journal.
