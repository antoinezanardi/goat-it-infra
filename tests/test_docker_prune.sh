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
  [[ "${FAKE_IMAGE_PRUNE_FAIL:-0}" == "1" ]] && exit 1
  exit 0
fi
if [[ "${1:-}" == "image" && "${2:-}" == "ls" ]]; then
  [[ "${FAKE_IMAGE_LS_FAIL:-0}" == "1" ]] && exit 1
  if [[ -n "${FAKE_DANGLING_IMAGE_ROWS:-}" ]]; then
    printf '%s\n' "${FAKE_DANGLING_IMAGE_ROWS}"
  fi
  exit 0
fi
if [[ "${1:-}" == "image" && "${2:-}" == "rm" ]]; then
  id="${3:-}"
  for failed in ${FAKE_IMAGE_RM_FAIL_IDS:-}; do
    if [[ "${id}" == "${failed}" ]]; then
      echo "fake docker: image ${id} is in use" >&2
      exit 1
    fi
  done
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

echo "- prunes dangling images with default age and keeps the count under the cap"
: > "${FAKE_DOCKER_LOG}"
rm -f "${STAMP}"
ROWS=$'2026-12-16 10:00:00 +0000 UTC|img-newest2\n2026-12-10 08:00:00 +0000 UTC|img-oldest\n2026-12-16 09:00:00 +0000 UTC|img-newest1\n2026-12-14 12:00:00 +0000 UTC|img-middle'
run env -u GOAT_IT_DOCKER_PRUNE_AGE -u GOAT_IT_DOCKER_PRUNE_MAX_IMAGES \
  GOAT_IT_STATE_DIR="${GOAT_IT_STATE_DIR}" FAKE_DANGLING_IMAGE_ROWS="${ROWS}" bash "${PRUNE}"
assert_status 0 "${STATUS}" "exits successfully"
LOG="$(cat "${FAKE_DOCKER_LOG}")"
assert_contains "${LOG}" "image prune -f --filter until=336h" "uses the default 14-day age filter"
assert_contains "${LOG}" "image ls --no-trunc --filter dangling=true --format {{.CreatedAt}}|{{.ID}}" "lists full dangling image IDs by creation time"
assert_not_contains "${LOG}" "label=" "does not filter by labels"
assert_not_contains "${LOG}" "image prune -a" "never uses --all"
assert_not_contains "${LOG}" "volume prune" "never prunes volumes"
assert_not_contains "${LOG}" "image rm" "keeps fewer than thirty dangling images"
assert_file "${STAMP}" "records the completion time"
assert_status 600 "$(stat -c '%a' "${STAMP}")" "keeps the record private"

echo "- caps dangling images oldest first and honours the overrides"
: > "${FAKE_DOCKER_LOG}"
rm -f "${STAMP}"
run env GOAT_IT_STATE_DIR="${GOAT_IT_STATE_DIR}" GOAT_IT_DOCKER_PRUNE_AGE=168h \
  GOAT_IT_DOCKER_PRUNE_MAX_IMAGES=2 FAKE_DANGLING_IMAGE_ROWS="${ROWS}" bash "${PRUNE}"
assert_status 0 "${STATUS}" "exits successfully"
LOG="$(cat "${FAKE_DOCKER_LOG}")"
assert_contains "${LOG}" "image prune -f --filter until=168h" "uses the age override"
assert_before "image prune -f" "image ls --no-trunc" "runs the age prune before listing for the cap"
assert_contains "${LOG}" "image rm img-oldest" "removes the oldest excess image"
assert_contains "${LOG}" "image rm img-middle" "removes the next oldest excess image"
assert_before "image rm img-oldest" "image rm img-middle" "removes excess images oldest first"
assert_not_contains "${LOG}" "image rm img-newest1" "keeps the newest images"
assert_not_contains "${LOG}" "image rm img-newest2" "keeps the newest images"
assert_file "${STAMP}" "records the completion time"
assert_status 600 "$(stat -c '%a' "${STAMP}")" "keeps the record private"

echo "- logs and skips a dangling image that cannot be removed"
: > "${FAKE_DOCKER_LOG}"
rm -f "${STAMP}"
ROWS=$'2026-12-10 08:00:00 +0000 UTC|img-in-use\n2026-12-14 12:00:00 +0000 UTC|img-middle\n2026-12-16 09:00:00 +0000 UTC|img-newest'
run env GOAT_IT_STATE_DIR="${GOAT_IT_STATE_DIR}" GOAT_IT_DOCKER_PRUNE_MAX_IMAGES=1 \
  FAKE_DANGLING_IMAGE_ROWS="${ROWS}" FAKE_IMAGE_RM_FAIL_IDS="img-in-use" bash "${PRUNE}"
assert_status 0 "${STATUS}" "exits successfully"
LOG="$(cat "${FAKE_DOCKER_LOG}")"
assert_contains "${LOG}" "image rm img-in-use" "attempts the failed removal"
assert_contains "${LOG}" "skip image=img-in-use reason=remove-failed" "logs the skipped image"
assert_contains "${LOG}" "image rm img-middle" "continues with the remaining excess image"
assert_not_contains "${LOG}" "image rm img-newest" "keeps the newest image"
assert_file "${STAMP}" "records the completed run"

echo "- dry run changes nothing"
: > "${FAKE_DOCKER_LOG}"
rm -f "${STAMP}"
ROWS=$'2026-12-10 08:00:00 +0000 UTC|img-oldest\n2026-12-14 12:00:00 +0000 UTC|img-middle\n2026-12-16 09:00:00 +0000 UTC|img-newest'
run env GOAT_IT_STATE_DIR="${GOAT_IT_STATE_DIR}" GOAT_IT_DOCKER_PRUNE_MAX_IMAGES=2 \
  FAKE_DANGLING_IMAGE_ROWS="${ROWS}" GOAT_IT_DOCKER_PRUNE_DRY_RUN=1 bash "${PRUNE}"
assert_status 0 "${STATUS}" "exits successfully"
assert_contains "${OUT}" "Would run: docker image prune -f --filter until=336h" "prints the age command"
assert_contains "${OUT}" "Would remove up to 1 oldest dangling image(s) beyond the cap of 2 after the age prune" "prints the cap plan"
LOG="$(cat "${FAKE_DOCKER_LOG}")"
assert_not_contains "${LOG}" "image prune" "does not prune"
assert_not_contains "${LOG}" "image rm" "does not remove images"
assert_no_file "${STAMP}" "does not record a dry run"

echo "- a failed Docker command fails the run and leaves the stamp untouched"
: > "${FAKE_DOCKER_LOG}"
rm -f "${STAMP}"
run env GOAT_IT_STATE_DIR="${GOAT_IT_STATE_DIR}" FAKE_IMAGE_PRUNE_FAIL=1 bash "${PRUNE}"
assert_nonzero "${STATUS}" "fails when the age prune fails"
assert_no_file "${STAMP}" "does not record a failed age prune"
run env GOAT_IT_STATE_DIR="${GOAT_IT_STATE_DIR}" FAKE_IMAGE_LS_FAIL=1 bash "${PRUNE}"
assert_nonzero "${STATUS}" "fails when the dangling image listing fails"
assert_no_file "${STAMP}" "does not record a failed listing"

echo "- argument validation"
run env GOAT_IT_STATE_DIR="${GOAT_IT_STATE_DIR}" GOAT_IT_DOCKER_PRUNE_AGE=30d bash "${PRUNE}"
assert_status 2 "${STATUS}" "rejects a non-Go duration age"
run env GOAT_IT_STATE_DIR="${GOAT_IT_STATE_DIR}" GOAT_IT_DOCKER_PRUNE_MAX_IMAGES=0 bash "${PRUNE}"
assert_status 2 "${STATUS}" "rejects a zero image cap"
run env GOAT_IT_STATE_DIR="${GOAT_IT_STATE_DIR}" GOAT_IT_DOCKER_PRUNE_MAX_IMAGES=many bash "${PRUNE}"
assert_status 2 "${STATUS}" "rejects a non-numeric image cap"
run env GOAT_IT_STATE_DIR="${GOAT_IT_STATE_DIR}" GOAT_IT_DOCKER_PRUNE_MAX_IMAGES=9999999 bash "${PRUNE}"
assert_status 2 "${STATUS}" "rejects an out-of-range image cap"
run env GOAT_IT_STATE_DIR="${GOAT_IT_STATE_DIR}" GOAT_IT_DOCKER_PRUNE_DRY_RUN=yes bash "${PRUNE}"
assert_status 2 "${STATUS}" "rejects an invalid dry-run value"

finish_tests
