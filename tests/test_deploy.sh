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

echo "- automatic rollback after a failed gate"
: > "${GOAT_IT_STATE_DIR}/deploy-history.log"
: > "${FAKE_DOCKER_LOG}"
rm -f "${SANDBOX}/curl.count" "${SANDBOX}/docker-fail-once"
FAKE_DOCKER_FAIL_ON="__never__" FAKE_CURL_FAIL=0 FAKE_CURL_FAIL_FIRST_N=10 FAKE_MIGRATION_PENDING=0 \
  run "${SERVICE}" production api 10.0.0
assert_nonzero "${STATUS}" "fails the deploy after the gate"
assert_status 2 "$(grep -c 'up -d --no-deps' "${FAKE_DOCKER_LOG}")" "recreates the failed service and then rolls back"
assert_contains "$(cat "${GOAT_IT_STATE_DIR}/deploy-history.log")" "rollback start env=production service=api" "audits the rollback start"
assert_contains "$(cat "${GOAT_IT_STATE_DIR}/deploy-history.log")" "rollback ok env=production service=api" "audits the successful rollback"
assert_contains "$(cat "${GOAT_IT_STATE_DIR}/deploy-history.log")" "@sha256:" "records digest-pinned references"
assert_not_contains "$(cat "${GOAT_IT_STATE_DIR}/production.images.env" 2>/dev/null)" "10.0.0" "does not record the failed tag"

echo "- a failed rollback is loud and leaves the state alone"
: > "${GOAT_IT_STATE_DIR}/deploy-history.log"
: > "${FAKE_DOCKER_LOG}"
rm -f "${SANDBOX}/curl.count"
FAKE_DOCKER_FAIL_ON="__never__" FAKE_CURL_FAIL=1 FAKE_CURL_FAIL_FIRST_N=0 FAKE_MIGRATION_PENDING=0 \
  run "${SERVICE}" production api 11.0.0
assert_nonzero "${STATUS}" "fails when the rollback also fails"
assert_contains "$(cat "${GOAT_IT_STATE_DIR}/deploy-history.log")" "rollback FAILED env=production service=api" "audits the failed rollback"
assert_contains "$(cat "${GOAT_IT_STATE_DIR}/deploy-history.log")" "reason=health" "records the rollback failure reason"
assert_not_contains "$(cat "${GOAT_IT_STATE_DIR}/production.images.env" 2>/dev/null)" "11.0.0" "does not record the failed tag after a failed rollback"

echo "- failures before recreate never roll back"
: > "${GOAT_IT_STATE_DIR}/deploy-history.log"
: > "${FAKE_DOCKER_LOG}"
FAKE_DOCKER_FAIL_ON="pull api" FAKE_CURL_FAIL=0 FAKE_CURL_FAIL_FIRST_N=0 FAKE_MIGRATION_PENDING=0 \
  run "${SERVICE}" production api 12.0.0
assert_nonzero "${STATUS}" "fails when the image pull fails"
assert_not_contains "$(cat "${GOAT_IT_STATE_DIR}/deploy-history.log")" "rollback" "does not roll back when nothing was recreated"
assert_status 0 "$(grep -c 'up -d --no-deps' "${FAKE_DOCKER_LOG}")" "does not recreate the service"

echo "- API rollback is skipped after a migration"
: > "${GOAT_IT_STATE_DIR}/deploy-history.log"
: > "${FAKE_DOCKER_LOG}"
rm -f "${SANDBOX}/curl.count"
FAKE_DOCKER_FAIL_ON="__never__" FAKE_CURL_FAIL=1 FAKE_CURL_FAIL_FIRST_N=0 FAKE_MIGRATION_PENDING=1 \
  run "${SERVICE}" production api 13.0.0
assert_nonzero "${STATUS}" "fails the deploy after a migration"
assert_contains "$(cat "${GOAT_IT_STATE_DIR}/deploy-history.log")" "rollback skipped env=production service=api reason=migrations-applied applied=1" "skips the API rollback after a migration"
assert_not_contains "$(cat "${GOAT_IT_STATE_DIR}/deploy-history.log")" "rollback start" "does not start a rollback after a migration"
assert_status 1 "$(grep -c 'up -d --no-deps' "${FAKE_DOCKER_LOG}")" "does not recreate the API after a migration"
assert_not_contains "$(cat "${GOAT_IT_STATE_DIR}/production.images.env" 2>/dev/null)" "13.0.0" "does not record the failed tag after a migration"

echo "- rollback covers web-admin"
: > "${GOAT_IT_STATE_DIR}/deploy-history.log"
: > "${FAKE_DOCKER_LOG}"
rm -f "${SANDBOX}/curl.count"
FAKE_DOCKER_FAIL_ON="__never__" FAKE_CURL_FAIL=0 FAKE_CURL_FAIL_FIRST_N=10 FAKE_MIGRATION_PENDING=0 \
  run "${SERVICE}" production web-admin 2.0.0
assert_nonzero "${STATUS}" "fails a web-admin deploy after the gate"
assert_contains "$(cat "${GOAT_IT_STATE_DIR}/deploy-history.log")" "rollback ok env=production service=web-admin" "rolls back web-admin"
assert_contains "$(cat "${GOAT_IT_STATE_DIR}/deploy-history.log")" "previous=antoinezanardi/goat-it-web-admin:v1.0.0@sha256:" "pins the web-admin digest"
assert_not_contains "$(cat "${GOAT_IT_STATE_DIR}/production.images.env")" "2.0.0" "does not record the failed web-admin tag"

echo "- deploy wait timeout"
GOAT_IT_DEPLOY_WAIT_TIMEOUT=0 run "${SERVICE}" production api
assert_status 2 "${STATUS}" "rejects a non-positive deploy wait timeout"
: > "${FAKE_DOCKER_LOG}"
FAKE_DOCKER_FAIL_ON="__never__" FAKE_CURL_FAIL=0 FAKE_CURL_FAIL_FIRST_N=0 FAKE_MIGRATION_PENDING=0 \
  GOAT_IT_DEPLOY_WAIT_TIMEOUT=42 run "${SERVICE}" production web-game
assert_status 0 "${STATUS}" "accepts a custom deploy wait timeout"
assert_contains "$(cat "${FAKE_DOCKER_LOG}")" "--wait-timeout 42" "passes the custom wait timeout to Compose"

echo "- concurrency lock"
( exec 9> "${GOAT_IT_STATE_DIR}/deploy.lock"; flock 9; sleep 5 ) &
HOLDER=$!
sleep 1
GOAT_IT_DEPLOY_LOCK_TIMEOUT=1 run "${STACK}" production
assert_nonzero "${STATUS}" "times out while another deployment holds the lock"
assert_contains "${OUT}" "Timed out after 1s" "explains the lock timeout"
assert_contains "$(cat "${GOAT_IT_STATE_DIR}/deploy-history.log")" "lock timeout context=deploy-stack" "audits the lock timeout"
kill "${HOLDER}" 2> /dev/null || true

finish_tests
