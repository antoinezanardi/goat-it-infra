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
    -*)
      reject_audit "invalid-arguments"
      usage
      exit 2
      ;;
    *)
      if [[ -n "${ENVIRONMENT_ARG}" ]]; then
        reject_audit "invalid-arguments"
        usage
        exit 2
      fi
      ENVIRONMENT_ARG="${arg}"
      ;;
  esac
done
if [[ -z "${ENVIRONMENT_ARG}" ]]; then
  reject_audit "invalid-arguments"
  usage
  exit 2
fi
load_environment "${ENVIRONMENT_ARG}" || {
  reject_audit "invalid-environment"
  usage
  exit 2
}

WAIT_TIMEOUT="${GOAT_IT_DEPLOY_WAIT_TIMEOUT:-180}"
if [[ ! "${WAIT_TIMEOUT}" =~ ^[1-9][0-9]*$ ]]; then
  reject_audit "invalid-wait-timeout"
  usage_error "GOAT_IT_DEPLOY_WAIT_TIMEOUT must be a positive integer"
fi
readonly WAIT_TIMEOUT
FIRST_BOOT_TIMEOUT="${GOAT_IT_DEPLOY_FIRST_BOOT_TIMEOUT:-120}"
if [[ ! "${FIRST_BOOT_TIMEOUT}" =~ ^[1-9][0-9]*$ ]]; then
  reject_audit "invalid-first-boot-timeout"
  usage_error "GOAT_IT_DEPLOY_FIRST_BOOT_TIMEOUT must be a positive integer"
fi
readonly FIRST_BOOT_TIMEOUT

[[ -f "${COMPOSE_FILE}" ]] || die "Missing Compose file: ${COMPOSE_FILE}"
require_secret_file "${ENV_FILE}" "${SECRETS_DIR}"
refuse_placeholders "${ENV_FILE}"
validate_api_keys "${ENV_FILE}"
validate_cors_origin "${ENV_FILE}"
validate_mongodb_credentials "${ENV_FILE}"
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

# Refuse a subnet collision with the co-located project before creating or recreating a network.
"${SCRIPT_DIR}/check-network-subnets.sh" "${ENVIRONMENT}"

# A Compose change that moves the MongoDB image is a deliberate, documented operation: it can run
# the new binaries at the old FCV, and raising the FCV is not reversible. An ordinary config deploy
# must refuse it rather than apply it silently.
check_mongodb_image_change() {
  local target running containers
  target="$("${COMPOSE[@]}" config --images 2>/dev/null | grep -E '^mongo:' | head -n 1 || true)"
  [[ -n "${target}" ]] || die "Cannot resolve the MongoDB image from Compose"
  if ! running="$(docker inspect --format '{{.Config.Image}}' "${MONGO_CONTAINER}" 2>/dev/null)"; then
    if ! containers="$(docker ps -a --filter "name=${MONGO_CONTAINER}" --format '{{.Names}}' 2>/dev/null)"; then
      audit "mongodb-change refused env=${ENVIRONMENT} reason=docker-unavailable target=${target}"
      die "Cannot inspect Docker while checking the MongoDB image; refusing to deploy."
    fi
    if ! grep -Fxq "${MONGO_CONTAINER}" <<< "${containers}"; then
      audit "mongodb-change skipped env=${ENVIRONMENT} reason=no-mongodb-container target=${target}"
      return 0
    fi
    audit "mongodb-change refused env=${ENVIRONMENT} reason=inspect-failed target=${target}"
    die "Cannot read the running MongoDB image; refusing to change it blindly."
  fi
  [[ "$(image_identity "${target}")" == "$(image_identity "${running}")" ]] && return 0
  if [[ "${GOAT_IT_ALLOW_MONGODB_CHANGE:-0}" == "1" ]]; then
    audit "mongodb-change allowed env=${ENVIRONMENT} from=${running} to=${target}"
    return 0
  fi
  audit "mongodb-change refused env=${ENVIRONMENT} from=${running} to=${target}"
  die "The Compose MongoDB image changed (${running} -> ${target}). Follow docs/runbook.md section 7 (MongoDB backups and version changes) and set GOAT_IT_ALLOW_MONGODB_CHANGE=1 for the planned deploy."
}

record_running_images before
"${COMPOSE[@]}" config -q
if [[ "${ENVIRONMENT}" == "production" ]]; then
  validate_production_app_images ""
fi
check_mongodb_image_change
if [[ "${PULL}" -eq 1 ]]; then
  "${COMPOSE[@]}" pull "${APP_SERVICES[@]}"
fi
if [[ "${ENVIRONMENT}" == "production" ]]; then
  verify_production_image_digests
fi
migrate_api --allow-first-boot
if [[ "${MIGRATIONS_SKIPPED_NO_MONGODB}" -eq 1 ]]; then
  # Fresh host: create MongoDB alone first, provision the application user with the root
  # credentials created by the image, then take the first backup and apply the initial
  # migrations before the API is started against an empty schema.
  "${COMPOSE[@]}" up -d --no-deps --wait --wait-timeout "${FIRST_BOOT_TIMEOUT}" mongodb
  "${SCRIPT_DIR}/ensure-mongodb-app-user.sh" "${ENVIRONMENT}" --lock-held
  migrate_api
fi
audit "deploy-stack up env=${ENVIRONMENT} commit=${COMMIT} wait=${WAIT_TIMEOUT}s"
"${COMPOSE[@]}" up -d --remove-orphans --wait --wait-timeout "${WAIT_TIMEOUT}"
"${COMPOSE[@]}" ps
"${SCRIPT_DIR}/health-check.sh" "${ENVIRONMENT}"
record_running_images after
audit "deploy-stack ok env=${ENVIRONMENT} commit=${COMMIT}"
