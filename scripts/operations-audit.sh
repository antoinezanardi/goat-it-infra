#!/usr/bin/env bash
set -euo pipefail

# shellcheck source=lib/common.sh
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/lib/common.sh"

# Nightly operations audit: read-only checks for the drift the deploy gates and the external
# uptime/heartbeat monitors do not cover. Prints a markdown report and exits 1 when a check fails.
# The thresholds below are documented in docs/runbook.md; change both together.

readonly TLS_HOST="goat-it.fr"
readonly TLS_MIN_DAYS=21
readonly OFFSITE_MAX_AGE_HOURS=26 # daily 03:15/03:20 UTC backup plus the two-hour healthchecks grace
readonly DISK_WARN_PERCENT=80
readonly DISK_FAIL_PERCENT=90
readonly MAX_RESTARTS=5
readonly DISK_PATH="/"
readonly AUDIT_ENVIRONMENTS=(production preproduction)

usage() {
  echo "Usage: $0 [--simulate-failure]" >&2
  echo "  --simulate-failure  force a deterministic failure to exercise the alert path" >&2
}

SIMULATE_FAILURE=0
for argument in "$@"; do
  case "${argument}" in
    --simulate-failure) SIMULATE_FAILURE=1 ;;
    -h | --help)
      usage
      exit 0
      ;;
    *)
      usage
      usage_error "Unsupported argument: ${argument}"
      ;;
  esac
done
readonly SIMULATE_FAILURE

FAILED=0
WARNED=0
REPORT=()
DETAILS=()
REPORT_PRINTED=0

pass() { REPORT+=("- ✅ ${1}"); }
warn() { WARNED=$((WARNED + 1)); REPORT+=("- ⚠️ ${1}"); }
fail() { FAILED=$((FAILED + 1)); REPORT+=("- ❌ ${1}"); }

detail() { # title text
  DETAILS+=("#### ${1}"$'\n\n```text\n'"${2}"$'\n```')
}

format_age() { # seconds -> "3h04m", or "2d" from two days
  local seconds="$1" days hours
  if (( seconds < 0 )); then
    seconds=0
  fi
  if (( seconds >= 172800 )); then
    days=$((seconds / 86400))
    printf '%dd' "${days}"
  else
    hours=$((seconds / 3600))
    printf '%dh%02dm' "${hours}" "$(((seconds % 3600) / 60))"
  fi
}

# Always print a report, including when a helper aborts the script before the checks complete.
print_report() {
  local status=$?
  local detail_block
  if (( REPORT_PRINTED )); then
    return 0
  fi
  REPORT_PRINTED=1

  printf '## Operations audit — %s\n\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  printf 'VPS checkout: %s\n\n' "\`$(current_commit)\`"

  if (( ${#REPORT[@]} )); then
    printf '%s\n' "${REPORT[@]}"
  fi

  if (( ${#DETAILS[@]} )); then
    printf '\n### Details\n'
    for detail_block in "${DETAILS[@]}"; do
      printf '\n%s\n' "${detail_block}"
    done
  fi

  printf '\n**Result:** '
  if (( FAILED > 0 )); then
    printf '%d check(s) failed, %d warning(s).\n' "${FAILED}" "${WARNED}"
  elif (( status != 0 )); then
    printf 'the audit stopped early (exit %d); see the run log.\n' "${status}"
  else
    printf 'all checks passed, %d warning(s).\n' "${WARNED}"
  fi
}

trap print_report EXIT

check_health() {
  local environment="$1" output status=0
  if output="$("${SCRIPT_DIR}/health-check.sh" "${environment}" all 2>&1)"; then
    pass "**health-check ${environment}** — api, web-admin and web-game answered"
    return 0
  else
    status=$?
  fi
  fail "**health-check ${environment}** — health-check.sh exited ${status}"
  detail "health-check ${environment}" "$(printf '%s\n' "${output}" | tail -n 8)"
}

check_certificate() {
  local handshake end_date epoch days
  handshake="$(timeout 20 openssl s_client -servername "${TLS_HOST}" -connect "${TLS_HOST}:443" </dev/null 2>/dev/null || true)"
  end_date="$(printf '%s\n' "${handshake}" | openssl x509 -noout -enddate 2>/dev/null | sed -n 's/^notAfter=//p' || true)"

  if [[ -z "${end_date}" ]]; then
    fail "**TLS ${TLS_HOST}** — could not read the certificate"
    return 0
  fi

  if ! epoch="$(date -u -d "${end_date}" +%s 2>/dev/null)"; then
    fail "**TLS ${TLS_HOST}** — could not parse the expiry date"
    detail "TLS ${TLS_HOST}" "notAfter=${end_date}"
    return 0
  fi

  days=$(( (epoch - $(date -u +%s)) / 86400 ))
  if (( days < 0 )); then
    fail "**TLS ${TLS_HOST}** — certificate expired $(format_age "$((-days * 86400))") ago"
  elif (( days < TLS_MIN_DAYS )); then
    fail "**TLS ${TLS_HOST}** — expires in ${days} day(s) (minimum ${TLS_MIN_DAYS})"
  else
    pass "**TLS ${TLS_HOST}** — expires in ${days} day(s)"
  fi
}

check_offsite_backup() {
  local environment="$1" list newest timestamp object epoch seconds
  local -a rclone_command=(rclone)

  if [[ -n "${RCLONE_CONFIG:-}" ]]; then
    rclone_command+=(--config "${RCLONE_CONFIG}")
  fi

  if [[ -z "${OFFSITE_PATH:-}" ]]; then
    fail "**off-site backup ${environment}** — OFFSITE_PATH is not set in backup.env"
    return 0
  fi

  if ! list="$(TZ=UTC "${rclone_command[@]}" lsl "${OFFSITE_PATH}/${environment}" 2>&1)"; then
    fail "**off-site backup ${environment}** — rclone could not list the remote directory"
    detail "off-site backup ${environment}" "$(printf '%s\n' "${list}" | tail -n 5)"
    return 0
  fi

  # lsl prints "size YYYY-MM-DD HH:MM:SS.fffffffff name" in UTC (TZ=UTC); ISO timestamps sort lexicographically.
  newest="$(printf '%s\n' "${list}" | awk 'NF >= 4 { stamp = $2 "T" $3; if (stamp > latest) { latest = stamp; name = $4 } } END { if (latest != "") print latest "\t" name }')"

  if [[ -z "${newest}" ]]; then
    fail "**off-site backup ${environment}** — no object found"
    return 0
  fi

  timestamp="${newest%%$'\t'*}"
  object="${newest#*$'\t'}"

  if ! epoch="$(date -u -d "${timestamp%%.*}" +%s 2>/dev/null)"; then
    fail "**off-site backup ${environment}** — could not parse the newest object timestamp"
    detail "off-site backup ${environment}" "${object} ${timestamp}"
    return 0
  fi

  seconds=$(( $(date -u +%s) - epoch ))
  if (( seconds > OFFSITE_MAX_AGE_HOURS * 3600 )); then
    fail "**off-site backup ${environment}** — ${object} is $(format_age "${seconds}") old (maximum ${OFFSITE_MAX_AGE_HOURS}h)"
  else
    pass "**off-site backup ${environment}** — ${object}, $(format_age "${seconds}") old"
  fi
}

check_disk() {
  local usage
  if ! usage="$(df -P "${DISK_PATH}" 2>/dev/null | awk 'NR == 2 { gsub(/%/, "", $5); print $5 }')"; then
    fail "**disk ${DISK_PATH}** — df exited non-zero"
    return 0
  fi
  if [[ ! "${usage}" =~ ^[0-9]+$ ]]; then
    fail "**disk ${DISK_PATH}** — could not read the usage with df"
    return 0
  fi
  if (( usage >= DISK_FAIL_PERCENT )); then
    fail "**disk ${DISK_PATH}** — ${usage}% used (fail at ${DISK_FAIL_PERCENT}%)"
  elif (( usage >= DISK_WARN_PERCENT )); then
    warn "**disk ${DISK_PATH}** — ${usage}% used (warn at ${DISK_WARN_PERCENT}%)"
  else
    pass "**disk ${DISK_PATH}** — ${usage}% used"
  fi
}

check_restarts() {
  local container count
  for container in "${APP_CONTAINERS[@]}"; do
    if ! count="$(docker inspect --format '{{.RestartCount}}' "${container}" 2>/dev/null)"; then
      fail "**restarts ${container}** — container not found or not inspectable"
      continue
    fi
    if [[ ! "${count}" =~ ^[0-9]+$ ]]; then
      fail "**restarts ${container}** — unexpected restart count '${count}'"
    elif (( count > MAX_RESTARTS )); then
      fail "**restarts ${container}** — ${count} restart(s) (maximum ${MAX_RESTARTS})"
    else
      pass "**restarts ${container}** — ${count} restart(s)"
    fi
  done
}

for environment in "${AUDIT_ENVIRONMENTS[@]}"; do
  check_health "${environment}"
done

check_certificate

# backup.env is required to verify the off-site copies. Validate it in a subshell first so an unsafe
# file is reported as a failed check instead of aborting the whole report; then load it for real so
# its settings are available below.
if ! backup_env_error="$( ( load_backup_env_settings ) 2>&1 )"; then
  fail "**off-site backups** — backup.env is not usable"
  detail "backup.env" "${backup_env_error}"
else
  load_backup_env_settings
fi

for environment in "${AUDIT_ENVIRONMENTS[@]}"; do
  check_offsite_backup "${environment}"
done

check_disk

for environment in "${AUDIT_ENVIRONMENTS[@]}"; do
  load_environment "${environment}"
  check_restarts
done

if (( SIMULATE_FAILURE )); then
  fail "**simulated failure** — --simulate-failure was requested; no threshold changed"
fi

if (( FAILED > 0 )); then
  exit 1
fi
