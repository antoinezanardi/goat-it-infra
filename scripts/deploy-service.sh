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
  reject_audit "invalid-arguments"
  usage
  exit 2
fi
load_environment "${ENVIRONMENT_ARG}" || {
  reject_audit "invalid-environment"
  usage
  exit 2
}

case "${SERVICE}" in
  api) TAG_VARIABLE="API_TAG" ;;
  web-admin) TAG_VARIABLE="WEB_ADMIN_TAG" ;;
  web-game) TAG_VARIABLE="WEB_GAME_TAG" ;;
  *)
    reject_audit "invalid-service"
    echo "Unsupported service: ${SERVICE}" >&2
    usage
    exit 2
    ;;
esac

if [[ -n "${TAG}" && ! "${TAG}" =~ ^[A-Za-z0-9_][A-Za-z0-9._-]{0,127}$ ]]; then
  reject_audit "invalid-tag" "service=${SERVICE}"
  usage_error "Invalid image tag."
fi
if [[ "${ENVIRONMENT}" == "production" && -n "${TAG}" && ! "${TAG}" =~ ${PRODUCTION_TAG_PATTERN} ]]; then
  reject_audit "production-tag-policy" "service=${SERVICE}"
  usage_error "Production images must use a vX.Y.Z release tag (docs/runbook.md section 2)."
fi

WAIT_TIMEOUT="${GOAT_IT_DEPLOY_WAIT_TIMEOUT:-180}"
if [[ ! "${WAIT_TIMEOUT}" =~ ^[1-9][0-9]*$ ]]; then
  reject_audit "invalid-wait-timeout"
  usage_error "GOAT_IT_DEPLOY_WAIT_TIMEOUT must be a positive integer"
fi
readonly WAIT_TIMEOUT

[[ -f "${COMPOSE_FILE}" ]] || die "Missing Compose file: ${COMPOSE_FILE}"
require_secret_file "${ENV_FILE}" "${SECRETS_DIR}"
refuse_placeholders "${ENV_FILE}"
validate_api_keys "${ENV_FILE}"
validate_cors_origin "${ENV_FILE}"
validate_mongodb_credentials "${ENV_FILE}"
ensure_state_dir
acquire_lock "${STATE_DIR}/deploy.lock" "deploy-service"

if [[ -n "${TAG}" ]]; then
  export "${TAG_VARIABLE}=${TAG}"
  build_compose_command "${TAG_VARIABLE}"
else
  build_compose_command
fi
if [[ "${ENVIRONMENT}" == "production" ]]; then
  validate_production_app_images "${SERVICE}"
fi
require_service_network_layout

# Capture the exact image that is running now, before a pull can move a mutable tag. The rollback
# reference is the registry manifest digest, not the Docker image ID: <tag>@sha256:<manifest> is
# accepted by Compose, while an image ID appended to a tag is not a valid registry reference.
# The digest is resolved through the container image ID, because the local tag may already point to a
# newer image; a previous rollback already produced a digest-pinned reference, keep it as it is.
PREVIOUS_CONTAINER="$(service_container "${SERVICE}" || true)"
PREVIOUS_IMAGE_ID=""
if [[ -n "${PREVIOUS_CONTAINER}" ]]; then
  PREVIOUS_IMAGE_ID="$(docker inspect --format '{{.Image}}' "${PREVIOUS_CONTAINER}" 2>/dev/null || true)"
fi
PREVIOUS_IMAGE="$(running_service_image "${SERVICE}" || true)"
PREVIOUS_TAG=""
PREVIOUS_DIGEST=""
PREVIOUS_REF=""
if [[ -n "${PREVIOUS_IMAGE}" && "${PREVIOUS_IMAGE}" == *"@"* ]]; then
  previous_digest="${PREVIOUS_IMAGE##*@}"
  previous_tag="$(image_tag_from_reference "${PREVIOUS_IMAGE}")" || previous_tag=""
  if [[ "${previous_digest}" =~ ^sha256:[0-9a-f]{64}$ && "${previous_tag}" =~ ^[A-Za-z0-9_][A-Za-z0-9._-]{0,127}$ ]]; then
    PREVIOUS_TAG="${previous_tag}"
    PREVIOUS_DIGEST="${previous_digest}"
    PREVIOUS_REF="${PREVIOUS_IMAGE}"
  fi
elif [[ -n "${PREVIOUS_IMAGE}" ]]; then
  previous_tag="${PREVIOUS_IMAGE##*:}"
  if [[ "${previous_tag}" =~ ^[A-Za-z0-9_][A-Za-z0-9._-]{0,127}$ ]]; then
    previous_digest="$(image_id_manifest_digest "${PREVIOUS_IMAGE_ID}" || true)"
    if [[ -z "${previous_digest}" ]]; then
      previous_digest="$(image_manifest_digest "${PREVIOUS_IMAGE}")"
    fi
    if [[ -n "${previous_digest}" ]]; then
      PREVIOUS_TAG="${previous_tag}"
      PREVIOUS_DIGEST="${previous_digest}"
      PREVIOUS_REF="${PREVIOUS_IMAGE}@${previous_digest}"
    fi
  fi
fi

COMMIT="$(current_commit)"
audit "deploy-service start env=${ENVIRONMENT} service=${SERVICE} tag=${TAG:-from-env} commit=${COMMIT}"
finish() {
  local status=$?
  if [[ "${status}" -ne 0 ]]; then
    audit "deploy-service FAILED env=${ENVIRONMENT} service=${SERVICE} tag=${TAG:-from-env} status=${status}"
  fi
}
trap finish EXIT

# The rollback is attempted only for a failed post-deploy gate. One attempt, never recursive.
rollback_or_skip() {
  local reason="$1" rollback_tag migration_reason

  if [[ "${SERVICE}" == "api" && "${MIGRATIONS_APPLIED}" != "0" ]]; then
    migration_reason="migrations-applied"
    if [[ "${MIGRATIONS_APPLIED}" == "-1" ]]; then
      migration_reason="migrations-status-unknown"
    fi
    echo "Deploy gate failed for ${SERVICE} (${reason}); rollback skipped: ${MIGRATIONS_APPLIED} migration(s) applied or unknown." >&2
    audit "rollback skipped env=${ENVIRONMENT} service=${SERVICE} reason=${migration_reason} applied=${MIGRATIONS_APPLIED} failed=${TARGET_REF}"
    exit 1
  fi

  if [[ -z "${PREVIOUS_IMAGE}" ]]; then
    echo "Deploy gate failed for ${SERVICE} (${reason}); rollback skipped: no previous container." >&2
    audit "rollback skipped env=${ENVIRONMENT} service=${SERVICE} reason=no-previous-container failed=${TARGET_REF}"
    exit 1
  fi

  if [[ -z "${PREVIOUS_TAG}" ]]; then
    echo "Deploy gate failed for ${SERVICE} (${reason}); rollback skipped: no previous tag for ${PREVIOUS_IMAGE}." >&2
    audit "rollback skipped env=${ENVIRONMENT} service=${SERVICE} reason=no-previous-tag previous=${PREVIOUS_IMAGE} failed=${TARGET_REF}"
    exit 1
  fi

  if [[ -z "${PREVIOUS_DIGEST}" ]]; then
    echo "Deploy gate failed for ${SERVICE} (${reason}); rollback skipped: no registry digest for ${PREVIOUS_IMAGE}." >&2
    audit "rollback skipped env=${ENVIRONMENT} service=${SERVICE} reason=no-previous-digest previous=${PREVIOUS_IMAGE} failed=${TARGET_REF}"
    exit 1
  fi

  rollback_tag="${PREVIOUS_TAG}@${PREVIOUS_DIGEST}"
  echo "Deploy gate failed for ${SERVICE} (${reason}); rolling back to ${PREVIOUS_REF}..." >&2
  audit "rollback start env=${ENVIRONMENT} service=${SERVICE} failed=${TARGET_REF} previous=${PREVIOUS_REF}"

  export "${TAG_VARIABLE}=${rollback_tag}"
  # Rebuild the command so this rollback tag survives the env-file clearing in build_compose_command.
  build_compose_command "${TAG_VARIABLE}"
  if ! "${COMPOSE[@]}" up -d --no-deps --wait --wait-timeout "${WAIT_TIMEOUT}" "${SERVICE}"; then
    echo "Rollback of ${SERVICE} FAILED (compose); manual intervention required." >&2
    audit "rollback FAILED env=${ENVIRONMENT} service=${SERVICE} previous=${PREVIOUS_REF} reason=compose"
    exit 1
  fi
  if ! "${SCRIPT_DIR}/health-check.sh" "${ENVIRONMENT}" "${SERVICE}"; then
    echo "Rollback of ${SERVICE} FAILED (health); manual intervention required." >&2
    audit "rollback FAILED env=${ENVIRONMENT} service=${SERVICE} previous=${PREVIOUS_REF} reason=health"
    exit 1
  fi

  echo "Rollback of ${SERVICE} succeeded; the deploy remains failed (the broker stays red)." >&2
  audit "rollback ok env=${ENVIRONMENT} service=${SERVICE} previous=${PREVIOUS_REF} health=pass"
  exit 1
}

record_running_images before
"${COMPOSE[@]}" config -q
"${COMPOSE[@]}" pull "${SERVICE}"

# Resolve the image Compose will use, after the pull and before any migration or recreation: the
# production state is never recorded without a digest, and a failed resolution stops the deploy
# before it changes anything.
TARGET_IMAGE="$("${COMPOSE[@]}" config --images 2>/dev/null | grep -F "goat-it-${SERVICE}:" | head -n 1 || true)"
TARGET_DIGEST=""
if [[ -n "${TARGET_IMAGE}" ]]; then
  if [[ "${TARGET_IMAGE}" == *"@"* ]]; then
    TARGET_DIGEST="${TARGET_IMAGE##*@}"
  else
    TARGET_DIGEST="$(image_manifest_digest "${TARGET_IMAGE}")"
  fi
fi
if [[ -z "${TARGET_DIGEST}" ]]; then
  reject_audit "digest-unresolved" "service=${SERVICE}"
  die "Cannot resolve the registry digest of ${TARGET_IMAGE:-the ${SERVICE} image}; refusing to deploy without it"
fi
if [[ -z "${TARGET_IMAGE}" ]]; then
  TARGET_REF="unknown"
elif [[ "${TARGET_IMAGE}" == *"@"* ]]; then
  TARGET_REF="${TARGET_IMAGE}"
else
  TARGET_REF="${TARGET_IMAGE}${TARGET_DIGEST:+@${TARGET_DIGEST}}"
fi

if [[ "${SERVICE}" == "api" ]]; then
  migrate_api --service
fi

if ! "${COMPOSE[@]}" up -d --no-deps --wait --wait-timeout "${WAIT_TIMEOUT}" "${SERVICE}"; then
  rollback_or_skip "compose"
fi
if ! "${SCRIPT_DIR}/health-check.sh" "${ENVIRONMENT}" "${SERVICE}"; then
  rollback_or_skip "health"
fi

# Only a healthy deployment becomes the recorded state that later config deploys will keep. The
# digest is recorded next to the tag so a production config deploy can refuse a moved tag instead
# of silently changing the running image.
RUNNING_TAG="$(image_tag_from_reference "${TARGET_IMAGE}" || true)"
if [[ -z "${RUNNING_TAG}" ]]; then
  RUNNING_TAG="${TAG}"
fi
if [[ -z "${RUNNING_TAG}" ]]; then
  die "Cannot resolve the deployed ${SERVICE} image tag from Compose"
fi
record_image_state "${TAG_VARIABLE}" "${RUNNING_TAG}" "${TARGET_DIGEST}"
record_running_images after
audit "deploy-service ok env=${ENVIRONMENT} service=${SERVICE} tag=${RUNNING_TAG} digest=${TARGET_DIGEST}"
