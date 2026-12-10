# SSH hardening

`sshd_config.d/00-hardening.conf` is the reference for the drop-in installed on the VPS. It disables
password and keyboard-interactive authentication, root login and X11 forwarding, and shortens the
login grace time. `MaxAuthTries` stays at its default of 6: an SSH agent offering several keys can
use up a low value before it reaches the right key, and the `sshd` fail2ban jail throttles guessing.

## Why a `00-` drop-in

sshd keeps the first value it reads and processes `sshd_config.d/*.conf` in lexical order. The
instance's `50-cloud-init.conf` sets `PasswordAuthentication yes` and is read before the values in
`sshd_config`, so password logins stay enabled unless an earlier drop-in overrides it.
`00-hardening.conf` sorts first, so its values win. Keep `50-cloud-init.conf` aligned
(`PasswordAuthentication no`) so the two files agree.

cloud-init writes `50-cloud-init.conf` once per instance (on the first boot) and never removes it. A VPS
reinstall re-reads the provider's user-data and can restore `ssh_pwauth: true`, and user-data outranks
any `cloud.cfg.d` file, so check `sshd -T` after every reinstall.

## Install (needs root; keep a second session open)

Use a new backup directory for every run, so an older backup is never mixed with the current files:

```bash
B=/root/ssh-backup-$(date +%Y%m%d-%H%M)
sudo install -d -m 0700 "$B"
sudo cp -a /etc/ssh/sshd_config /etc/ssh/sshd_config.d "$B"/
sudo install -m 0600 host/ssh/sshd_config.d/00-hardening.conf /etc/ssh/sshd_config.d/
[ -f /etc/ssh/sshd_config.d/50-cloud-init.conf ] && sudo sed -i 's/^PasswordAuthentication yes/PasswordAuthentication no/' /etc/ssh/sshd_config.d/50-cloud-init.conf
sudo sshd -t
sudo sshd -T -C user=debian,host=localhost,addr=127.0.0.1 | grep -iE '^(passwordauthentication|kbdinteractiveauthentication|permitrootlogin|x11forwarding|logingracetime)'
```

Arm an automatic revert before reloading, so a mistake restores the old files instead of locking you
out. `systemd-run` creates `NAME.timer` and `NAME.service`, and stopping the timer before it elapses
cancels the revert. The revert fires 300 seconds after it is armed, which is the time budget for the
checks below. It restores the previous drop-ins from the backup and deletes `00-hardening.conf` only
when the backup did not contain it, so re-running the procedure keeps the earlier hardening. `$B` is expanded by your shell when you arm the timer:

```bash
sudo systemd-run --on-active=300 --unit=ssh-hardening-revert --collect \
  --timer-property=AccuracySec=1s /bin/bash -c \
  "cp -a $B/sshd_config.d/. /etc/ssh/sshd_config.d/ && { [ -e $B/sshd_config.d/00-hardening.conf ] || rm -f /etc/ssh/sshd_config.d/00-hardening.conf; } && systemctl reload ssh"
sudo systemctl reload ssh
```

Verify from fresh connections, then cancel the revert. `-F /dev/null` ignores your SSH client
configuration, so the alias's own `IdentityFile` is not offered and only the recovery key is tried:

```bash
ssh <vps-alias> true                                                              # a key login must work
ssh -F /dev/null -i <recovery-key> -o IdentitiesOnly=yes debian@<vps-host> true   # the recovery key alone must work
ssh -o PreferredAuthentications=password -o PubkeyAuthentication=no -o BatchMode=yes <vps-alias> true
                                                                                  # must end in "Permission denied (publickey)"
sudo systemctl stop ssh-hardening-revert.timer
```

Confirm which key authenticated from the host journal; the fingerprint comes from
`ssh-keygen -lf <recovery-key>.pub`:

```bash
sudo journalctl -u ssh --since -5min --no-pager | grep 'Accepted publickey for debian'
```

## Keys and break-glass access

- `~debian/.ssh/authorized_keys` holds the maintainer key, a recovery key, and one deploy key per
  environment (`goat-it-infra-preproduction`, `goat-it-infra-production`). Keep it to keys that
  authenticate regularly; confirm a key is unused (journal fingerprints over 90 days) before removing it.
- The recovery key has a strong passphrase and lives in the maintainer's password manager, so losing the
  workstation does not lock anyone out.
- SSH password login is disabled, so the `debian` password only works at the provider's web console.
  That console accepts digits only from a numeric keypad, so use a long passphrase of lowercase
  words (no digits or symbols). Set it as root (`sudo passwd debian`), which does not ask for the old
  password, and store it in the password manager.
- The provider's rescue mode is the last resort if SSH and the console both fail.

Never print key material in issues or logs; share only fingerprints (`ssh-keygen -lf`).
