#!/usr/bin/env bash
set -euo pipefail

# shellcheck source=lib/common.sh
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/lib/common.sh"

usage() {
  echo "Usage: $0 <production|preproduction>" >&2
}

if [[ $# -ne 1 ]]; then
  usage
  exit 2
fi
load_environment "$1" || { usage; exit 2; }

readonly DATABASE="goat-it"
BACKUP_ROOT="${GOAT_IT_BACKUP_DIR:-/home/debian/backups/goat-it}"
RETENTION_DAYS="${GOAT_IT_BACKUP_RETENTION_DAYS:-14}"
readonly BACKUP_ROOT RETENTION_DAYS
[[ "${RETENTION_DAYS}" =~ ^[1-9][0-9]*$ ]] || usage_error "GOAT_IT_BACKUP_RETENTION_DAYS must be a positive integer"

DEST_DIR="${BACKUP_ROOT}/${ENVIRONMENT}"
STAMP="$(date -u +%Y%m%dT%H%M%SZ)"
DEST_FILE="${DEST_DIR}/goat-it-${STAMP}.archive.gz"
PARTIAL_FILE="${DEST_DIR}/.goat-it-${STAMP}.archive.gz.partial"
readonly DEST_DIR STAMP DEST_FILE PARTIAL_FILE

# Dumps contain production data: private to the owner (umask 077 from the shared library).
install -d -m 700 "${BACKUP_ROOT}" "${DEST_DIR}"
acquire_lock "${DEST_DIR}/.backup.lock"

trap 'rm -f "${PARTIAL_FILE}"' EXIT

echo "Dumping '${DATABASE}' from ${MONGO_CONTAINER}..."
docker exec "${MONGO_CONTAINER}" mongodump --db "${DATABASE}" --archive --gzip > "${PARTIAL_FILE}"

[[ -s "${PARTIAL_FILE}" ]] || die "Backup is empty: nothing was kept"
gzip -t "${PARTIAL_FILE}" || die "Backup failed the gzip integrity test: nothing was kept"
chmod 600 "${PARTIAL_FILE}"
mv "${PARTIAL_FILE}" "${DEST_FILE}"

# Prune only after the new backup is verified, so a failing job never erodes the retention window.
find "${DEST_DIR}" -type f -name 'goat-it-*.archive.gz' -mtime +"${RETENTION_DAYS}" -delete

echo "Backup written: ${DEST_FILE}"
du -h "${DEST_FILE}"

# Optional off-site copy: the hook receives the file path and should encrypt before upload.
if [[ -n "${GOAT_IT_BACKUP_POST_HOOK:-}" ]]; then
  [[ -x "${GOAT_IT_BACKUP_POST_HOOK}" ]] || die "GOAT_IT_BACKUP_POST_HOOK is not executable"
  "${GOAT_IT_BACKUP_POST_HOOK}" "${DEST_FILE}"
fi

# Optional dead-man's switch (for example a healthchecks.io URL): only pinged after a verified backup.
if [[ -n "${GOAT_IT_BACKUP_PING_URL:-}" ]]; then
  curl --fail --silent --show-error --max-time 10 --retry 3 --output /dev/null "${GOAT_IT_BACKUP_PING_URL}"
fi
