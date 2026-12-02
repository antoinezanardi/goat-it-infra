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
assert_not_contains "${LOG}" " pull " "does not pull by default"
assert_not_contains "${LOG}" " down" "never runs compose down"
: > "${FAKE_DOCKER_LOG}"
run "${STACK}" --pull production
assert_contains "$(cat "${FAKE_DOCKER_LOG}")" "pull api web-admin web-game" "--pull pulls only the three app images (never mongodb)"
assert_contains "$(cat "${GOAT_IT_STATE_DIR}/deploy-history.log")" "deploy-stack ok env=production" "writes an audit trail"

echo "- tag state: a service deploy survives a later config deploy"
: > "${FAKE_DOCKER_LOG}"
run "${SERVICE}" production api 1.2.3
assert_status 0 "${STATUS}" "deploys one service with an explicit tag"
assert_contains "$(cat "${GOAT_IT_STATE_DIR}/production.images.env")" "API_TAG=1.2.3" "records the deployed tag"
: > "${FAKE_DOCKER_LOG}"
run "${STACK}" production
LOG="$(cat "${FAKE_DOCKER_LOG}")"
assert_contains "${LOG}" "--env-file ${GOAT_IT_STATE_DIR}/production.images.env" "config deploy loads the recorded tags"
run "${SERVICE}" production api 1.2.4
assert_contains "$(cat "${GOAT_IT_STATE_DIR}/production.images.env")" "API_TAG=1.2.4" "a newer tag replaces the old one"
assert_not_contains "$(cat "${GOAT_IT_STATE_DIR}/production.images.env")" "1.2.3" "no stale tag is left behind"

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
