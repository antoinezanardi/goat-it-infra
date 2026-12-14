#!/usr/bin/env bash
# shellcheck disable=SC2016  # $date is literal Extended JSON, not shell expansion
# shellcheck source=lib.sh
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

new_sandbox
SCRIPT="${REPO}/scripts/restore-test.sh"
ARCHIVE_DIR="${GOAT_IT_BACKUP_DIR}/preproduction"
ARCHIVE="${ARCHIVE_DIR}/goat-it-20260101T000000Z.archive.gz"
SIDECAR="${ARCHIVE}.json"
STATE_FILE="${GOAT_IT_STATE_DIR}/restore-test-preproduction.json"
MIGRATION='{"fileName":"20260101000000-init.ts","appliedAt":{"$date":"2026-01-01T00:00:00.000Z"},"migrationBlock":1}'

make_backup() {
  local size sha created_at
  rm -rf "${GOAT_IT_BACKUP_DIR}"
  mkdir -p "${ARCHIVE_DIR}"
  chmod 700 "${GOAT_IT_BACKUP_DIR}" "${ARCHIVE_DIR}"
  printf 'archive-bytes' | gzip -c > "${ARCHIVE}"
  chmod 600 "${ARCHIVE}"
  size="$(stat -c '%s' "${ARCHIVE}")"
  sha="$(sha256sum "${ARCHIVE}" | awk '{print $1}')"
  created_at="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  jq -n \
    --arg environment preproduction \
    --arg database goat-it \
    --argjson size "${size}" \
    --arg sha256 "${sha}" \
    --arg created_at "${created_at}" \
    --argjson collection_counts '{"questions":3,"migration_changelog":1}' \
    --argjson migration "${MIGRATION}" \
    '{environment: $environment, database: $database, size: $size, sha256: $sha256, created_at: $created_at, collection_counts: $collection_counts, migration: $migration}' \
    > "${SIDECAR}"
  chmod 600 "${SIDECAR}"
}

echo "- happy path"
make_backup
run "${SCRIPT}" preproduction
assert_status 0 "${STATUS}" "restores and verifies the newest archive"
assert_file "${STATE_FILE}" "writes the state file"
assert_status 600 "$(stat -c '%a' "${STATE_FILE}")" "state file is private (600)"
assert_status "ok" "$(jq -r '.status' "${STATE_FILE}")" "records an ok status"
assert_status "preproduction" "$(jq -r '.environment' "${STATE_FILE}")" "records the environment"
assert_status "3" "$(jq -r '.documents' "${STATE_FILE}")" "records the restored document count"
assert_status "2" "$(jq -r '.collections' "${STATE_FILE}")" "records the restored collection count"
assert_status "20260101000000-init.ts" "$(jq -r '.migration.fileName' "${STATE_FILE}")" "records the migration file"
assert_status "0" "$(jq -r '.warnings' "${STATE_FILE}")" "records no warnings"
assert_contains "$(cat "${FAKE_DOCKER_LOG}")" "--network none" "starts the container without a network"
assert_contains "$(cat "${FAKE_DOCKER_LOG}")" "--cap-drop ALL" "drops every capability"
assert_contains "$(cat "${FAKE_DOCKER_LOG}")" "--user 999:999" "runs as the MongoDB user"
assert_contains "$(cat "${FAKE_DOCKER_LOG}")" "--pull=never" "never pulls an image"
assert_contains "$(cat "${FAKE_DOCKER_LOG}")" "--tmpfs /data/db" "uses a tmpfs data directory"
assert_contains "$(cat "${FAKE_DOCKER_LOG}")" "--nsFrom=goat-it.*" "remaps the source namespace"
assert_contains "$(cat "${FAKE_DOCKER_LOG}")" "docker rm -f goat-it-restore-test-preproduction" "removes the throwaway container"
assert_not_contains "$(cat "${FAKE_DOCKER_LOG}")" "exec goat-it-mongodb-preproduction" "never execs the live MongoDB container"
assert_not_contains "$(cat "${FAKE_DOCKER_LOG}")" "exec -t goat-it-mongodb-preproduction" "never opens a live MongoDB session"

echo "- collection count drift warns"
make_backup
FAKE_RESTORE_METADATA='{"collections":{"questions":4,"migration_changelog":1},"migration":{"fileName":"20260101000000-init.ts","appliedAt":{"$date":"2026-01-01T00:00:00.000Z"},"migrationBlock":1}}' run "${SCRIPT}" preproduction
assert_status 0 "${STATUS}" "keeps the run green on count drift"
assert_status "1" "$(jq -r '.warnings' "${STATE_FILE}")" "records the count-drift warning"
assert_contains "${OUT}" "differ from the sidecar" "reports the count drift"

echo "- a missing collection fails"
make_backup
FAKE_RESTORE_METADATA='{"collections":{"questions":3},"migration":{"fileName":"20260101000000-init.ts","appliedAt":{"$date":"2026-01-01T00:00:00.000Z"},"migrationBlock":1}}' run "${SCRIPT}" preproduction
assert_nonzero "${STATUS}" "fails when an expected collection is missing"
assert_contains "${OUT}" "missing" "names the missing collection"
assert_status "failed" "$(jq -r '.status' "${STATE_FILE}")" "records the failure"

echo "- a migration mismatch fails"
make_backup
FAKE_RESTORE_METADATA='{"collections":{"questions":3,"migration_changelog":1},"migration":{"fileName":"20260102000000-other.ts","appliedAt":{"$date":"2026-01-02T00:00:00.000Z"},"migrationBlock":2}}' run "${SCRIPT}" preproduction
assert_nonzero "${STATUS}" "fails when the restored migration differs"
assert_contains "${OUT}" "migration file differs" "explains the migration mismatch"

echo "- mongorestore failure fails and cleans up"
make_backup
FAKE_MONGORESTORE_MODE=fail run "${SCRIPT}" preproduction
assert_nonzero "${STATUS}" "fails when mongorestore fails"
assert_contains "${OUT}" "mongorestore failed" "explains the restore failure"
assert_status "failed" "$(jq -r '.status' "${STATE_FILE}")" "records the restore failure"
assert_contains "$(cat "${FAKE_DOCKER_LOG}")" "docker rm -f goat-it-restore-test-preproduction" "removes the container after a failure"

echo "- a partial restore fails"
make_backup
FAKE_RESTORE_FAILED_DOCUMENTS=1 run "${SCRIPT}" preproduction
assert_nonzero "${STATUS}" "fails a restore with failed documents"
assert_contains "${OUT}" "reported failed documents" "explains the partial restore"
assert_status "failed" "$(jq -r '.status' "${STATE_FILE}")" "records the partial restore"

echo "- a missing sidecar fails"
make_backup
rm -f "${SIDECAR}"
run "${SCRIPT}" preproduction
assert_nonzero "${STATUS}" "refuses an archive without a sidecar"
assert_contains "${OUT}" "sidecar is missing" "names the sidecar"

echo "- a sidecar sha256 mismatch fails"
make_backup
bad_sha="$(printf 'd%.0s' {1..64})"
jq --arg sha "${bad_sha}" '.sha256 = $sha' "${SIDECAR}" > "${SANDBOX}/bad-sidecar.json"
mv "${SANDBOX}/bad-sidecar.json" "${SIDECAR}"
chmod 600 "${SIDECAR}"
run "${SCRIPT}" preproduction
assert_nonzero "${STATUS}" "refuses a sidecar sha256 mismatch"
assert_contains "${OUT}" "sha256" "names the sha256 mismatch"

echo "- no archive fails"
rm -rf "${GOAT_IT_BACKUP_DIR}"
mkdir -p "${ARCHIVE_DIR}"
chmod 700 "${GOAT_IT_BACKUP_DIR}" "${ARCHIVE_DIR}"
run "${SCRIPT}" preproduction
assert_nonzero "${STATUS}" "fails without an archive"
assert_contains "${OUT}" "No backup archive" "explains the missing archive"
assert_status "failed" "$(jq -r '.status' "${STATE_FILE}")" "records the missing archive"

echo "- a stale archive fails the automated run"
make_backup
touch -d '80 hours ago' "${ARCHIVE}"
run "${SCRIPT}" preproduction
assert_nonzero "${STATUS}" "refuses an archive older than the maximum"
assert_contains "${OUT}" "old (maximum" "names the archive age"

echo "- an explicit archive skips the age limit"
make_backup
touch -d '80 hours ago' "${ARCHIVE}"
run "${SCRIPT}" preproduction --archive "${ARCHIVE}"
assert_status 0 "${STATUS}" "restores an explicit archive regardless of age"
assert_status "ok" "$(jq -r '.status' "${STATE_FILE}")" "records the explicit restore"

echo "- an older sidecar is reported but unchecked"
make_backup
jq 'del(.collection_counts, .migration)' "${SIDECAR}" > "${SANDBOX}/old-sidecar.json"
mv "${SANDBOX}/old-sidecar.json" "${SIDECAR}"
chmod 600 "${SIDECAR}"
run "${SCRIPT}" preproduction
assert_status 0 "${STATUS}" "accepts a sidecar without the new metadata"
assert_status "2" "$(jq -r '.warnings' "${STATE_FILE}")" "records both unchecked warnings"
assert_contains "${OUT}" "older backup" "reports the missing metadata"

echo "- invalid arguments"
run "${SCRIPT}"
assert_status 2 "${STATUS}" "requires an environment"
run "${SCRIPT}" staging
assert_status 2 "${STATUS}" "rejects an unknown environment"
run "${SCRIPT}" preproduction --archive
assert_status 2 "${STATUS}" "requires a path after --archive"

finish_tests
