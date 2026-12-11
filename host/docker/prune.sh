#!/usr/bin/env bash
set -euo pipefail

# Removes dangling images older than the configured age. Volumes are deliberately not pruned:
# Docker volume prune has no age filter, and volumes can hold data that no container references.
readonly AGE="${GOAT_IT_DOCKER_PRUNE_AGE:-720h}"
readonly DRY_RUN="${GOAT_IT_DOCKER_PRUNE_DRY_RUN:-0}"
STATE_DIR="${GOAT_IT_STATE_DIR:-/home/debian/goat-it-state}"
readonly STATE_DIR
readonly STAMP="${GOAT_IT_DOCKER_PRUNE_STAMP:-${STATE_DIR}/docker-prune.last}"

log() {
  logger -t goat-it-docker-prune -- "$*" 2>/dev/null || true
}

[[ "${AGE}" =~ ^[1-9][0-9]*[hm]$ ]] || {
  echo "GOAT_IT_DOCKER_PRUNE_AGE must be a positive Go duration in hours or minutes, for example 720h" >&2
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

log "start age=${AGE} dry_run=${DRY_RUN}"
docker system df || true

if [[ "${DRY_RUN}" == "1" ]]; then
  echo "Would run: docker image prune -f --filter until=${AGE}"
else
  docker image prune -f --filter "until=${AGE}"
  install -d -m 700 "${STATE_DIR}"
  date -u +%Y-%m-%dT%H:%M:%SZ > "${STAMP}"
  chmod 600 "${STAMP}"
fi

docker system df || true
log "done age=${AGE} dry_run=${DRY_RUN}"
