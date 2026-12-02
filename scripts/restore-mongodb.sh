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

[[ -f "${BACKUP_FILE}" && -r "${BACKUP_FILE}" ]] || die "Backup file is missing or unreadable: ${BACKUP_FILE}"
[[ "${TARGET_DB}" =~ ^[A-Za-z0-9_-]+$ ]] || usage_error "Invalid target database name: ${TARGET_DB}"

if [[ "${TARGET_DB}" == "goat-it" ]]; then
  echo "Refusing to restore over the live database." >&2
  echo "Restore into a scratch database, verify it, then perform a live restore manually (see docs/runbook.md)." >&2
  exit 1
fi

gzip -t "${BACKUP_FILE}" || die "Backup failed the gzip integrity test: ${BACKUP_FILE}"

echo "Restoring ${BACKUP_FILE} into database '${TARGET_DB}' on ${MONGO_CONTAINER}..."
docker exec -i "${MONGO_CONTAINER}" mongorestore \
  --archive \
  --gzip \
  --drop \
  --nsFrom="goat-it.*" \
  --nsTo="${TARGET_DB}.*" < "${BACKUP_FILE}"

echo "Restore finished. Verify with:"
echo "  docker exec ${MONGO_CONTAINER} mongosh ${TARGET_DB} --quiet --eval 'db.getCollectionNames()'"
