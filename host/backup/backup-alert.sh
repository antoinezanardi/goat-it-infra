#!/usr/bin/env bash
# Reference copy of the VPS-only cron wrapper for MongoDB backups.
#
# Install it at /home/debian/goat-it-secrets/backup-alert.sh (mode 700) and replace ALERT_EMAIL.
# It appends to /home/debian/backups/goat-it/<environment>.log and mails failures locally.
# The off-site hook and the dead-man's switch are read by backup-mongodb.sh from backup.env, so this
# wrapper also uploads when it runs from cron.
set -uo pipefail
PATH=/usr/local/bin:/usr/bin:/bin

readonly ALERT_EMAIL="CHANGE_ME@example.invalid"
readonly LOG_DIR="/home/debian/backups/goat-it"
readonly BACKUP="/home/debian/goat-it-infra/scripts/backup-mongodb.sh"

if [[ $# -ne 1 || ! "$1" =~ ^(production|preproduction)$ ]]; then
  echo "Usage: $0 <production|preproduction>" >&2
  exit 2
fi

if [[ "${ALERT_EMAIL}" == CHANGE_ME* ]]; then
  echo "backup-alert: set ALERT_EMAIL before installing this wrapper; refusing to run." >&2
  exit 1
fi

environment="$1"
log="${LOG_DIR}/${environment}.log"

install -d -m 700 "${LOG_DIR}"
[[ -e "${log}" ]] || install -m 600 /dev/null "${log}"
chmod 600 "${log}"

"${BACKUP}" "${environment}" >> "${log}" 2>&1
status=$?

if [[ "${status}" -ne 0 ]]; then
  {
    echo "Backup failed at $(date -u +%Y-%m-%dT%H:%M:%SZ) with status ${status}"
    echo
    tail -n 80 "${log}"
  } | mail -s "Goat It ${environment} backup failed" "${ALERT_EMAIL}" || true
fi

exit "${status}"
