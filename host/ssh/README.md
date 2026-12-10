# SSH hardening

`sshd_config.d/00-hardening.conf` is the reference for the drop-in running on the VPS. It disables
password and keyboard-interactive authentication, root login and X11 forwarding, and shortens the
login grace time. `MaxAuthTries` is left at its default of 6: an SSH agent offering several keys can
use up a low value before it reaches the right key, and the `sshd` fail2ban jail already throttles
guessing.

## Why a `00-` drop-in

sshd keeps the first value it reads and processes `sshd_config.d/*.conf` in lexical order. The Debian
cloud image ships `sshd_config.d/50-cloud-init.conf` with `PasswordAuthentication yes`, which is read
before the later `PasswordAuthentication no` in `sshd_config` and silently re-enabled password logins.
`00-hardening.conf` sorts first, so its values win. Align `50-cloud-init.conf` as well so the two files
agree.

cloud-init writes that drop-in only once per instance (on the first boot) and never removes it. A VPS
reinstall re-reads the provider's user-data and can bring `ssh_pwauth: true` back, so re-check
`sshd -T` after any reinstall; a `cloud.cfg.d` file is not a reliable guard because user-data
outranks it.

## Install (needs root and a second open session)

```bash
sudo install -d -m 0700 /root/ssh-backup
sudo cp -a /etc/ssh/sshd_config /etc/ssh/sshd_config.d /root/ssh-backup/
sudo install -m 0600 host/ssh/sshd_config.d/00-hardening.conf /etc/ssh/sshd_config.d/
sudo sed -i 's/^PasswordAuthentication yes/PasswordAuthentication no/' /etc/ssh/sshd_config.d/50-cloud-init.conf
sudo sshd -t
sudo sshd -T | grep -E '^(passwordauthentication|kbdinteractiveauthentication|permitrootlogin|x11forwarding|logingracetime)'
```

Arm an automatic revert before reloading, so a mistake restores the old files instead of locking you
out. `systemd-run` creates `NAME.timer` and `NAME.service`; stopping the timer before it elapses
cancels the revert (verified on the VPS):

```bash
sudo systemd-run --on-active=300 --unit=ssh-hardening-revert --collect \
  --timer-property=AccuracySec=1s /bin/bash -c \
  'cp -a /root/ssh-backup/sshd_config.d/50-cloud-init.conf /etc/ssh/sshd_config.d/ && rm -f /etc/ssh/sshd_config.d/00-hardening.conf && systemctl reload ssh'
sudo systemctl reload ssh
```

Verify from fresh connections, then cancel the revert:

```bash
ssh <vps-alias> true                                                   # a key login must work
ssh -i <recovery-key> -o IdentitiesOnly=yes <vps-alias> true           # the recovery key must work
ssh -o PreferredAuthentications=password -o PubkeyAuthentication=no -o BatchMode=yes <vps-alias> true
                                                                       # must end in "Permission denied (publickey)"
sudo systemctl stop ssh-hardening-revert.timer
```

## Keys and break-glass access

- `~debian/.ssh/authorized_keys` holds the maintainer key, a recovery key, and one deploy key per
  environment (`goat-it-infra-preproduction`, `goat-it-infra-production`). Keep it to keys that
  authenticate regularly; confirm a key is unused (journal fingerprints, 90 days) before removing it.
- The recovery key is generated with a strong passphrase and stored in the maintainer's password
  manager, so losing the workstation does not lock anyone out.
- SSH password login is disabled, so the `debian` password only works at the provider's web console.
  Keep it strong and in the password manager. Changing it as root (`sudo passwd debian`) does not
  ask for the old password.
- The provider's rescue mode is the last resort if SSH and the console both fail.

Never print key material in issues or logs; share only fingerprints (`ssh-keygen -lf`).
