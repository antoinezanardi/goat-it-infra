#!/usr/bin/env bash
# shellcheck source=lib.sh
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

new_sandbox
export GOAT_IT_BACKUP_DIR="${SANDBOX}/backups"
BACKUP="${REPO}/scripts/backup-mongodb.sh"
RESTORE="${REPO}/scripts/restore-mongodb.sh"
DIR="${GOAT_IT_BACKUP_DIR}/production"

echo "- backup"
run "${BACKUP}" production
assert_status 0 "${STATUS}" "writes a backup"
FILE="$(first_file "${DIR}" 'goat-it-2*.archive.gz')"
assert_file "${FILE}" "backup file exists"
assert_status 600 "$(stat -c '%a' "${FILE}")" "backup is private (600)"
assert_status 700 "$(stat -c '%a' "${DIR}")" "backup directory is private (700)"
assert_status 0 "$(gzip -t "${FILE}" && echo 0)" "backup passes gzip -t"
assert_status "" "$(first_file "${DIR}" '*.partial')" "no partial file is left behind"

echo "- failed or corrupt dumps keep older backups"
touch -d '30 days ago' "${DIR}/goat-it-OLD.archive.gz"
FAKE_MONGODUMP_MODE=corrupt run "${BACKUP}" production
assert_nonzero "${STATUS}" "rejects a corrupt dump"
FAKE_MONGODUMP_MODE=empty run "${BACKUP}" production
assert_nonzero "${STATUS}" "rejects an empty dump"
assert_file "${DIR}/goat-it-OLD.archive.gz" "does not prune when the new backup failed"
assert_status "" "$(first_file "${DIR}" '*.partial')" "failed dumps leave no partial file"

echo "- retention"
run "${BACKUP}" production
assert_no_file "${DIR}/goat-it-OLD.archive.gz" "prunes expired backups after a verified one"
GOAT_IT_BACKUP_RETENTION_DAYS=0 run "${BACKUP}" production
assert_status 2 "${STATUS}" "rejects a retention of 0"

echo "- count retention"
for i in 1 2 3; do
  printf 'old-backup' | gzip -c > "${DIR}/goat-it-manual-${i}.archive.gz"
  touch -d "${i} hours ago" "${DIR}/goat-it-manual-${i}.archive.gz"
done
GOAT_IT_BACKUP_RETENTION_COUNT=2 run "${BACKUP}" production
assert_status 0 "${STATUS}" "writes a backup with a count cap"
COUNT="$(find "${DIR}" -maxdepth 1 -type f -name 'goat-it-*.archive.gz' | wc -l | tr -d ' ')"
assert_status 2 "${COUNT}" "keeps only the configured count"
GOAT_IT_BACKUP_RETENTION_COUNT=0 run "${BACKUP}" production
assert_status 2 "${STATUS}" "rejects a retention count of 0"

echo "- off-site hook and dead-man's switch"
cat > "${SANDBOX}/hook" <<'HOOK'
#!/usr/bin/env bash
echo "$1" > "${SANDBOX}/hook-called"
HOOK
chmod +x "${SANDBOX}/hook"
GOAT_IT_BACKUP_POST_HOOK="${SANDBOX}/hook" GOAT_IT_BACKUP_PING_URL="https://ping.invalid/x" run "${BACKUP}" production
assert_file "${SANDBOX}/hook-called" "calls the post hook with the backup path"
assert_contains "$(cat "${FAKE_DOCKER_LOG}")" "https://ping.invalid/x" "pings the dead-man's switch after success"

echo "- restore"
FILE="$(first_file "${DIR}" 'goat-it-2*.archive.gz')"
run "${RESTORE}" production "${FILE}" goat-it
assert_nonzero "${STATUS}" "refuses the live database"
run "${RESTORE}" production "${FILE}"
assert_status 0 "${STATUS}" "restores into the scratch database by default"
assert_contains "$(cat "${FAKE_DOCKER_LOG}")" "--nsTo=goat-it-restore.*" "targets goat-it-restore"
printf 'not gzip' > "${SANDBOX}/bad.archive.gz"
run "${RESTORE}" production "${SANDBOX}/bad.archive.gz"
assert_nonzero "${STATUS}" "refuses a corrupt archive"

finish_tests
