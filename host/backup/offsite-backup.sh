#!/usr/bin/env bash
# Reference copy of the VPS-only GOAT_IT_BACKUP_POST_HOOK.
#
# It encrypts a verified mongodump archive with age (public key only), uploads the ciphertext and the
# plaintext metadata sidecar to a Backblaze B2 bucket through rclone. Install it outside the
# repository, for example /home/debian/goat-it-secrets/offsite-backup.sh (mode 700). Settings come
# from the environment:
#
#   AGE_RECIPIENT            age public key (age1...)
#   OFFSITE_PATH             rclone destination, for example b2:goat-it-backups
#   OFFSITE_RETENTION_DAYS   off-site retention in days (default 14)
#   RCLONE_CONFIG            optional path to the rclone configuration (mode 600)
#
# The age identity, the B2 application key and the rclone configuration never enter the repository.
set -euo pipefail

note() {
  if command -v logger > /dev/null 2>&1; then
    logger -t goat-it-backup -- "$*" || true
  else
    echo "offsite-backup: $*" >&2
  fi
}

usage() {
  echo "Usage: $0 <verified-backup-archive>" >&2
}

if [[ $# -ne 1 ]]; then
  usage
  exit 2
fi

archive="$1"
if [[ ! -f "${archive}" ]]; then
  echo "Not a file: ${archive}" >&2
  exit 1
fi

: "${AGE_RECIPIENT:?AGE_RECIPIENT is required (age public key)}"
: "${OFFSITE_PATH:?OFFSITE_PATH is required (for example b2:goat-it-backups)}"

retention_days="${OFFSITE_RETENTION_DAYS:-14}"
if [[ ! "${retention_days}" =~ ^[1-9][0-9]*$ ]]; then
  echo "OFFSITE_RETENTION_DAYS must be a positive integer" >&2
  exit 1
fi

environment="$(basename -- "$(dirname -- "${archive}")")"
case "${environment}" in
  production | preproduction) ;;
  *)
    echo "Cannot derive the environment from ${archive}" >&2
    exit 1
    ;;
esac

for tool in age rclone; do
  if ! command -v "${tool}" >/dev/null 2>&1; then
    echo "${tool} is required" >&2
    exit 1
  fi
done

rclone_command=(rclone --b2-hard-delete)
if [[ -n "${RCLONE_CONFIG:-}" ]]; then
  rclone_command+=(--config "${RCLONE_CONFIG}")
fi

tmp_dir="$(mktemp -d)"
trap 'rm -rf "${tmp_dir}"' EXIT

name="$(basename -- "${archive}")"
encrypted="${tmp_dir}/${name}.age"

echo "Encrypting ${name} for off-site storage..."
age --encrypt --recipient "${AGE_RECIPIENT}" --output "${encrypted}" "${archive}"

remote_dir="${OFFSITE_PATH}/${environment}"
remote_file="${remote_dir}/${name}.age"

echo "Uploading to ${remote_file}..."
"${rclone_command[@]}" mkdir "${remote_dir}"
"${rclone_command[@]}" copyto "${encrypted}" "${remote_file}"

remote_size="$("${rclone_command[@]}" lsl "${remote_file}" | awk 'NR == 1 { print $1 }')"
local_size="$(stat -c '%s' "${encrypted}" 2>/dev/null || stat -f '%z' "${encrypted}")"
if [[ "${remote_size}" != "${local_size}" ]]; then
  echo "Upload verification failed: remote ${remote_size:-missing} bytes, local ${local_size} bytes" >&2
  exit 1
fi

# The sidecar holds only metadata (environment, database, size, sha256, creation time), not data.
# Uploading it lets a DR host verify the decrypted archive before restoring it. A missing sidecar is
# tolerated for an old archive, but a failed upload of a present sidecar fails the backup.
sidecar="${archive}.json"
if [[ -f "${sidecar}" ]]; then
  remote_sidecar="${remote_dir}/${name}.json"
  echo "Uploading the backup sidecar to ${remote_sidecar}..."
  "${rclone_command[@]}" copyto "${sidecar}" "${remote_sidecar}"
  remote_sidecar_size="$("${rclone_command[@]}" lsl "${remote_sidecar}" | awk 'NR == 1 { print $1 }')"
  local_sidecar_size="$(stat -c '%s' "${sidecar}" 2>/dev/null || stat -f '%z' "${sidecar}")"
  if [[ "${remote_sidecar_size}" != "${local_sidecar_size}" ]]; then
    echo "Sidecar upload verification failed: remote ${remote_sidecar_size:-missing} bytes, local ${local_sidecar_size} bytes" >&2
    exit 1
  fi
else
  note "sidecar missing for ${name}; the archive was uploaded without provenance"
fi

echo "Pruning off-site copies older than ${retention_days} days in ${remote_dir}..."
if ! "${rclone_command[@]}" delete "${remote_dir}" \
  --min-age "${retention_days}d" \
  --include '*.archive.gz.age'; then
  note "off-site archive prune failed in ${remote_dir}; the upload succeeded"
fi
if ! "${rclone_command[@]}" delete "${remote_dir}" \
  --min-age "${retention_days}d" \
  --include '*.json'; then
  note "off-site sidecar prune failed in ${remote_dir}; the upload succeeded"
fi

echo "Off-site copy verified: ${remote_file} (${local_size} bytes)"
