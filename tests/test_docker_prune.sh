#!/usr/bin/env bash
# shellcheck source=lib.sh
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

new_sandbox
PRUNE="${REPO}/host/docker/prune.sh"
STAMP="${GOAT_IT_STATE_DIR}/docker-prune.last"

cat > "${SANDBOX}/bin/docker" <<'FAKE'
#!/usr/bin/env bash
echo "docker $*" >> "${FAKE_DOCKER_LOG}"
if [[ "${1:-}" == "system" && "${2:-}" == "df" ]]; then
  echo "TYPE            TOTAL     ACTIVE    SIZE      RECLAIMABLE"
  echo "Images          0         0         0B        0B (0%)"
  exit 0
fi
if [[ "${1:-}" == "image" && "${2:-}" == "prune" ]]; then
  exit 0
fi
echo "fake docker: unsupported command" >&2
exit 1
FAKE

cat > "${SANDBOX}/bin/logger" <<'FAKE'
#!/usr/bin/env bash
echo "logger $*" >> "${FAKE_DOCKER_LOG}"
FAKE

chmod +x "${SANDBOX}/bin/docker" "${SANDBOX}/bin/logger"

echo "- prunes dangling images by age"
run env GOAT_IT_STATE_DIR="${GOAT_IT_STATE_DIR}" GOAT_IT_DOCKER_PRUNE_AGE=720h bash "${PRUNE}"
assert_status 0 "${STATUS}" "exits successfully"
LOG="$(cat "${FAKE_DOCKER_LOG}")"
assert_contains "${LOG}" "image prune -f --filter until=720h" "uses the age filter"
assert_not_contains "${LOG}" "image prune -a" "never uses --all"
assert_not_contains "${LOG}" "volume prune" "never prunes volumes"
assert_file "${STAMP}" "records the completion time"
assert_status 600 "$(stat -c '%a' "${STAMP}")" "keeps the record private"

echo "- dry run changes nothing"
: > "${FAKE_DOCKER_LOG}"
rm -f "${STAMP}"
run env GOAT_IT_STATE_DIR="${GOAT_IT_STATE_DIR}" GOAT_IT_DOCKER_PRUNE_DRY_RUN=1 bash "${PRUNE}"
assert_status 0 "${STATUS}" "exits successfully"
assert_contains "${OUT}" "Would run: docker image prune -f --filter until=720h" "prints the command"
assert_not_contains "$(cat "${FAKE_DOCKER_LOG}")" "image prune" "does not prune"
assert_no_file "${STAMP}" "does not record a dry run"

echo "- argument validation"
run env GOAT_IT_STATE_DIR="${GOAT_IT_STATE_DIR}" GOAT_IT_DOCKER_PRUNE_AGE=30d bash "${PRUNE}"
assert_status 2 "${STATUS}" "rejects a non-Go duration age"
run env GOAT_IT_STATE_DIR="${GOAT_IT_STATE_DIR}" GOAT_IT_DOCKER_PRUNE_DRY_RUN=yes bash "${PRUNE}"
assert_status 2 "${STATUS}" "rejects an invalid dry-run value"

finish_tests
