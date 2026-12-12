#!/usr/bin/env bash
set -euo pipefail

# shellcheck source=lib/common.sh
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/lib/common.sh"

# Nightly operations audit: read-only checks for the drift the deploy gates and the external
# uptime/heartbeat monitors do not cover. Prints a markdown report and exits 1 when a check fails.
# The thresholds below are documented in docs/runbook.md; change both together.

readonly TLS_HOST="goat-it.fr"
readonly TLS_MIN_DAYS=21
readonly TLS_PROBE_TIMEOUT=10
# Last probe output, used only to add a diagnostic detail when a protocol check fails.
TLS_PROBE_OUTPUT=""
readonly OFFSITE_MAX_AGE_HOURS=26 # daily 03:15/03:20 UTC backup plus the two-hour healthchecks grace
readonly DISK_WARN_PERCENT=80
readonly DISK_FAIL_PERCENT=90
readonly MAX_RESTARTS=5
readonly DISK_PATH="/"
readonly AUDIT_ENVIRONMENTS=(production preproduction)
readonly REBOOT_WARN_DAYS=7
readonly REBOOT_FAIL_DAYS=14
readonly MEMORY_PRESSURE_SOME_WARN=10
readonly MEMORY_PRESSURE_SOME_FAIL=50
readonly MEMORY_PRESSURE_FULL_WARN=1
readonly MEMORY_PRESSURE_FULL_FAIL=10
readonly JOURNALD_WARN_BYTES=$((600 * 1024 * 1024))
readonly JOURNALD_FAIL_BYTES=$((1024 * 1024 * 1024))
readonly DOCKER_IMAGE_WARN=50
readonly DOCKER_IMAGE_FAIL=150
readonly DOCKER_VOLUME_WARN=200
readonly DOCKER_VOLUME_FAIL=500
readonly DOCKER_PRUNE_MAX_AGE_HOURS=192
readonly REBOOT_REQUIRED_FILE="${GOAT_IT_REBOOT_REQUIRED_FILE:-/var/run/reboot-required}"
readonly MEMORY_PRESSURE_FILE="${GOAT_IT_MEMORY_PRESSURE_FILE:-/proc/pressure/memory}"
readonly SWAPS_FILE="${GOAT_IT_SWAPS_FILE:-/proc/swaps}"
readonly LOGROTATE_BIN="${GOAT_IT_LOGROTATE_BIN:-/usr/sbin/logrotate}"
readonly LOGROTATE_CONFIG="${GOAT_IT_LOGROTATE_CONFIG:-/etc/logrotate.conf}"
readonly BTMP_RULE="${GOAT_IT_BTMP_RULE:-/etc/logrotate.d/btmp}"
readonly UFW_CONF="${GOAT_IT_UFW_CONF:-/etc/ufw/ufw.conf}"
readonly DOCKER_PRUNE_STAMP="${GOAT_IT_DOCKER_PRUNE_STAMP:-${STATE_DIR}/docker-prune.last}"

usage() {
  echo "Usage: $0 [--simulate-failure] [--simulate-warning]" >&2
  echo "  --simulate-failure  force a deterministic failure to exercise the failure-issue path" >&2
  echo "  --simulate-warning  add a deterministic warning to exercise the warning-issue path" >&2
}

SIMULATE_FAILURE=0
SIMULATE_WARNING=0
for argument in "$@"; do
  case "${argument}" in
    --simulate-failure) SIMULATE_FAILURE=1 ;;
    --simulate-warning) SIMULATE_WARNING=1 ;;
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
if (( SIMULATE_FAILURE && SIMULATE_WARNING )); then
  usage
  usage_error "--simulate-failure and --simulate-warning cannot be combined"
fi
readonly SIMULATE_FAILURE SIMULATE_WARNING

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
  # Contract with scripts/report-operations-audit.sh (run by
  # .github/workflows/operations-audit.yml): the reporting script reads this marker to decide whether
  # to open, update or close the ops warning issue.
  printf '<!-- goat-it-audit-warnings:%d -->\n' "${WARNED}"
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

probe_tls() { # openssl s_client protocol argument(s); 0 negotiated, 1 refused, 2 inconclusive
  local output status
  if output="$(timeout "${TLS_PROBE_TIMEOUT}" openssl s_client -connect "${TLS_HOST}:443" \
    -servername "${TLS_HOST}" "$@" </dev/null 2>&1)"; then
    TLS_PROBE_OUTPUT="${output}"
    return 0
  else
    status=$?
  fi
  TLS_PROBE_OUTPUT="${output}"
  if (( status == 124 )); then
    return 2
  fi
  if grep -qE 'no protocols available|unsupported protocol|no ciphers available' <<< "${output}"; then
    return 2
  fi
  if grep -qE 'tlsv1 alert protocol version|SSL alert number 70' <<< "${output}"; then
    return 1
  fi
  return 2
}

tls_probe_detail() { # label
  detail "TLS protocols ${TLS_HOST} (${1})" "$(printf '%s\n' "${TLS_PROBE_OUTPUT}" | tail -n 8)"
}

check_tls_protocols() {
  local status
  if probe_tls -min_protocol TLSv1 -max_protocol TLSv1.1; then
    fail "**TLS protocols ${TLS_HOST}** — TLS 1.0/1.1 is still accepted"
    tls_probe_detail "legacy probe"
  else
    status=$?
    if (( status == 1 )); then
      pass "**TLS protocols ${TLS_HOST}** — TLS 1.0/1.1 refused"
    else
      fail "**TLS protocols ${TLS_HOST}** — could not determine whether TLS 1.0/1.1 is refused"
      tls_probe_detail "legacy probe"
    fi
  fi
  if probe_tls -tls1_2; then
    pass "**TLS protocols ${TLS_HOST}** — TLS 1.2 accepted"
  else
    fail "**TLS protocols ${TLS_HOST}** — TLS 1.2 not accepted"
    tls_probe_detail "TLS 1.2 probe"
  fi
  if probe_tls -tls1_3; then
    pass "**TLS protocols ${TLS_HOST}** — TLS 1.3 accepted"
  else
    fail "**TLS protocols ${TLS_HOST}** — TLS 1.3 not accepted"
    tls_probe_detail "TLS 1.3 probe"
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

check_firewall() {
  local enabled
  if ! systemctl is-active --quiet ufw 2>/dev/null; then
    fail "**firewall** — ufw.service is not active"
    return 0
  fi
  # ufw disable keeps the oneshot unit active (RemainAfterExit=yes) and only flips ENABLED=no.
  if [[ ! -r "${UFW_CONF}" ]]; then
    fail "**firewall** — cannot read ${UFW_CONF}; the filtering state is unknown"
    return 0
  fi
  enabled="$(sed -n 's/^[[:space:]]*ENABLED=//p' "${UFW_CONF}" | tail -n 1)"
  if [[ "${enabled}" != "yes" ]]; then
    fail "**firewall** — ufw filtering is disabled (ENABLED=${enabled:-unset} in ${UFW_CONF})"
  else
    pass "**firewall** — ufw filtering is enabled"
  fi
}

check_public_listeners() {
  local output line netid address port unexpected=""
  if ! output="$(ss -tulnH 2>/dev/null)"; then
    fail "**public listeners** — ss exited non-zero"
    return 0
  fi
  while IFS= read -r line; do
    [[ -n "${line}" ]] || continue
    netid="${line%% *}"
    address="$(awk '{ print $5 }' <<< "${line}")"
    port="${address##*:}"
    case "${address}" in
      127.* | \[::1\]* | ::1*) continue ;;
    esac
    if [[ "${netid}" == "tcp" && " 22 80 443 " == *" ${port} "* ]]; then
      continue
    fi
    if [[ "${netid}" == "udp" && "${port}" == "68" ]]; then
      continue
    fi
    unexpected+="${netid}:${port} "
  done <<< "${output}"
  if [[ -n "${unexpected}" ]]; then
    fail "**public listeners** — unexpected public sockets: ${unexpected}"
  else
    pass "**public listeners** — only 22/80/443, loopback and DHCP"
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

check_swap() {
  local devices
  if [[ ! -r "${SWAPS_FILE}" ]]; then
    fail "**swap** — ${SWAPS_FILE} is not readable"
    return 0
  fi
  devices="$(awk 'NR > 1 && NF { print $1 " (" $3 ")" }' "${SWAPS_FILE}" | tr '\n' ' ' | sed 's/ $//')"
  if [[ -z "${devices}" ]]; then
    fail "**swap** — no active swap device"
  else
    pass "**swap** — active: ${devices}"
  fi
}

check_memory_pressure() {
  local some full
  if [[ ! -r "${MEMORY_PRESSURE_FILE}" ]]; then
    warn "**memory pressure** — ${MEMORY_PRESSURE_FILE} is not readable"
    return 0
  fi
  some="$(awk '/^some / { for (i = 1; i <= NF; i++) if ($i ~ /^avg10=/) { sub(/^avg10=/, "", $i); print $i; exit } }' "${MEMORY_PRESSURE_FILE}")"
  full="$(awk '/^full / { for (i = 1; i <= NF; i++) if ($i ~ /^avg10=/) { sub(/^avg10=/, "", $i); print $i; exit } }' "${MEMORY_PRESSURE_FILE}")"
  if [[ -z "${some}" || -z "${full}" ]]; then
    warn "**memory pressure** — could not parse ${MEMORY_PRESSURE_FILE}"
    return 0
  fi
  if awk -v s="${some}" -v f="${full}" -v sf="${MEMORY_PRESSURE_SOME_FAIL}" -v ff="${MEMORY_PRESSURE_FULL_FAIL}" \
    'BEGIN { exit !(s >= sf || f >= ff) }'; then
    fail "**memory pressure** — some avg10=${some}%, full avg10=${full}% (fail at some ${MEMORY_PRESSURE_SOME_FAIL}% or full ${MEMORY_PRESSURE_FULL_FAIL}%)"
  elif awk -v s="${some}" -v f="${full}" -v sw="${MEMORY_PRESSURE_SOME_WARN}" -v fw="${MEMORY_PRESSURE_FULL_WARN}" \
    'BEGIN { exit !(s >= sw || f >= fw) }'; then
    warn "**memory pressure** — some avg10=${some}%, full avg10=${full}% (warn at some ${MEMORY_PRESSURE_SOME_WARN}% or full ${MEMORY_PRESSURE_FULL_WARN}%)"
  else
    pass "**memory pressure** — some avg10=${some}%, full avg10=${full}%"
  fi
}

check_reboot_required() {
  local mtime now age_days
  if [[ ! -e "${REBOOT_REQUIRED_FILE}" ]]; then
    pass "**reboot required** — no pending reboot"
    return 0
  fi
  if ! mtime="$(stat -c %Y "${REBOOT_REQUIRED_FILE}" 2>/dev/null)"; then
    fail "**reboot required** — cannot read ${REBOOT_REQUIRED_FILE}"
    return 0
  fi
  now="$(date -u +%s)"
  age_days=$(( (now - mtime) / 86400 ))
  if (( age_days < 0 )); then
    age_days=0
  fi
  if (( age_days >= REBOOT_FAIL_DAYS )); then
    fail "**reboot required** — pending for ${age_days} day(s) (fail at ${REBOOT_FAIL_DAYS})"
  elif (( age_days >= REBOOT_WARN_DAYS )); then
    warn "**reboot required** — pending for ${age_days} day(s) (warn at ${REBOOT_WARN_DAYS}, fail at ${REBOOT_FAIL_DAYS})"
  else
    pass "**reboot required** — pending for ${age_days} day(s), within the ${REBOOT_WARN_DAYS}-day grace"
  fi
}

check_journald() {
  local usage size bytes
  if ! usage="$(LC_ALL=C journalctl --disk-usage 2>/dev/null)"; then
    fail "**journald** — journalctl --disk-usage failed"
    return 0
  fi
  size="$(printf '%s\n' "${usage}" | sed -n 's/.*take up \([0-9.]*[BKMGTP]\).*/\1/p')"
  if [[ -z "${size}" ]]; then
    fail "**journald** — could not parse the disk usage"
    detail "journald" "${usage}"
    return 0
  fi
  if [[ "${size}" =~ ^([0-9]+)B$ ]]; then
    bytes="${BASH_REMATCH[1]}"
  elif ! bytes="$(numfmt --from=iec "${size}" 2>/dev/null)"; then
    fail "**journald** — could not convert ${size} to bytes"
    return 0
  fi
  if (( bytes >= JOURNALD_FAIL_BYTES )); then
    fail "**journald** — ${size} used (fail at 1G)"
  elif (( bytes >= JOURNALD_WARN_BYTES )); then
    warn "**journald** — ${size} used (warn at 600M, fail at 1G)"
  else
    pass "**journald** — ${size} used"
  fi
}

check_logrotate() {
  local output
  if ! systemctl is-active --quiet logrotate.timer 2>/dev/null; then
    fail "**logrotate** — logrotate.timer is not active"
    return 0
  fi
  if ! output="$("${LOGROTATE_BIN}" -d "${LOGROTATE_CONFIG}" 2>&1)"; then
    fail "**logrotate** — logrotate -d reported an error"
    detail "logrotate" "$(printf '%s\n' "${output}" | tail -n 12)"
    return 0
  fi
  pass "**logrotate** — timer active and ${LOGROTATE_CONFIG} parses"
  if grep -q -E '^[[:space:]]*maxsize[[:space:]]+100M([[:space:]]|$)' "${BTMP_RULE}" 2>/dev/null; then
    pass "**logrotate btmp** — Goat It override present"
  else
    warn "**logrotate btmp** — Goat It override is missing; the package btmp rule is active"
  fi
}

check_docker_disk() {
  local images_output volumes_output images volumes
  if ! images_output="$(docker image ls --filter dangling=true -q 2>/dev/null)"; then
    fail "**docker disk** — docker image ls failed"
    return 0
  fi
  if ! volumes_output="$(docker volume ls --filter dangling=true -q 2>/dev/null)"; then
    fail "**docker disk** — docker volume ls failed"
    return 0
  fi
  images="$(printf '%s\n' "${images_output}" | awk 'NF { count++ } END { print count + 0 }')"
  volumes="$(printf '%s\n' "${volumes_output}" | awk 'NF { count++ } END { print count + 0 }')"
  detail "docker system df" "$(docker system df 2>&1 | head -n 10)"
  if (( images >= DOCKER_IMAGE_FAIL || volumes >= DOCKER_VOLUME_FAIL )); then
    fail "**docker disk** — ${images} dangling image(s), ${volumes} dangling volume(s) (fail at ${DOCKER_IMAGE_FAIL}/${DOCKER_VOLUME_FAIL})"
  elif (( images >= DOCKER_IMAGE_WARN || volumes >= DOCKER_VOLUME_WARN )); then
    warn "**docker disk** — ${images} dangling image(s), ${volumes} dangling volume(s) (warn at ${DOCKER_IMAGE_WARN}/${DOCKER_VOLUME_WARN})"
  else
    pass "**docker disk** — ${images} dangling image(s), ${volumes} dangling volume(s)"
  fi
}

check_docker_prune_stamp() {
  local mtime now age_hours
  if [[ ! -f "${DOCKER_PRUNE_STAMP}" ]]; then
    warn "**docker prune** — no completed run recorded at ${DOCKER_PRUNE_STAMP}"
    return 0
  fi
  if ! mtime="$(stat -c %Y "${DOCKER_PRUNE_STAMP}" 2>/dev/null)"; then
    warn "**docker prune** — cannot read ${DOCKER_PRUNE_STAMP}"
    return 0
  fi
  now="$(date -u +%s)"
  age_hours=$(( (now - mtime) / 3600 ))
  if (( age_hours < 0 )); then
    age_hours=0
  fi
  if (( age_hours > DOCKER_PRUNE_MAX_AGE_HOURS )); then
    warn "**docker prune** — last completed run was ${age_hours}h ago (maximum ${DOCKER_PRUNE_MAX_AGE_HOURS}h)"
  else
    pass "**docker prune** — last completed run was ${age_hours}h ago"
  fi
}

check_docker_updates() {
  local output packages
  if ! output="$(apt list --upgradable 2>/dev/null)"; then
    warn "**docker updates** — could not read the upgradable package list"
    return 0
  fi
  packages="$(printf '%s\n' "${output}" | grep -E '^(docker-ce|docker-ce-cli|containerd\.io|docker-compose-plugin|docker-buildx-plugin)/' || true)"
  if [[ -n "${packages}" ]]; then
    warn "**docker updates** — Docker/containerd packages have updates available"
    detail "apt list --upgradable" "${packages}"
  else
    pass "**docker updates** — Docker/containerd packages are current"
  fi
}

for environment in "${AUDIT_ENVIRONMENTS[@]}"; do
  check_health "${environment}"
done

check_certificate
check_tls_protocols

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
check_firewall
check_public_listeners
check_swap
check_memory_pressure
check_reboot_required
check_journald
check_logrotate
check_docker_disk
check_docker_prune_stamp
check_docker_updates

for environment in "${AUDIT_ENVIRONMENTS[@]}"; do
  load_environment "${environment}"
  check_restarts
done

if (( SIMULATE_WARNING )); then
  warn "**simulated warning** — --simulate-warning was requested; no threshold changed"
fi

if (( SIMULATE_FAILURE )); then
  fail "**simulated failure** — --simulate-failure was requested; no threshold changed"
fi

if (( FAILED > 0 )); then
  exit 1
fi
