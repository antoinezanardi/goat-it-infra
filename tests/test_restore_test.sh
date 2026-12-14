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
assert_contains "$(cat "${FAKE_DOCKER_LOG}")" "--setParameter indexBuildMinAvailableDiskSpaceMB=0" "disables the index-build free-space floor on the tmpfs"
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

echo "- a newer restored migration warns"
make_backup
FAKE_RESTORE_METADATA='{"collections":{"questions":3,"migration_changelog":1},"migration":{"fileName":"20260102000000-other.ts","appliedAt":{"$date":"2026-01-02T00:00:00.000Z"},"migrationBlock":2}}' run "${SCRIPT}" preproduction
assert_status 0 "${STATUS}" "keeps the run green when the archive has a newer migration"
assert_status "1" "$(jq -r '.warnings' "${STATE_FILE}")" "records the migration-drift warning"
assert_status "20260102000000-other.ts" "$(jq -r '.migration.fileName' "${STATE_FILE}")" "records the archive migration"
assert_contains "${OUT}" "newer than the sidecar" "reports the newer migration"

echo "- a first migration in an archive whose sidecar recorded none fails"
make_backup
jq '.migration = null' "${SIDECAR}" > "${SANDBOX}/null-migration.json"
mv "${SANDBOX}/null-migration.json" "${SIDECAR}"
chmod 600 "${SIDECAR}"
FAKE_RESTORE_METADATA='{"collections":{"questions":3,"migration_changelog":1},"migration":{"fileName":"20260101000000-init.ts","appliedAt":{"$date":"2026-01-01T00:00:00.000Z"},"migrationBlock":1}}' run "${SCRIPT}" preproduction
assert_nonzero "${STATUS}" "fails when the sidecar has no migration and the archive has one"
assert_contains "${OUT}" "sidecar has no migration" "explains the null sidecar migration"
assert_status "failed" "$(jq -r '.status' "${STATE_FILE}")" "records the null sidecar migration"

echo "- an older restored migration fails"
make_backup
FAKE_RESTORE_METADATA='{"collections":{"questions":3,"migration_changelog":1},"migration":{"fileName":"20251231000000-old.ts","appliedAt":{"$date":"2025-12-31T00:00:00.000Z"},"migrationBlock":1}}' run "${SCRIPT}" preproduction
assert_nonzero "${STATUS}" "fails when the restored migration is older"
assert_contains "${OUT}" "older than the sidecar" "explains the older migration"
assert_status "failed" "$(jq -r '.status' "${STATE_FILE}")" "records the older migration"

echo "- an older appliedAt with a matching identity fails"
make_backup
FAKE_RESTORE_METADATA='{"collections":{"questions":3,"migration_changelog":1},"migration":{"fileName":"20260101000000-init.ts","appliedAt":{"$date":"2025-12-31T00:00:00.000Z"},"migrationBlock":1}}' run "${SCRIPT}" preproduction
assert_nonzero "${STATUS}" "fails when the identity matches but the appliedAt is older"
assert_contains "${OUT}" "older than the sidecar" "explains the older appliedAt"
assert_status "failed" "$(jq -r '.status' "${STATE_FILE}")" "records the older appliedAt"

echo "- a same-time migration block mismatch fails"
make_backup
FAKE_RESTORE_METADATA='{"collections":{"questions":3,"migration_changelog":1},"migration":{"fileName":"20260101000000-init.ts","appliedAt":{"$date":"2026-01-01T00:00:00.000Z"},"migrationBlock":2}}' run "${SCRIPT}" preproduction
assert_nonzero "${STATUS}" "fails when only the migration block differs"
assert_contains "${OUT}" "migration block differs" "explains the migration-block mismatch"

echo "- an unreadable appliedAt fails closed"
make_backup
FAKE_RESTORE_METADATA='{"collections":{"questions":3,"migration_changelog":1},"migration":{"fileName":"20260102000000-other.ts","migrationBlock":2}}' run "${SCRIPT}" preproduction
assert_nonzero "${STATUS}" "fails when the appliedAt cannot be compared"
assert_status "failed" "$(jq -r '.status' "${STATE_FILE}")" "records the unreadable appliedAt"
assert_status "The restored migration timestamp is unreadable" "$(jq -r '.error' "${STATE_FILE}")" "keeps the specific unreadable-timestamp reason"

echo "- a metadata failure names its reason"
make_backup
FAKE_RESTORE_MONGO_MODE=fail run "${SCRIPT}" preproduction
assert_nonzero "${STATUS}" "fails when the restored metadata cannot be read"
assert_status "failed" "$(jq -r '.status' "${STATE_FILE}")" "records the metadata failure"
assert_status "Cannot read the restored collection metadata" "$(jq -r '.error' "${STATE_FILE}")" "records the specific metadata reason"

echo "- invalid restored metadata names its reason"
make_backup
FAKE_RESTORE_METADATA='{"unexpected":true}' run "${SCRIPT}" preproduction
assert_nonzero "${STATUS}" "fails on invalid restored metadata"
assert_contains "$(jq -r '.error' "${STATE_FILE}")" "Invalid restored collection metadata" "records the invalid-metadata reason"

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

echo "- a plain mongorestore summary is still parsed"
make_backup
FAKE_RESTORE_SUMMARY_PREFIX="" run "${SCRIPT}" preproduction
assert_status 0 "${STATUS}" "accepts an unprefixed mongorestore summary"
assert_status "3" "$(jq -r '.documents' "${STATE_FILE}")" "records the document count from a plain summary"

echo "- a container that survives cleanup fails the run"
make_backup
FAKE_DOCKER_RM_FAIL=1 FAKE_DOCKER_PS_NAMES=goat-it-restore-test-preproduction run "${SCRIPT}" preproduction
assert_nonzero "${STATUS}" "fails when the throwaway container survives cleanup"
assert_contains "${OUT}" "survived cleanup" "explains the cleanup failure"
assert_status "failed" "$(jq -r '.status' "${STATE_FILE}")" "records the cleanup failure"
assert_contains "$(jq -r '.error' "${STATE_FILE}")" "survived cleanup" "records the cleanup reason"

echo "- an unreadable Docker during cleanup fails the run"
make_backup
FAKE_DOCKER_PS_FAIL=1 run "${SCRIPT}" preproduction
assert_nonzero "${STATUS}" "fails when the container removal cannot be verified"
assert_contains "${OUT}" "cannot confirm" "explains the unverified cleanup"
assert_status "failed" "$(jq -r '.status' "${STATE_FILE}")" "records the unverified cleanup"
assert_contains "$(jq -r '.error' "${STATE_FILE}")" "cannot confirm" "records the unverified-cleanup reason"

echo "- a lock timeout leaves the active run alone"
make_backup
run "${SCRIPT}" preproduction
assert_status 0 "${STATUS}" "records a first successful run"
: > "${FAKE_DOCKER_LOG}"
( exec 9> "${GOAT_IT_STATE_DIR}/restore-test-preproduction.lock"; flock 9; sleep 5 ) &
HOLDER=$!
sleep 0.5
GOAT_IT_DEPLOY_LOCK_TIMEOUT=1 run "${SCRIPT}" preproduction
assert_nonzero "${STATUS}" "times out while another restore test holds the lock"
assert_contains "${OUT}" "Timed out after 1s" "explains the lock timeout"
assert_status "ok" "$(jq -r '.status' "${STATE_FILE}")" "keeps the active run result"
assert_not_contains "$(cat "${FAKE_DOCKER_LOG}")" "docker rm -f goat-it-restore-test-preproduction" "does not remove the active run container"
kill "${HOLDER}" 2> /dev/null || true
wait "${HOLDER}" 2> /dev/null || true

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
assert_status "20260101000000-init.ts" "$(jq -r '.migration.fileName' "${STATE_FILE}")" "records the archive migration for an older sidecar"

echo "- invalid arguments"
run "${SCRIPT}"
assert_status 2 "${STATUS}" "requires an environment"
run "${SCRIPT}" staging
assert_status 2 "${STATUS}" "rejects an unknown environment"
run "${SCRIPT}" preproduction --archive
assert_status 2 "${STATUS}" "requires a path after --archive"

finish_tests
