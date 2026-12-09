#!/usr/bin/env bash
# shellcheck source=lib.sh
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

new_sandbox
ROOT="${SANDBOX}/broker"
mkdir -p "${ROOT}/scripts/lib"
cp "${REPO}/scripts/lib/common.sh" "${ROOT}/scripts/lib/common.sh"
cp "${REPO}/scripts/deploy-broker.sh" "${ROOT}/scripts/deploy-broker.sh"
chmod +x "${ROOT}/scripts/deploy-broker.sh"
BROKER="${ROOT}/scripts/deploy-broker.sh"
BROKER_LOG="${SANDBOX}/broker.log"
AUDIT="${GOAT_IT_STATE_DIR}/deploy-history.log"
export BROKER_TEST_ROOT="${ROOT}"
export BROKER_TEST_LOG="${BROKER_LOG}"
export GOAT_IT_DEPLOY_LOCK_TIMEOUT=10

cat > "${ROOT}/scripts/sync-checkout.sh" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
# shellcheck source=/dev/null
source "${BROKER_TEST_ROOT}/scripts/lib/common.sh"
acquire_lock "${GOAT_IT_STATE_DIR}/deploy.lock" "stub-sync-checkout"
if flock -n "${GOAT_IT_STATE_DIR}/deploy.lock" true; then
  echo "ERROR sync-checkout: the wrapper does not hold the lock" >> "${BROKER_TEST_LOG}"
  exit 1
fi
echo "sync-checkout.sh $* lock_held=${GOAT_IT_DEPLOY_LOCK_HELD:-no}" >> "${BROKER_TEST_LOG}"
sleep "${FAKE_DEPLOY_SLEEP:-0}"
STUB

cat > "${ROOT}/scripts/deploy-service.sh" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
# shellcheck source=/dev/null
source "${BROKER_TEST_ROOT}/scripts/lib/common.sh"
acquire_lock "${GOAT_IT_STATE_DIR}/deploy.lock" "stub-deploy-service"
if flock -n "${GOAT_IT_STATE_DIR}/deploy.lock" true; then
  echo "ERROR deploy-service: the wrapper does not hold the lock" >> "${BROKER_TEST_LOG}"
  exit 1
fi
echo "deploy-service.sh $* lock_held=${GOAT_IT_DEPLOY_LOCK_HELD:-no}" >> "${BROKER_TEST_LOG}"
sleep "${FAKE_DEPLOY_SLEEP:-0}"
STUB

cat > "${ROOT}/scripts/deploy-stack.sh" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
# shellcheck source=/dev/null
source "${BROKER_TEST_ROOT}/scripts/lib/common.sh"
acquire_lock "${GOAT_IT_STATE_DIR}/deploy.lock" "stub-deploy-stack"
if flock -n "${GOAT_IT_STATE_DIR}/deploy.lock" true; then
  echo "ERROR deploy-stack: the wrapper does not hold the lock" >> "${BROKER_TEST_LOG}"
  exit 1
fi
echo "deploy-stack.sh $* lock_held=${GOAT_IT_DEPLOY_LOCK_HELD:-no}" >> "${BROKER_TEST_LOG}"
sleep "${FAKE_DEPLOY_SLEEP:-0}"
STUB

chmod +x "${ROOT}/scripts/sync-checkout.sh" "${ROOT}/scripts/deploy-service.sh" "${ROOT}/scripts/deploy-stack.sh"

SHA_A="$(printf 'a%.0s' {1..40})"
SHA_B="$(printf 'b%.0s' {1..40})"

echo "- broker wrapper holds one lock across sync and deploy"
: > "${BROKER_LOG}"
: > "${AUDIT}"
run timeout 20 "${BROKER}" "${SHA_A}" preproduction service web-game develop
assert_status 0 "${STATUS}" "runs the wrapper"
assert_contains "$(cat "${BROKER_LOG}")" "sync-checkout.sh ${SHA_A} lock_held=1" "syncs the requested commit under the lock"
assert_contains "$(cat "${BROKER_LOG}")" "deploy-service.sh preproduction web-game develop lock_held=1" "deploys the requested service under the lock"
assert_contains "$(cat "${AUDIT}")" "deploy-broker ok env=preproduction" "audits the broker success"
assert_contains "$(cat "${AUDIT}")" "lock acquired context=deploy-broker" "audits the lock acquisition"

echo "- broker waits for the lock and audits the wait"
( exec 9> "${GOAT_IT_STATE_DIR}/deploy.lock"; flock 9; sleep 2 ) &
HOLDER=$!
sleep 0.3
: > "${BROKER_LOG}"
: > "${AUDIT}"
GOAT_IT_DEPLOY_LOCK_TIMEOUT=10 run timeout 20 "${BROKER}" "${SHA_A}" preproduction service web-admin develop
assert_status 0 "${STATUS}" "succeeds after waiting"
assert_contains "$(cat "${AUDIT}")" "lock waiting context=deploy-broker" "audits the wait"
if grep -qE 'lock acquired context=deploy-broker .*waited=[1-9][0-9]*s' "${AUDIT}"; then
  ok "records the waited time"
else
  ko "records the waited time (no positive waited value)"
fi
wait "${HOLDER}" 2>/dev/null || true

echo "- broker times out cleanly without touching the checkout"
( exec 9> "${GOAT_IT_STATE_DIR}/deploy.lock"; flock 9; sleep 5 ) &
HOLDER=$!
sleep 0.3
: > "${BROKER_LOG}"
: > "${AUDIT}"
GOAT_IT_DEPLOY_LOCK_TIMEOUT=1 run timeout 20 "${BROKER}" "${SHA_B}" preproduction service api develop
assert_nonzero "${STATUS}" "fails when the lock wait times out"
assert_contains "${OUT}" "Timed out after 1s" "explains the timeout"
assert_not_contains "$(cat "${BROKER_LOG}")" "sync-checkout.sh" "does not sync after a timeout"
assert_contains "$(cat "${AUDIT}")" "lock timeout context=deploy-broker" "audits the timeout"
kill "${HOLDER}" 2>/dev/null || true
wait "${HOLDER}" 2>/dev/null || true

echo "- two broker calls cannot interleave the shared checkout"
: > "${BROKER_LOG}"
: > "${AUDIT}"
FAKE_DEPLOY_SLEEP=2 timeout 20 "${BROKER}" "${SHA_A}" preproduction service web-admin develop > /dev/null 2>&1 &
FIRST=$!
sleep 0.3
FAKE_DEPLOY_SLEEP=0 timeout 20 "${BROKER}" "${SHA_B}" preproduction service web-game develop > /dev/null 2>&1 &
SECOND=$!
wait "${FIRST}"; FIRST_STATUS=$?
wait "${SECOND}"; SECOND_STATUS=$?
assert_status 0 "${FIRST_STATUS}" "first concurrent deploy succeeds"
assert_status 0 "${SECOND_STATUS}" "second concurrent deploy succeeds"
FIRST_DEPLOY="$(grep -n 'deploy-service.sh preproduction web-admin develop' "${BROKER_LOG}" | cut -d: -f1)"
SECOND_SYNC="$(grep -n "sync-checkout.sh ${SHA_B}" "${BROKER_LOG}" | cut -d: -f1)"
if [[ -n "${FIRST_DEPLOY}" && -n "${SECOND_SYNC}" && "${FIRST_DEPLOY}" -lt "${SECOND_SYNC}" ]]; then
  ok "the second sync starts after the first deploy"
else
  ko "the second sync starts after the first deploy (first deploy=${FIRST_DEPLOY:-missing}, second sync=${SECOND_SYNC:-missing})"
fi
assert_contains "$(cat "${AUDIT}")" "lock waiting context=deploy-broker" "audits the queued call"

echo "- broker stack path and --require-tip"
: > "${BROKER_LOG}"
run timeout 20 "${BROKER}" --require-tip "${SHA_A}" production stack
assert_status 0 "${STATUS}" "runs a stack deploy"
assert_contains "$(cat "${BROKER_LOG}")" "sync-checkout.sh --require-tip ${SHA_A}" "passes --require-tip to the sync"
assert_contains "$(cat "${BROKER_LOG}")" "deploy-stack.sh production" "runs the stack deploy"

echo "- broker argument validation"
run "${BROKER}" notasha production stack
assert_status 2 "${STATUS}" "rejects a malformed SHA"
run "${BROKER}" "${SHA_A}" staging stack
assert_status 2 "${STATUS}" "rejects an unknown environment"
run "${BROKER}" "${SHA_A}" production unknown
assert_status 2 "${STATUS}" "rejects an unknown kind"
run "${BROKER}" "${SHA_A}" production service mysql
assert_status 2 "${STATUS}" "rejects an unsupported service"
run "${BROKER}" "${SHA_A}" production service api 'bad tag;rm'
assert_status 2 "${STATUS}" "rejects an unsafe tag"

echo "- broker audits the caller correlation id"
: > "${BROKER_LOG}"
: > "${AUDIT}"
export GOAT_IT_DEPLOY_CORRELATION_ID=test-corr
run timeout 20 "${BROKER}" "${SHA_A}" preproduction service web-game develop
unset GOAT_IT_DEPLOY_CORRELATION_ID
assert_status 0 "${STATUS}" "runs with a correlation id"
assert_contains "$(cat "${AUDIT}")" "deploy-broker ok env=preproduction" "audits the broker success"
assert_contains "$(cat "${AUDIT}")" "correlation=test-corr" "audits the caller correlation id"

finish_tests
