#!/usr/bin/env bash
set -euo pipefail

# shellcheck source=lib/common.sh
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/lib/common.sh"

# Restores the newest local archive (or an explicit --archive) into a throwaway MongoDB container
# with no network, verifies it against the sidecar and records the result for the nightly audit.
# The manual off-site drill decrypts an off-site copy on a trusted machine and passes it here with
# --archive; the container never gets a network, a published port or a persistent volume.

RESTORE_DATABASE="goat-it-restore-test"
readonly RESTORE_DATABASE
MAX_ARCHIVE_AGE_HOURS="${GOAT_IT_RESTORE_TEST_MAX_ARCHIVE_AGE_HOURS:-72}"
[[ "${MAX_ARCHIVE_AGE_HOURS}" =~ ^[1-9][0-9]*$ ]] || usage_error "GOAT_IT_RESTORE_TEST_MAX_ARCHIVE_AGE_HOURS must be a positive integer"
readonly MAX_ARCHIVE_AGE_HOURS
TMPFS_MB="${GOAT_IT_RESTORE_TEST_TMPFS_MB:-256}"
[[ "${TMPFS_MB}" =~ ^[1-9][0-9]*$ ]] || usage_error "GOAT_IT_RESTORE_TEST_TMPFS_MB must be a positive integer"
(( TMPFS_MB <= 320 )) || usage_error "GOAT_IT_RESTORE_TEST_TMPFS_MB must be at most 320 (--memory 768m and the 256 MiB cache leave no headroom)"
readonly TMPFS_MB
CONTAINER_NAME="goat-it-restore-test-${ENVIRONMENT:-unknown}"

usage() {
  echo "Usage: $0 <production|preproduction> [--archive <path>]" >&2
  echo "  --archive  restore this archive instead of the newest local backup" >&2
}

ENVIRONMENT_ARG=""
ARCHIVE_ARG=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --archive)
      [[ $# -ge 2 ]] || { usage; exit 2; }
      ARCHIVE_ARG="$2"
      shift 2
      ;;
    -*)
      usage
      exit 2
      ;;
    *)
      [[ -z "${ENVIRONMENT_ARG}" ]] || { usage; exit 2; }
      ENVIRONMENT_ARG="$1"
      shift
      ;;
  esac
done
if [[ -z "${ENVIRONMENT_ARG}" ]]; then
  usage
  exit 2
fi
load_environment "${ENVIRONMENT_ARG}" || { usage; exit 2; }
CONTAINER_NAME="goat-it-restore-test-${ENVIRONMENT}"

readonly BACKUP_ROOT="${GOAT_IT_BACKUP_DIR:-${DEFAULT_BACKUP_DIR}}"
readonly ARCHIVE_DIR="${BACKUP_ROOT}/${ENVIRONMENT}"
readonly STATE_FILE="${STATE_DIR}/restore-test-${ENVIRONMENT}.json"
STARTED_AT="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
START_EPOCH="$(date -u +%s)"
readonly STARTED_AT START_EPOCH

ARCHIVE=""
ARCHIVE_CREATED_AT=""
ARCHIVE_AGE_SECONDS=0
ARCHIVE_SHA256=""
SIDECAR=""
CONTAINER_ID=""
RUN_STATUS="running"
FAILURE_REASON=""
WARNINGS=0
DOCUMENTS=0
COLLECTIONS=0
MIGRATION_JSON="null"

command -v docker > /dev/null 2>&1 || die "docker is required for the restore test"
command -v jq > /dev/null 2>&1 || die "jq is required for the restore test"
command -v sha256sum > /dev/null 2>&1 || die "sha256sum is required for the restore test"

write_state() { # status error documents collections migration warnings
  local status="$1" error="${2:-}" documents="${3:-0}" collections="${4:-0}" migration="${5:-null}" warnings="${6:-0}" tmp finished_at elapsed
  finished_at="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  elapsed=$(( $(date -u +%s) - START_EPOCH ))
  # Callers use `if ! write_state`, which disables errexit inside this function, so every step is
  # checked explicitly: nothing may be published unless the whole file was written and restricted.
  tmp="$(mktemp "${STATE_DIR}/.restore-test.XXXXXX")" || return 1
  if ! jq -n \
    --arg environment "${ENVIRONMENT}" \
    --arg status "${status}" \
    --arg started_at "${STARTED_AT}" \
    --arg finished_at "${finished_at}" \
    --argjson elapsed_seconds "${elapsed}" \
    --arg archive "$(basename -- "${ARCHIVE:-none}")" \
    --arg archive_created_at "${ARCHIVE_CREATED_AT}" \
    --argjson archive_age_seconds "${ARCHIVE_AGE_SECONDS}" \
    --arg sha256 "${ARCHIVE_SHA256}" \
    --argjson documents "${documents}" \
    --argjson collections "${collections}" \
    --argjson migration "${migration}" \
    --argjson warnings "${warnings}" \
    --arg error "${error}" \
    '{environment: $environment, status: $status, started_at: $started_at, finished_at: $finished_at, elapsed_seconds: $elapsed_seconds, archive: $archive, archive_created_at: $archive_created_at, archive_age_seconds: $archive_age_seconds, sha256: $sha256, documents: $documents, collections: $collections, migration: $migration, warnings: $warnings, error: (if $error == "" then null else $error end)}' \
    > "${tmp}"; then
    rm -f "${tmp}"
    return 1
  fi
  if ! chmod 600 "${tmp}"; then
    rm -f "${tmp}"
    return 1
  fi
  if ! mv "${tmp}" "${STATE_FILE}"; then
    rm -f "${tmp}"
    return 1
  fi
}

# docker inspect cannot tell a transient failure from an absent container, and Docker's CLI
# reference documents no exit status for `docker rm`, so presence is confirmed with docker ps.
# An unreadable Docker is neither presence nor absence: cleanup reports it as unverified instead of
# claiming the container survived.
container_state() { # 0 when present, 1 when absent, 2 when Docker cannot be queried
  local containers
  if ! containers="$(docker ps -a --format '{{.Names}}' 2> /dev/null)"; then
    return 2
  fi
  if grep -Fxq "${CONTAINER_NAME}" <<< "${containers}"; then
    return 0
  fi
  return 1
}

cleanup() { # removes the throwaway container; 1 when it survives, 2 when removal cannot be verified
  local state=0
  docker rm -f "${CONTAINER_NAME}" > /dev/null 2>&1 || true
  container_state || state=$?
  case "${state}" in
    0) return 1 ;;
    2) return 2 ;;
    *) return 0 ;;
  esac
}

finish() {
  local status=$?
  local cleanup_status=0 reason
  if [[ "${RUN_STATUS}" == "running" ]]; then
    RUN_STATUS="failed"
    if ! write_state "failed" "${FAILURE_REASON:-unexpected failure}" "${DOCUMENTS}" "${COLLECTIONS}" "${MIGRATION_JSON}" "${WARNINGS}"; then
      echo "Error: cannot write the restore-test state file ${STATE_FILE}" >&2
    fi
  fi
  cleanup || cleanup_status=$?
  if (( cleanup_status != 0 )); then
    if (( cleanup_status == 2 )); then
      reason="cannot confirm that the throwaway container ${CONTAINER_NAME} was removed"
      echo "Error: ${reason}; check it with: docker ps -a --filter name=${CONTAINER_NAME}" >&2
    else
      reason="the throwaway container ${CONTAINER_NAME} survived cleanup"
      echo "Error: ${reason}; remove it with: docker rm -f ${CONTAINER_NAME}" >&2
    fi
    if [[ "${RUN_STATUS}" != "failed" ]]; then
      RUN_STATUS="failed"
      if ! write_state "failed" "${reason}" "${DOCUMENTS}" "${COLLECTIONS}" "${MIGRATION_JSON}" "${WARNINGS}"; then
        echo "Error: cannot write the restore-test state file ${STATE_FILE}" >&2
      fi
    fi
    if [[ "${status}" -eq 0 ]]; then
      status=1
    fi
  fi
  exit "${status}"
}

fail_run() {
  FAILURE_REASON="$1"
  echo "Error: $1" >&2
  exit 1
}

warn_run() {
  WARNINGS=$((WARNINGS + 1))
  echo "Warning: $1" >&2
}

select_archive() {
  local newest age_hours
  if [[ -n "${ARCHIVE_ARG}" ]]; then
    ARCHIVE="${ARCHIVE_ARG}"
    [[ -f "${ARCHIVE}" && -r "${ARCHIVE}" ]] || fail_run "Archive is missing or unreadable: ${ARCHIVE}"
  else
    newest="$(find "${ARCHIVE_DIR}" -maxdepth 1 -type f -name 'goat-it-*.archive.gz' -printf '%T@ %p\n' 2> /dev/null | sort -rn | head -n 1 | cut -d' ' -f2- || true)"
    [[ -n "${newest}" ]] || fail_run "No backup archive found in ${ARCHIVE_DIR}"
    ARCHIVE="${newest}"
  fi
  ARCHIVE_AGE_SECONDS=$(( $(date -u +%s) - $(stat -c '%Y' "${ARCHIVE}") ))
  age_hours=$(( ARCHIVE_AGE_SECONDS / 3600 ))
  if [[ -z "${ARCHIVE_ARG}" ]] && (( age_hours > MAX_ARCHIVE_AGE_HOURS )); then
    fail_run "The newest archive is ${age_hours}h old (maximum ${MAX_ARCHIVE_AGE_HOURS}h): ${ARCHIVE}"
  fi
}

verify_archive() {
  local sidecar_environment sidecar_database sidecar_size sidecar_sha256 actual_size actual_sha256 archive_mode
  SIDECAR="${ARCHIVE}.json"
  [[ -f "${SIDECAR}" && -r "${SIDECAR}" ]] || fail_run "The backup sidecar is missing: ${SIDECAR}"
  archive_mode="$(file_mode "${ARCHIVE}")"
  [[ "${archive_mode}" == "600" || "${archive_mode}" == "400" ]] \
    || warn_run "Archive mode is ${archive_mode}, not 600; restore from a private copy"
  if ! jq -e '
    (.environment | type == "string") and
    (.database | type == "string") and
    (.size | type == "number") and
    (.sha256 | type == "string") and
    ((.sha256 | length) == 64)
  ' "${SIDECAR}" > /dev/null 2>&1; then
    fail_run "Invalid backup sidecar: ${SIDECAR}"
  fi
  sidecar_environment="$(jq -r '.environment' "${SIDECAR}")"
  sidecar_database="$(jq -r '.database' "${SIDECAR}")"
  sidecar_size="$(jq -r '.size' "${SIDECAR}")"
  sidecar_sha256="$(jq -r '.sha256' "${SIDECAR}")"
  [[ "${sidecar_environment}" == "${ENVIRONMENT}" ]] \
    || fail_run "Archive is from ${sidecar_environment}, not ${ENVIRONMENT}: ${ARCHIVE}"
  [[ "${sidecar_database}" == "goat-it" ]] \
    || fail_run "Sidecar names database '${sidecar_database}', not 'goat-it'."
  actual_size="$(stat -c '%s' "${ARCHIVE}")"
  [[ "${actual_size}" == "${sidecar_size}" ]] || fail_run "Archive size does not match its sidecar: ${ARCHIVE}"
  actual_sha256="$(sha256sum "${ARCHIVE}" | awk '{ print $1 }')"
  [[ "${actual_sha256}" == "${sidecar_sha256}" ]] || fail_run "Archive sha256 does not match its sidecar: ${ARCHIVE}"
  gzip -t "${ARCHIVE}" || fail_run "Archive failed the gzip integrity test: ${ARCHIVE}"
  ARCHIVE_SHA256="${sidecar_sha256}"
  ARCHIVE_CREATED_AT="$(jq -r '.created_at // empty' "${SIDECAR}")"
  if [[ -z "${ARCHIVE_CREATED_AT}" ]]; then
    ARCHIVE_CREATED_AT="$(date -u -d "@$(stat -c '%Y' "${ARCHIVE}")" +%Y-%m-%dT%H:%M:%SZ)"
  fi
}

start_mongo() {
  local image
  image="$(docker inspect --format '{{.Config.Image}}' "${MONGO_CONTAINER}" 2> /dev/null)" \
    || fail_run "Cannot inspect the running MongoDB container ${MONGO_CONTAINER}"
  [[ -n "${image}" ]] || fail_run "Cannot resolve the MongoDB image from ${MONGO_CONTAINER}"
  docker rm -f "${CONTAINER_NAME}" > /dev/null 2>&1 || true
  # The sized tmpfs cannot offer the 500 MB of free space mongod requires before an index build, so
  # the documented 0 disables that floor for this throwaway copy. A real lack of space still fails.
  CONTAINER_ID="$(docker run -d --rm --name "${CONTAINER_NAME}" --network none --pull=never \
    --user 999:999 --cap-drop ALL --security-opt no-new-privileges --read-only \
    --memory 768m --pids-limit 256 --stop-timeout 30 \
    --tmpfs "/data/db:rw,noexec,nosuid,nodev,size=${TMPFS_MB}m,uid=999,gid=999,mode=0700" \
    --tmpfs "/data/configdb:rw,noexec,nosuid,nodev,size=64m,uid=999,gid=999,mode=0700" \
    --tmpfs "/tmp:rw,noexec,nosuid,nodev,size=64m,mode=1777" \
    "${image}" mongod --dbpath /data/db --bind_ip 127.0.0.1 --port 27017 \
    --wiredTigerCacheSizeGB 0.256 --setParameter diagnosticDataCollectionEnabled=false \
    --setParameter indexBuildMinAvailableDiskSpaceMB=0)" \
    || fail_run "Cannot start the throwaway MongoDB container"
  [[ -n "${CONTAINER_ID}" ]] || fail_run "Docker did not return a throwaway container ID"
  local attempt
  for ((attempt = 1; attempt <= 30; attempt++)); do
    if docker exec "${CONTAINER_ID}" mongosh --quiet --eval 'quit(0)' > /dev/null 2>&1; then
      return 0
    fi
    sleep 1
  done
  fail_run "The throwaway MongoDB container did not become ready"
}

restore_archive() {
  local failure_output
  if ! failure_output="$(docker exec -i "${CONTAINER_ID}" mongorestore \
    --archive --gzip --drop --stopOnError \
    --nsFrom="goat-it.*" --nsTo="${RESTORE_DATABASE}.*" < "${ARCHIVE}" 2>&1)"; then
    echo "${failure_output}" >&2
    fail_run "mongorestore failed for ${ARCHIVE}"
  fi
  printf '%s\n' "${failure_output}" > "${STATE_DIR}/restore-test-${ENVIRONMENT}.mongorestore.log"
  # mongorestore prefixes the summary with a local timestamp, for example
  # `2026-01-23T11:26:31.867-0500 1 document(s) restored successfully. 0 document(s) failed to restore.`
  DOCUMENTS="$(printf '%s\n' "${failure_output}" | sed -n -E 's/^([0-9T:.+-]+[[:space:]]+)?[[:space:]]*([0-9]+) document\(s\) restored successfully.*/\2/p' | tail -n 1)"
  [[ -n "${DOCUMENTS}" ]] || fail_run "Could not read the mongorestore document count"
  if grep -Eq '[1-9][0-9]* document\(s\) failed to restore' <<< "${failure_output}"; then
    fail_run "mongorestore reported failed documents for ${ARCHIVE}"
  fi
}

restored_metadata() { # prints the restored metadata JSON, or an error message and a failure
  local script output
  script="$(cat <<JS
try {
  const database = db.getSiblingDB("${RESTORE_DATABASE}");
  const collections = {};
  for (const name of database.getCollectionNames().sort()) {
    if (name.startsWith("system.")) {
      continue;
    }
    collections[name] = database.getCollection(name).countDocuments({}, { hint: "_id_", maxTimeMS: 10000 });
  }
  const migration = database.getCollection("migration_changelog")
    .find({}, { fileName: 1, appliedAt: 1, migrationBlock: 1 })
    .sort({ appliedAt: -1, _id: -1 })
    .limit(1)
    .next();
  print(EJSON.stringify({ collections: collections, migration: migration }));
} catch (error) {
  print(EJSON.stringify({ error: String(error) }));
  exit(1);
}
JS
)"
  if ! output="$(docker exec "${CONTAINER_ID}" mongosh --quiet --eval "${script}" 2>&1)"; then
    echo "${output}" >&2
    printf 'Cannot read the restored collection metadata'
    return 1
  fi
  output="$(printf '%s\n' "${output}" | tail -n 1)"
  if ! jq -e 'has("collections") and has("migration")' <<< "${output}" > /dev/null 2>&1; then
    printf 'Invalid restored collection metadata: %s' "${output}"
    return 1
  fi
  printf '%s' "${output}"
}

# Reads a migration's `appliedAt` as epoch milliseconds. The sidecar stores Extended JSON dates as
# `{"$date":"..."}` (relaxed) or `{"$date":{"$numberLong":"..."}}` (canonical); a lexicographic
# string compare would be wrong when a fraction is present on one side only, so the instant is
# parsed. Anything unreadable prints nothing and the caller fails closed.
migration_millis() { # migration JSON
  jq -r '
    (.appliedAt // empty)
    | if type == "object" then (."$date" // empty) else empty end
    | if type == "string" then
        try (
          capture("^(?<base>[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2})(\\.(?<fraction>[0-9]+))?Z$")
          | (((.fraction // "0") + "00" | .[0:3] | tonumber)) as $millis
          | (((.base + "Z") | fromdateiso8601) * 1000 + $millis)
        ) catch empty
      elif type == "object" then
        (."$numberLong" // empty)
        | if type == "string" then (tonumber? // empty) else empty end
      else empty end
  ' <<< "$1" 2> /dev/null
}

verify_restored() {
  local restored_json missing drift expected_migration restored_migration
  local expected_file restored_file expected_block restored_block expected_applied_at restored_applied_at
  local expected_millis restored_millis newer_migration
  # The caller reports the failure: fail_run inside command substitution would only set
  # FAILURE_REASON in the subshell, and the state file would lose the specific reason.
  if ! restored_json="$(restored_metadata)"; then
    fail_run "${restored_json:-Cannot read the restored collection metadata}"
  fi
  COLLECTIONS="$(jq -r '.collections | length' <<< "${restored_json}")"

  if [[ "$(jq -r 'has("collection_counts")' "${SIDECAR}")" == "true" ]]; then
    missing="$(jq -r --argjson restored "${restored_json}" \
      '.collection_counts | keys - ($restored.collections | keys) | join(", ")' "${SIDECAR}")"
    [[ -z "${missing}" ]] || fail_run "Restored collections are missing: ${missing}"
    drift="$(jq -r --argjson restored "${restored_json}" '
      .collection_counts | to_entries[] |
      select(($restored.collections[.key] // -1) != .value) |
      "\(.key): \(.value) expected, \($restored.collections[.key] // "missing") restored"
    ' "${SIDECAR}")"
    if [[ -n "${drift}" ]]; then
      warn_run "Collection document counts differ from the sidecar (concurrent writes): ${drift//$'\n'/; }"
    fi
  else
    warn_run "The sidecar has no collection counts (older backup); counts are reported but unchecked"
  fi

  # The state records the migration found in the archive, including for an older sidecar without the
  # field, so the nightly audit reports what was actually restored.
  restored_migration="$(jq -c '.migration' <<< "${restored_json}")"
  MIGRATION_JSON="${restored_migration}"

  if [[ "$(jq -r 'has("migration")' "${SIDECAR}")" == "true" ]]; then
    expected_migration="$(jq -c '.migration' "${SIDECAR}")"
    if [[ "${expected_migration}" == "null" && "${restored_migration}" != "null" ]]; then
      fail_run "The sidecar has no migration, but the restored database has one"
    fi
    if [[ "${expected_migration}" != "null" ]]; then
      expected_file="$(jq -r '.fileName // empty' <<< "${expected_migration}")"
      restored_file="$(jq -r '.fileName // empty' <<< "${restored_migration}")"
      expected_block="$(jq -r '.migrationBlock // empty' <<< "${expected_migration}")"
      restored_block="$(jq -r '.migrationBlock // empty' <<< "${restored_migration}")"
      expected_applied_at="$(jq -r '.appliedAt["$date"] // empty' <<< "${expected_migration}")"
      restored_applied_at="$(jq -r '.appliedAt["$date"] // empty' <<< "${restored_migration}")"
      expected_millis="$(migration_millis "${expected_migration}")"
      restored_millis="$(migration_millis "${restored_migration}")"
      # The instants are validated before the identity: an unreadable or older restored migration is
      # a genuine mismatch even when the file and block happen to match.
      if ! [[ "${expected_millis}" =~ ^[0-9]+$ && "${restored_millis}" =~ ^[0-9]+$ ]]; then
        fail_run "The restored migration timestamp is unreadable"
      fi
      if (( restored_millis < expected_millis )); then
        fail_run "The restored migration is older than the sidecar"
      fi
      newer_migration="The restored migration is newer than the sidecar (archive ${restored_file} at ${restored_applied_at:-unknown}, sidecar ${expected_file} at ${expected_applied_at:-unknown})"
      if [[ "${expected_file}" != "${restored_file}" || "${expected_block}" != "${restored_block}" ]]; then
        # The backup samples the migration before the dump, so a migration that commits in between
        # is in the archive but not in the sidecar. That drift is benign, like the collection counts.
        if (( restored_millis > expected_millis )); then
          warn_run "${newer_migration}"
        elif [[ "${expected_file}" != "${restored_file}" ]]; then
          fail_run "The restored migration file differs from the sidecar"
        else
          fail_run "The restored migration block differs from the sidecar"
        fi
      elif (( restored_millis > expected_millis )); then
        warn_run "${newer_migration}"
      fi
    fi
  else
    warn_run "The sidecar has no migration state (older backup); it is reported but unchecked"
  fi
}

ensure_state_dir
acquire_lock "${STATE_DIR}/restore-test-${ENVIRONMENT}.lock"
# Only the lock owner writes the result and removes the container: an invocation that times out
# here must not touch the state or the container of the run it was waiting for.
# A signal exits through the EXIT trap so a terminating run records its failure and cleans up.
trap 'FAILURE_REASON="${FAILURE_REASON:-terminated by a signal}"; exit 143' TERM
trap 'FAILURE_REASON="${FAILURE_REASON:-terminated by a signal}"; exit 130' INT
trap finish EXIT
select_archive
verify_archive
write_state "running" "" 0 0 null 0
start_mongo
restore_archive
verify_restored

write_state "ok" "" "${DOCUMENTS}" "${COLLECTIONS}" "${MIGRATION_JSON}" "${WARNINGS}"
RUN_STATUS="ok"
echo "Restore test passed for ${ENVIRONMENT}: ${DOCUMENTS} document(s), ${COLLECTIONS} collection(s), ${WARNINGS} warning(s)."
