# Off-site MongoDB backups (reference)

These are reference copies of the VPS-only files that ship encrypted backups to Backblaze B2. Nothing
here is applied automatically; install the files by hand as described below. No credential or
private key belongs in this repository.

| Path | Installed as | Mode |
|---|---|---|
| `offsite-backup.sh` | `/home/debian/goat-it-secrets/offsite-backup.sh` | `700` |
| `backup-alert.sh` | `/home/debian/goat-it-secrets/backup-alert.sh` | `700` |
| `../../host/crontab.example` | `crontab -e` for `debian` | — |

## How it works

`scripts/backup-mongodb.sh` verifies the archive, then calls `GOAT_IT_BACKUP_POST_HOOK` with the
archive path and, only if the hook succeeds, pings `GOAT_IT_BACKUP_PING_URL`. The hook encrypts the
archive with **age** using a public key only, uploads the ciphertext with **rclone**, verifies the
remote object size, and prunes off-site copies older than `OFFSITE_RETENTION_DAYS`.

Settings are read from `/home/debian/goat-it-secrets/backup.env` (mode `600`), which
`backup-mongodb.sh` loads for cron, deploy-triggered and manual backups alike. Only the keys listed
below are accepted; an unknown key, a placeholder value, or a mode other than `600`/`400` stops the
backup before anything is uploaded.

```
GOAT_IT_BACKUP_POST_HOOK=/home/debian/goat-it-secrets/offsite-backup.sh
GOAT_IT_BACKUP_PING_URL_PRODUCTION=https://hc-ping.com/<production-uuid>
GOAT_IT_BACKUP_PING_URL_PREPRODUCTION=https://hc-ping.com/<preproduction-uuid>
AGE_RECIPIENT=age1...
OFFSITE_PATH=b2:goat-it-backups
OFFSITE_RETENTION_DAYS=14
RCLONE_CONFIG=/home/debian/goat-it-secrets/rclone.conf
```

Values are parsed literally: no quotes, no spaces, no `export`. `GOAT_IT_BACKUP_PING_URL` is a
shared fallback; the per-environment keys win. The backups still work without this file (local
only), which is what tests and new hosts use.

## Prerequisites

```bash
sudo apt-get install -y age rclone   # Debian 12: age 1.1.1, rclone 1.60.1
```

Create a Backblaze B2 account (no credit card), a **private** bucket in the EU region, and an
application key scoped to that bucket with read/write/list/delete permissions. Put the key in
`/home/debian/goat-it-secrets/rclone.conf` (mode `600`):

```ini
[b2]
type = b2
account = <keyID>
key = <applicationKey>
hard_delete = true
```

`hard_delete = true` makes rclone delete versions permanently; without it, pruned objects stay
hidden in B2 and keep billing.

Generate the age key pair **on a trusted machine, never on the VPS**:

```bash
age-keygen -o goat-it-backup-age.key    # prints the public key: age1...
```

Store the identity file in your password manager and in an encrypted local backup. Only the public
key goes into `backup.env`. Losing the identity makes every off-site copy unreadable.

## Install

```bash
sudo install -o debian -g debian -m 700 host/backup/offsite-backup.sh \
  /home/debian/goat-it-secrets/offsite-backup.sh
sudo install -o debian -g debian -m 600 /dev/null /home/debian/goat-it-secrets/backup.env
sudo install -o debian -g debian -m 600 /dev/null /home/debian/goat-it-secrets/rclone.conf
```

The VPS already runs a `backup-alert.sh` wrapper at `/home/debian/goat-it-secrets/backup-alert.sh`;
`host/backup/backup-alert.sh` is a reference copy. If you reinstall it, set `ALERT_EMAIL` first,
otherwise failure mails stop.

Then edit `backup.env` and `rclone.conf`, and check the result:

```bash
sudo -u debian stat -c '%a %U %n' /home/debian/goat-it-secrets/backup.env \
  /home/debian/goat-it-secrets/rclone.conf /home/debian/goat-it-secrets/offsite-backup.sh
sudo -u debian rclone --config /home/debian/goat-it-secrets/rclone.conf lsd b2:goat-it-backups
```

## Alerting

Create two checks on <https://healthchecks.io> (free plan: 20 checks), one per environment, named
`goat-it production backup` and `goat-it preproduction backup`, with a period of 1 day and a grace
time of 2 hours. Put their ping URLs in `backup.env`. A missing ping, a failed encryption, or a
failed upload triggers the email alert; a successful ping is sent only after the upload is verified.
`backup-alert.sh` also mails local failures to `debian`.

The daily cron runs at 03:15 UTC (production) and 03:20 UTC (preproduction); see
`../../host/crontab.example`.

## Verify and restore

```bash
# On the VPS: manual run, then list the remote objects
./scripts/backup-mongodb.sh production
sudo -u debian rclone --config /home/debian/goat-it-secrets/rclone.conf \
  lsl b2:goat-it-backups/production

# On a trusted machine holding the age identity: download and decrypt
rclone copyto b2:goat-it-backups/production/<file>.archive.gz.age /tmp/<file>.archive.gz.age
age --decrypt --identity goat-it-backup-age.key --output /tmp/<file>.archive.gz /tmp/<file>.archive.gz.age

# Restore into a scratch database on the VPS
scp /tmp/<file>.archive.gz <vps-alias>:/home/debian/backups/goat-it/restore/
ssh <vps-alias> \
  '/home/debian/goat-it-infra/scripts/restore-mongodb.sh production /home/debian/backups/goat-it/restore/<file>.archive.gz'
```

Verify the collections, then drop the scratch database:

```bash
docker exec goat-it-mongodb-production mongosh goat-it-restore --quiet --eval 'db.getCollectionNames()'
docker exec goat-it-mongodb-production mongosh goat-it-restore --quiet --eval 'db.dropDatabase()'
```

Never restore production data into preproduction: `admin.staging.goat-it.fr` is intentionally open
for contributor testing. See [the accepted risks](../../docs/security-model.md#accepted-risks).
