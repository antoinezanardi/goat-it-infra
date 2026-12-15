#!/usr/bin/env bash
# shellcheck source=lib.sh
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

new_sandbox
write_secrets production 600
write_secrets preproduction 600
export GOAT_IT_BACKUP_DIR="${SANDBOX}/backups"
BACKUP="${REPO}/scripts/backup-mongodb.sh"
RESTORE="${REPO}/scripts/restore-mongodb.sh"
DIR="${GOAT_IT_BACKUP_DIR}/production"
DUMMY_FILLER="$(printf 'x%.0s' {1..40})"

install_counter_date() {
  cat > "${SANDBOX}/bin/date" <<'FAKE'
#!/usr/bin/env bash
if [[ "$*" == "-u +%Y%m%dT%H%M%SZ" ]]; then
  counter="${SANDBOX}/date.count"
  n=0
  [[ -f "${counter}" ]] && n="$(cat "${counter}")"
  n=$((n + 1))
  echo "${n}" > "${counter}"
  printf '20260101T%06dZ\n' "${n}"
else
  /bin/date "$@"
fi
FAKE
  chmod +x "${SANDBOX}/bin/date"
}
install_counter_date

echo "- backup"
run "${BACKUP}" production
assert_status 0 "${STATUS}" "writes a backup"
FILE="$(first_file "${DIR}" 'goat-it-2*.archive.gz')"
assert_file "${FILE}" "backup file exists"
assert_status 600 "$(stat -c '%a' "${FILE}")" "backup is private (600)"
assert_status 700 "$(stat -c '%a' "${DIR}")" "backup directory is private (700)"
assert_status 0 "$(gzip -t "${FILE}" && echo 0)" "backup passes gzip -t"
assert_status "" "$(first_file "${DIR}" '*.partial')" "no partial file is left behind"
SIDECAR="${FILE}.json"
assert_file "${SIDECAR}" "writes a provenance sidecar"
assert_status 600 "$(stat -c '%a' "${SIDECAR}")" "sidecar is private (600)"
assert_status "production" "$(jq -r '.environment' "${SIDECAR}")" "records the environment"
assert_status "goat-it" "$(jq -r '.database' "${SIDECAR}")" "records the database"
assert_status "$(stat -c '%s' "${FILE}")" "$(jq -r '.size' "${SIDECAR}")" "records the archive size"
assert_status "$(sha256sum "${FILE}" | awk '{print $1}')" "$(jq -r '.sha256' "${SIDECAR}")" "records the archive sha256"
assert_status "3" "$(jq -r '.collection_counts.questions' "${SIDECAR}")" "records the collection counts"
assert_status "1" "$(jq -r '.collection_counts.migration_changelog' "${SIDECAR}")" "counts the migration changelog collection"
assert_status "20260101000000-init.ts" "$(jq -r '.migration.fileName' "${SIDECAR}")" "records the latest migration file"
assert_status "1" "$(jq -r '.migration.migrationBlock' "${SIDECAR}")" "records the migration block"
for archive in "${DIR}"/*.archive.gz; do
  assert_file "${archive}.json" "publishes no archive without its sidecar"
done
DUMP_INVOCATION="$(grep -F 'mongodump --username' "${FAKE_DOCKER_LOG}" | tail -n 1)"
assert_contains "${DUMP_INVOCATION}" "-e MONGODB_ROOT_USERNAME" "passes the root username through the dump process environment"
assert_contains "${DUMP_INVOCATION}" "-e MONGODB_ROOT_PASSWORD" "passes the root password through the dump process environment"
assert_contains "${DUMP_INVOCATION}" "mongodump --username" "authenticates the dump"
assert_contains "${DUMP_INVOCATION}" "_ goat-it" "dumps the configured goat-it database"
assert_not_contains "$(cat "${FAKE_DOCKER_LOG}")" "${DUMMY_FILLER}" "never puts the root password in the Docker command line"
assert_not_contains "${OUT}" "${DUMMY_FILLER}" "never prints the root password"

echo "- an unauthenticated legacy container dumps without credentials"
rm -f "${SANDBOX}/mongo-auth-enabled"
sed -i '/^MONGODB_/d' "${GOAT_IT_SECRETS_DIR}/production.env"
FAKE_MONGO_AUTH_DISABLED=1 run "${BACKUP}" production
assert_status 0 "${STATUS}" "writes a backup before authentication is enabled"
assert_contains "$(cat "${FAKE_DOCKER_LOG}")" "mongodump --db goat-it" "uses the unauthenticated dump for a legacy container"
write_secrets production 600
rm -f "${SANDBOX}/mongo-auth-enabled"

echo "- an orphan sidecar is pruned"
printf '{}' > "${DIR}/goat-it-orphan.archive.gz.json"
chmod 600 "${DIR}/goat-it-orphan.archive.gz.json"
run "${BACKUP}" production
assert_status 0 "${STATUS}" "writes a backup beside an orphan sidecar"
assert_no_file "${DIR}/goat-it-orphan.archive.gz.json" "prunes a sidecar whose archive is absent"

echo "- same-second backups do not overwrite"
cat > "${SANDBOX}/bin/date" <<'FAKE'
#!/usr/bin/env bash
if [[ "$*" == "-u +%Y%m%dT%H%M%SZ" ]]; then
  echo "20260101T999999Z"
else
  /bin/date "$@"
fi
FAKE
chmod +x "${SANDBOX}/bin/date"
run "${BACKUP}" production
assert_status 0 "${STATUS}" "writes the fixed-stamp backup"
run "${BACKUP}" production
assert_nonzero "${STATUS}" "refuses a second backup with the same timestamp"
assert_contains "${OUT}" "already exists" "explains the timestamp collision"
install_counter_date

echo "- failed or corrupt dumps keep older backups"
touch -d '30 days ago' "${DIR}/goat-it-OLD.archive.gz"
FAKE_MONGODUMP_MODE=corrupt run "${BACKUP}" production
assert_nonzero "${STATUS}" "rejects a corrupt dump"
FAKE_MONGODUMP_MODE=empty run "${BACKUP}" production
assert_nonzero "${STATUS}" "rejects an empty dump"
assert_file "${DIR}/goat-it-OLD.archive.gz" "does not prune when the new backup failed"
assert_status "" "$(first_file "${DIR}" '*.partial')" "failed dumps leave no partial file"

echo "- a failed metadata query fails the backup"
cat > "${SANDBOX}/bin/date" <<'FAKE'
#!/usr/bin/env bash
if [[ "$*" == "-u +%Y%m%dT%H%M%SZ" ]]; then
  echo "20260102T000000Z"
else
  /bin/date "$@"
fi
FAKE
chmod +x "${SANDBOX}/bin/date"
FAKE_MONGOSH_MODE=fail run "${BACKUP}" production
assert_nonzero "${STATUS}" "fails when the backup metadata cannot be read"
assert_contains "${OUT}" "Cannot read the backup metadata" "explains the metadata failure"
assert_no_file "${DIR}/goat-it-20260102T000000Z.archive.gz" "writes no archive when the metadata query fails"
assert_no_file "${DIR}/goat-it-20260102T000000Z.archive.gz.json" "writes no sidecar when the metadata query fails"
install_counter_date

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

echo "- the dead-man's switch requires an off-site hook"
: > "${FAKE_DOCKER_LOG}"
GOAT_IT_BACKUP_PING_URL="https://ping.invalid/no-hook" run "${BACKUP}" production
assert_status 0 "${STATUS}" "succeeds locally without a hook"
assert_not_contains "$(cat "${FAKE_DOCKER_LOG}")" "https://ping.invalid/no-hook" "does not ping without an off-site hook"
: > "${FAKE_DOCKER_LOG}"
FAKE_CURL_FAIL=1 GOAT_IT_BACKUP_POST_HOOK="${SANDBOX}/hook" GOAT_IT_BACKUP_PING_URL="https://ping.invalid/fail" run "${BACKUP}" production
assert_status 0 "${STATUS}" "a failed ping does not fail the backup"
assert_contains "$(cat "${FAKE_DOCKER_LOG}")" "https://ping.invalid/fail" "attempts the ping"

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

printf 'GOAT_IT_BACKUP_PING_URL=\n' >> "${BACKUP_ENV}"
GOAT_IT_BACKUP_ENV_FILE="${BACKUP_ENV}" run "${BACKUP}" production
assert_status 0 "${STATUS}" "allows a blank optional key in the settings file"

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
    [[ "${FAKE_RCLONE_FAIL_SIDECAR:-0}" == "1" && "${args[i]}" == *.json ]] && { echo "fake rclone: forced sidecar failure" >&2; exit 1; }
    cp "${args[i]}" "${args[i + 1]}"
    ;;
  lsl)
    [[ -f "${args[i]}" ]] || exit 1
    printf '%s 2026-01-01 00:00:00.000000000 %s\n' "$(stat -c '%s' "${args[i]}")" "$(basename "${args[i]}")"
    ;;
  delete)
    [[ "${FAKE_RCLONE_FAIL:-}" == "delete" ]] && { echo "fake rclone: forced delete failure" >&2; exit 1; }
    directory="${args[i]}"
    days=14
    pattern='*.archive.gz.age'
    for ((j = i + 1; j < ${#args[@]}; j++)); do
      [[ "${args[j]}" == "--min-age" ]] && days="${args[j + 1]%d}"
      [[ "${args[j]}" == "--include" ]] && pattern="${args[j + 1]}"
    done
    find "${directory}" -maxdepth 1 -type f -name "${pattern}" -mtime +"${days}" -delete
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
assert_file "$(first_file "${REMOTE}/production" 'goat-it-2*.archive.gz.json')" "uploads the metadata sidecar"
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
FAKE_RCLONE_FAIL_SIDECAR=1 GOAT_IT_BACKUP_ENV_FILE="${FAIL_ENV}" run "${BACKUP}" production
assert_nonzero "${STATUS}" "fails the backup when the sidecar upload fails"
assert_contains "${OUT}" "fake rclone: forced sidecar failure" "surfaces the sidecar upload failure"
assert_not_contains "$(cat "${FAKE_DOCKER_LOG}")" "https://ping.invalid/offsite-should-not-ping" "does not ping when the sidecar upload fails"

echo "- a failed off-site prune is best effort"
FAKE_RCLONE_FAIL=delete GOAT_IT_BACKUP_ENV_FILE="${OFFSITE_ENV}" run "${BACKUP}" production
assert_status 0 "${STATUS}" "keeps the backup green when the prune fails"
assert_contains "$(cat "${FAKE_DOCKER_LOG}")" "copyto" "still uploads before the prune"
assert_contains "$(cat "${FAKE_DOCKER_LOG}")" "https://ping.invalid/offsite-production" "still pings after a failed prune"

echo "- restore"
FILE="$(first_file "${DIR}" 'goat-it-2*.archive.gz')"
run "${RESTORE}" production "${FILE}" goat-it
assert_nonzero "${STATUS}" "refuses the live database"
run "${RESTORE}" production "${FILE}"
assert_status 0 "${STATUS}" "restores into the scratch database by default"
RESTORE_INVOCATION="$(grep -F 'mongorestore' "${FAKE_DOCKER_LOG}" | tail -n 1)"
assert_contains "${RESTORE_INVOCATION}" "goat-it-restore.*" "targets goat-it-restore"
assert_contains "${RESTORE_INVOCATION}" "-e MONGODB_ROOT_USERNAME" "passes the root username through the restore process environment"
assert_contains "${RESTORE_INVOCATION}" "-e MONGODB_ROOT_PASSWORD" "passes the root password through the restore process environment"
assert_contains "${RESTORE_INVOCATION}" "--config" "keeps the restore password in a temporary config file"
assert_not_contains "$(cat "${FAKE_DOCKER_LOG}")" "${DUMMY_FILLER}" "never puts the restore password in the Docker command line"
run "${RESTORE}" production "${FILE}" admin
assert_nonzero "${STATUS}" "refuses a MongoDB system database"
assert_contains "${OUT}" "system database" "explains the system database refusal"
run "${RESTORE}" preproduction "${FILE}" goat-it-restore
assert_nonzero "${STATUS}" "refuses a cross-environment restore"
assert_contains "${OUT}" "from production" "names the archive environment"
GOAT_IT_ALLOW_RESTORE_ENV_MISMATCH=1 run "${RESTORE}" preproduction "${FILE}" goat-it-restore
assert_status 0 "${STATUS}" "allows a verified cross-environment restore with the override"
cp "${FILE}" "${SANDBOX}/no-sidecar.archive.gz"
chmod 600 "${SANDBOX}/no-sidecar.archive.gz"
run "${RESTORE}" production "${SANDBOX}/no-sidecar.archive.gz"
assert_status 0 "${STATUS}" "restores an old archive without a sidecar"
assert_contains "${OUT}" "no sidecar" "warns about the missing sidecar"
cp "${FILE}" "${SANDBOX}/bad-sha.archive.gz"
chmod 600 "${SANDBOX}/bad-sha.archive.gz"
jq '.sha256 = "deadbeef"' "${FILE}.json" > "${SANDBOX}/bad-sha.archive.gz.json"
chmod 600 "${SANDBOX}/bad-sha.archive.gz.json"
run "${RESTORE}" production "${SANDBOX}/bad-sha.archive.gz"
assert_nonzero "${STATUS}" "refuses a sidecar sha256 mismatch"
assert_contains "${OUT}" "sha256" "names the sha256 mismatch"
cp "${FILE}" "${SANDBOX}/public.archive.gz"
chmod 644 "${SANDBOX}/public.archive.gz"
run "${RESTORE}" production "${SANDBOX}/public.archive.gz"
assert_status 0 "${STATUS}" "restores a public archive with a warning"
assert_contains "${OUT}" "not 600" "warns about the archive mode"
printf 'not gzip' > "${SANDBOX}/bad.archive.gz"
run "${RESTORE}" production "${SANDBOX}/bad.archive.gz"
assert_nonzero "${STATUS}" "refuses a corrupt archive"

echo "- the alert wrapper refuses its placeholder address"
run "${REPO}/host/backup/backup-alert.sh" production
assert_nonzero "${STATUS}" "refuses to run with CHANGE_ME"
assert_contains "${OUT}" "ALERT_EMAIL" "names the placeholder variable"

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
