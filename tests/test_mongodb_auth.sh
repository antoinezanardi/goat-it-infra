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
DUMMY_APP_FILLER="${DUMMY_FILLER:0:39}z"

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
USER_QUERY="$(grep -F 'print("partial")' "${FAKE_DOCKER_LOG}" | tail -n 1)"
assert_contains "${USER_QUERY}" ".getUsers().users.map(user => user.user)" "reads the users array returned by getUser"
assert_contains "${USER_QUERY}" "adminNames.some(name => name !== rootName)" "checks admin usernames against the root identity"
assert_contains "${USER_QUERY}" "appNames.some(name => name !== appName)" "checks application database usernames against the application identity"
USER_CREATE_QUERY="$(grep -F 'const rootRoles' "${FAKE_DOCKER_LOG}" | tail -n 1)"
assert_contains "${USER_CREATE_QUERY}" ".getUsers().users.map(user => user.user)" "reads the users array before creating users"
assert_contains "$(cat "${GOAT_IT_STATE_DIR}/deploy-history.log")" "auth-prep api-stopped env=production" "audits the API stop"
assert_contains "$(cat "${GOAT_IT_STATE_DIR}/deploy-history.log")" "auth-prep ok env=production" "audits a successful preparation"
assert_not_contains "$(cat "${FAKE_DOCKER_LOG}")" "${DUMMY_FILLER}" "never puts the root MongoDB password in the Docker command line"
assert_not_contains "${OUT}" "${DUMMY_FILLER}" "never prints the root MongoDB password"
assert_not_contains "$(cat "${GOAT_IT_STATE_DIR}/deploy-history.log")" "${DUMMY_FILLER}" "never writes the root MongoDB password to the audit log"
assert_not_contains "$(cat "${FAKE_DOCKER_LOG}")" "${DUMMY_APP_FILLER}" "never puts the application MongoDB password in the Docker command line"
assert_not_contains "${OUT}" "${DUMMY_APP_FILLER}" "never prints the application MongoDB password"
assert_not_contains "$(cat "${GOAT_IT_STATE_DIR}/deploy-history.log")" "${DUMMY_APP_FILLER}" "never writes the application MongoDB password to the audit log"

echo "- preparation fails when the API cannot be restarted"
rm -f "${SANDBOX}/mongo-auth-enabled"
: > "${FAKE_DOCKER_LOG}"
: > "${GOAT_IT_STATE_DIR}/deploy-history.log"
FAKE_MONGO_AUTH_DISABLED=1 FAKE_API_RUNNING=1 \
  FAKE_DOCKER_FAIL_ON="start goat-it-api-production" run "${PREPARE}" production
assert_nonzero "${STATUS}" "fails when the API cannot be restarted"
assert_contains "${OUT}" "could not restart goat-it-api-production" "warns about the API restart failure"
assert_contains "$(cat "${GOAT_IT_STATE_DIR}/deploy-history.log")" "auth-prep FAILED env=production status=1" "audits the restart failure"
assert_not_contains "$(cat "${GOAT_IT_STATE_DIR}/deploy-history.log")" "auth-prep ok" "does not retain the success audit"

echo "- preparation refuses when an existing API state cannot be read"
rm -f "${SANDBOX}/mongo-auth-enabled"
: > "${FAKE_DOCKER_LOG}"
: > "${GOAT_IT_STATE_DIR}/deploy-history.log"
FAKE_MONGO_AUTH_DISABLED=1 FAKE_API_STATE_INSPECT_FAIL=1 \
  FAKE_DOCKER_PS_NAMES="goat-it-api-production" run "${PREPARE}" production
assert_nonzero "${STATUS}" "refuses when the API state cannot be read"
assert_contains "$(cat "${GOAT_IT_STATE_DIR}/deploy-history.log")" "REJECTED env=production reason=mongodb-auth-prep-refused detail=api-inspect-failed" "audits the API state refusal"
assert_not_contains "$(cat "${FAKE_DOCKER_LOG}")" "mongodump" "does not back up before refusing the API state"
assert_not_contains "$(cat "${FAKE_DOCKER_LOG}")" "createUser" "does not create users before refusing the API state"

echo "- preparation refuses when Docker cannot be queried for the API state"
rm -f "${SANDBOX}/mongo-auth-enabled"
: > "${FAKE_DOCKER_LOG}"
: > "${GOAT_IT_STATE_DIR}/deploy-history.log"
FAKE_MONGO_AUTH_DISABLED=1 FAKE_API_STATE_INSPECT_FAIL=1 FAKE_DOCKER_PS_FAIL=1 run "${PREPARE}" production
assert_nonzero "${STATUS}" "refuses when Docker cannot be queried for the API state"
assert_contains "$(cat "${GOAT_IT_STATE_DIR}/deploy-history.log")" "REJECTED env=production reason=mongodb-auth-prep-refused detail=docker-unavailable" "audits the Docker query refusal"
assert_not_contains "$(cat "${FAKE_DOCKER_LOG}")" "mongodump" "does not back up when Docker cannot be queried"

echo "- preparation continues when the API container is absent"
rm -f "${SANDBOX}/mongo-auth-enabled"
: > "${FAKE_DOCKER_LOG}"
: > "${GOAT_IT_STATE_DIR}/deploy-history.log"
FAKE_MONGO_AUTH_DISABLED=1 FAKE_API_STATE_INSPECT_FAIL=1 FAKE_DOCKER_PS_NAMES="" run "${PREPARE}" production
assert_status 0 "${STATUS}" "prepares when the API container is absent"
assert_not_contains "$(cat "${FAKE_DOCKER_LOG}")" "docker stop goat-it-api-production" "does not stop an absent API container"
assert_contains "$(cat "${GOAT_IT_STATE_DIR}/deploy-history.log")" "auth-prep ok env=production" "audits the preparation without an API"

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
assert_not_contains "$(cat "${FAKE_DOCKER_LOG}")" "${DUMMY_FILLER}" "never puts the root MongoDB password in the Docker command line"
assert_not_contains "${OUT}" "${DUMMY_FILLER}" "never prints the root MongoDB password"
assert_not_contains "$(cat "${GOAT_IT_STATE_DIR}/deploy-history.log")" "${DUMMY_FILLER}" "never writes the root MongoDB password to the audit log"
assert_not_contains "$(cat "${FAKE_DOCKER_LOG}")" "${DUMMY_APP_FILLER}" "never puts the application MongoDB password in the Docker command line"
assert_not_contains "${OUT}" "${DUMMY_APP_FILLER}" "never prints the application MongoDB password"
assert_not_contains "$(cat "${GOAT_IT_STATE_DIR}/deploy-history.log")" "${DUMMY_APP_FILLER}" "never writes the application MongoDB password to the audit log"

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
