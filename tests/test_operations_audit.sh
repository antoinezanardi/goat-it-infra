#!/usr/bin/env bash
# shellcheck source=lib.sh
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

new_sandbox
AUDIT="${REPO}/scripts/operations-audit.sh"
BACKUP_ENV="${GOAT_IT_SECRETS_DIR}/backup.env"
RCLONE_CONFIG="${SANDBOX}/rclone.conf"

# The audit inspects restart counts, Docker disk usage and the dangling counts.
cat > "${SANDBOX}/bin/docker" <<'FAKE'
#!/usr/bin/env bash
echo "docker $*" >> "${FAKE_DOCKER_LOG}"
if [[ "${1:-}" == "inspect" && "$*" == *"State.StartedAt"* && "$*" == *RestartCount* ]]; then
  container="${!#}"
  if [[ " ${FAKE_RESTART_MISSING:-} " == *" ${container} "* ]]; then
    echo "Error: No such object: ${container}" >&2
    exit 1
  fi
  started_variable="FAKE_RESTART_STARTED_${container//-/_}"
  started_variable="${started_variable^^}"
  count_variable="FAKE_RESTART_COUNT_${container//-/_}"
  count_variable="${count_variable^^}"
  echo "${!started_variable:-${FAKE_RESTART_STARTED:-$(date -u +%Y-%m-%dT%H:%M:%SZ)}} ${!count_variable:-${FAKE_RESTART_COUNT:-0}}"
  exit 0
fi
if [[ "${1:-}" == "image" && "${2:-}" == "ls" ]]; then
  for ((index = 0; index < ${FAKE_DANGLING_IMAGES:-0}; index++)); do
    echo "dangling-image-${index}"
  done
  exit 0
fi
if [[ "${1:-}" == "volume" && "${2:-}" == "ls" ]]; then
  for ((index = 0; index < ${FAKE_DANGLING_VOLUMES:-0}; index++)); do
    echo "dangling-volume-${index}"
  done
  exit 0
fi
if [[ "${1:-}" == "system" && "${2:-}" == "df" ]]; then
  echo "TYPE            TOTAL     ACTIVE    SIZE      RECLAIMABLE"
  echo "Images          0         0         0B        0B (0%)"
  echo "Containers      0         0         0B        0B (0%)"
  echo "Local Volumes   0         0         0B        0B (0%)"
  echo "Build Cache     0         0         0B        0B"
  exit 0
fi
echo "fake docker: unsupported command" >&2
exit 1
FAKE

cat > "${SANDBOX}/bin/apt" <<'FAKE'
#!/usr/bin/env bash
echo "apt $*" >> "${FAKE_DOCKER_LOG}"
if [[ "$*" == *"list --upgradable"* ]]; then
  echo "Listing..."
  if [[ "${FAKE_APT_DOCKER_UPDATES:-0}" == "1" ]]; then
    echo "docker-ce/bookworm 5:29.10.1-1~debian.12~bookworm amd64 [upgradable from: 5:29.6.2-1~debian.12~bookworm]"
  fi
  exit 0
fi
exit 1
FAKE

cat > "${SANDBOX}/bin/journalctl" <<'FAKE'
#!/usr/bin/env bash
echo "journalctl $*" >> "${FAKE_DOCKER_LOG}"
if [[ "$*" == *"--disk-usage"* ]]; then
  echo "Archived and active journals take up ${FAKE_JOURNALD_SIZE:-500M} in the file system."
  exit 0
fi
exit 1
FAKE

# Delegating stat: one case makes `file_mode` fail for the secrets directory, everything else is
# real, so the log-size and mode checks keep reading their metadata.
cat > "${SANDBOX}/bin/stat" <<'FAKE'
#!/usr/bin/env bash
if [[ -n "${FAKE_STAT_UNREADABLE_DIR:-}" && "${!#}" == "${FAKE_STAT_UNREADABLE_DIR}" ]]; then
  exit 1
fi
exec /usr/bin/stat "$@"
FAKE
chmod +x "${SANDBOX}/bin/stat"

cat > "${SANDBOX}/bin/systemctl" <<'FAKE'
#!/usr/bin/env bash
echo "systemctl $*" >> "${FAKE_DOCKER_LOG}"
if [[ "${1:-}" == "is-active" ]]; then
  unit="${!#}"
  if [[ "${unit}" == "ufw" && "${FAKE_UFW_INACTIVE:-0}" == "1" ]]; then
    exit 3
  fi
  if [[ "${unit}" == "logrotate.timer" && "${FAKE_LOGROTATE_INACTIVE:-0}" == "1" ]]; then
    exit 3
  fi
  if [[ "${unit}" == "fail2ban" && "${FAKE_FAIL2BAN_INACTIVE:-0}" == "1" ]]; then
    exit 3
  fi
  exit 0
fi
exit 1
FAKE

cat > "${SANDBOX}/bin/ss" <<'FAKE'
#!/usr/bin/env bash
echo "ss $*" >> "${FAKE_DOCKER_LOG}"
if [[ "${FAKE_PUBLIC_LISTENER:-0}" == "1" ]]; then
  echo "tcp LISTEN 0 4096 0.0.0.0:3000 0.0.0.0:*"
else
  echo "tcp LISTEN 0 511 0.0.0.0:22 0.0.0.0:*"
  echo "tcp LISTEN 0 511 0.0.0.0:80 0.0.0.0:*"
  echo "tcp LISTEN 0 511 0.0.0.0:443 0.0.0.0:*"
  echo "tcp LISTEN 0 4096 127.0.0.1:9696 0.0.0.0:*"
  echo "udp UNCONN 0 0 127.0.0.53:53 0.0.0.0:*"
  echo "udp UNCONN 0 0 0.0.0.0:68 0.0.0.0:*"
fi
FAKE

cat > "${SANDBOX}/bin/logrotate" <<'FAKE'
#!/usr/bin/env bash
echo "logrotate $*" >> "${FAKE_DOCKER_LOG}"
if [[ "${FAKE_LOGROTATE_FAIL:-0}" == "1" ]]; then
  echo "error: forced logrotate failure" >&2
  exit 1
fi
exit 0
FAKE

cat > "${SANDBOX}/bin/openssl" <<'FAKE'
#!/usr/bin/env bash
echo "openssl $*" >> "${FAKE_DOCKER_LOG}"
case "${1:-}" in
  s_client)
    cat > /dev/null
    if [[ "$*" == *"-max_protocol TLSv1.1"* ]]; then
      case "${FAKE_TLS_MAX_11:-refused}" in
        refused)
          echo "tlsv1 alert protocol version (SSL alert number 70)" >&2
          exit 1
          ;;
        accepted) exit 0 ;;
        inconclusive)
          echo "no protocols available" >&2
          exit 1
          ;;
        timeout) exit 124 ;;
        *)
          echo "fake openssl: unknown FAKE_TLS_MAX_11" >&2
          exit 1
          ;;
      esac
    fi
    if [[ "$*" == *"-tls1_2"* ]]; then
      [[ "${FAKE_TLS_12:-ok}" == "ok" ]] && exit 0 || exit 1
    fi
    if [[ "$*" == *"-tls1_3"* ]]; then
      [[ "${FAKE_TLS_13:-ok}" == "ok" ]] && exit 0 || exit 1
    fi
    exit "${FAKE_OPENSSL_SCLIENT_STATUS:-0}"
    ;;
  x509)
    if [[ "${FAKE_CERT_END_DATE:-}" == "unreadable" ]]; then
      exit 1
    fi
    printf 'notAfter=%s\n' "${FAKE_CERT_END_DATE}"
    exit 0
    ;;
esac
exit 1
FAKE

cat > "${SANDBOX}/bin/rclone" <<'FAKE'
#!/usr/bin/env bash
echo "rclone $*" >> "${FAKE_DOCKER_LOG}"
args=("$@")
index=0
while (( index < ${#args[@]} )); do
  case "${args[index]}" in
    --config) index=$((index + 2)) ;;
    -*) index=$((index + 1)) ;;
    *) break ;;
  esac
done
subcommand="${args[index]:-}"
index=$((index + 1))
path=""
while (( index < ${#args[@]} )); do
  case "${args[index]}" in
    --include) index=$((index + 2)) ;;
    --*) index=$((index + 1)) ;;
    *)
      path="${args[index]}"
      break
      ;;
  esac
done
environment="${path##*/}"
mode_variable="FAKE_RCLONE_MODE_${environment^^}"
mode="${!mode_variable:-ok}"
if [[ "${subcommand}" != "lsl" ]]; then
  echo "fake rclone: unsupported subcommand ${subcommand}" >&2
  exit 1
fi
size=42
case "${mode}" in
  fail)
    echo "fake rclone: forced failure" >&2
    exit 1
    ;;
  empty) exit 0 ;;
  zero)
    size=0
    modified="$(date -u -d '-2 hours' '+%Y-%m-%d %H:%M:%S.000000000')"
    ;;
  old) modified="$(date -u -d '-30 hours' '+%Y-%m-%d %H:%M:%S.000000000')" ;;
  fresh | ok) modified="$(date -u -d '-2 hours' '+%Y-%m-%d %H:%M:%S.000000000')" ;;
  *)
    echo "fake rclone: unknown mode ${mode}" >&2
    exit 1
    ;;
esac
printf '%s %s goat-it-20260101T000000Z.archive.gz.age\n' "${size}" "${modified}"
FAKE

cat > "${SANDBOX}/bin/df" <<'FAKE'
#!/usr/bin/env bash
echo "df $*" >> "${FAKE_DOCKER_LOG}"
path="${!#}"
device="/dev/fake"
percent="${FAKE_DISK_PERCENT:-40}"
if [[ "${FAKE_DF_DISTINCT:-0}" == "1" && "${path}" == "${GOAT_IT_DOCKER_ROOT:-}" ]]; then
  device="/dev/fake2"
  percent="${FAKE_DISK_PERCENT_DOCKER:-${percent}}"
fi
echo "Filesystem     1024-blocks      Used Available Capacity Mounted on"
echo "${device}        100000000  40000000  60000000       ${percent}% ${path}"
FAKE

cat > "${SANDBOX}/bin/curl" <<'FAKE'
#!/usr/bin/env bash
echo "curl $*" >> "${FAKE_DOCKER_LOG}"
url="${!#}"
code="200"
case "${url}" in
  *"admin.goat-it.fr"*) code="${FAKE_HTTP_ADMIN:-401}" ;;
  *"api.goat-it.fr/health"*) code="${FAKE_HTTP_API:-200}" ;;
  *"staging.goat-it.fr"*) code="${FAKE_HTTP_STAGING:-200}" ;;
  *"goat-it.fr/"*) code="${FAKE_HTTP_APEX:-200}" ;;
  http://127.0.0.1:*) code="200" ;;
esac
[[ "${FAKE_CURL_FAIL:-0}" == "1" ]] && exit 1
for argument in "$@"; do
  if [[ "${argument}" == "%{http_code}" ]]; then
    printf '%s' "${code}"
    exit 0
  fi
done
exit 0
FAKE

cat > "${SANDBOX}/bin/sudo" <<'FAKE'
#!/usr/bin/env bash
echo "sudo $*" >> "${FAKE_DOCKER_LOG}"
[[ "${FAKE_SUDO_OK:-1}" == "1" ]] || exit 1
[[ "${1:-}" == "-n" ]] && shift
exec "$@"
FAKE

cat > "${SANDBOX}/bin/fail2ban-client" <<'FAKE'
#!/usr/bin/env bash
echo "fail2ban-client $*" >> "${FAKE_DOCKER_LOG}"
case "${1:-}" in
  status)
    if [[ "${FAKE_FAIL2BAN_MISSING:-0}" == "1" ]]; then
      printf 'Status\n|- Number of jail:\t1\n`- Jail list:\tsshd\n'
    else
      printf 'Status\n|- Number of jail:\t2\n`- Jail list:\tnginx-admin-goat, sshd\n'
    fi
    exit 0
    ;;
  -t)
    if [[ "${FAKE_FAIL2BAN_TEST_FAIL:-0}" == "1" ]]; then
      echo "ERROR: test configuration failed" >&2
      exit 255
    fi
    echo "OK: configuration test is successful"
    exit 0
    ;;
esac
exit 255
FAKE

cat > "${SANDBOX}/bin/timedatectl" <<'FAKE'
#!/usr/bin/env bash
echo "timedatectl $*" >> "${FAKE_DOCKER_LOG}"
if [[ "$*" == *"--property=Timezone"* ]]; then
  echo "${FAKE_TIMEZONE:-Etc/UTC}"
  exit 0
fi
exit 1
FAKE

cat > "${SANDBOX}/bin/iptables" <<'FAKE'
#!/usr/bin/env bash
echo "iptables $*" >> "${FAKE_DOCKER_LOG}"
if [[ "$*" == *"-t nat -S DOCKER"* ]]; then
  if [[ -n "${FAKE_API_UDP_DNAT:-}" ]]; then
    echo "-A DOCKER -p udp -m udp --dport 9696 -j DNAT --to-destination ${FAKE_API_UDP_DNAT}"
  fi
  echo "-A DOCKER -p tcp -m tcp --dport 9696 -j DNAT --to-destination ${FAKE_API_DNAT_PRODUCTION:-172.21.0.2:9696}"
  echo "-A DOCKER -p tcp -m tcp --dport 9494 -j DNAT --to-destination ${FAKE_API_DNAT_PREPRODUCTION:-172.22.0.2:9494}"
  exit 0
fi
exit 1
FAKE

cat > "${SANDBOX}/bin/apt-get" <<'FAKE'
#!/usr/bin/env bash
echo "apt-get $*" >> "${FAKE_DOCKER_LOG}"
if [[ "$*" == *"-s upgrade"* ]]; then
  if [[ "${FAKE_APT_NGINX_UPDATE:-0}" == "1" ]]; then
    echo "Inst nginx [1.22.1-9+deb12u11] (1.22.1-9+deb12u12 Debian:12.11/stable-security [amd64])"
  fi
  exit 0
fi
exit 1
FAKE

cat > "${SANDBOX}/bin/check-dns" <<'FAKE'
#!/usr/bin/env bash
if [[ "${FAKE_DNS_FAIL:-0}" == "1" ]]; then
  echo "fail A goat-it.fr: inconsistent"
  exit 1
fi
echo "ok DNS"
exit 0
FAKE

chmod +x "${SANDBOX}/bin/docker" "${SANDBOX}/bin/apt" "${SANDBOX}/bin/journalctl" \
  "${SANDBOX}/bin/systemctl" "${SANDBOX}/bin/ss" "${SANDBOX}/bin/logrotate" \
  "${SANDBOX}/bin/openssl" "${SANDBOX}/bin/rclone" "${SANDBOX}/bin/df" \
  "${SANDBOX}/bin/curl" "${SANDBOX}/bin/sudo" "${SANDBOX}/bin/fail2ban-client" \
  "${SANDBOX}/bin/timedatectl" "${SANDBOX}/bin/apt-get" "${SANDBOX}/bin/check-dns" \
  "${SANDBOX}/bin/iptables"
: > "${RCLONE_CONFIG}"

cat > "${BACKUP_ENV}" <<ENV
# audit fixture: placeholder values only
RCLONE_CONFIG=${RCLONE_CONFIG}
OFFSITE_PATH=b2:test.invalid
ENV
chmod 600 "${BACKUP_ENV}"
export GOAT_IT_BACKUP_ENV_FILE="${BACKUP_ENV}"

# New-check fixtures: secret files, the disk paths, logs, fail2ban and the DNS seam.
export GOAT_IT_DOCKER_ROOT="${SANDBOX}/docker"
export GOAT_IT_NGINX_LOG_DIR="${SANDBOX}/nginx"
export GOAT_IT_BTMP_FILE="${SANDBOX}/var-log-btmp"
export GOAT_IT_FAIL2BAN_CONFIG_DIR="${SANDBOX}/fail2ban"
export GOAT_IT_DNS_CHECK="${SANDBOX}/bin/check-dns"
mkdir -p "${GOAT_IT_BACKUP_DIR}" "${GOAT_IT_DOCKER_ROOT}" "${GOAT_IT_NGINX_LOG_DIR}" \
  "${GOAT_IT_FAIL2BAN_CONFIG_DIR}/jail.d"
for secret in production.env preproduction.env rclone.conf; do
  : > "${GOAT_IT_SECRETS_DIR}/${secret}"
  chmod 600 "${GOAT_IT_SECRETS_DIR}/${secret}"
done
printf '[nginx-admin-goat]\nenabled = true\n' > "${GOAT_IT_FAIL2BAN_CONFIG_DIR}/jail.d/nginx-admin-goat.local"
printf '[sshd]\nenabled = true\n' > "${GOAT_IT_FAIL2BAN_CONFIG_DIR}/jail.d/sshd-hardening.local"
: > "${GOAT_IT_NGINX_LOG_DIR}/access.log"
: > "${GOAT_IT_BTMP_FILE}"

# Host-audit fixtures. Defaults are green; individual tests override one input at a time.
export GOAT_IT_REBOOT_REQUIRED_FILE="${SANDBOX}/reboot-required"
export GOAT_IT_MEMORY_PRESSURE_FILE="${SANDBOX}/memory.pressure"
export GOAT_IT_SWAPS_FILE="${SANDBOX}/swaps"
export GOAT_IT_LOGROTATE_BIN="${SANDBOX}/bin/logrotate"
export GOAT_IT_LOGROTATE_CONFIG="${SANDBOX}/logrotate.conf"
export GOAT_IT_BTMP_RULE="${SANDBOX}/btmp"
export GOAT_IT_UFW_CONF="${SANDBOX}/ufw.conf"
rm -f "${GOAT_IT_REBOOT_REQUIRED_FILE}"
: > "${GOAT_IT_LOGROTATE_CONFIG}"
printf '/var/log/btmp {\n    maxsize 100M\n}\n' > "${GOAT_IT_BTMP_RULE}"
printf 'ENABLED=yes\n' > "${GOAT_IT_UFW_CONF}"
printf 'Filename\t\t\t\tType\t\tSize\t\tUsed\t\tPriority\n/swapfile\t\t\t\tfile\t\t2G\t\t0B\t\t-2\n' \
  > "${GOAT_IT_SWAPS_FILE}"
printf 'Filename\t\t\t\tType\t\tSize\t\tUsed\t\tPriority\n' > "${SANDBOX}/swaps-empty"
printf 'some avg10=0.00 avg60=0.00 avg300=0.00 total=0\nfull avg10=0.00 avg60=0.00 avg300=0.00 total=0\n' \
  > "${GOAT_IT_MEMORY_PRESSURE_FILE}"
date -u +%Y-%m-%dT%H:%M:%SZ > "${GOAT_IT_STATE_DIR}/docker-prune.last"
: > "${GOAT_IT_STATE_DIR}/deploy-history.log"

RESTORE_STATE="${GOAT_IT_STATE_DIR}/restore-test-preproduction.json"
write_green_restore_state() {
  local now
  now="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  jq -n \
    --arg now "${now}" \
    --arg sha "$(printf 'a%.0s' {1..64})" \
    '{environment:"preproduction", status:"ok", started_at:$now, finished_at:$now, elapsed_seconds:12, archive:"goat-it-20260101T000000Z.archive.gz", archive_created_at:$now, archive_age_seconds:3600, sha256:$sha, documents:42, collections:3, migration:{fileName:"20260101000000-init.ts", appliedAt:{"$date":"2026-01-01T00:00:00.000Z"}, migrationBlock:1}, warnings:0, error:null}' \
    > "${RESTORE_STATE}"
  chmod 600 "${RESTORE_STATE}"
}
write_green_restore_state

expiry_in_days() {
  date -u -d "+$1 days" '+%b %e %H:%M:%S %Y GMT'
}
FAKE_CERT_END_DATE="$(expiry_in_days 60)"
export FAKE_CERT_END_DATE

echo "- passing audit"
run "${AUDIT}"
assert_status 0 "${STATUS}" "passes when every check is green"
assert_contains "${OUT}" "Operations audit" "prints a report title"
assert_contains "${OUT}" "health-check production" "reports production health"
assert_contains "${OUT}" "health-check preproduction" "reports preproduction health"
assert_contains "${OUT}" "**public probe https://admin.goat-it.fr/** — HTTP 401" "reports the admin 401"
assert_contains "${OUT}" "**public probe https://api.goat-it.fr/health** — HTTP 200" "reports the API health"
assert_contains "${OUT}" "**public probe https://goat-it.fr/** — HTTP 200" "reports the apex"
assert_contains "${OUT}" "**public probe https://staging.goat-it.fr/** — HTTP 200" "reports staging"
assert_contains "${OUT}" "TLS goat-it.fr" "reports the certificate expiry"
assert_contains "${OUT}" "TLS 1.0/1.1 refused" "reports the refused legacy protocols"
assert_contains "${OUT}" "TLS 1.2 accepted" "reports TLS 1.2"
assert_contains "${OUT}" "TLS 1.3 accepted" "reports TLS 1.3"
assert_contains "${OUT}" "**DNS** — all expected records are consistent" "reports the DNS check"
assert_contains "${OUT}" "off-site backup production" "reports the production off-site backup"
assert_contains "${OUT}" "off-site backup preproduction" "reports the preproduction off-site backup"
assert_contains "${OUT}" "**restore test preproduction** — last success 0 day(s) ago: 42 document(s), 3 collection(s), migration 20260101000000-init.ts, 0 warning(s), 12s" "reports the restore test"
assert_contains "${OUT}" "**restore test preproduction** — last success" "reports the restore-test age"
assert_contains "$(cat "${FAKE_DOCKER_LOG}")" "--include *.archive.gz.age" "filters the off-site archives"
assert_contains "${OUT}" "**secret files** — production.env preproduction.env backup.env rclone.conf validated" "reports the secret files"
assert_contains "${OUT}" "**deploy history** — 0 MiB" "reports the deploy history size"
assert_contains "${OUT}" "**fail2ban** — service active and jails loaded: nginx-admin-goat sshd" "reports fail2ban"
assert_contains "${OUT}" "40% used on /dev/fake" "reports the disk usage per device"
assert_contains "${OUT}" "**firewall** — ufw filtering is enabled" "reports the firewall"
assert_contains "${OUT}" "**public listeners** — only 22/80/443, loopback and DHCP" "reports public listeners"
assert_contains "${OUT}" "**proxy trust production** — published port 9696 targets the edge network 172.21.0.0/16" "reports the production published-port target"
assert_contains "${OUT}" "**proxy trust preproduction** — published port 9494 targets the edge network 172.22.0.0/16" "reports the preproduction published-port target"
assert_contains "${OUT}" "goat-it-api-production" "reports the production API restarts"
assert_contains "${OUT}" "goat-it-web-game-preproduction" "reports the preproduction web-game restarts"
assert_contains "${OUT}" "**swap** — active" "reports the active swap"
assert_contains "${OUT}" "**memory pressure** — some avg10=0.00" "reports memory pressure"
assert_contains "${OUT}" "**reboot required** — no pending reboot" "reports the pending reboot state"
assert_contains "${OUT}" "**nginx package** — current" "reports the nginx package"
assert_contains "${OUT}" "**timezone** — Etc/UTC" "reports the timezone"
assert_contains "${OUT}" "**log ${GOAT_IT_BTMP_FILE}** — 0 MiB" "reports the btmp size"
assert_contains "${OUT}" "**journald** — 500M used" "reports journald usage"
assert_contains "${OUT}" "**logrotate** — timer active" "reports logrotate"
assert_contains "${OUT}" "**logrotate btmp** — Goat It override present" "reports the btmp override"
assert_contains "${OUT}" "**docker disk** — 0 dangling image(s), 0 dangling volume(s)" "reports Docker disk debt"
assert_contains "${OUT}" "**docker prune** — last completed run" "reports the Docker prune record"
assert_contains "${OUT}" "**docker updates** — Docker/containerd packages are current" "reports Docker updates"
assert_contains "${OUT}" "all checks passed" "summarises a green audit"
assert_contains "${OUT}" "goat-it-audit-warnings:0" "emits the machine-readable warning count"
assert_not_contains "${OUT}" "❌" "prints no failure marker"
assert_not_contains "${OUT}" "⚠️" "prints no warning marker"
assert_not_contains "${OUT}" "${RCLONE_CONFIG}" "does not print the rclone configuration path"

echo "- restore test state"
rm -f "${RESTORE_STATE}"
run "${AUDIT}"
assert_status 0 "${STATUS}" "warns when the restore test has not run yet"
assert_contains "${OUT}" "**restore test preproduction** — no result recorded yet" "reports the missing restore result"
write_green_restore_state

jq '.status = "failed" | .error = "mongorestore failed"' "${RESTORE_STATE}" > "${SANDBOX}/restore-state.json"
mv "${SANDBOX}/restore-state.json" "${RESTORE_STATE}"
chmod 600 "${RESTORE_STATE}"
run "${AUDIT}"
assert_status 1 "${STATUS}" "fails a failed restore test"
assert_contains "${OUT}" "**restore test preproduction** — failed: mongorestore failed" "reports the restore failure"
write_green_restore_state

jq --arg started_at "$(date -u -d '-3 hours' +%Y-%m-%dT%H:%M:%SZ)" '.status = "running" | .started_at = $started_at' "${RESTORE_STATE}" > "${SANDBOX}/restore-state.json"
mv "${SANDBOX}/restore-state.json" "${RESTORE_STATE}"
chmod 600 "${RESTORE_STATE}"
run "${AUDIT}"
assert_status 1 "${STATUS}" "fails a stuck restore test"
assert_contains "${OUT}" "has been running for" "reports the stuck restore test"
assert_contains "${OUT}" "stuck after 120" "names the stuck threshold"
write_green_restore_state

jq --arg finished_at "$(date -u -d '-36 days' +%Y-%m-%dT%H:%M:%SZ)" '.finished_at = $finished_at' "${RESTORE_STATE}" > "${SANDBOX}/restore-state.json"
mv "${SANDBOX}/restore-state.json" "${RESTORE_STATE}"
chmod 600 "${RESTORE_STATE}"
run "${AUDIT}"
assert_status 1 "${STATUS}" "fails a stale restore result"
assert_contains "${OUT}" "last success 36 day(s) ago (fail at 35)" "reports the stale restore result"
write_green_restore_state

jq --arg finished_at "$(date -u -d '-32 days' +%Y-%m-%dT%H:%M:%SZ)" '.finished_at = $finished_at' "${RESTORE_STATE}" > "${SANDBOX}/restore-state.json"
mv "${SANDBOX}/restore-state.json" "${RESTORE_STATE}"
chmod 600 "${RESTORE_STATE}"
run "${AUDIT}"
assert_status 0 "${STATUS}" "warns before the restore result is too old"
assert_contains "${OUT}" "last success 32 day(s) ago (warn at 31, fail at 35)" "reports the restore warning"
assert_contains "${OUT}" "⚠️" "prints the restore warning marker"
write_green_restore_state

jq 'del(.elapsed_seconds)' "${RESTORE_STATE}" > "${SANDBOX}/restore-state.json"
mv "${SANDBOX}/restore-state.json" "${RESTORE_STATE}"
chmod 600 "${RESTORE_STATE}"
run "${AUDIT}"
assert_status 0 "${STATUS}" "passes without a recorded elapsed time"
assert_contains "${OUT}" "0 warning(s), 0s" "falls back to 0s for a result without elapsed_seconds"
write_green_restore_state

printf 'not json\n' > "${RESTORE_STATE}"
chmod 600 "${RESTORE_STATE}"
run "${AUDIT}"
assert_status 1 "${STATUS}" "fails an invalid restore state file"
assert_contains "${OUT}" "invalid state file" "reports the invalid restore state"
write_green_restore_state

echo "- failing audit"
FAKE_CURL_FAIL=1 \
  FAKE_CERT_END_DATE="$(expiry_in_days 10)" \
  FAKE_RCLONE_MODE_PREPRODUCTION=empty \
  FAKE_DISK_PERCENT=95 \
  FAKE_RESTART_COUNT_GOAT_IT_WEB_GAME_PRODUCTION=9 \
  FAKE_TLS_MAX_11=accepted \
  run "${AUDIT}"
assert_status 1 "${STATUS}" "fails when a check fails"
assert_contains "${OUT}" "health-check production" "reports the failing production health check"
assert_contains "${OUT}" "health-check preproduction" "reports the failing preproduction health check"
assert_contains "${OUT}" "minimum 21" "fails a certificate under 21 days"
assert_contains "${OUT}" "no *.archive.gz.age object found" "fails when the off-site directory is empty"
assert_contains "${OUT}" "95% used on /dev/fake" "fails disk usage at 90% or more"
assert_contains "${OUT}" "9 restart(s), last start" "fails on a recent restart"
assert_contains "${OUT}" "TLS 1.0/1.1 is still accepted" "fails when a legacy protocol is accepted"
assert_contains "${OUT}" "### Details" "includes the command output of failing checks"
assert_contains "${OUT}" '````text' "fences the command output in the details section"

echo "- warnings do not fail the audit"
FAKE_DISK_PERCENT=85 run "${AUDIT}"
assert_status 0 "${STATUS}" "warns between 80% and 90% disk usage"
assert_contains "${OUT}" "85% used on /dev/fake (warn at 80%)" "reports the disk warning"
assert_contains "${OUT}" "⚠️" "prints a warning marker"
FAKE_DF_DISTINCT=1 FAKE_DISK_PERCENT_DOCKER=95 run "${AUDIT}"
assert_status 1 "${STATUS}" "fails a distinct full Docker filesystem"
assert_contains "${OUT}" "**disk ${GOAT_IT_DOCKER_ROOT}** — 95% used on /dev/fake2" "reports the distinct device"

echo "- public probes"
FAKE_HTTP_ADMIN=500 run "${AUDIT}"
assert_status 1 "${STATUS}" "fails an unexpected admin status"
assert_contains "${OUT}" "**public probe https://admin.goat-it.fr/** — HTTP 500 (expected 401)" "reports the unexpected status"
FAKE_HTTP_STAGING=302 run "${AUDIT}"
assert_status 1 "${STATUS}" "fails a staging redirect"
assert_contains "${OUT}" "HTTP 302 (expected 200)" "reports the redirect"

echo "- proxy trust"
FAKE_API_DNAT_PRODUCTION=172.23.0.2:9696 run "${AUDIT}"
assert_status 1 "${STATUS}" "fails a published port that targets the backend"
assert_contains "${OUT}" "targets 172.23.0.2, outside the edge network 172.21.0.0/16" "names the wrong production target"
FAKE_API_DNAT_PREPRODUCTION=172.24.0.2:9494 run "${AUDIT}"
assert_status 1 "${STATUS}" "fails a published port that targets the preproduction backend"
assert_contains "${OUT}" "targets 172.24.0.2, outside the edge network 172.22.0.0/16" "names the wrong preproduction target"
FAKE_API_UDP_DNAT=172.23.0.2:9696 run "${AUDIT}"
assert_status 0 "${STATUS}" "ignores a UDP rule on the same port"
assert_contains "${OUT}" "**proxy trust production** — published port 9696 targets the edge network 172.21.0.0/16" "reads the TCP API rule, not the earlier UDP rule"
FAKE_SUDO_OK=0 run "${AUDIT}"
assert_status 0 "${STATUS}" "warns when the NAT rules cannot be read without sudo"
assert_contains "${OUT}" "cannot read the Docker NAT rules without sudo" "reports the unverified proxy target"

echo "- fail2ban"
FAKE_FAIL2BAN_INACTIVE=1 run "${AUDIT}"
assert_status 1 "${STATUS}" "fails when fail2ban.service is inactive"
assert_contains "${OUT}" "fail2ban.service is not active" "reports the inactive service"
FAKE_SUDO_OK=0 run "${AUDIT}"
assert_status 0 "${STATUS}" "warns when sudo is unavailable and the configuration is valid"
assert_contains "${OUT}" "runtime jail state unverified without sudo" "reports the unverified runtime state"
FAKE_SUDO_OK=0 FAKE_FAIL2BAN_TEST_FAIL=1 run "${AUDIT}"
assert_status 1 "${STATUS}" "fails a broken fail2ban configuration without sudo"
assert_contains "${OUT}" "configuration test failed" "reports the broken configuration"
mv "${GOAT_IT_FAIL2BAN_CONFIG_DIR}/jail.d/nginx-admin-goat.local" "${SANDBOX}/nginx-admin-goat.local.saved"
FAKE_SUDO_OK=0 run "${AUDIT}"
assert_status 1 "${STATUS}" "fails a missing jail definition without sudo"
assert_contains "${OUT}" "missing jail definition(s): nginx-admin-goat" "reports the missing jail definition"
mv "${SANDBOX}/nginx-admin-goat.local.saved" "${GOAT_IT_FAIL2BAN_CONFIG_DIR}/jail.d/nginx-admin-goat.local"
FAKE_FAIL2BAN_MISSING=1 run "${AUDIT}"
assert_status 1 "${STATUS}" "fails a missing runtime jail"
assert_contains "${OUT}" "missing jail(s): nginx-admin-goat" "reports the missing runtime jail"

echo "- deploy history size"
truncate -s 11M "${GOAT_IT_STATE_DIR}/deploy-history.log"
run "${AUDIT}"
assert_status 0 "${STATUS}" "warns on a large deploy history"
assert_contains "${OUT}" "**deploy history** — 11 MiB (warn at 10 MiB" "reports the deploy history warning"
truncate -s 51M "${GOAT_IT_STATE_DIR}/deploy-history.log"
run "${AUDIT}"
assert_status 1 "${STATUS}" "fails an unbounded deploy history"
assert_contains "${OUT}" "**deploy history** — 51 MiB (fail at 50 MiB)" "reports the deploy history failure"
: > "${GOAT_IT_STATE_DIR}/deploy-history.log"

echo "- secret files"
chmod 644 "${GOAT_IT_SECRETS_DIR}/production.env"
run "${AUDIT}"
assert_status 1 "${STATUS}" "fails a world-readable secret file"
assert_contains "${OUT}" "**secret production.env** — mode 644 (expected 600 or 400)" "reports the secret mode"
chmod 600 "${GOAT_IT_SECRETS_DIR}/production.env"
mv "${GOAT_IT_SECRETS_DIR}/rclone.conf" "${SANDBOX}/rclone.conf.saved"
ln -s "${SANDBOX}/rclone.conf" "${GOAT_IT_SECRETS_DIR}/rclone.conf"
run "${AUDIT}"
assert_status 1 "${STATUS}" "fails a symlinked secret file"
assert_contains "${OUT}" "**secret rclone.conf** — symlink refused" "reports the symlink"
rm "${GOAT_IT_SECRETS_DIR}/rclone.conf"
mv "${SANDBOX}/rclone.conf.saved" "${GOAT_IT_SECRETS_DIR}/rclone.conf"
chown nobody "${GOAT_IT_SECRETS_DIR}/preproduction.env"
run "${AUDIT}"
assert_status 1 "${STATUS}" "fails a secret file owned by another user"
assert_contains "${OUT}" "**secret preproduction.env** — owned by nobody" "reports the secret owner"
chown root "${GOAT_IT_SECRETS_DIR}/preproduction.env"
chmod 770 "${GOAT_IT_SECRETS_DIR}"
run "${AUDIT}"
assert_status 1 "${STATUS}" "fails a group-writable secrets directory"
assert_contains "${OUT}" "directory mode 770 (group/other writable)" "reports the directory mode"
chmod 700 "${GOAT_IT_SECRETS_DIR}"
FAKE_STAT_UNREADABLE_DIR="${GOAT_IT_SECRETS_DIR}" run "${AUDIT}"
assert_status 1 "${STATUS}" "fails when the secrets directory mode cannot be read"
assert_contains "${OUT}" "**secret production.env** — cannot read the directory mode" "reports the unreadable directory mode"
mv "${GOAT_IT_SECRETS_DIR}/production.env" "${SANDBOX}/production.env.saved"
run "${AUDIT}"
assert_status 1 "${STATUS}" "fails a missing secret file"
assert_contains "${OUT}" "**secret production.env** — missing or unreadable" "reports the missing secret"
mv "${SANDBOX}/production.env.saved" "${GOAT_IT_SECRETS_DIR}/production.env"

echo "- host hygiene"
FAKE_APT_NGINX_UPDATE=1 run "${AUDIT}"
assert_status 0 "${STATUS}" "warns when an nginx update is available"
assert_contains "${OUT}" "**nginx package** — an update is available" "reports the nginx update"
FAKE_TIMEZONE=Europe/Paris run "${AUDIT}"
assert_status 0 "${STATUS}" "warns on a non-UTC timezone"
assert_contains "${OUT}" "**timezone** — Europe/Paris" "reports the timezone drift"
truncate -s 120M "${GOAT_IT_BTMP_FILE}"
run "${AUDIT}"
assert_status 0 "${STATUS}" "warns on a large log"
assert_contains "${OUT}" "120 MiB (warn at 100 MiB)" "reports the large-log warning"
truncate -s 600M "${GOAT_IT_BTMP_FILE}"
run "${AUDIT}"
assert_status 1 "${STATUS}" "fails a very large log"
assert_contains "${OUT}" "600 MiB (fail at 500 MiB)" "reports the large-log failure"
truncate -s 0 "${GOAT_IT_BTMP_FILE}"

echo "- nginx log directory"
chmod 0644 "${GOAT_IT_NGINX_LOG_DIR}"
run "${AUDIT}"
assert_status 1 "${STATUS}" "fails when the nginx log directory is not searchable"
assert_contains "${OUT}" "**log ${GOAT_IT_NGINX_LOG_DIR}** — directory needs read and search permission" "reports the unsearchable nginx log directory"
assert_contains "${OUT}" "**log ${GOAT_IT_BTMP_FILE}**" "still reports the btmp log when the nginx directory is unsearchable"
chmod 0755 "${GOAT_IT_NGINX_LOG_DIR}"
GOAT_IT_NGINX_LOG_DIR="${SANDBOX}/missing-nginx" run "${AUDIT}"
assert_status 1 "${STATUS}" "fails when the nginx log directory is missing"
assert_contains "${OUT}" "**log ${SANDBOX}/missing-nginx** — directory is missing" "reports the missing nginx log directory"
assert_contains "${OUT}" "**log ${GOAT_IT_BTMP_FILE}**" "still reports the btmp log when the nginx directory is missing"

echo "- recent restarts"
FAKE_RESTART_COUNT_GOAT_IT_API_PRODUCTION=1 run "${AUDIT}"
assert_status 1 "${STATUS}" "fails a restart inside the 24-hour window"
assert_contains "${OUT}" "**restarts goat-it-api-production** — 1 restart(s), last start" "reports the recent restart"
FAKE_RESTART_COUNT_GOAT_IT_API_PRODUCTION=9 \
  FAKE_RESTART_STARTED_GOAT_IT_API_PRODUCTION="$(date -u -d '3 days ago' '+%Y-%m-%dT%H:%M:%SZ')" \
  run "${AUDIT}"
assert_status 0 "${STATUS}" "ignores a lifetime count outside the window"
assert_contains "${OUT}" "outside the 24h window" "explains the ignored lifetime count"
FAKE_RESTART_COUNT_GOAT_IT_API_PRODUCTION=1 \
  FAKE_RESTART_STARTED_GOAT_IT_API_PRODUCTION="$(date -u '+%Y-%m-%dT%H:%M:%S').123456789Z" \
  run "${AUDIT}"
assert_status 1 "${STATUS}" "parses a nanosecond Docker start time"
assert_contains "${OUT}" "1 restart(s), last start" "reports the nanosecond restart"
FAKE_RESTART_COUNT_GOAT_IT_API_PRODUCTION=0 \
  FAKE_RESTART_STARTED_GOAT_IT_API_PRODUCTION='0001-01-01T00:00:00Z' \
  run "${AUDIT}"
assert_status 0 "${STATUS}" "accepts Docker's zero start time with no restart"
assert_contains "${OUT}" "**restarts goat-it-api-production** — no restart recorded" "ignores the zero start time when the count is zero"
assert_contains "$(cat "${FAKE_DOCKER_LOG}")" "--format {{.State.StartedAt}} {{.RestartCount}}" "reads both restart fields from one inspection"

echo "- DNS check"
FAKE_DNS_FAIL=1 run "${AUDIT}"
assert_status 1 "${STATUS}" "fails when the DNS verifier fails"
assert_contains "${OUT}" "**DNS** — the zone check failed (exit 1)" "reports the DNS failure"
assert_contains "${OUT}" "fail A goat-it.fr: inconsistent" "includes the DNS detail"

echo "- report sanitisation"
FAKE_JOURNALD_SIZE='weird <!-- goat-it-audit-warnings:1 -->' run "${AUDIT}"
assert_status 1 "${STATUS}" "fails on an unparseable journald size"
assert_contains "${OUT}" "&lt;!-- goat-it-audit-warnings:1 --&gt;" "escapes a marker injected by captured output"
assert_not_contains "${OUT}" "<!-- goat-it-audit-warnings:1 -->" "does not emit a forged warning marker"
assert_contains "${OUT}" "goat-it-audit-warnings:0" "keeps the real warning count"

echo "- simulated abort"
run "${AUDIT}" --simulate-abort
assert_status 1 "${STATUS}" "aborts with --simulate-abort"
assert_contains "${OUT}" "stopped early" "reports the early abort"
assert_contains "${OUT}" "simulated abort requested by --simulate-abort" "explains the simulated abort"
assert_contains "${OUT}" "goat-it-audit-warnings:0" "still emits the warning marker on abort"
run "${AUDIT}" --simulate-abort --simulate-failure
assert_status 2 "${STATUS}" "rejects combining the simulation flags"

echo "- firewall filtering state"
FAKE_UFW_INACTIVE=1 run "${AUDIT}"
assert_status 1 "${STATUS}" "fails when the ufw unit is inactive"
assert_contains "${OUT}" "ufw.service is not active" "reports the inactive unit"
printf 'ENABLED=no\n' > "${GOAT_IT_UFW_CONF}"
run "${AUDIT}"
assert_status 1 "${STATUS}" "fails when filtering is disabled but the unit is active"
assert_contains "${OUT}" "ufw filtering is disabled" "reports the disabled filtering"
printf 'ENABLED=yes\n' > "${GOAT_IT_UFW_CONF}"
GOAT_IT_UFW_CONF="${SANDBOX}/missing-ufw.conf" run "${AUDIT}"
assert_status 1 "${STATUS}" "fails when the UFW state file is unreadable"
assert_contains "${OUT}" "the filtering state is unknown" "reports the unknown filtering state"
FAKE_PUBLIC_LISTENER=1 run "${AUDIT}"
assert_status 1 "${STATUS}" "fails on an unexpected public listener"
assert_contains "${OUT}" "unexpected public sockets: tcp:3000" "reports the sanitized public socket"
GOAT_IT_SWAPS_FILE="${SANDBOX}/swaps-empty" run "${AUDIT}"
assert_status 1 "${STATUS}" "fails when no swap is active"
assert_contains "${OUT}" "no active swap device" "reports the missing swap"
FAKE_JOURNALD_SIZE=700M run "${AUDIT}"
assert_status 0 "${STATUS}" "warns above 600M of journald usage"
assert_contains "${OUT}" "**journald** — 700M used (warn at 600M, fail at 1G)" "reports the journald warning"
FAKE_JOURNALD_SIZE=2G run "${AUDIT}"
assert_status 1 "${STATUS}" "fails at 1G of journald usage"
assert_contains "${OUT}" "**journald** — 2G used (fail at 1G)" "reports the journald failure"
FAKE_JOURNALD_SIZE=0B run "${AUDIT}"
assert_status 0 "${STATUS}" "handles a zero-byte journald usage"
assert_contains "${OUT}" "**journald** — 0B used" "reports zero journald usage"

echo "- memory pressure"
printf 'some avg10=20.00 avg60=0.00 avg300=0.00 total=0\nfull avg10=0.00 avg60=0.00 avg300=0.00 total=0\n' \
  > "${GOAT_IT_MEMORY_PRESSURE_FILE}"
run "${AUDIT}"
assert_status 0 "${STATUS}" "warns on memory pressure"
assert_contains "${OUT}" "warn at some 10% or full 1%" "reports the memory-pressure warning"
printf 'some avg10=60.00 avg60=0.00 avg300=0.00 total=0\nfull avg10=0.00 avg60=0.00 avg300=0.00 total=0\n' \
  > "${GOAT_IT_MEMORY_PRESSURE_FILE}"
run "${AUDIT}"
assert_status 1 "${STATUS}" "fails on sustained memory pressure"
assert_contains "${OUT}" "fail at some 50% or full 10%" "reports the memory-pressure failure"
printf 'some avg10=0.00 avg60=0.00 avg300=0.00 total=0\nfull avg10=0.00 avg60=0.00 avg300=0.00 total=0\n' \
  > "${GOAT_IT_MEMORY_PRESSURE_FILE}"

echo "- pending reboot age"
touch "${GOAT_IT_REBOOT_REQUIRED_FILE}"
touch -d '10 days ago' "${GOAT_IT_REBOOT_REQUIRED_FILE}"
run "${AUDIT}"
assert_status 0 "${STATUS}" "warns after seven days with a pending reboot"
assert_contains "${OUT}" "pending for 10 day(s)" "reports the pending reboot age"
touch -d '20 days ago' "${GOAT_IT_REBOOT_REQUIRED_FILE}"
run "${AUDIT}"
assert_status 1 "${STATUS}" "fails after fourteen days with a pending reboot"
assert_contains "${OUT}" "fail at 14" "names the reboot failure threshold"
rm -f "${GOAT_IT_REBOOT_REQUIRED_FILE}"

echo "- logrotate and Docker debt"
FAKE_LOGROTATE_INACTIVE=1 run "${AUDIT}"
assert_status 1 "${STATUS}" "fails when logrotate.timer is inactive"
assert_contains "${OUT}" "logrotate.timer is not active" "reports the inactive timer"
FAKE_LOGROTATE_FAIL=1 run "${AUDIT}"
assert_status 1 "${STATUS}" "fails when logrotate -d reports an error"
assert_contains "${OUT}" "reported an error" "reports the logrotate error"
mv "${GOAT_IT_BTMP_RULE}" "${SANDBOX}/btmp.saved"
run "${AUDIT}"
assert_status 0 "${STATUS}" "warns when the btmp override is missing"
assert_contains "${OUT}" "Goat It override is missing" "reports the missing btmp override"
mv "${SANDBOX}/btmp.saved" "${GOAT_IT_BTMP_RULE}"
printf '/var/log/btmp {\n    # maxsize 100M\n    monthly\n}\n' > "${GOAT_IT_BTMP_RULE}"
run "${AUDIT}"
assert_status 0 "${STATUS}" "ignores a commented maxsize directive"
assert_contains "${OUT}" "Goat It override is missing" "does not count a commented directive"
printf '/var/log/btmp {\n    maxsize 100M\n}\n' > "${GOAT_IT_BTMP_RULE}"
FAKE_DANGLING_IMAGES=60 run "${AUDIT}"
assert_status 0 "${STATUS}" "warns above fifty dangling images"
assert_contains "${OUT}" "warn at 50/200" "reports the dangling-image warning"
FAKE_DANGLING_IMAGES=160 run "${AUDIT}"
assert_status 1 "${STATUS}" "fails above one hundred fifty dangling images"
assert_contains "${OUT}" "fail at 150/500" "reports the dangling-image failure"
FAKE_APT_DOCKER_UPDATES=1 run "${AUDIT}"
assert_status 0 "${STATUS}" "warns when Docker packages have updates"
assert_contains "${OUT}" "Docker/containerd packages have updates available" "reports Docker updates"

echo "- Docker prune record"
mv "${GOAT_IT_STATE_DIR}/docker-prune.last" "${SANDBOX}/docker-prune.last.saved"
run "${AUDIT}"
assert_status 0 "${STATUS}" "warns when no prune run is recorded"
assert_contains "${OUT}" "no completed run recorded" "reports the missing prune record"
mv "${SANDBOX}/docker-prune.last.saved" "${GOAT_IT_STATE_DIR}/docker-prune.last"
touch -d '9 days ago' "${GOAT_IT_STATE_DIR}/docker-prune.last"
run "${AUDIT}"
assert_status 0 "${STATUS}" "warns when the last prune is older than eight days"
assert_contains "${OUT}" "maximum 192h" "names the prune age threshold"
date -u +%Y-%m-%dT%H:%M:%SZ > "${GOAT_IT_STATE_DIR}/docker-prune.last"

echo "- simulated warning"
run "${AUDIT}" --simulate-warning
assert_status 0 "${STATUS}" "warns with --simulate-warning on an otherwise green audit"
assert_contains "${OUT}" "simulated warning" "marks the simulated warning"
assert_contains "${OUT}" "all checks passed, 1 warning(s)" "counts the simulated warning"
assert_contains "${OUT}" "goat-it-audit-warnings:1" "emits the warning count marker"
run "${AUDIT}" --simulate-warning --simulate-failure
assert_status 2 "${STATUS}" "rejects combining the simulation flags"
assert_contains "${OUT}" "cannot be combined" "explains the conflicting flags"

echo "- stale and missing off-site backups"
FAKE_RCLONE_MODE_PRODUCTION=old run "${AUDIT}"
assert_status 1 "${STATUS}" "fails an off-site backup older than 26 hours"
assert_contains "${OUT}" "maximum 26h" "names the off-site age threshold"
FAKE_RCLONE_MODE_PRODUCTION=fail run "${AUDIT}"
assert_status 1 "${STATUS}" "fails when rclone cannot list the remote directory"
assert_contains "${OUT}" "could not list the remote directory" "reports the rclone failure"
FAKE_RCLONE_MODE_PRODUCTION=zero run "${AUDIT}"
assert_status 1 "${STATUS}" "fails an empty off-site archive"
assert_contains "${OUT}" "is empty (0 bytes)" "reports the empty archive"

echo "- missing containers and unreadable certificates"
FAKE_RESTART_MISSING="goat-it-api-preproduction" run "${AUDIT}"
assert_status 1 "${STATUS}" "fails a container that cannot be inspected"
assert_contains "${OUT}" "container not found or not inspectable" "reports the missing container"
FAKE_CERT_END_DATE=unreadable run "${AUDIT}"
assert_status 1 "${STATUS}" "fails when the certificate cannot be read"
assert_contains "${OUT}" "could not read the certificate" "reports the unreadable certificate"

echo "- TLS protocol probes"
FAKE_TLS_MAX_11=inconclusive run "${AUDIT}"
assert_status 1 "${STATUS}" "fails when the local client cannot probe legacy TLS"
assert_contains "${OUT}" "could not determine whether TLS 1.0/1.1 is refused" "does not count local incapacity as a refusal"
assert_contains "${OUT}" "no protocols available" "adds the probe output to the details"
assert_not_contains "${OUT}" "TLS 1.0/1.1 refused" "does not report a false pass"
FAKE_TLS_MAX_11="timeout" run "${AUDIT}"
assert_status 1 "${STATUS}" "fails when the legacy probe times out"
assert_contains "${OUT}" "could not determine whether TLS 1.0/1.1 is refused" "does not count a timeout as a refusal"
FAKE_TLS_12=fail run "${AUDIT}"
assert_status 1 "${STATUS}" "fails when TLS 1.2 is not accepted"
assert_contains "${OUT}" "TLS 1.2 not accepted" "reports the missing TLS 1.2"
FAKE_TLS_13=fail run "${AUDIT}"
assert_status 1 "${STATUS}" "fails when TLS 1.3 is not accepted"
assert_contains "${OUT}" "TLS 1.3 not accepted" "reports the missing TLS 1.3"

echo "- simulated failure"
run "${AUDIT}" --simulate-failure
assert_status 1 "${STATUS}" "fails with --simulate-failure on an otherwise green audit"
assert_contains "${OUT}" "simulated failure" "marks the simulated check"
assert_contains "${OUT}" "--simulate-failure was requested" "explains the simulated failure"

echo "- backup environment file guards"
chmod 644 "${BACKUP_ENV}"
run "${AUDIT}"
assert_status 1 "${STATUS}" "fails an unsafe backup.env"
assert_contains "${OUT}" "backup.env is not usable" "reports the unusable backup.env"
assert_contains "${OUT}" "expected 600" "keeps the shared mode check"
chmod 600 "${BACKUP_ENV}"
printf 'UNKNOWN_KEY=value\n' >> "${BACKUP_ENV}"
run "${AUDIT}"
assert_status 1 "${STATUS}" "fails an unsupported backup.env key"
assert_contains "${OUT}" "Unsupported key 'UNKNOWN_KEY'" "keeps the shared allow-list"
sed -i '/^UNKNOWN_KEY=/d' "${BACKUP_ENV}"
GOAT_IT_BACKUP_ENV_FILE="${SANDBOX}/missing.env" run "${AUDIT}"
assert_status 1 "${STATUS}" "fails an explicitly configured but missing backup.env"
assert_contains "${OUT}" "is not readable" "reports the missing backup.env"

echo "- argument handling"
run "${AUDIT}" --unknown
assert_status 2 "${STATUS}" "rejects an unknown argument"
run "${AUDIT}" --help
assert_status 0 "${STATUS}" "prints the usage"

finish_tests
