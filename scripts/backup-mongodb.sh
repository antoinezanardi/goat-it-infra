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

# Optional VPS-only settings file (mode 600/400, outside the repository). Loading it here means
# cron, deploy-triggered and manual backups all run the same off-site hook and dead-man's switch.
# The loader and its allow-list live in scripts/lib/common.sh so the nightly audit reads the same file.
load_backup_env_settings

command -v jq > /dev/null 2>&1 || die "jq is required to write the backup sidecar"
command -v sha256sum > /dev/null 2>&1 || die "sha256sum is required to write the backup sidecar"

# A per-environment ping URL wins over the shared one.
readonly PING_URL_VARIABLE="GOAT_IT_BACKUP_PING_URL_${ENVIRONMENT^^}"
if [[ -n "${!PING_URL_VARIABLE:-}" ]]; then
  GOAT_IT_BACKUP_PING_URL="${!PING_URL_VARIABLE}"
fi

readonly DATABASE="goat-it"
BACKUP_ROOT="${GOAT_IT_BACKUP_DIR:-/home/debian/backups/goat-it}"
if [[ "${ENVIRONMENT}" == "production" ]]; then
  default_retention_days=14
  default_retention_count=50
else
  default_retention_days=7
  default_retention_count=14
fi
RETENTION_DAYS="${GOAT_IT_BACKUP_RETENTION_DAYS:-${default_retention_days}}"
RETENTION_COUNT="${GOAT_IT_BACKUP_RETENTION_COUNT:-${default_retention_count}}"
readonly BACKUP_ROOT RETENTION_DAYS RETENTION_COUNT
[[ "${RETENTION_DAYS}" =~ ^[1-9][0-9]*$ ]] || usage_error "GOAT_IT_BACKUP_RETENTION_DAYS must be a positive integer"
[[ "${RETENTION_COUNT}" =~ ^[1-9][0-9]*$ ]] || usage_error "GOAT_IT_BACKUP_RETENTION_COUNT must be a positive integer"

DEST_DIR="${BACKUP_ROOT}/${ENVIRONMENT}"
STAMP="$(date -u +%Y%m%dT%H%M%SZ)"
DEST_FILE="${DEST_DIR}/goat-it-${STAMP}.archive.gz"
PARTIAL_FILE="${DEST_DIR}/.goat-it-${STAMP}.archive.gz.partial"
SIDECAR_FILE="${DEST_FILE}.json"
SIDECAR_PARTIAL="${SIDECAR_FILE}.tmp"
readonly DEST_DIR STAMP DEST_FILE PARTIAL_FILE SIDECAR_FILE SIDECAR_PARTIAL

# Dumps contain production data: private to the owner (umask 077 from the shared library).
install -d -m 700 "${BACKUP_ROOT}" "${DEST_DIR}"
chmod 700 "${BACKUP_ROOT}" "${DEST_DIR}"
acquire_lock "${DEST_DIR}/.backup.lock"

trap 'rm -f "${PARTIAL_FILE}" "${SIDECAR_PARTIAL}"' EXIT

if [[ -e "${DEST_FILE}" || -e "${SIDECAR_FILE}" ]]; then
  die "A backup with this timestamp already exists: ${DEST_FILE}"
fi

echo "Dumping '${DATABASE}' from ${MONGO_CONTAINER}..."
docker exec "${MONGO_CONTAINER}" mongodump --db "${DATABASE}" --archive --gzip > "${PARTIAL_FILE}"

[[ -s "${PARTIAL_FILE}" ]] || die "Backup is empty: nothing was kept"
gzip -t "${PARTIAL_FILE}" || die "Backup failed the gzip integrity test: nothing was kept"
chmod 600 "${PARTIAL_FILE}"
mv -n "${PARTIAL_FILE}" "${DEST_FILE}"
[[ ! -e "${PARTIAL_FILE}" ]] || die "A backup with this timestamp already exists: ${DEST_FILE}"

# The sidecar records provenance and integrity next to the archive. The off-site hook uploads it too,
# so a disaster-recovery host can verify the decrypted archive before restoring it.
SIZE="$(stat -c '%s' "${DEST_FILE}")"
SHA256="$(sha256sum "${DEST_FILE}" | awk '{ print $1 }')"
CREATED_AT="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
jq -n \
  --arg environment "${ENVIRONMENT}" \
  --arg database "${DATABASE}" \
  --argjson size "${SIZE}" \
  --arg sha256 "${SHA256}" \
  --arg created_at "${CREATED_AT}" \
  '{environment: $environment, database: $database, size: $size, sha256: $sha256, created_at: $created_at}' \
  > "${SIDECAR_PARTIAL}"
chmod 600 "${SIDECAR_PARTIAL}"
mv "${SIDECAR_PARTIAL}" "${SIDECAR_FILE}"

# Prune only after the new backup and sidecar are verified, so a failing job never erodes the
# retention window. Age-based retention (14/7 days) plus a hard count cap (50/14) bounds frequent
# deploy backups. A sidecar whose archive was pruned is removed with it.
find "${DEST_DIR}" -type f -name 'goat-it-*.archive.gz' -mtime +"${RETENTION_DAYS}" -delete
mapfile -t excess < <(find "${DEST_DIR}" -maxdepth 1 -type f -name 'goat-it-*.archive.gz' -printf '%T@\t%p\n' | sort -rn | tail -n +"$((RETENTION_COUNT + 1))" | cut -f2-)
for old in "${excess[@]}"; do
  rm -f -- "${old}"
done
shopt -s nullglob
sidecars=("${DEST_DIR}"/goat-it-*.archive.gz.json)
shopt -u nullglob
for sidecar in "${sidecars[@]}"; do
  [[ -e "${sidecar%.json}" ]] || rm -f -- "${sidecar}"
done

echo "Backup written: ${DEST_FILE}"
echo "Sidecar written: ${SIDECAR_FILE}"
du -h "${DEST_FILE}"

# Optional off-site copy: the hook receives the file path and should encrypt before upload.
# Close the backup-lock descriptor so a slow hook cannot keep the lock after this script exits.
hook_succeeded=0
if [[ -n "${GOAT_IT_BACKUP_POST_HOOK:-}" ]]; then
  [[ -x "${GOAT_IT_BACKUP_POST_HOOK}" ]] || die "GOAT_IT_BACKUP_POST_HOOK is not executable"
  "${GOAT_IT_BACKUP_POST_HOOK}" "${DEST_FILE}" 9>&-
  hook_succeeded=1
fi

# Optional dead-man's switch (for example a healthchecks.io URL): only after a verified off-site
# copy. A ping failure is best effort; the verified local archive and upload are already safe.
if [[ -n "${GOAT_IT_BACKUP_PING_URL:-}" ]]; then
  if [[ "${hook_succeeded}" -eq 1 ]]; then
    if ! curl --fail --silent --show-error --max-time 10 --retry 3 --output /dev/null "${GOAT_IT_BACKUP_PING_URL}" 9>&-; then
      syslog_note "backup ping failed env=${ENVIRONMENT}"
    fi
  else
    syslog_note "backup ping skipped env=${ENVIRONMENT} reason=no-offsite-hook"
  fi
fi
