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

echo "- VPS-only backup environment file"
BACKUP_ENV="${SANDBOX}/backup.env"
cat > "${BACKUP_ENV}" <<ENV
# comment lines and blank lines are ignored

GOAT_IT_BACKUP_POST_HOOK=${SANDBOX}/hook
GOAT_IT_BACKUP_PING_URL_PRODUCTION=https://ping.invalid/env-production
GOAT_IT_BACKUP_PING_URL_PREPRODUCTION=https://ping.invalid/env-preproduction
AGE_RECIPIENT=test-recipient.invalid
OFFSITE_PATH=b2:test.invalid
ENV
chmod 600 "${BACKUP_ENV}"
rm -f "${SANDBOX}/hook-called"
GOAT_IT_BACKUP_ENV_FILE="${BACKUP_ENV}" run "${BACKUP}" production
assert_status 0 "${STATUS}" "loads the backup environment file"
assert_file "${SANDBOX}/hook-called" "runs the hook configured in the environment file"
assert_contains "$(cat "${FAKE_DOCKER_LOG}")" "https://ping.invalid/env-production" "uses the production ping URL"
assert_not_contains "$(cat "${FAKE_DOCKER_LOG}")" "https://ping.invalid/env-preproduction" "does not use the preproduction ping URL for production"
GOAT_IT_BACKUP_ENV_FILE="${BACKUP_ENV}" run "${BACKUP}" preproduction
assert_status 0 "${STATUS}" "loads the environment file for preproduction"
assert_contains "$(cat "${FAKE_DOCKER_LOG}")" "https://ping.invalid/env-preproduction" "uses the preproduction ping URL"

echo "- backup environment file guards"
chmod 644 "${BACKUP_ENV}"
GOAT_IT_BACKUP_ENV_FILE="${BACKUP_ENV}" run "${BACKUP}" production
assert_nonzero "${STATUS}" "rejects a world-readable environment file"
assert_contains "${OUT}" "expected 600" "reports the required mode"
chmod 600 "${BACKUP_ENV}"
printf 'UNKNOWN_KEY=value\n' >> "${BACKUP_ENV}"
GOAT_IT_BACKUP_ENV_FILE="${BACKUP_ENV}" run "${BACKUP}" production
assert_nonzero "${STATUS}" "rejects an unsupported key"
assert_contains "${OUT}" "Unsupported key 'UNKNOWN_KEY'" "names the unsupported key"
sed -i '/^UNKNOWN_KEY=/d' "${BACKUP_ENV}"
sed -i 's/^AGE_RECIPIENT=.*/AGE_RECIPIENT=CHANGE_ME/' "${BACKUP_ENV}"
GOAT_IT_BACKUP_ENV_FILE="${BACKUP_ENV}" run "${BACKUP}" production
assert_nonzero "${STATUS}" "rejects a placeholder value"
assert_contains "${OUT}" "placeholder values for: AGE_RECIPIENT" "names the placeholder variable"
GOAT_IT_BACKUP_ENV_FILE="${SANDBOX}/missing.env" run "${BACKUP}" production
assert_nonzero "${STATUS}" "rejects an explicitly configured but missing environment file"
assert_contains "${OUT}" "is not readable" "reports the missing environment file"

echo "- off-site encrypted hook"
HOOK="${REPO}/host/backup/offsite-backup.sh"
REMOTE="${SANDBOX}/remote"
mkdir -p "${REMOTE}/production"
printf 'old-offsite-copy' > "${REMOTE}/production/goat-it-OLD.archive.gz.age"
touch -d '30 days ago' "${REMOTE}/production/goat-it-OLD.archive.gz.age"

cat > "${SANDBOX}/bin/age" <<'FAKE'
#!/usr/bin/env bash
echo "age $*" >> "${FAKE_DOCKER_LOG}"
[[ "${FAKE_AGE_FAIL:-0}" == "1" ]] && { echo "fake age: forced failure" >&2; exit 1; }
input="${!#}"
output=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --output) output="$2"; shift 2 ;;
    *) shift ;;
  esac
done
cp "${input}" "${output}"
FAKE

cat > "${SANDBOX}/bin/rclone" <<'FAKE'
#!/usr/bin/env bash
echo "rclone $*" >> "${FAKE_DOCKER_LOG}"
args=("$@")
i=0
while (( i < ${#args[@]} )); do
  case "${args[i]}" in
    --config) i=$((i + 2)) ;;
    -*) i=$((i + 1)) ;;
    *) break ;;
  esac
done
subcommand="${args[i]}"
i=$((i + 1))
case "${subcommand}" in
  mkdir) mkdir -p "${args[i]}" ;;
  copyto)
    [[ "${FAKE_RCLONE_FAIL:-}" == "copyto" ]] && { echo "fake rclone: forced failure" >&2; exit 1; }
    cp "${args[i]}" "${args[i + 1]}"
    ;;
  lsl)
    [[ -f "${args[i]}" ]] || exit 1
    printf '%s 2026-01-01 00:00:00.000000000 %s\n' "$(stat -c '%s' "${args[i]}")" "$(basename "${args[i]}")"
    ;;
  delete)
    directory="${args[i]}"
    days=14
    for ((j = i + 1; j < ${#args[@]}; j++)); do
      [[ "${args[j]}" == "--min-age" ]] && days="${args[j + 1]%d}"
    done
    find "${directory}" -maxdepth 1 -type f -name '*.archive.gz.age' -mtime +"${days}" -delete
    ;;
esac
FAKE
chmod +x "${SANDBOX}/bin/age" "${SANDBOX}/bin/rclone"

OFFSITE_ENV="${SANDBOX}/offsite.env"
cat > "${OFFSITE_ENV}" <<ENV
GOAT_IT_BACKUP_POST_HOOK=${HOOK}
GOAT_IT_BACKUP_PING_URL_PRODUCTION=https://ping.invalid/offsite-production
AGE_RECIPIENT=test-recipient.invalid
OFFSITE_PATH=${REMOTE}
OFFSITE_RETENTION_DAYS=14
ENV
chmod 600 "${OFFSITE_ENV}"

GOAT_IT_BACKUP_ENV_FILE="${OFFSITE_ENV}" run "${BACKUP}" production
assert_status 0 "${STATUS}" "runs the encrypted off-site hook"
assert_contains "$(cat "${FAKE_DOCKER_LOG}")" "age --encrypt --recipient test-recipient.invalid" "encrypts with the public key"
assert_contains "$(cat "${FAKE_DOCKER_LOG}")" "copyto" "uploads the encrypted archive"
assert_file "$(first_file "${REMOTE}/production" 'goat-it-2*.archive.gz.age')" "writes the encrypted object off-site"
assert_no_file "${REMOTE}/production/goat-it-OLD.archive.gz.age" "prunes expired off-site objects"
assert_contains "$(cat "${FAKE_DOCKER_LOG}")" "https://ping.invalid/offsite-production" "pings only after a verified upload"

FAIL_ENV="${SANDBOX}/offsite-fail.env"
sed 's#offsite-production#offsite-should-not-ping#' "${OFFSITE_ENV}" > "${FAIL_ENV}"
chmod 600 "${FAIL_ENV}"
FAKE_AGE_FAIL=1 GOAT_IT_BACKUP_ENV_FILE="${FAIL_ENV}" run "${BACKUP}" production
assert_nonzero "${STATUS}" "fails the backup when encryption fails"
assert_contains "${OUT}" "fake age: forced failure" "surfaces the encryption failure"
assert_not_contains "$(cat "${FAKE_DOCKER_LOG}")" "https://ping.invalid/offsite-should-not-ping" "does not ping when encryption fails"
FAKE_AGE_FAIL=0 FAKE_RCLONE_FAIL=copyto GOAT_IT_BACKUP_ENV_FILE="${FAIL_ENV}" run "${BACKUP}" production
assert_nonzero "${STATUS}" "fails the backup when the upload fails"
assert_contains "${OUT}" "fake rclone: forced failure" "surfaces the upload failure"
assert_not_contains "$(cat "${FAKE_DOCKER_LOG}")" "https://ping.invalid/offsite-should-not-ping" "does not ping when the upload fails"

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

echo "- the deploy lock flag does not bypass the backup lock"
( exec 9> "${DIR}/.backup.lock"; flock 9; sleep 5 ) &
HOLDER=$!
sleep 0.5
GOAT_IT_DEPLOY_LOCK_HELD=1 GOAT_IT_DEPLOY_LOCK_TIMEOUT=1 run "${BACKUP}" production
assert_nonzero "${STATUS}" "waits for a concurrent backup under the broker flag"
assert_contains "${OUT}" "Timed out after 1s" "explains the backup lock timeout"
kill "${HOLDER}" 2>/dev/null || true
wait "${HOLDER}" 2>/dev/null || true

finish_tests
