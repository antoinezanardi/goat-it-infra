#!/usr/bin/env bash
set -euo pipefail

# shellcheck source=lib/common.sh
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/lib/common.sh"

usage() {
  echo "Usage: $0 <production|preproduction> <backup-file> [target-database]" >&2
}

ENVIRONMENT_ARG="${1:-}"
BACKUP_FILE="${2:-}"
TARGET_DB="${3:-goat-it-restore}"
if [[ -z "${ENVIRONMENT_ARG}" || -z "${BACKUP_FILE}" || $# -gt 3 ]]; then
  usage
  exit 2
fi
load_environment "${ENVIRONMENT_ARG}" || { usage; exit 2; }

require_secret_file "${ENV_FILE}" "${SECRETS_DIR}"
refuse_placeholders "${ENV_FILE}"
command -v jq > /dev/null 2>&1 || die "jq is required to inspect the MongoDB authentication state"

mongo_auth_status=0
mongodb_auth_enabled || mongo_auth_status=$?
case "${mongo_auth_status}" in
  0)
    validate_mongodb_credentials "${ENV_FILE}"
    ;;
  1)
    ;;
  *)
    die "Cannot determine whether MongoDB authentication is enabled on ${MONGO_CONTAINER}"
    ;;
esac

[[ -f "${BACKUP_FILE}" && -r "${BACKUP_FILE}" ]] || die "Backup file is missing or unreadable: ${BACKUP_FILE}"
[[ "${TARGET_DB}" =~ ^[A-Za-z0-9_-]+$ ]] || usage_error "Invalid target database name: ${TARGET_DB}"

if [[ "${TARGET_DB}" == "goat-it" ]]; then
  echo "Refusing to restore over the live database." >&2
  echo "Restore into a scratch database, verify it, then perform a live restore manually (see docs/runbook.md)." >&2
  exit 1
fi

case "${TARGET_DB}" in
  admin | config | local)
    die "Refusing to restore into the MongoDB system database '${TARGET_DB}'."
    ;;
esac

ARCHIVE_MODE="$(stat -c '%a' "${BACKUP_FILE}")"
if [[ "${ARCHIVE_MODE}" != "600" ]]; then
  echo "Warning: ${BACKUP_FILE} is mode ${ARCHIVE_MODE}, not 600; restore from a private copy." >&2
fi

gzip -t "${BACKUP_FILE}" || die "Backup failed the gzip integrity test: ${BACKUP_FILE}"

SIDECAR_FILE="${BACKUP_FILE}.json"
if [[ -f "${SIDECAR_FILE}" ]]; then
  command -v jq > /dev/null 2>&1 || die "jq is required to verify the backup sidecar"
  command -v sha256sum > /dev/null 2>&1 || die "sha256sum is required to verify the backup sidecar"

  sidecar_environment="$(jq -r '.environment // empty' "${SIDECAR_FILE}" 2> /dev/null)" || die "Invalid backup sidecar: ${SIDECAR_FILE}"
  sidecar_database="$(jq -r '.database // empty' "${SIDECAR_FILE}" 2> /dev/null)" || die "Invalid backup sidecar: ${SIDECAR_FILE}"
  sidecar_size="$(jq -r '.size // empty' "${SIDECAR_FILE}" 2> /dev/null)" || die "Invalid backup sidecar: ${SIDECAR_FILE}"
  sidecar_sha256="$(jq -r '.sha256 // empty' "${SIDECAR_FILE}" 2> /dev/null)" || die "Invalid backup sidecar: ${SIDECAR_FILE}"
  [[ -n "${sidecar_environment}" && -n "${sidecar_database}" && -n "${sidecar_size}" && -n "${sidecar_sha256}" ]] \
    || die "Backup sidecar is missing required fields: ${SIDECAR_FILE}"
  [[ "${sidecar_database}" == "goat-it" ]] \
    || die "Backup sidecar names database '${sidecar_database}', not 'goat-it'."

  if [[ "${sidecar_environment}" != "${ENVIRONMENT}" ]]; then
    if [[ "${GOAT_IT_ALLOW_RESTORE_ENV_MISMATCH:-0}" == "1" ]]; then
      syslog_note "restore environment mismatch allowed archive=${sidecar_environment} target=${ENVIRONMENT} database=${TARGET_DB}"
    else
      die "Archive is from ${sidecar_environment}, not ${ENVIRONMENT}; set GOAT_IT_ALLOW_RESTORE_ENV_MISMATCH=1 only for a verified restore."
    fi
  fi

  actual_size="$(stat -c '%s' "${BACKUP_FILE}")"
  [[ "${actual_size}" == "${sidecar_size}" ]] || die "Archive size does not match its sidecar: ${BACKUP_FILE}"
  actual_sha256="$(sha256sum "${BACKUP_FILE}" | awk '{ print $1 }')"
  [[ "${actual_sha256}" == "${sidecar_sha256}" ]] || die "Archive sha256 does not match its sidecar: ${BACKUP_FILE}"
else
  echo "Warning: no sidecar next to ${BACKUP_FILE}; provenance and integrity are not verified." >&2
fi

echo "Restoring ${BACKUP_FILE} into database '${TARGET_DB}' on ${MONGO_CONTAINER}..."
if [[ "${mongo_auth_status}" -eq 0 ]]; then
  if ! mongodb_root_docker_exec -i "${MONGO_CONTAINER}" sh -c "
    set -eu
    umask 077
    config=\"\$(mktemp)\"
    trap 'rm -f \"\${config}\"' EXIT
    printf \"password: '%s'\n\" \"\${MONGODB_ROOT_PASSWORD}\" > \"\${config}\"
    mongorestore --config \"\${config}\" --username \"\${MONGODB_ROOT_USERNAME}\" --authenticationDatabase admin \
      --archive --gzip --drop --nsFrom='goat-it.*' --nsTo='${TARGET_DB}.*'
  " < "${BACKUP_FILE}"; then
    die "MongoDB restore failed for ${BACKUP_FILE}"
  fi
else
  docker exec -i "${MONGO_CONTAINER}" mongorestore \
    --archive \
    --gzip \
    --drop \
    --nsFrom="goat-it.*" \
    --nsTo="${TARGET_DB}.*" < "${BACKUP_FILE}"
fi

echo "Restore finished. Verify with an authenticated MongoDB session (see docs/runbook.md)."
