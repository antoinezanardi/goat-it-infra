#!/usr/bin/env bash
set -euo pipefail

# shellcheck source=lib/common.sh
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/lib/common.sh"

usage() {
  echo "Usage: $0 <production|preproduction>" >&2
}

if [[ $# -ne 1 ]]; then
  usage
  exit 2
fi
load_environment "$1" || { usage; exit 2; }

command -v jq > /dev/null 2>&1 || die "jq is required for the MongoDB authentication preparation"
require_secret_file "${ENV_FILE}" "${SECRETS_DIR}"
refuse_placeholders "${ENV_FILE}"
validate_mongodb_credentials "${ENV_FILE}"
ensure_state_dir
acquire_lock "${STATE_DIR}/deploy.lock" "prepare-mongodb-auth"

api_was_running=0
restore_api() {
  local status=$?
  if [[ "${api_was_running}" -eq 1 ]]; then
    if ! docker start "${API_CONTAINER}" > /dev/null 2>&1; then
      syslog_note "auth-prep api-restart-failed env=${ENVIRONMENT}"
      echo "Warning: could not restart ${API_CONTAINER}; start it or deploy the stack." >&2
    fi
  fi
  if (( status != 0 )); then
    audit "auth-prep FAILED env=${ENVIRONMENT} status=${status}"
  fi
}
trap restore_api EXIT

audit "auth-prep start env=${ENVIRONMENT}"

if ! mongo_health="$(docker inspect --format '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' "${MONGO_CONTAINER}" 2> /dev/null)"; then
  reject_audit "mongodb-auth-prep-refused" "detail=mongo-inspect-failed"
  die "Cannot inspect MongoDB container ${MONGO_CONTAINER}"
fi
if [[ "${mongo_health}" != "healthy" ]]; then
  reject_audit "mongodb-auth-prep-refused" "detail=mongo-unhealthy"
  die "MongoDB container ${MONGO_CONTAINER} is not healthy (status: ${mongo_health:-unknown})"
fi

mongo_auth_status=0
mongodb_auth_enabled || mongo_auth_status=$?
case "${mongo_auth_status}" in
  0)
    reject_audit "mongodb-auth-prep-refused" "detail=already-authenticated"
    die "MongoDB on ${MONGO_CONTAINER} is already running with authentication"
    ;;
  1)
    ;;
  *)
    reject_audit "mongodb-auth-prep-refused" "detail=auth-state-unreadable"
    die "Cannot read the MongoDB authentication state on ${MONGO_CONTAINER}"
    ;;
esac

if ! users_output="$(docker exec "${MONGO_CONTAINER}" mongosh --nodb --quiet --eval '
  const admin = connect("mongodb://127.0.0.1:27017/admin");
  const count = admin.getSiblingDB("admin").getUsers().length + admin.getSiblingDB("goat-it").getUsers().length;
  print(count === 0 ? "empty" : "present");
' 2>&1)"; then
  reject_audit "mongodb-auth-prep-refused" "detail=users-unreadable"
  die "Cannot read the MongoDB users on ${MONGO_CONTAINER}: ${users_output}"
fi
if [[ "$(printf '%s\n' "${users_output}" | tail -n 1)" != "empty" ]]; then
  reject_audit "mongodb-auth-prep-refused" "detail=users-exist"
  die "MongoDB on ${MONGO_CONTAINER} already contains users; refusing to create them again"
fi

if [[ "$(docker inspect --format '{{.State.Running}}' "${API_CONTAINER}" 2> /dev/null || printf 'false')" == "true" ]]; then
  api_was_running=1
  docker stop "${API_CONTAINER}" > /dev/null
  audit "auth-prep api-stopped env=${ENVIRONMENT}"
fi

if ! "${SCRIPT_DIR}/backup-mongodb.sh" "${ENVIRONMENT}"; then
  audit "auth-prep backup-failed env=${ENVIRONMENT}"
  die "The pre-migration backup failed; no user was created"
fi

root_user="$(env_file_value "${ENV_FILE}" MONGODB_ROOT_USERNAME)"
root_password="$(env_file_value "${ENV_FILE}" MONGODB_ROOT_PASSWORD)"
app_user="$(env_file_value "${ENV_FILE}" MONGODB_USERNAME)"
app_password="$(env_file_value "${ENV_FILE}" MONGODB_PASSWORD)"

if ! users_created="$(
  (
    export MONGODB_ROOT_USERNAME="${root_user}" MONGODB_ROOT_PASSWORD="${root_password}"
    export MONGODB_USERNAME="${app_user}" MONGODB_PASSWORD="${app_password}"
    exec docker exec -e MONGODB_ROOT_USERNAME -e MONGODB_ROOT_PASSWORD \
      -e MONGODB_USERNAME -e MONGODB_PASSWORD "${MONGO_CONTAINER}" \
      mongosh --nodb --quiet --eval '
        const admin = connect("mongodb://127.0.0.1:27017/admin");
        if (admin.getSiblingDB("admin").getUsers().length > 0 || admin.getSiblingDB("goat-it").getUsers().length > 0) {
          print("users-exist");
          quit(1);
        }
        admin.getSiblingDB("admin").createUser({
          user: process.env.MONGODB_ROOT_USERNAME,
          pwd: process.env.MONGODB_ROOT_PASSWORD,
          roles: [{ role: "root", db: "admin" }],
          mechanisms: ["SCRAM-SHA-256"],
        });
        admin.getSiblingDB("goat-it").createUser({
          user: process.env.MONGODB_USERNAME,
          pwd: process.env.MONGODB_PASSWORD,
          roles: [{ role: "readWrite", db: "goat-it" }],
          mechanisms: ["SCRAM-SHA-256"],
        });
        print("created");
      ' 2>&1
  )
)"; then
  reject_audit "mongodb-auth-prep-refused" "detail=user-creation-failed"
  die "Cannot create the MongoDB users on ${MONGO_CONTAINER}: ${users_created}"
fi
if [[ "$(printf '%s\n' "${users_created}" | tail -n 1)" != "created" ]]; then
  reject_audit "mongodb-auth-prep-refused" "detail=user-creation-unverified"
  die "The MongoDB user creation on ${MONGO_CONTAINER} returned an unexpected result"
fi

audit "auth-prep ok env=${ENVIRONMENT}"
echo "MongoDB root and application users created for ${ENVIRONMENT}."
echo "Deploy the authentication-enabled configuration next (docs/runbook.md)."
