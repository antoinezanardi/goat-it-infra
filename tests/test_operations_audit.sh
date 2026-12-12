#!/usr/bin/env bash
# shellcheck source=lib.sh
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

new_sandbox
AUDIT="${REPO}/scripts/operations-audit.sh"
BACKUP_ENV="${SANDBOX}/backup.env"
RCLONE_CONFIG="${SANDBOX}/rclone.conf"

# The audit inspects restart counts, Docker disk usage and the dangling counts.
cat > "${SANDBOX}/bin/docker" <<'FAKE'
#!/usr/bin/env bash
echo "docker $*" >> "${FAKE_DOCKER_LOG}"
if [[ "${1:-}" == "inspect" && "$*" == *RestartCount* ]]; then
  container="${!#}"
  if [[ " ${FAKE_RESTART_MISSING:-} " == *" ${container} "* ]]; then
    echo "Error: No such object: ${container}" >&2
    exit 1
  fi
  variable="FAKE_RESTART_COUNT_${container//-/_}"
  variable="${variable^^}"
  echo "${!variable:-${FAKE_RESTART_COUNT:-0}}"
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
path="${args[index]:-}"
environment="${path##*/}"
mode_variable="FAKE_RCLONE_MODE_${environment^^}"
mode="${!mode_variable:-ok}"
if [[ "${subcommand}" != "lsl" ]]; then
  echo "fake rclone: unsupported subcommand ${subcommand}" >&2
  exit 1
fi
case "${mode}" in
  fail)
    echo "fake rclone: forced failure" >&2
    exit 1
    ;;
  empty) exit 0 ;;
  old) modified="$(date -u -d '-30 hours' '+%Y-%m-%d %H:%M:%S.000000000')" ;;
  fresh | ok) modified="$(date -u -d '-2 hours' '+%Y-%m-%d %H:%M:%S.000000000')" ;;
  *)
    echo "fake rclone: unknown mode ${mode}" >&2
    exit 1
    ;;
esac
printf '42 %s goat-it-20260101T000000Z.archive.gz.age\n' "${modified}"
FAKE

cat > "${SANDBOX}/bin/df" <<'FAKE'
#!/usr/bin/env bash
echo "Filesystem     1024-blocks      Used Available Capacity Mounted on"
echo "/dev/fake        100000000  40000000  60000000       ${FAKE_DISK_PERCENT:-40}% /"
FAKE

chmod +x "${SANDBOX}/bin/docker" "${SANDBOX}/bin/apt" "${SANDBOX}/bin/journalctl" \
  "${SANDBOX}/bin/systemctl" "${SANDBOX}/bin/ss" "${SANDBOX}/bin/logrotate" \
  "${SANDBOX}/bin/openssl" "${SANDBOX}/bin/rclone" "${SANDBOX}/bin/df"
: > "${RCLONE_CONFIG}"

cat > "${BACKUP_ENV}" <<ENV
# audit fixture: placeholder values only
RCLONE_CONFIG=${RCLONE_CONFIG}
OFFSITE_PATH=b2:test.invalid
ENV
chmod 600 "${BACKUP_ENV}"
export GOAT_IT_BACKUP_ENV_FILE="${BACKUP_ENV}"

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
assert_contains "${OUT}" "TLS goat-it.fr" "reports the certificate expiry"
assert_contains "${OUT}" "TLS 1.0/1.1 refused" "reports the refused legacy protocols"
assert_contains "${OUT}" "TLS 1.2 accepted" "reports TLS 1.2"
assert_contains "${OUT}" "TLS 1.3 accepted" "reports TLS 1.3"
assert_contains "${OUT}" "off-site backup production" "reports the production off-site backup"
assert_contains "${OUT}" "off-site backup preproduction" "reports the preproduction off-site backup"
assert_contains "${OUT}" "disk /" "reports disk usage"
assert_contains "${OUT}" "**firewall** — ufw filtering is enabled" "reports the firewall"
assert_contains "${OUT}" "**public listeners** — only 22/80/443, loopback and DHCP" "reports public listeners"
assert_contains "${OUT}" "goat-it-api-production" "reports the production API restarts"
assert_contains "${OUT}" "goat-it-web-game-preproduction" "reports the preproduction web-game restarts"
assert_contains "${OUT}" "**swap** — active" "reports the active swap"
assert_contains "${OUT}" "**memory pressure** — some avg10=0.00" "reports memory pressure"
assert_contains "${OUT}" "**reboot required** — no pending reboot" "reports the pending reboot state"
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
assert_contains "${OUT}" "no object found" "fails when the off-site directory is empty"
assert_contains "${OUT}" "95% used" "fails disk usage at 90% or more"
assert_contains "${OUT}" "9 restart(s) (maximum 5)" "fails above the restart threshold"
assert_contains "${OUT}" "TLS 1.0/1.1 is still accepted" "fails when a legacy protocol is accepted"
assert_contains "${OUT}" "### Details" "includes the command output of failing checks"
assert_contains "${OUT}" '```text' "fences the command output in the details section"

echo "- warnings do not fail the audit"
FAKE_DISK_PERCENT=85 run "${AUDIT}"
assert_status 0 "${STATUS}" "warns between 80% and 90% disk usage"
assert_contains "${OUT}" "85% used (warn at 80%)" "reports the disk warning"
assert_contains "${OUT}" "⚠️" "prints a warning marker"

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
