#!/usr/bin/env bash
# shellcheck source=lib.sh
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

new_sandbox
write_secrets production 600
cat > "${SANDBOX}/bin/date" <<'FAKE'
#!/usr/bin/env bash
if [[ "$*" == "-u +%Y%m%dT%H%M%SZ" ]]; then
  counter="${SANDBOX}/date.count"
  n=0
  [[ -f "${counter}" ]] && n="$(cat "${counter}")"
  n=$((n + 1))
  echo "${n}" > "${counter}"
  printf '20260101T%06dZ\n' "${n}"
else
  /bin/date "$@"
fi
FAKE
chmod +x "${SANDBOX}/bin/date"
PREPARE="${REPO}/scripts/prepare-mongodb-auth.sh"
ENSURE="${REPO}/scripts/ensure-mongodb-app-user.sh"
DUMMY_FILLER="$(printf 'x%.0s' {1..40})"

echo "- preparation refuses an already authenticated MongoDB"
run "${PREPARE}" production
assert_nonzero "${STATUS}" "refuses to prepare an authenticated MongoDB"
assert_contains "$(cat "${GOAT_IT_STATE_DIR}/deploy-history.log")" "REJECTED env=production reason=mongodb-auth-prep-refused detail=already-authenticated" "audits the authenticated refusal"

echo "- preparation creates the users after the verified backup"
rm -f "${SANDBOX}/mongo-auth-enabled"
: > "${FAKE_DOCKER_LOG}"
: > "${GOAT_IT_STATE_DIR}/deploy-history.log"
FAKE_MONGO_AUTH_DISABLED=1 FAKE_API_RUNNING=1 run "${PREPARE}" production
assert_status 0 "${STATUS}" "prepares an unauthenticated MongoDB"
assert_contains "$(cat "${FAKE_DOCKER_LOG}")" "docker stop goat-it-api-production" "stops the API while users are created"
assert_contains "$(cat "${FAKE_DOCKER_LOG}")" "docker start goat-it-api-production" "restarts the API after the preparation"
assert_contains "$(cat "${FAKE_DOCKER_LOG}")" "mongodump --db goat-it" "takes the pre-migration backup"
assert_contains "$(cat "${FAKE_DOCKER_LOG}")" "createUser" "creates the MongoDB users"
assert_before "mongodump" "createUser" "creates the users after the backup"
assert_contains "$(cat "${GOAT_IT_STATE_DIR}/deploy-history.log")" "auth-prep api-stopped env=production" "audits the API stop"
assert_contains "$(cat "${GOAT_IT_STATE_DIR}/deploy-history.log")" "auth-prep ok env=production" "audits a successful preparation"
assert_not_contains "$(cat "${FAKE_DOCKER_LOG}")" "${DUMMY_FILLER}" "never puts a MongoDB password in the Docker command line"
assert_not_contains "${OUT}" "${DUMMY_FILLER}" "never prints a MongoDB password"
assert_not_contains "$(cat "${GOAT_IT_STATE_DIR}/deploy-history.log")" "${DUMMY_FILLER}" "never writes a MongoDB password to the audit log"

echo "- preparation refuses an existing user set"
rm -f "${SANDBOX}/mongo-auth-enabled"
: > "${FAKE_DOCKER_LOG}"
FAKE_MONGO_AUTH_DISABLED=1 FAKE_MONGODB_USERS_PRESENT=1 run "${PREPARE}" production
assert_nonzero "${STATUS}" "refuses to recreate existing users"
assert_contains "$(cat "${GOAT_IT_STATE_DIR}/deploy-history.log")" "detail=users-exist" "audits the existing-user refusal"
assert_not_contains "$(cat "${FAKE_DOCKER_LOG}")" "mongodump" "does not back up before the user guard"

echo "- preparation refuses foreign users"
rm -f "${SANDBOX}/mongo-auth-enabled"
: > "${FAKE_DOCKER_LOG}"
FAKE_MONGO_AUTH_DISABLED=1 FAKE_MONGODB_USERS_FOREIGN=1 run "${PREPARE}" production
assert_nonzero "${STATUS}" "refuses a foreign user set"
assert_contains "$(cat "${GOAT_IT_STATE_DIR}/deploy-history.log")" "detail=foreign-users" "audits the foreign-user refusal"

echo "- preparation completes a partial configured user set"
rm -f "${SANDBOX}/mongo-auth-enabled"
: > "${FAKE_DOCKER_LOG}"
: > "${GOAT_IT_STATE_DIR}/deploy-history.log"
FAKE_MONGO_AUTH_DISABLED=1 FAKE_MONGODB_USERS_PARTIAL=1 run "${PREPARE}" production
assert_status 0 "${STATUS}" "completes a partial configured user set"
assert_contains "${OUT}" "partial configured user set" "announces the partial recovery"
assert_contains "$(cat "${GOAT_IT_STATE_DIR}/deploy-history.log")" "auth-prep ok env=production" "audits the recovered preparation"

echo "- a failed backup stops the preparation"
rm -f "${SANDBOX}/mongo-auth-enabled"
: > "${FAKE_DOCKER_LOG}"
: > "${GOAT_IT_STATE_DIR}/deploy-history.log"
FAKE_MONGO_AUTH_DISABLED=1 FAKE_MONGODUMP_MODE=corrupt run "${PREPARE}" production
assert_nonzero "${STATUS}" "stops when the pre-migration backup fails"
assert_contains "$(cat "${GOAT_IT_STATE_DIR}/deploy-history.log")" "auth-prep backup-failed env=production" "audits the failed backup"
assert_not_contains "$(cat "${FAKE_DOCKER_LOG}")" "createUser" "does not create users after a failed backup"

echo "- a failed user creation is reported"
rm -f "${SANDBOX}/mongo-auth-enabled"
: > "${FAKE_DOCKER_LOG}"
: > "${GOAT_IT_STATE_DIR}/deploy-history.log"
FAKE_MONGO_AUTH_DISABLED=1 FAKE_MONGODB_USER_CREATE_FAIL=1 run "${PREPARE}" production
assert_nonzero "${STATUS}" "fails when the users cannot be created"
assert_contains "$(cat "${GOAT_IT_STATE_DIR}/deploy-history.log")" "detail=user-creation-failed" "audits the user creation failure"

echo "- the application user is created when authentication is enabled"
: > "${FAKE_DOCKER_LOG}"
: > "${GOAT_IT_STATE_DIR}/deploy-history.log"
run "${ENSURE}" production
assert_status 0 "${STATUS}" "creates the application user"
assert_contains "$(cat "${GOAT_IT_STATE_DIR}/deploy-history.log")" "mongodb-app-user env=production action=created" "audits the created user"
assert_contains "$(cat "${FAKE_DOCKER_LOG}")" "-e MONGODB_USERNAME" "passes the application username through the process environment"
assert_contains "$(cat "${FAKE_DOCKER_LOG}")" "-e MONGODB_PASSWORD" "passes the application password through the process environment"
assert_not_contains "$(cat "${FAKE_DOCKER_LOG}")" "${DUMMY_FILLER}" "never puts a MongoDB password in the Docker command line"
assert_not_contains "${OUT}" "${DUMMY_FILLER}" "never prints a MongoDB password"
assert_not_contains "$(cat "${GOAT_IT_STATE_DIR}/deploy-history.log")" "${DUMMY_FILLER}" "never writes a MongoDB password to the audit log"

echo "- the application user is updated when it already exists"
: > "${GOAT_IT_STATE_DIR}/deploy-history.log"
FAKE_MONGODB_APP_USER_ACTION=updated run "${ENSURE}" production
assert_status 0 "${STATUS}" "updates an existing application user"
assert_contains "$(cat "${GOAT_IT_STATE_DIR}/deploy-history.log")" "mongodb-app-user env=production action=updated" "audits the updated user"

echo "- the application user provisioning requires authentication"
rm -f "${SANDBOX}/mongo-auth-enabled"
: > "${GOAT_IT_STATE_DIR}/deploy-history.log"
FAKE_MONGO_AUTH_DISABLED=1 run "${ENSURE}" production
assert_nonzero "${STATUS}" "refuses to provision a user without authentication"
assert_contains "$(cat "${GOAT_IT_STATE_DIR}/deploy-history.log")" "REJECTED env=production reason=mongodb-app-user-refused detail=auth-not-enabled" "audits the unauthenticated refusal"

echo "- an application user failure is audited"
: > "${GOAT_IT_STATE_DIR}/deploy-history.log"
FAKE_MONGODB_APP_USER_FAIL=1 run "${ENSURE}" production
assert_nonzero "${STATUS}" "fails when the application user cannot be provisioned"
assert_contains "$(cat "${GOAT_IT_STATE_DIR}/deploy-history.log")" "detail=user-update-failed" "audits the application user failure"

finish_tests
