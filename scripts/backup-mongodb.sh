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
BACKUP_ENV_FILE="${GOAT_IT_BACKUP_ENV_FILE:-${SECRETS_DIR}/backup.env}"
readonly BACKUP_ENV_FILE
readonly BACKUP_ENV_KEYS=(
  AGE_RECIPIENT
  GOAT_IT_BACKUP_PING_URL
  GOAT_IT_BACKUP_PING_URL_PREPRODUCTION
  GOAT_IT_BACKUP_PING_URL_PRODUCTION
  GOAT_IT_BACKUP_POST_HOOK
  OFFSITE_PATH
  OFFSITE_RETENTION_DAYS
  RCLONE_CONFIG
)

# Parses allow-listed KEY=VALUE pairs without executing the file.
load_backup_env_file() {
  local file="$1" line key value allowed candidate
  while IFS= read -r line || [[ -n "${line}" ]]; do
    line="${line%$'\r'}"
    [[ -z "${line}" || "${line}" == \#* ]] && continue
    [[ "${line}" == *=* ]] || die "Invalid line in ${file}: expected KEY=VALUE"
    key="${line%%=*}"
    value="${line#*=}"
    allowed=0
    for candidate in "${BACKUP_ENV_KEYS[@]}"; do
      if [[ "${key}" == "${candidate}" ]]; then
        allowed=1
        break
      fi
    done
    (( allowed )) || die "Unsupported key '${key}' in ${file}"
    printf -v "${key}" '%s' "${value}"
    export "${key?}"
  done < "${file}"
}

if [[ -n "${GOAT_IT_BACKUP_ENV_FILE:-}" ]]; then
  [[ -r "${BACKUP_ENV_FILE}" ]] || die "GOAT_IT_BACKUP_ENV_FILE is not readable: ${BACKUP_ENV_FILE}"
  require_secret_file "${BACKUP_ENV_FILE}"
  refuse_placeholders "${BACKUP_ENV_FILE}"
  load_backup_env_file "${BACKUP_ENV_FILE}"
elif [[ -e "${BACKUP_ENV_FILE}" ]]; then
  require_secret_file "${BACKUP_ENV_FILE}"
  refuse_placeholders "${BACKUP_ENV_FILE}"
  load_backup_env_file "${BACKUP_ENV_FILE}"
fi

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
# Age-based retention (14/7 days) plus a hard count cap (50/14) bounds frequent deploy backups.
find "${DEST_DIR}" -type f -name 'goat-it-*.archive.gz' -mtime +"${RETENTION_DAYS}" -delete
mapfile -t excess < <(find "${DEST_DIR}" -maxdepth 1 -type f -name 'goat-it-*.archive.gz' -printf '%T@\t%p\n' | sort -rn | tail -n +"$((RETENTION_COUNT + 1))" | cut -f2-)
for old in "${excess[@]}"; do
  rm -f -- "${old}"
done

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
