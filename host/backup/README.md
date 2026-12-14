# Off-site MongoDB backups (reference)

These are reference copies of the VPS-only files that ship encrypted backups to Backblaze B2. Nothing
here is applied automatically; install the files by hand as described below. No credential or
private key belongs in this repository.

| Path | Installed as | Mode |
|---|---|---|
| `offsite-backup.sh` | `/home/debian/goat-it-secrets/offsite-backup.sh` | `700` |
| `backup-alert.sh` | `/home/debian/goat-it-secrets/backup-alert.sh` | `700` |
| `../../host/crontab.example` | `crontab -e` for `debian` | — |
| `../../host/logrotate/goat-it-backups` | `/etc/logrotate.d/goat-it-backups` | `644` |

## How it works

`scripts/backup-mongodb.sh` writes the gzip archive and a sidecar (`<archive>.json`) with the
environment, database, size, sha256, creation time, collection counts and the latest
`migration_changelog` entry. It verifies the archive, then calls
`GOAT_IT_BACKUP_POST_HOOK` with the archive path. The hook encrypts the archive with **age** using a
public key only, uploads the ciphertext with **rclone**, verifies the remote object size, uploads the
plaintext metadata sidecar, verifies its size, and prunes off-site copies older than
`OFFSITE_RETENTION_DAYS`. Encryption and both uploads are hard failures; the prune is best effort.
Only after the hook succeeds does `backup-mongodb.sh` ping `GOAT_IT_BACKUP_PING_URL`; a ping failure
is best effort and does not fail the backup. A local-only backup never pings.

Settings are read from `/home/debian/goat-it-secrets/backup.env` (mode `600`), which
`backup-mongodb.sh` loads for cron, deploy-triggered and manual backups alike. Only the keys listed
below are accepted; an unknown key, a placeholder value, or a mode other than `600`/`400` stops the
backup before anything is uploaded. A blank optional URL is allowed, so a disabled ping or off-site
setting does not stop a local backup.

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
sudo apt-get install -y age rclone jq   # on the VPS; Debian 12: age 1.1.1, rclone 1.60.1
```

The trusted machine that downloads and decrypts a copy needs `age`, `rclone` with its own B2 remote
(the VPS `rclone.conf` is not transferred), `jq`, and `sha256sum` (macOS: `shasum -a 256`).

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
sudo install -o debian -g debian -m 700 host/backup/backup-alert.sh \
  /home/debian/goat-it-secrets/backup-alert.sh
sudo install -o debian -g debian -m 600 /dev/null /home/debian/goat-it-secrets/backup.env
sudo install -o debian -g debian -m 600 /dev/null /home/debian/goat-it-secrets/rclone.conf
sudo install -m 0644 host/logrotate/goat-it-backups /etc/logrotate.d/goat-it-backups
```

The backup wrapper refuses to run while its `ALERT_EMAIL` is still `CHANGE_ME@example.invalid`, so a
reinstall fails loudly instead of dropping failure mail. Install it, then set `ALERT_EMAIL` in the
installed file before the first run. The VPS already runs a configured copy at
`/home/debian/goat-it-secrets/backup-alert.sh`; it matches this reference except for its configured
`ALERT_EMAIL`.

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
`backup-alert.sh` also mails local failures to `debian`; it refuses to run while its placeholder
address is still set. The backup logs are rotated weekly by `host/logrotate/goat-it-backups`.

The daily cron runs at 03:15 UTC (production) and 03:20 UTC (preproduction); see
`../../host/crontab.example`.

## Verify and restore

The automated monthly test restores the newest local preproduction archive with
`scripts/restore-test.sh preproduction`; the result lands in
`/home/debian/goat-it-state/restore-test-preproduction.json` and the nightly audit reads it. The
manual off-site drill below exercises the encrypted copy instead.

```bash
# On the VPS: manual run, then list the remote archive and its sidecar
./scripts/backup-mongodb.sh production
sudo -u debian rclone --config /home/debian/goat-it-secrets/rclone.conf \
  lsl b2:goat-it-backups/production

# On a trusted machine holding the age identity: download the pair into a private directory and decrypt
install -d -m 700 "$HOME/goat-it-restore"
rclone copyto b2:goat-it-backups/production/<file>.archive.gz.age "$HOME/goat-it-restore/<file>.archive.gz.age"
rclone copyto b2:goat-it-backups/production/<file>.archive.gz.json "$HOME/goat-it-restore/<file>.archive.gz.json"
age --decrypt --identity goat-it-backup-age.key --output "$HOME/goat-it-restore/<file>.archive.gz" "$HOME/goat-it-restore/<file>.archive.gz.age"
sha256sum "$HOME/goat-it-restore/<file>.archive.gz"       # must equal .sha256 in the sidecar (macOS: shasum -a 256)
jq '{environment, database, size, sha256, collections: (.collection_counts | length), migration: .migration.fileName}' \
  "$HOME/goat-it-restore/<file>.archive.gz.json"
wc -c < "$HOME/goat-it-restore/<file>.archive.gz"        # must equal .size in the sidecar

# Transfer privately; the test starts a throwaway container with no network.
ssh <vps-alias> 'install -d -m 700 /home/debian/backups/goat-it/restore'
scp -p "$HOME/goat-it-restore/<file>.archive.gz" "$HOME/goat-it-restore/<file>.archive.gz.json" \
  <vps-alias>:/home/debian/backups/goat-it/restore/
ssh <vps-alias> 'chmod 600 /home/debian/backups/goat-it/restore/<file>.archive.gz*'
ssh <vps-alias> \
  '/home/debian/goat-it-infra/scripts/restore-test.sh production --archive /home/debian/backups/goat-it/restore/<file>.archive.gz'
ssh <vps-alias> 'jq . /home/debian/goat-it-state/restore-test-production.json'
```

After the restore, remove the plaintext archive and sidecar from the trusted machine and the VPS.

`restore-test.sh` verifies the sidecar's environment, size and sha256, restores into the
`goat-it-restore-test` database inside a disposable container (no network, tmpfs data), compares the
collection counts and latest migration with the sidecar, and removes the container. A missing
collection, an archive migration older than the sidecar, or a first migration in an archive whose
sidecar recorded none fails; document-count drift and a newer archive migration warn. A container
that survives cleanup fails the run. `--archive` skips the 72-hour freshness check. An older sidecar
without `collection_counts`/`migration` is accepted and reported as unchecked.

An archive without a sidecar is refused by the automated test. For an old archive, use
`restore-mongodb.sh` against the live MongoDB's scratch database; it warns and skips provenance and
still refuses the live `goat-it` database and the system databases. Prefer `restore-test.sh` because
it never touches the live MongoDB.

```bash
# Only for a restore-mongodb.sh scratch restore (authenticated as the MongoDB root user):
docker exec goat-it-mongodb-production sh -c 'mongosh --username "$(cat /run/secrets/mongodb_root_username)" --password "$(cat /run/secrets/mongodb_root_password)" --authenticationDatabase admin goat-it-restore --quiet --eval "db.getCollectionNames()"'
docker exec goat-it-mongodb-production sh -c 'mongosh --username "$(cat /run/secrets/mongodb_root_username)" --password "$(cat /run/secrets/mongodb_root_password)" --authenticationDatabase admin goat-it-restore --quiet --eval "db.dropDatabase()"'
```

Keep the transferred archive and sidecar at mode `600` in the private restore directory. Rehearse at
least once per quarter and after any key rotation.

Never restore production data into preproduction: `admin.staging.goat-it.fr` is intentionally open
for contributor testing. See [the accepted risks](../../docs/security-model.md#accepted-risks).
