#!/usr/bin/env bash
set -euo pipefail

# shellcheck source=lib/common.sh
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/lib/common.sh"

usage() {
  echo "Usage: $0 [--pull] <production|preproduction>" >&2
}

PULL=0
ENVIRONMENT_ARG=""
for arg in "$@"; do
  case "${arg}" in
    --pull) PULL=1 ;;
    -*) usage; exit 2 ;;
    *)
      [[ -z "${ENVIRONMENT_ARG}" ]] || { usage; exit 2; }
      ENVIRONMENT_ARG="${arg}"
      ;;
  esac
done
[[ -n "${ENVIRONMENT_ARG}" ]] || { usage; exit 2; }
load_environment "${ENVIRONMENT_ARG}" || { usage; exit 2; }

[[ -f "${COMPOSE_FILE}" ]] || die "Missing Compose file: ${COMPOSE_FILE}"
require_secret_file "${ENV_FILE}"
refuse_placeholders "${ENV_FILE}"
ensure_state_dir
acquire_lock "${STATE_DIR}/deploy.lock" "deploy-stack"
build_compose_command

COMMIT="$(current_commit)"
audit "deploy-stack start env=${ENVIRONMENT} commit=${COMMIT} pull=${PULL}"
finish() {
  local status=$?
  if [[ "${status}" -ne 0 ]]; then
    audit "deploy-stack FAILED env=${ENVIRONMENT} commit=${COMMIT} status=${status}"
  fi
}
trap finish EXIT

record_running_images before
"${COMPOSE[@]}" config -q
if [[ "${PULL}" -eq 1 ]]; then
  "${COMPOSE[@]}" pull "${APP_SERVICES[@]}"
fi
migrate_api
"${COMPOSE[@]}" up -d --remove-orphans --wait --wait-timeout 180
"${COMPOSE[@]}" ps
"${SCRIPT_DIR}/health-check.sh" "${ENVIRONMENT}"
record_running_images after
audit "deploy-stack ok env=${ENVIRONMENT} commit=${COMMIT}"
