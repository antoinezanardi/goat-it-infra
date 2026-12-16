#!/usr/bin/env bash
set -euo pipefail

# Removes dangling images older than the configured age, then targets at most the configured number
# of newest dangling images by removing the oldest excess; skipped removals can leave more dangling
# images than the target. Volumes are deliberately not pruned: Docker volume prune has no age filter,
# and volumes can hold data that no container references.
# The policy is host-wide, never uses --all, and skips individual images that cannot be removed.
readonly AGE="${GOAT_IT_DOCKER_PRUNE_AGE:-336h}"
readonly MAX_IMAGES="${GOAT_IT_DOCKER_PRUNE_MAX_IMAGES:-30}"
readonly DRY_RUN="${GOAT_IT_DOCKER_PRUNE_DRY_RUN:-0}"
STATE_DIR="${GOAT_IT_STATE_DIR:-/home/debian/goat-it-state}"
readonly STATE_DIR
readonly STAMP="${GOAT_IT_DOCKER_PRUNE_STAMP:-${STATE_DIR}/docker-prune.last}"

log() {
  logger -t goat-it-docker-prune -- "$*" 2>/dev/null || true
}

[[ "${AGE}" =~ ^[1-9][0-9]*[hm]$ ]] || {
  echo "GOAT_IT_DOCKER_PRUNE_AGE must be a positive Go duration in hours or minutes, for example 336h" >&2
  exit 2
}
[[ "${MAX_IMAGES}" =~ ^[1-9][0-9]{0,5}$ ]] || {
  echo "GOAT_IT_DOCKER_PRUNE_MAX_IMAGES must be a positive integer up to 999999, for example 30" >&2
  exit 2
}
[[ "${DRY_RUN}" == "0" || "${DRY_RUN}" == "1" ]] || {
  echo "GOAT_IT_DOCKER_PRUNE_DRY_RUN must be 0 or 1" >&2
  exit 2
}
command -v docker >/dev/null 2>&1 || {
  echo "docker is required" >&2
  exit 1
}

list_dangling_images() {
  local images
  # The host runs in UTC, so Docker's "YYYY-MM-DD HH:MM:SS +0000 UTC" CreatedAt sorts as text.
  if ! images="$(docker image ls --no-trunc --filter dangling=true --format '{{.CreatedAt}}|{{.ID}}' | LC_ALL=C sort)"; then
    echo "docker image ls failed" >&2
    return 1
  fi
  printf '%s' "${images}"
}

prune_to_cap() {
  local images image_count excess excess_ids id removed=0 skipped=0
  if ! images="$(list_dangling_images)"; then
    return 1
  fi
  image_count="$(printf '%s\n' "${images}" | awk 'NF { count++ } END { print count + 0 }')"
  if (( image_count <= MAX_IMAGES )); then
    if [[ "${DRY_RUN}" == "1" ]]; then
      echo "Dangling images within the cap of ${MAX_IMAGES}"
    fi
    log "cap images=${image_count} max=${MAX_IMAGES} removed=0 skipped=0"
    return 0
  fi
  excess=$((image_count - MAX_IMAGES))
  excess_ids="$(printf '%s\n' "${images}" | awk -F '|' -v limit="${excess}" 'NR <= limit { print $2 }')"
  if [[ "${DRY_RUN}" == "1" ]]; then
    echo "Would remove up to ${excess} oldest dangling image(s) beyond the cap of ${MAX_IMAGES} after the age prune"
    log "cap dry_run images=${image_count} max=${MAX_IMAGES} excess=${excess}"
    return 0
  fi
  while IFS= read -r id; do
    [[ -n "${id}" ]] || continue
    if docker image rm "${id}" >/dev/null; then
      removed=$((removed + 1))
    else
      skipped=$((skipped + 1))
      log "skip image=${id} reason=remove-failed"
    fi
  done <<< "${excess_ids}"
  log "cap images=${image_count} max=${MAX_IMAGES} removed=${removed} skipped=${skipped}"
}

log "start age=${AGE} max_images=${MAX_IMAGES} dry_run=${DRY_RUN}"
docker system df || true

if [[ "${DRY_RUN}" == "1" ]]; then
  echo "Would run: docker image prune -f --filter until=${AGE}"
else
  docker image prune -f --filter "until=${AGE}"
fi

prune_to_cap

if [[ "${DRY_RUN}" != "1" ]]; then
  install -d -m 700 "${STATE_DIR}"
  date -u +%Y-%m-%dT%H:%M:%SZ > "${STAMP}"
  chmod 600 "${STAMP}"
fi

docker system df || true
log "done age=${AGE} max_images=${MAX_IMAGES} dry_run=${DRY_RUN}"
