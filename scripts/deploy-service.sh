#!/usr/bin/env bash
set -euo pipefail

# shellcheck source=lib/common.sh
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/lib/common.sh"

usage() {
  echo "Usage: $0 <production|preproduction> <api|web-admin|web-game> [image-tag]" >&2
}

ENVIRONMENT_ARG="${1:-}"
SERVICE="${2:-}"
TAG="${3:-}"
if [[ -z "${ENVIRONMENT_ARG}" || -z "${SERVICE}" || $# -gt 3 ]]; then
  usage
  exit 2
fi
load_environment "${ENVIRONMENT_ARG}" || { usage; exit 2; }

case "${SERVICE}" in
  api) TAG_VARIABLE="API_TAG" ;;
  web-admin) TAG_VARIABLE="WEB_ADMIN_TAG" ;;
  web-game) TAG_VARIABLE="WEB_GAME_TAG" ;;
  *)
    echo "Unsupported service: ${SERVICE}" >&2
    usage
    exit 2
    ;;
esac

if [[ -n "${TAG}" && ! "${TAG}" =~ ^[A-Za-z0-9_][A-Za-z0-9._-]{0,127}$ ]]; then
  usage_error "Invalid image tag: ${TAG}"
fi

[[ -f "${COMPOSE_FILE}" ]] || die "Missing Compose file: ${COMPOSE_FILE}"
require_secret_file "${ENV_FILE}"
refuse_placeholders "${ENV_FILE}"
ensure_state_dir
acquire_lock "${STATE_DIR}/deploy.lock"

if [[ -n "${TAG}" ]]; then
  export "${TAG_VARIABLE}=${TAG}"
fi
build_compose_command

COMMIT="$(current_commit)"
audit "deploy-service start env=${ENVIRONMENT} service=${SERVICE} tag=${TAG:-from-env} commit=${COMMIT}"
finish() {
  local status=$?
  if [[ "${status}" -ne 0 ]]; then
    audit "deploy-service FAILED env=${ENVIRONMENT} service=${SERVICE} tag=${TAG:-from-env} status=${status}"
  fi
}
trap finish EXIT

record_running_images before
"${COMPOSE[@]}" config -q
"${COMPOSE[@]}" pull "${SERVICE}"
if [[ "${SERVICE}" == "api" ]]; then
  migrate_api
fi
"${COMPOSE[@]}" up -d --no-deps --wait --wait-timeout 180 "${SERVICE}"
"${SCRIPT_DIR}/health-check.sh" "${ENVIRONMENT}" "${SERVICE}"

# Only a healthy deployment becomes the recorded state that later config deploys will keep.
if [[ -n "${TAG}" ]]; then
  record_tag "${TAG_VARIABLE}" "${TAG}"
fi
record_running_images after
audit "deploy-service ok env=${ENVIRONMENT} service=${SERVICE} tag=${TAG:-from-env}"
