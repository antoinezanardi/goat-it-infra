#!/usr/bin/env bash
set -euo pipefail

# shellcheck source=lib/common.sh
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/lib/common.sh"

SOURCE_DIR="$REPO_ROOT/nginx/sites-available"
SNIPPET_SOURCE_DIR="$REPO_ROOT/nginx/snippets"
readonly SOURCE_DIR SNIPPET_SOURCE_DIR

NGINX_AVAILABLE="/etc/nginx/sites-available"
readonly NGINX_AVAILABLE
NGINX_ENABLED="/etc/nginx/sites-enabled"
readonly NGINX_ENABLED
# NGINX_SNIPPET_DIR comes from lib/common.sh: it is the host installation path.
BACKUP_ROOT="/var/backups/goat-it-nginx"
readonly BACKUP_ROOT
# Keep the ten most recent vhost snapshots; the directory is root-only and each apply creates one.
BACKUP_RETENTION=10
readonly BACKUP_RETENTION
# This script runs as root: binaries are fixed. The overrides exist only for the test suite.
if [[ "${GOAT_IT_TESTING:-0}" == "1" ]]; then
  NGINX_BIN="${NGINX_BIN:-/usr/sbin/nginx}"
  SYSTEMCTL_BIN="${SYSTEMCTL_BIN:-/usr/bin/systemctl}"
else
  NGINX_BIN="/usr/sbin/nginx"
  SYSTEMCTL_BIN="/usr/bin/systemctl"
fi
readonly NGINX_BIN SYSTEMCTL_BIN

FILES=("${NGINX_VHOST_FILES[@]}")
readonly FILES
SNIPPETS=("${NGINX_SNIPPET_FILES[@]}")
readonly SNIPPETS

# Create the shared snippet directory if needed; never change the mode of an existing one, because
# /etc/nginx/snippets is shared with the co-located stack.
ensure_snippet_dir() {
  [[ -d "${NGINX_SNIPPET_DIR}" ]] || install -d -m 0755 "${NGINX_SNIPPET_DIR}"
}

usage() {
  echo "Usage: $0 [--dry-run] [--only <vhost>]..." >&2
  echo "The shared snippets in nginx/snippets are always applied before the selected vhosts." >&2
}

DRY_RUN=0
ONLY=()
while [[ $# -gt 0 ]]; do
  case "${1}" in
    --dry-run)
      DRY_RUN=1
      shift
      ;;
    --only)
      [[ $# -ge 2 ]] || { usage; exit 2; }
      ONLY+=("${2}")
      shift 2
      ;;
    *)
      usage
      exit 2
      ;;
  esac
done
readonly DRY_RUN

SELECTED_FILES=()
if [[ "${#ONLY[@]}" -eq 0 ]]; then
  SELECTED_FILES=("${FILES[@]}")
else
  for requested in "${ONLY[@]}"; do
    found=0
    for file in "${FILES[@]}"; do
      if [[ "${requested}" == "${file}" ]]; then
        found=1
        break
      fi
    done
    if [[ "${found}" -eq 0 ]]; then
      echo "Unknown vhost: ${requested}" >&2
      usage
      exit 2
    fi
  done
  for file in "${FILES[@]}"; do
    for requested in "${ONLY[@]}"; do
      if [[ "${requested}" == "${file}" ]]; then
        SELECTED_FILES+=("${file}")
        break
      fi
    done
  done
fi
readonly SELECTED_FILES

for file in "${FILES[@]}"; do
  if [[ ! -f "${SOURCE_DIR}/${file}" ]]; then
    echo "Missing source file: ${SOURCE_DIR}/${file}" >&2
    exit 1
  fi
done
for file in "${SNIPPETS[@]}"; do
  if [[ ! -f "${SNIPPET_SOURCE_DIR}/${file}" ]]; then
    echo "Missing source file: ${SNIPPET_SOURCE_DIR}/${file}" >&2
    exit 1
  fi
done

if [[ "${DRY_RUN}" -eq 1 ]]; then
  STATUS=0
  for file in "${SNIPPETS[@]}"; do
    if [[ ! -f "${NGINX_SNIPPET_DIR}/${file}" ]]; then
      echo "Would install new snippet: ${NGINX_SNIPPET_DIR}/${file}"
      STATUS=1
      continue
    fi
    if ! diff -u "${NGINX_SNIPPET_DIR}/${file}" "${SNIPPET_SOURCE_DIR}/${file}"; then
      STATUS=1
    fi
  done
  for file in "${SELECTED_FILES[@]}"; do
    if [[ ! -f "${NGINX_AVAILABLE}/${file}" ]]; then
      echo "Would install new file: ${NGINX_AVAILABLE}/${file}"
      STATUS=1
      continue
    fi
    if ! diff -u "${NGINX_AVAILABLE}/${file}" "${SOURCE_DIR}/${file}"; then
      STATUS=1
    fi
  done
  exit "${STATUS}"
fi

if [[ "${EUID}" -ne 0 ]]; then
  echo "Run this script with sudo, or use --dry-run." >&2
  exit 1
fi
if [[ ! -x "${NGINX_BIN}" ]]; then
  echo "Nginx binary is not executable: ${NGINX_BIN}" >&2
  exit 1
fi
if [[ ! -x "${SYSTEMCTL_BIN}" ]]; then
  echo "systemctl binary is not executable: ${SYSTEMCTL_BIN}" >&2
  exit 1
fi

acquire_lock "/var/lock/goat-it-nginx.lock"

for file in "${SELECTED_FILES[@]}"; do
  if [[ -e "${NGINX_ENABLED}/${file}" && ! -L "${NGINX_ENABLED}/${file}" ]]; then
    echo "Refusing to replace non-symlink: ${NGINX_ENABLED}/${file}" >&2
    exit 1
  fi
done

CHANGED=0
for file in "${SNIPPETS[@]}"; do
  if [[ ! -f "${NGINX_SNIPPET_DIR}/${file}" ]] || ! cmp -s "${SNIPPET_SOURCE_DIR}/${file}" "${NGINX_SNIPPET_DIR}/${file}"; then
    CHANGED=1
  fi
done
for file in "${SELECTED_FILES[@]}"; do
  if [[ ! -f "${NGINX_AVAILABLE}/${file}" ]] || ! cmp -s "${SOURCE_DIR}/${file}" "${NGINX_AVAILABLE}/${file}"; then
    CHANGED=1
  fi
  if [[ -L "${NGINX_ENABLED}/${file}" ]]; then
    if [[ "$(readlink "${NGINX_ENABLED}/${file}")" != "${NGINX_AVAILABLE}/${file}" ]]; then
      CHANGED=1
    fi
  else
    CHANGED=1
  fi
done

if [[ "${CHANGED}" -eq 0 ]]; then
  echo "Nginx configuration is already up to date."
  exit 0
fi

STAMP="$(date -u +%Y%m%dT%H%M%SZ)"
readonly STAMP
BACKUP_DIR="${BACKUP_ROOT}/${STAMP}"
readonly BACKUP_DIR
mkdir -p "${BACKUP_DIR}/snippets"

SNIPPET_DIR_EXISTED=0
if [[ -d "${NGINX_SNIPPET_DIR}" ]]; then
  SNIPPET_DIR_EXISTED=1
fi
readonly SNIPPET_DIR_EXISTED

declare -A SNIPPET_STATE=()
declare -A AVAILABLE_STATE=()
declare -A ENABLED_STATE=()

for file in "${SNIPPETS[@]}"; do
  if [[ -f "${NGINX_SNIPPET_DIR}/${file}" ]]; then
    cp -a "${NGINX_SNIPPET_DIR}/${file}" "${BACKUP_DIR}/snippets/${file}"
    SNIPPET_STATE["${file}"]="present"
  else
    SNIPPET_STATE["${file}"]="absent"
  fi
done

for file in "${SELECTED_FILES[@]}"; do
  if [[ -f "${NGINX_AVAILABLE}/${file}" ]]; then
    cp -a "${NGINX_AVAILABLE}/${file}" "${BACKUP_DIR}/${file}"
    AVAILABLE_STATE["${file}"]="present"
  else
    AVAILABLE_STATE["${file}"]="absent"
  fi

  if [[ -L "${NGINX_ENABLED}/${file}" ]]; then
    ENABLED_STATE["${file}"]="$(readlink "${NGINX_ENABLED}/${file}")"
  else
    ENABLED_STATE["${file}"]=""
  fi
done

restore_files() {
  local file
  for file in "${SNIPPETS[@]}"; do
    if [[ "${SNIPPET_STATE[${file}]:-absent}" == "present" ]]; then
      ensure_snippet_dir
      cp -a "${BACKUP_DIR}/snippets/${file}" "${NGINX_SNIPPET_DIR}/${file}"
    else
      rm -f "${NGINX_SNIPPET_DIR}/${file}"
    fi
  done
  if [[ "${SNIPPET_DIR_EXISTED}" -eq 0 ]]; then
    rmdir "${NGINX_SNIPPET_DIR}" 2> /dev/null || true
  fi

  for file in "${SELECTED_FILES[@]}"; do
    if [[ "${AVAILABLE_STATE[${file}]:-absent}" == "present" ]]; then
      cp -a "${BACKUP_DIR}/${file}" "${NGINX_AVAILABLE}/${file}"
    else
      rm -f "${NGINX_AVAILABLE}/${file}"
    fi

    if [[ -n "${ENABLED_STATE[${file}]:-}" ]]; then
      ln -sfn "${ENABLED_STATE[${file}]}" "${NGINX_ENABLED}/${file}"
    else
      rm -f "${NGINX_ENABLED}/${file}"
    fi
  done
}

prune_backups() {
  local old output
  local -a dirs=()
  # Capture the pipeline first: mapfile would hide a failed enumeration behind an empty array.
  if ! output="$(find "${BACKUP_ROOT}" -mindepth 1 -maxdepth 1 -type d -printf '%f\n' | sort)"; then
    return 1
  fi
  if [[ -n "${output}" ]]; then
    mapfile -t dirs <<< "${output}"
  fi
  (( ${#dirs[@]} > BACKUP_RETENTION )) || return 0
  for old in "${dirs[@]:0:${#dirs[@]}-BACKUP_RETENTION}"; do
    rm -rf -- "${BACKUP_ROOT:?}/${old:?}" || return 1
  done
}

cleanup_on_error() {
  # Must capture $? in the assignment itself: a preceding `local exit_code` would reset it to 0.
  local exit_code=$?
  if [[ "${exit_code}" -ne 0 ]]; then
    echo "Applying Nginx configuration failed; restoring previous files." >&2
    syslog_note "apply-nginx FAILED status=${exit_code}; restoring previous files from ${BACKUP_DIR}"
    restore_files
    if "${NGINX_BIN}" -t; then
      "${SYSTEMCTL_BIN}" reload nginx || syslog_note "apply-nginx restore reload failed"
    else
      echo "Restored configuration still fails nginx -t; not reloading." >&2
      syslog_note "apply-nginx restore nginx -t failed; not reloading"
    fi
    if ! prune_backups; then
      syslog_note "apply-nginx backup prune failed; old snapshots remain under ${BACKUP_ROOT}"
    fi
  fi
}
trap cleanup_on_error EXIT

ensure_snippet_dir
for file in "${SNIPPETS[@]}"; do
  install -m 0644 "${SNIPPET_SOURCE_DIR}/${file}" "${NGINX_SNIPPET_DIR}/${file}"
done
for file in "${SELECTED_FILES[@]}"; do
  install -m 0644 "${SOURCE_DIR}/${file}" "${NGINX_AVAILABLE}/${file}"
  ln -sfn "${NGINX_AVAILABLE}/${file}" "${NGINX_ENABLED}/${file}"
done

"${NGINX_BIN}" -t
"${SYSTEMCTL_BIN}" reload nginx

trap - EXIT
syslog_note "apply-nginx ok commit=$(current_commit) backup=${BACKUP_DIR}"
if ! prune_backups; then
  syslog_note "apply-nginx backup prune failed; old snapshots remain under ${BACKUP_ROOT}"
fi
echo "Nginx configuration applied. Previous files: ${BACKUP_DIR}"
