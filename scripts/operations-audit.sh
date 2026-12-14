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
readonly PUBLIC_PROBE_TIMEOUT=10
# Last probe output, used only to add a diagnostic detail when a protocol check fails.
TLS_PROBE_OUTPUT=""
readonly OFFSITE_MAX_AGE_HOURS=26 # daily 03:15/03:20 UTC backup plus the two-hour healthchecks grace
readonly OFFSITE_ARCHIVE_INCLUDE='*.archive.gz.age'
readonly DISK_WARN_PERCENT=80
readonly DISK_FAIL_PERCENT=90
readonly BACKUP_ROOT="${GOAT_IT_BACKUP_DIR:-/home/debian/backups/goat-it}"
readonly DOCKER_ROOT="${GOAT_IT_DOCKER_ROOT:-/var/lib/docker}"
readonly DISK_PATHS=("/" "${BACKUP_ROOT}" "${DOCKER_ROOT}")
readonly SECRET_FILES=(production.env preproduction.env backup.env rclone.conf)
readonly FAIL2BAN_JAILS=(nginx-admin-goat sshd)
readonly FAIL2BAN_CONFIG_DIR="${GOAT_IT_FAIL2BAN_CONFIG_DIR:-/etc/fail2ban}"
readonly RESTART_WINDOW_HOURS=24
readonly NGINX_LOG_DIR="${GOAT_IT_NGINX_LOG_DIR:-/var/log/nginx}"
readonly BTMP_FILE="${GOAT_IT_BTMP_FILE:-/var/log/btmp}"
readonly LARGE_LOG_WARN_BYTES=$((100 * 1024 * 1024))
readonly LARGE_LOG_FAIL_BYTES=$((500 * 1024 * 1024))
readonly DNS_CHECK_BIN="${GOAT_IT_DNS_CHECK:-${SCRIPT_DIR}/check-dns.sh}"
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
readonly DEPLOY_HISTORY_WARN_BYTES=$((10 * 1024 * 1024))
readonly DEPLOY_HISTORY_FAIL_BYTES=$((50 * 1024 * 1024))
readonly DOCKER_PRUNE_MAX_AGE_HOURS=192
readonly REBOOT_REQUIRED_FILE="${GOAT_IT_REBOOT_REQUIRED_FILE:-/var/run/reboot-required}"
readonly MEMORY_PRESSURE_FILE="${GOAT_IT_MEMORY_PRESSURE_FILE:-/proc/pressure/memory}"
readonly SWAPS_FILE="${GOAT_IT_SWAPS_FILE:-/proc/swaps}"
readonly LOGROTATE_BIN="${GOAT_IT_LOGROTATE_BIN:-/usr/sbin/logrotate}"
readonly LOGROTATE_CONFIG="${GOAT_IT_LOGROTATE_CONFIG:-/etc/logrotate.conf}"
readonly BTMP_RULE="${GOAT_IT_BTMP_RULE:-/etc/logrotate.d/btmp}"
readonly UFW_CONF="${GOAT_IT_UFW_CONF:-/etc/ufw/ufw.conf}"
readonly DOCKER_PRUNE_STAMP="${GOAT_IT_DOCKER_PRUNE_STAMP:-${STATE_DIR}/docker-prune.last}"
# The monthly restore test runs against the preproduction local archive. Missing results are a
# warning until the host cron is installed; a failed, stuck or stale result is a failure.
readonly RESTORE_TEST_ENVIRONMENT="preproduction"
readonly RESTORE_TEST_WARN_DAYS=31
readonly RESTORE_TEST_FAIL_DAYS=35
readonly RESTORE_TEST_STUCK_MINUTES=120

usage() {
  echo "Usage: $0 [--simulate-failure] [--simulate-warning] [--simulate-abort]" >&2
  echo "  --simulate-failure  force a deterministic failure to exercise the failure-issue path" >&2
  echo "  --simulate-warning  add a deterministic warning to exercise the warning-issue path" >&2
  echo "  --simulate-abort    abort before the checks to exercise the early-abort report path" >&2
}

SIMULATE_FAILURE=0
SIMULATE_WARNING=0
SIMULATE_ABORT=0
for argument in "$@"; do
  case "${argument}" in
    --simulate-failure) SIMULATE_FAILURE=1 ;;
    --simulate-warning) SIMULATE_WARNING=1 ;;
    --simulate-abort) SIMULATE_ABORT=1 ;;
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
if (( (SIMULATE_FAILURE + SIMULATE_WARNING + SIMULATE_ABORT) > 1 )); then
  usage
  usage_error "--simulate-failure, --simulate-warning and --simulate-abort cannot be combined"
fi
readonly SIMULATE_FAILURE SIMULATE_WARNING SIMULATE_ABORT

FAILED=0
WARNED=0
REPORT=()
DETAILS=()
REPORT_PRINTED=0

pass() { REPORT+=("- ✅ ${1}"); }
warn() { WARNED=$((WARNED + 1)); REPORT+=("- ⚠️ ${1}"); }
fail() { FAILED=$((FAILED + 1)); REPORT+=("- ❌ ${1}"); }

# Captured command output can contain log lines or file names controlled by a remote client. Escape
# the HTML-significant characters so a line such as a fake audit marker cannot inject markdown or
# spoof the warning count the reporting script reads, and fence with four backticks.
readonly DETAIL_FENCE='````'

sanitize_text() { # text
  printf '%s' "$1" | sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g'
}

detail() { # title text
  DETAILS+=("#### ${1}"$'\n\n'"${DETAIL_FENCE}text"$'\n'"$(sanitize_text "${2}")"$'\n'"${DETAIL_FENCE}")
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

# --simulate-abort stops here, after the trap is installed, so the "stopped early" report path is
# exercised without changing any threshold or reading the host.
if (( SIMULATE_ABORT )); then
  die "simulated abort requested by --simulate-abort"
fi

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

probe_public_endpoint() { # url expected-code
  local url="$1" expected="$2" code status=0
  if code="$(curl -sS -o /dev/null -w '%{http_code}' --max-time "${PUBLIC_PROBE_TIMEOUT}" "${url}" 2>/dev/null)"; then
    :
  else
    status=$?
    fail "**public probe ${url}** — request failed (curl exit ${status})"
    detail "public probe ${url}" "curl exit ${status}"
    return 0
  fi
  if [[ "${code}" != "${expected}" ]]; then
    fail "**public probe ${url}** — HTTP ${code:-none} (expected ${expected})"
    detail "public probe ${url}" "HTTP ${code:-none}; expected ${expected}"
  else
    pass "**public probe ${url}** — HTTP ${code}"
  fi
}

check_public_probes() {
  load_environment production
  probe_public_endpoint "https://${VHOST_WEB_ADMIN}/" 401
  probe_public_endpoint "https://${VHOST_API}/health" 200
  probe_public_endpoint "https://${VHOST_WEB_GAME}/" 200
  load_environment preproduction
  probe_public_endpoint "https://${VHOST_WEB_GAME}/" 200
}

check_dns() {
  local output status=0
  if output="$("${DNS_CHECK_BIN}" 2>&1)"; then
    pass "**DNS** — all expected records are consistent"
    return 0
  else
    status=$?
  fi
  fail "**DNS** — the zone check failed (exit ${status})"
  detail "check-dns.sh" "$(printf '%s\n' "${output}" | tail -n 20)"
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
  local environment="$1" list newest size timestamp object safe_object epoch seconds
  local -a rclone_command=(rclone)

  if [[ -n "${RCLONE_CONFIG:-}" ]]; then
    rclone_command+=(--config "${RCLONE_CONFIG}")
  fi

  if [[ -z "${OFFSITE_PATH:-}" ]]; then
    fail "**off-site backup ${environment}** — OFFSITE_PATH is not set in backup.env"
    return 0
  fi

  if ! list="$(TZ=UTC "${rclone_command[@]}" lsl --include "${OFFSITE_ARCHIVE_INCLUDE}" "${OFFSITE_PATH}/${environment}" 2>&1)"; then
    fail "**off-site backup ${environment}** — rclone could not list the remote directory"
    detail "off-site backup ${environment}" "$(printf '%s\n' "${list}" | tail -n 5)"
    return 0
  fi

  # lsl prints "size YYYY-MM-DD HH:MM:SS.fffffffff name" in the process timezone (TZ=UTC); ISO
  # timestamps sort lexicographically. The --include filter keeps the encrypted archives and drops
  # the plaintext .json sidecars uploaded after them.
  newest="$(printf '%s\n' "${list}" | awk 'NF >= 4 { stamp = $2 "T" $3; if (stamp > latest) { latest = stamp; size = $1; name = $4 } } END { if (latest != "") print size "\t" latest "\t" name }')"

  if [[ -z "${newest}" ]]; then
    fail "**off-site backup ${environment}** — no ${OFFSITE_ARCHIVE_INCLUDE} object found"
    return 0
  fi

  IFS=$'\t' read -r size timestamp object <<< "${newest}"
  # The object name comes from the bucket; keep it printable in a public issue.
  safe_object="$(sanitize_text "${object}")"

  if [[ ! "${size}" =~ ^[0-9]+$ ]]; then
    fail "**off-site backup ${environment}** — could not parse the newest object size"
    detail "off-site backup ${environment}" "${object} size=${size}"
    return 0
  fi
  if (( size == 0 )); then
    fail "**off-site backup ${environment}** — ${safe_object} is empty (0 bytes)"
    return 0
  fi

  if ! epoch="$(date -u -d "${timestamp%%.*}" +%s 2>/dev/null)"; then
    fail "**off-site backup ${environment}** — could not parse the newest object timestamp"
    detail "off-site backup ${environment}" "${object} ${timestamp}"
    return 0
  fi

  seconds=$(( $(date -u +%s) - epoch ))
  if (( seconds > OFFSITE_MAX_AGE_HOURS * 3600 )); then
    fail "**off-site backup ${environment}** — ${safe_object} is $(format_age "${seconds}") old (maximum ${OFFSITE_MAX_AGE_HOURS}h)"
  else
    pass "**off-site backup ${environment}** — ${safe_object}, ${size} bytes, $(format_age "${seconds}") old"
  fi
}

format_bytes() { # bytes -> "120 MiB"
  local bytes="$1"
  if (( bytes >= 1024 * 1024 * 1024 )); then
    printf '%d GiB' "$((bytes / 1024 / 1024 / 1024))"
  else
    printf '%d MiB' "$((bytes / 1024 / 1024))"
  fi
}

check_restore_test() {
  local file="${STATE_DIR}/restore-test-${RESTORE_TEST_ENVIRONMENT}.json" status started_at finished_at error
  local epoch now age_seconds age_days minutes documents collections warnings migration elapsed snapshot
  if [[ ! -f "${file}" ]]; then
    warn "**restore test ${RESTORE_TEST_ENVIRONMENT}** — no result recorded yet"
    return 0
  fi
  # Read the file once: a concurrent run republishes it atomically, so one snapshot is consistent
  # while separate reads could pair the status of one run with the timestamp of the next.
  if ! snapshot="$(jq -c . "${file}" 2> /dev/null)"; then
    fail "**restore test ${RESTORE_TEST_ENVIRONMENT}** — invalid state file ${file}"
    return 0
  fi
  status="$(jq -r '.status // empty' <<< "${snapshot}")"
  now="$(date -u +%s)"
  case "${status}" in
    ok)
      finished_at="$(jq -r '.finished_at // empty' <<< "${snapshot}")"
      if [[ -z "${finished_at}" ]] || ! epoch="$(date -u -d "${finished_at}" +%s 2> /dev/null)"; then
        fail "**restore test ${RESTORE_TEST_ENVIRONMENT}** — cannot read the last success time"
        return 0
      fi
      age_seconds=$(( now - epoch ))
      age_days=$(( age_seconds / 86400 ))
      documents="$(jq -r '.documents // 0' <<< "${snapshot}")"
      collections="$(jq -r '.collections // 0' <<< "${snapshot}")"
      warnings="$(jq -r '.warnings // 0' <<< "${snapshot}")"
      migration="$(jq -r '.migration.fileName // "none"' <<< "${snapshot}")"
      elapsed="$(jq -r '.elapsed_seconds // 0' <<< "${snapshot}")"
      if (( age_days >= RESTORE_TEST_FAIL_DAYS )); then
        fail "**restore test ${RESTORE_TEST_ENVIRONMENT}** — last success ${age_days} day(s) ago (fail at ${RESTORE_TEST_FAIL_DAYS})"
      elif (( age_days >= RESTORE_TEST_WARN_DAYS )); then
        warn "**restore test ${RESTORE_TEST_ENVIRONMENT}** — last success ${age_days} day(s) ago (warn at ${RESTORE_TEST_WARN_DAYS}, fail at ${RESTORE_TEST_FAIL_DAYS})"
      else
        pass "**restore test ${RESTORE_TEST_ENVIRONMENT}** — last success ${age_days} day(s) ago: ${documents} document(s), ${collections} collection(s), migration ${migration}, ${warnings} warning(s), ${elapsed}s"
      fi
      ;;
    failed)
      error="$(jq -r '.error // "unknown"' <<< "${snapshot}")"
      fail "**restore test ${RESTORE_TEST_ENVIRONMENT}** — failed: $(sanitize_text "${error}")"
      ;;
    running)
      started_at="$(jq -r '.started_at // empty' <<< "${snapshot}")"
      if [[ -z "${started_at}" ]] || ! epoch="$(date -u -d "${started_at}" +%s 2> /dev/null)"; then
        fail "**restore test ${RESTORE_TEST_ENVIRONMENT}** — cannot read the start time of a running test"
        return 0
      fi
      minutes=$(( (now - epoch) / 60 ))
      if (( minutes > RESTORE_TEST_STUCK_MINUTES )); then
        fail "**restore test ${RESTORE_TEST_ENVIRONMENT}** — has been running for ${minutes} minute(s) (stuck after ${RESTORE_TEST_STUCK_MINUTES})"
      else
        warn "**restore test ${RESTORE_TEST_ENVIRONMENT}** — in progress for ${minutes} minute(s)"
      fi
      ;;
    *)
      fail "**restore test ${RESTORE_TEST_ENVIRONMENT}** — unexpected status '${status:-empty}'"
      ;;
  esac
}

check_disks() {
  local path usage device percent
  local -A device_paths=() device_percent=()
  for path in "${DISK_PATHS[@]}"; do
    if [[ ! -e "${path}" ]]; then
      fail "**disk ${path}** — path does not exist"
      continue
    fi
    if ! usage="$(df -P "${path}" 2>/dev/null | awk 'NR == 2 { gsub(/%/, "", $5); print $1 " " $5 }')"; then
      fail "**disk ${path}** — df exited non-zero"
      continue
    fi
    device="${usage%% *}"
    percent="${usage##* }"
    if [[ -z "${device}" || ! "${percent}" =~ ^[0-9]+$ ]]; then
      fail "**disk ${path}** — could not read the usage with df"
      continue
    fi
    if [[ -z "${device_paths[${device}]:-}" ]]; then
      device_paths[${device}]="${path}"
      device_percent[${device}]="${percent}"
    else
      device_paths[${device}]+=", ${path}"
    fi
  done
  while IFS= read -r device; do
    [[ -n "${device}" ]] || continue
    percent="${device_percent[${device}]}"
    if (( percent >= DISK_FAIL_PERCENT )); then
      fail "**disk ${device_paths[${device}]}** — ${percent}% used on ${device} (fail at ${DISK_FAIL_PERCENT}%)"
    elif (( percent >= DISK_WARN_PERCENT )); then
      warn "**disk ${device_paths[${device}]}** — ${percent}% used on ${device} (warn at ${DISK_WARN_PERCENT}%)"
    else
      pass "**disk ${device_paths[${device}]}** — ${percent}% used on ${device}"
    fi
  done < <(printf '%s\n' "${!device_paths[@]}" | sort)
}

check_secret_files() {
  local name file problem failed=0
  for name in "${SECRET_FILES[@]}"; do
    file="${SECRETS_DIR}/${name}"
    if problem="$(secret_file_problem "${file}" "${SECRETS_DIR}")"; then
      continue
    fi
    failed=1
    case "${problem}" in
      missing-or-unreadable) fail "**secret ${name}** — missing or unreadable" ;;
      symlink) fail "**secret ${name}** — symlink refused" ;;
      unresolvable | unresolvable-root) fail "**secret ${name}** — real path cannot be resolved" ;;
      outside-root) fail "**secret ${name}** — resolves outside ${SECRETS_DIR}" ;;
      mode=*) fail "**secret ${name}** — mode ${problem#mode=} (expected 600 or 400)" ;;
      owner=*) fail "**secret ${name}** — owned by ${problem#owner=} (expected $(id -un))" ;;
      directory-mode=*) fail "**secret ${name}** — directory mode ${problem#directory-mode=} (group/other writable)" ;;
      directory-mode-unreadable) fail "**secret ${name}** — cannot read the directory mode" ;;
      directory-owner=*) fail "**secret ${name}** — directory owned by ${problem#directory-owner=}" ;;
      *) fail "**secret ${name}** — ${problem}" ;;
    esac
  done
  if (( failed == 0 )); then
    pass "**secret files** — ${SECRET_FILES[*]} validated (mode and owner)"
  fi
}

check_fail2ban() {
  local output jails jail missing=""
  if ! systemctl is-active --quiet fail2ban 2>/dev/null; then
    fail "**fail2ban** — fail2ban.service is not active"
    return 0
  fi
  if output="$(sudo -n fail2ban-client status 2>&1)"; then
    jails="$(printf '%s\n' "${output}" | sed -n 's/^.*Jail list:[[:space:]]*//p' | tail -n 1)"
    for jail in "${FAIL2BAN_JAILS[@]}"; do
      [[ ", ${jails}, " == *", ${jail}, "* ]] || missing+="${jail} "
    done
    if [[ -n "${missing}" ]]; then
      fail "**fail2ban** — missing jail(s): ${missing% }"
      detail "fail2ban jail list" "${jails:-none}"
    else
      pass "**fail2ban** — service active and jails loaded: ${FAIL2BAN_JAILS[*]}"
    fi
    return 0
  fi
  # No passwordless sudo: validate the service configuration and the jail files, and say that the
  # runtime jail state could not be proven instead of failing the audit on a privilege change.
  if ! output="$(fail2ban-client -t 2>&1)"; then
    fail "**fail2ban** — configuration test failed and the runtime status is unavailable without sudo"
    detail "fail2ban-client -t" "$(printf '%s\n' "${output}" | tail -n 8)"
    return 0
  fi
  for jail in "${FAIL2BAN_JAILS[@]}"; do
    grep -qE "^\[${jail}\][[:space:]]*$" "${FAIL2BAN_CONFIG_DIR}/jail.d/"* 2>/dev/null || missing+="${jail} "
  done
  if [[ -n "${missing}" ]]; then
    fail "**fail2ban** — missing jail definition(s): ${missing% }"
  else
    warn "**fail2ban** — service active and configuration valid; runtime jail state unverified without sudo"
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

# The published API port must DNAT to the edge network. Docker does not document which endpoint of a
# multi-network container receives a published port, so this runtime check backs the static
# TRUST_PROXY guard in check-consistency.sh. A wrong endpoint silently merges every client behind the
# backend gateway for the API's rate limits.
check_proxy_trust() { # environment
  local environment="$1" rules target safe_target
  load_environment "${environment}"
  if ! rules="$(sudo -n iptables -t nat -S DOCKER 2>&1)"; then
    warn "**proxy trust ${environment}** — cannot read the Docker NAT rules without sudo"
    return 0
  fi
  target="$(printf '%s\n' "${rules}" | awk -v port="${API_PORT}" '
    {
      tcp = 0
      for (field = 1; field < NF; field++) {
        if ($field == "-p" && $(field + 1) == "tcp") {
          tcp = 1
        }
      }
      if (!tcp) {
        next
      }
      for (field = 1; field <= NF; field++) {
        if ($field == "--dport" && $(field + 1) == port) {
          for (destination = 1; destination <= NF; destination++) {
            if ($destination == "--to-destination") {
              print $(destination + 1)
              exit
            }
          }
        }
      }
    }
  ' | cut -d: -f1)"
  if [[ -z "${target}" ]]; then
    warn "**proxy trust ${environment}** — no published-port DNAT rule found for ${API_PORT}"
    return 0
  fi
  if python3 -c '
import ipaddress
import sys

address = ipaddress.ip_address(sys.argv[1])
network = ipaddress.ip_network(sys.argv[2], strict=False)
raise SystemExit(0 if address in network else 1)
' "${target}" "${EDGE_SUBNET}"; then
    pass "**proxy trust ${environment}** — published port ${API_PORT} targets the edge network ${EDGE_SUBNET}"
  else
    safe_target="$(sanitize_text "${target}")"
    fail "**proxy trust ${environment}** — published port ${API_PORT} targets ${safe_target}, outside the edge network ${EDGE_SUBNET}; TRUST_PROXY and rate limiting are wrong"
  fi
}

check_restarts() {
  local container state started count epoch now age
  now="$(date -u +%s)"
  for container in "${APP_CONTAINERS[@]}"; do
    # Both fields come from one inspection, so a restart between two calls cannot pair an old start
    # time with the new count and land in the "outside the window" pass branch.
    if ! state="$(docker inspect --format '{{.State.StartedAt}} {{.RestartCount}}' "${container}" 2>/dev/null)"; then
      fail "**restarts ${container}** — container not found or not inspectable"
      continue
    fi
    started="${state% *}"
    count="${state##* }"
    if [[ ! "${count}" =~ ^[0-9]+$ ]]; then
      fail "**restarts ${container}** — unexpected restart count '${count}'"
      continue
    fi
    if ! epoch="$(date -u -d "${started}" +%s 2>/dev/null)"; then
      fail "**restarts ${container}** — could not read the start time"
      continue
    fi
    age=$((now - epoch))
    if (( count == 0 )); then
      pass "**restarts ${container}** — no restart recorded"
    elif (( age < RESTART_WINDOW_HOURS * 3600 )); then
      fail "**restarts ${container}** — ${count} restart(s), last start $(format_age "${age}") ago (any restart in ${RESTART_WINDOW_HOURS}h fails)"
    else
      pass "**restarts ${container}** — ${count} lifetime restart(s), last start $(format_age "${age}") ago (outside the ${RESTART_WINDOW_HOURS}h window)"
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

check_nginx_package() {
  local output updates
  if ! output="$(LC_ALL=C apt-get -s upgrade 2>/dev/null)"; then
    warn "**nginx package** — could not simulate an upgrade with apt-get -s"
    return 0
  fi
  updates="$(printf '%s\n' "${output}" | grep -E '^Inst (nginx|libnginx-)' || true)"
  if [[ -n "${updates}" ]]; then
    warn "**nginx package** — an update is available"
    detail "apt-get -s upgrade" "${updates}"
  else
    pass "**nginx package** — current"
  fi
}

check_timezone() {
  local zone
  if ! zone="$(timedatectl show --property=Timezone --value 2>/dev/null)"; then
    fail "**timezone** — timedatectl show failed"
    return 0
  fi
  zone="${zone#Timezone=}"
  zone="${zone%%$'\r'}"
  if [[ "${zone}" == "UTC" || "${zone}" == "Etc/UTC" ]]; then
    pass "**timezone** — ${zone}"
  else
    warn "**timezone** — ${zone:-unknown} (the backup and audit schedules assume UTC)"
  fi
}

check_large_logs() {
  local file size mode nginx_logs=1 mode_denies=0
  local -a files=("${BTMP_FILE}")
  if [[ ! -d "${NGINX_LOG_DIR}" ]]; then
    fail "**log ${NGINX_LOG_DIR}** — directory is missing"
    nginx_logs=0
  else
    # A privileged caller bypasses the directory access checks, so -r/-x alone accept a mode no
    # regular user can search; the mode itself must also grant a read bit and a search bit.
    mode="$(file_mode "${NGINX_LOG_DIR}" || true)"
    if [[ "${mode}" =~ ^[0-7]{3,4}$ ]] \
      && (( (8#${mode} & 8#444) == 0 || (8#${mode} & 8#111) == 0 )); then
      mode_denies=1
    fi
    if [[ ! -r "${NGINX_LOG_DIR}" || ! -x "${NGINX_LOG_DIR}" || "${mode_denies}" == 1 ]]; then
      fail "**log ${NGINX_LOG_DIR}** — directory needs read and search permission"
      nginx_logs=0
    fi
  fi
  if (( nginx_logs == 1 )); then
    for file in "${NGINX_LOG_DIR}"/*.log; do
      [[ -e "${file}" ]] && files+=("${file}")
    done
  fi
  for file in "${files[@]}"; do
    [[ -e "${file}" ]] || continue
    if ! size="$(stat -c %s "${file}" 2>/dev/null)"; then
      fail "**log ${file}** — cannot read the size"
      continue
    fi
    if (( size >= LARGE_LOG_FAIL_BYTES )); then
      fail "**log ${file}** — $(format_bytes "${size}") (fail at $(format_bytes "${LARGE_LOG_FAIL_BYTES}"))"
    elif (( size >= LARGE_LOG_WARN_BYTES )); then
      warn "**log ${file}** — $(format_bytes "${size}") (warn at $(format_bytes "${LARGE_LOG_WARN_BYTES}"))"
    else
      pass "**log ${file}** — $(format_bytes "${size}")"
    fi
  done
}

check_deploy_history() {
  local log="${STATE_DIR}/deploy-history.log" size
  if [[ ! -f "${log}" ]]; then
    warn "**deploy history** — ${log} is missing"
    return 0
  fi
  if ! size="$(file_size "${log}" 2>/dev/null)"; then
    fail "**deploy history** — cannot read the size of ${log}"
    return 0
  fi
  if (( size >= DEPLOY_HISTORY_FAIL_BYTES )); then
    fail "**deploy history** — $(format_bytes "${size}") (fail at $(format_bytes "${DEPLOY_HISTORY_FAIL_BYTES}"))"
  elif (( size >= DEPLOY_HISTORY_WARN_BYTES )); then
    warn "**deploy history** — $(format_bytes "${size}") (warn at $(format_bytes "${DEPLOY_HISTORY_WARN_BYTES}"), fail at $(format_bytes "${DEPLOY_HISTORY_FAIL_BYTES}"))"
  else
    pass "**deploy history** — $(format_bytes "${size}")"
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

check_public_probes

for environment in "${AUDIT_ENVIRONMENTS[@]}"; do
  check_health "${environment}"
done

check_certificate
check_tls_protocols
check_dns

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

check_restore_test
check_disks
check_secret_files
check_deploy_history
check_fail2ban
check_firewall
check_public_listeners
for environment in "${AUDIT_ENVIRONMENTS[@]}"; do
  check_proxy_trust "${environment}"
done
check_swap
check_memory_pressure
check_reboot_required
check_nginx_package
check_timezone
check_large_logs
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
