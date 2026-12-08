#!/usr/bin/env bash
# shellcheck source=lib.sh
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

new_sandbox
STACK="${REPO}/scripts/deploy-stack.sh"
SERVICE="${REPO}/scripts/deploy-service.sh"

echo "- secret file guards"
run "${STACK}" production
assert_nonzero "${STATUS}" "refuses a missing secrets file"
write_secrets production 644
run "${STACK}" production
assert_nonzero "${STATUS}" "refuses a world-readable secrets file"
assert_contains "${OUT}" "expected 600" "explains how to fix the mode"
write_secrets production 600
sed -i 's/^ADMIN_API_KEY=.*/ADMIN_API_KEY=replace-with-admin-api-key/' "${GOAT_IT_SECRETS_DIR}/production.env"
run "${STACK}" production
assert_nonzero "${STATUS}" "refuses placeholder values"
assert_contains "${OUT}" "ADMIN_API_KEY" "names the offending variable"
assert_not_contains "${OUT}" "replace-with-admin-api-key" "never prints the secret value"
write_secrets production 600
chmod 777 "${GOAT_IT_SECRETS_DIR}"
run "${STACK}" production
assert_nonzero "${STATUS}" "refuses a group/other-writable secrets directory"
chmod 700 "${GOAT_IT_SECRETS_DIR}"

echo "- argument validation"
run "${STACK}" staging
assert_status 2 "${STATUS}" "deploy-stack rejects an unknown environment"
run "${SERVICE}" production mongodb
assert_status 2 "${STATUS}" "deploy-service rejects an unsupported service"
run "${SERVICE}" production api 'bad tag;rm'
assert_status 2 "${STATUS}" "deploy-service rejects an unsafe tag"

echo "- deploy-stack"
: > "${FAKE_DOCKER_LOG}"
run "${STACK}" production
assert_status 0 "${STATUS}" "deploys with valid secrets"
LOG="$(cat "${FAKE_DOCKER_LOG}")"
assert_contains "${LOG}" "up -d --remove-orphans" "runs compose up"
assert_contains "${LOG}" "--wait --wait-timeout 180" "waits for container healthchecks"
assert_not_contains "${LOG}" " pull " "does not pull by default"
assert_not_contains "${LOG}" " down" "never runs compose down"
assert_contains "${LOG}" "migrate-mongo status" "runs the migration status preview"
assert_contains "${LOG}" "migrate-mongo up" "applies migrations"
assert_contains "${LOG}" "configs/migrations/migrate-mongo.config.mjs" "uses the migration config"
assert_before "mongodump" "run --rm --no-deps api" "backs up before migrating"
assert_before "run --rm --no-deps api" "up -d --remove-orphans" "migrates before recreating the stack"
: > "${FAKE_DOCKER_LOG}"
run "${STACK}" --pull production
assert_contains "$(cat "${FAKE_DOCKER_LOG}")" "pull api web-admin web-game" "--pull pulls only the three app images (never mongodb)"
assert_contains "$(cat "${GOAT_IT_STATE_DIR}/deploy-history.log")" "deploy-stack ok env=production" "writes an audit trail"

echo "- tag state: a service deploy survives a later config deploy"
: > "${FAKE_DOCKER_LOG}"
run "${SERVICE}" production api 1.2.3
assert_status 0 "${STATUS}" "deploys one service with an explicit tag"
assert_contains "$(cat "${GOAT_IT_STATE_DIR}/production.images.env")" "API_TAG=1.2.3" "records the deployed tag"
assert_contains "$(cat "${FAKE_DOCKER_LOG}")" "run --rm --no-deps api" "runs migrations for an API service deploy"
assert_before "run --rm --no-deps api" "up -d --no-deps" "migrates before recreating the API"
: > "${FAKE_DOCKER_LOG}"
run "${STACK}" production
LOG="$(cat "${FAKE_DOCKER_LOG}")"
assert_contains "${LOG}" "--env-file ${GOAT_IT_STATE_DIR}/production.images.env" "config deploy loads the recorded tags"
run "${SERVICE}" production api 1.2.4
assert_contains "$(cat "${GOAT_IT_STATE_DIR}/production.images.env")" "API_TAG=1.2.4" "a newer tag replaces the old one"
assert_not_contains "$(cat "${GOAT_IT_STATE_DIR}/production.images.env")" "1.2.3" "no stale tag is left behind"

echo "- migrations are API-only"
: > "${FAKE_DOCKER_LOG}"
run "${SERVICE}" production web-admin
assert_status 0 "${STATUS}" "deploys web-admin without migrations"
assert_not_contains "$(cat "${FAKE_DOCKER_LOG}")" "migrate-mongo" "does not run migrations for web-admin"

echo "- migration failures stop the deploy"
: > "${FAKE_DOCKER_LOG}"
FAKE_DOCKER_FAIL_ON="run --rm --no-deps api" run "${STACK}" production
assert_nonzero "${STATUS}" "fails when the stack migration fails"
assert_not_contains "$(cat "${FAKE_DOCKER_LOG}")" "up -d --remove-orphans" "does not recreate the stack after a failed migration"
assert_contains "$(cat "${GOAT_IT_STATE_DIR}/deploy-history.log")" "migrate FAILED" "audits a failed migration"
: > "${FAKE_DOCKER_LOG}"
FAKE_DOCKER_FAIL_ON="run --rm --no-deps api" run "${SERVICE}" production api 7.7.7
assert_nonzero "${STATUS}" "fails when an API service migration fails"
assert_not_contains "$(cat "${GOAT_IT_STATE_DIR}/production.images.env")" "7.7.7" "does not record a tag after a failed migration"
assert_not_contains "$(cat "${FAKE_DOCKER_LOG}")" "up -d --no-deps" "does not recreate the API after a failed migration"

echo "- failed deployments do not change recorded state"
FAKE_DOCKER_FAIL_ON="up -d --no-deps" run "${SERVICE}" production api 9.9.9
assert_nonzero "${STATUS}" "propagates a compose failure"
assert_not_contains "$(cat "${GOAT_IT_STATE_DIR}/production.images.env")" "9.9.9" "does not record a tag that failed to deploy"
FAKE_CURL_FAIL=1 run "${SERVICE}" production api 8.8.8
assert_nonzero "${STATUS}" "fails when the health check fails"
assert_not_contains "$(cat "${GOAT_IT_STATE_DIR}/production.images.env")" "8.8.8" "does not record a tag that is unhealthy"
assert_contains "$(cat "${GOAT_IT_STATE_DIR}/deploy-history.log")" "deploy-service FAILED" "audits the failure"

echo "- concurrency lock"
( exec 9> "${GOAT_IT_STATE_DIR}/deploy.lock"; flock 9; sleep 5 ) &
HOLDER=$!
sleep 1
run "${STACK}" production
assert_nonzero "${STATUS}" "refuses to run while another deployment holds the lock"
assert_contains "${OUT}" "Another operation holds" "explains why"
kill "${HOLDER}" 2> /dev/null || true

finish_tests
