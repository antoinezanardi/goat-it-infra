#!/usr/bin/env bash
# shellcheck source=lib.sh
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

new_sandbox
AUDIT="${REPO}/scripts/operations-audit.sh"
BACKUP_ENV="${SANDBOX}/backup.env"
RCLONE_CONFIG="${SANDBOX}/rclone.conf"

# The audit only inspects restart counts with Docker; replace the shared fake with a focused one.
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
echo "fake docker: unsupported command" >&2
exit 1
FAKE

cat > "${SANDBOX}/bin/openssl" <<'FAKE'
#!/usr/bin/env bash
echo "openssl $*" >> "${FAKE_DOCKER_LOG}"
case "${1:-}" in
  s_client)
    cat > /dev/null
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

chmod +x "${SANDBOX}/bin/docker" "${SANDBOX}/bin/openssl" "${SANDBOX}/bin/rclone" "${SANDBOX}/bin/df"
: > "${RCLONE_CONFIG}"

cat > "${BACKUP_ENV}" <<ENV
# audit fixture: placeholder values only
RCLONE_CONFIG=${RCLONE_CONFIG}
OFFSITE_PATH=b2:test.invalid
ENV
chmod 600 "${BACKUP_ENV}"
export GOAT_IT_BACKUP_ENV_FILE="${BACKUP_ENV}"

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
assert_contains "${OUT}" "off-site backup production" "reports the production off-site backup"
assert_contains "${OUT}" "off-site backup preproduction" "reports the preproduction off-site backup"
assert_contains "${OUT}" "disk /" "reports disk usage"
assert_contains "${OUT}" "goat-it-api-production" "reports the production API restarts"
assert_contains "${OUT}" "goat-it-web-game-preproduction" "reports the preproduction web-game restarts"
assert_contains "${OUT}" "all checks passed" "summarises a green audit"
assert_not_contains "${OUT}" "❌" "prints no failure marker"
assert_not_contains "${OUT}" "${RCLONE_CONFIG}" "does not print the rclone configuration path"

echo "- failing audit"
FAKE_CURL_FAIL=1 \
  FAKE_CERT_END_DATE="$(expiry_in_days 10)" \
  FAKE_RCLONE_MODE_PREPRODUCTION=empty \
  FAKE_DISK_PERCENT=95 \
  FAKE_RESTART_COUNT_GOAT_IT_WEB_GAME_PRODUCTION=9 \
  run "${AUDIT}"
assert_status 1 "${STATUS}" "fails when a check fails"
assert_contains "${OUT}" "health-check production" "reports the failing production health check"
assert_contains "${OUT}" "health-check preproduction" "reports the failing preproduction health check"
assert_contains "${OUT}" "minimum 21" "fails a certificate under 21 days"
assert_contains "${OUT}" "no object found" "fails when the off-site directory is empty"
assert_contains "${OUT}" "95% used" "fails disk usage at 90% or more"
assert_contains "${OUT}" "9 restart(s) (maximum 5)" "fails above the restart threshold"
assert_contains "${OUT}" "### Details" "includes the command output of failing checks"
assert_contains "${OUT}" '```text' "fences the command output in the details section"

echo "- warnings do not fail the audit"
FAKE_DISK_PERCENT=85 run "${AUDIT}"
assert_status 0 "${STATUS}" "warns between 80% and 90% disk usage"
assert_contains "${OUT}" "85% used (warn at 80%)" "reports the disk warning"
assert_contains "${OUT}" "⚠️" "prints a warning marker"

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
