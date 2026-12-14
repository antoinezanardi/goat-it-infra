#!/usr/bin/env bash
set -euo pipefail

# shellcheck source=lib/common.sh
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/lib/common.sh"

usage() {
  echo "Usage: $0 <production|preproduction> [--lock-held]" >&2
}

if [[ $# -lt 1 || $# -gt 2 ]]; then
  usage
  exit 2
fi
LOCK_HELD=0
if [[ $# -eq 2 ]]; then
  [[ "$2" == "--lock-held" ]] || { usage; exit 2; }
  LOCK_HELD=1
fi
load_environment "$1" || { usage; exit 2; }

command -v jq > /dev/null 2>&1 || die "jq is required to inspect the MongoDB authentication state"
require_secret_file "${ENV_FILE}" "${SECRETS_DIR}"
refuse_placeholders "${ENV_FILE}"
validate_mongodb_credentials "${ENV_FILE}"
ensure_state_dir
if [[ "${LOCK_HELD}" -eq 0 ]]; then
  acquire_lock "${STATE_DIR}/deploy.lock" "ensure-mongodb-app-user"
fi

mongo_auth_status=0
mongodb_auth_enabled || mongo_auth_status=$?
if [[ "${mongo_auth_status}" -eq 2 ]]; then
  reject_audit "mongodb-app-user-refused" "detail=auth-state-unreadable"
  die "Cannot read the MongoDB authentication state on ${MONGO_CONTAINER}"
fi
if [[ "${mongo_auth_status}" -eq 1 ]]; then
  reject_audit "mongodb-app-user-refused" "detail=auth-not-enabled"
  die "MongoDB on ${MONGO_CONTAINER} is not running with authentication; the application user was not changed"
fi
if ! mongo_health="$(docker inspect --format '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' "${MONGO_CONTAINER}" 2> /dev/null)"; then
  reject_audit "mongodb-app-user-refused" "detail=mongo-inspect-failed"
  die "Cannot inspect MongoDB container ${MONGO_CONTAINER}"
fi
if [[ "${mongo_health}" != "healthy" ]]; then
  reject_audit "mongodb-app-user-refused" "detail=mongo-unhealthy"
  die "MongoDB container ${MONGO_CONTAINER} is not healthy (status: ${mongo_health:-unknown})"
fi

root_user="$(env_file_value "${ENV_FILE}" MONGODB_ROOT_USERNAME)"
root_password="$(env_file_value "${ENV_FILE}" MONGODB_ROOT_PASSWORD)"
app_user="$(env_file_value "${ENV_FILE}" MONGODB_USERNAME)"
app_password="$(env_file_value "${ENV_FILE}" MONGODB_PASSWORD)"

if ! app_user_output="$(
  (
    export MONGODB_ROOT_USERNAME="${root_user}" MONGODB_ROOT_PASSWORD="${root_password}"
    export MONGODB_USERNAME="${app_user}" MONGODB_PASSWORD="${app_password}"
    exec docker exec -e MONGODB_ROOT_USERNAME -e MONGODB_ROOT_PASSWORD \
      -e MONGODB_USERNAME -e MONGODB_PASSWORD "${MONGO_CONTAINER}" \
      mongosh --nodb --quiet --eval '
        const uri = "mongodb://" + encodeURIComponent(process.env.MONGODB_ROOT_USERNAME) + ":" + encodeURIComponent(process.env.MONGODB_ROOT_PASSWORD) + "@127.0.0.1:27017/admin?authSource=admin";
        const admin = connect(uri);
        const database = admin.getSiblingDB("goat-it");
        const username = process.env.MONGODB_USERNAME;
        const pass = process.env.MONGODB_PASSWORD;
        const roles = [{ role: "readWrite", db: "goat-it" }];
        if (database.getUser(username)) {
          database.updateUser(username, { pwd: pass, roles: roles, mechanisms: ["SCRAM-SHA-256"] });
          print("updated");
        } else {
          database.createUser({ user: username, pwd: pass, roles: roles, mechanisms: ["SCRAM-SHA-256"] });
          print("created");
        }
      ' 2>&1
  )
)"; then
  reject_audit "mongodb-app-user-refused" "detail=user-update-failed"
  die "Cannot provision the MongoDB application user on ${MONGO_CONTAINER}"
fi
action="$(printf '%s\n' "${app_user_output}" | tail -n 1)"
if [[ "${action}" != "created" && "${action}" != "updated" ]]; then
  reject_audit "mongodb-app-user-refused" "detail=user-update-unverified"
  die "The MongoDB application user provisioning on ${MONGO_CONTAINER} returned an unexpected result"
fi

audit "mongodb-app-user env=${ENVIRONMENT} action=${action}"
echo "MongoDB application user ${action} for ${ENVIRONMENT}."
