#!/usr/bin/env bash
# shellcheck source=lib.sh
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

new_sandbox
write_secrets production 600
write_secrets preproduction 600
ROOT="${SANDBOX}/broker"
mkdir -p "${ROOT}/scripts/lib"
cp "${REPO}/scripts/lib/common.sh" "${ROOT}/scripts/lib/common.sh"
cp "${REPO}/scripts/deploy-broker.sh" "${ROOT}/scripts/deploy-broker.sh"
cp "${REPO}/scripts/backup-mongodb.sh" "${ROOT}/scripts/backup-mongodb.sh"
chmod +x "${ROOT}/scripts/deploy-broker.sh" "${ROOT}/scripts/backup-mongodb.sh"
BROKER="${ROOT}/scripts/deploy-broker.sh"
BROKER_LOG="${SANDBOX}/broker.log"
AUDIT="${GOAT_IT_STATE_DIR}/deploy-history.log"
export BROKER_TEST_ROOT="${ROOT}"
export BROKER_TEST_LOG="${BROKER_LOG}"
export GOAT_IT_DEPLOY_LOCK_TIMEOUT=10

cat > "${ROOT}/scripts/sync-checkout.sh" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
if [[ ! -e "/proc/$$/fd/9" ]]; then
  echo "ERROR sync-checkout: the broker did not pass the deploy-lock descriptor" >> "${BROKER_TEST_LOG}"
  exit 1
fi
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
if [[ ! -e "/proc/$$/fd/9" ]]; then
  echo "ERROR deploy-service: the broker did not pass the deploy-lock descriptor" >> "${BROKER_TEST_LOG}"
  exit 1
fi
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
if [[ ! -e "/proc/$$/fd/9" ]]; then
  echo "ERROR deploy-stack: the broker did not pass the deploy-lock descriptor" >> "${BROKER_TEST_LOG}"
  exit 1
fi
# shellcheck source=/dev/null
source "${BROKER_TEST_ROOT}/scripts/lib/common.sh"
acquire_lock "${GOAT_IT_STATE_DIR}/deploy.lock" "stub-deploy-stack"
if flock -n "${GOAT_IT_STATE_DIR}/deploy.lock" true; then
  echo "ERROR deploy-stack: the wrapper does not hold the lock" >> "${BROKER_TEST_LOG}"
  exit 1
fi
echo "deploy-stack.sh $* lock_held=${GOAT_IT_DEPLOY_LOCK_HELD:-no}" >> "${BROKER_TEST_LOG}"
if [[ "${FAKE_STACK_BACKUP:-0}" == "1" ]]; then
  "${BROKER_TEST_ROOT}/scripts/backup-mongodb.sh" preproduction
fi
sleep "${FAKE_DEPLOY_SLEEP:-0}"
if [[ "${FAKE_STACK_FAIL:-0}" == "1" ]]; then
  exit 1
fi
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

echo "- a killed broker keeps the lock until its worker exits"
: > "${BROKER_LOG}"
: > "${AUDIT}"
mkdir -p "${SANDBOX}/tmp-killed"
FAKE_DEPLOY_SLEEP=3 TMPDIR="${SANDBOX}/tmp-killed" "${BROKER}" "${SHA_A}" preproduction service web-game develop > /dev/null 2>&1 &
BROKER_PID=$!
for ((attempt = 0; attempt < 50; attempt++)); do
  grep -q 'deploy-service.sh preproduction web-game develop' "${BROKER_LOG}" && break
  sleep 0.1
done
kill -9 "${BROKER_PID}" 2>/dev/null || true
wait "${BROKER_PID}" 2>/dev/null || true
GOAT_IT_DEPLOY_LOCK_TIMEOUT=1 run timeout 20 "${BROKER}" "${SHA_B}" preproduction service api develop
assert_nonzero "${STATUS}" "a second broker waits while the worker still runs"
assert_contains "${OUT}" "Timed out after 1s" "reports the lock still held by the worker"
for ((attempt = 0; attempt < 50; attempt++)); do
  flock -n "${GOAT_IT_STATE_DIR}/deploy.lock" true && break
  sleep 0.1
done
run timeout 20 "${BROKER}" "${SHA_B}" preproduction service api develop
assert_status 0 "${STATUS}" "takes the lock once the worker exits"
assert_contains "$(cat "${BROKER_LOG}")" "deploy-service.sh preproduction api develop lock_held=1" "deploys after the worker exits"
# SIGKILL skips the broker exit trap, so its stable copy stays behind. Remove it here: the
# "stable copy is removed" fixture scans ${SANDBOX}/tmp, and this run uses its own directory.
rm -f "${SANDBOX}/tmp-killed"/goat-it-deploy-broker.*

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

echo "- production requires --require-tip in the broker"
: > "${AUDIT}"
run timeout 20 "${BROKER}" "${SHA_A}" production stack
assert_status 2 "${STATUS}" "rejects production without --require-tip"
assert_contains "$(cat "${AUDIT}")" "REJECTED env=production kind=stack reason=require-tip" "audits the require-tip refusal"
: > "${BROKER_LOG}"
GOAT_IT_DEPLOY_ALLOW_NON_TIP=1 run timeout 20 "${BROKER}" "${SHA_A}" production stack
assert_status 0 "${STATUS}" "allows the audited non-tip override"
assert_contains "$(cat "${AUDIT}")" "require-tip bypassed env=production" "audits the non-tip override"

echo "- production tag policy in the broker"
run timeout 20 "${BROKER}" --require-tip "${SHA_A}" production service api develop
assert_status 2 "${STATUS}" "rejects develop for a production service"
assert_contains "$(cat "${AUDIT}")" "REJECTED env=production kind=service reason=production-tag-policy" "audits the production tag refusal"
run timeout 20 "${BROKER}" --require-tip "${SHA_A}" production service api v1.2.3
assert_status 0 "${STATUS}" "accepts a release tag for a production service"

echo "- invalid correlation ids are refused without logging the value"
: > "${AUDIT}"
GOAT_IT_DEPLOY_CORRELATION_ID=$'bad\ncorrelation' run timeout 20 "${BROKER}" "${SHA_A}" preproduction stack
assert_status 2 "${STATUS}" "rejects a correlation id with a newline"
assert_contains "$(cat "${AUDIT}")" "reason=invalid-correlation" "audits the invalid correlation id"
if grep -q 'correlation=bad' "${AUDIT}"; then
  ko "does not log the rejected correlation value"
else
  ok "does not log the rejected correlation value"
fi

echo "- a failed stack deploy keeps its correlation segment"
: > "${AUDIT}"
: > "${BROKER_LOG}"
FAKE_STACK_FAIL=1 GOAT_IT_DEPLOY_CORRELATION_ID=test-stack-failure run timeout 20 "${BROKER}" --require-tip "${SHA_A}" production stack
assert_nonzero "${STATUS}" "fails the stack deploy"
assert_contains "$(cat "${AUDIT}")" "deploy-broker FAILED env=production kind=stack target=stack step=deploy status=1 commit=${SHA_A} correlation=test-stack-failure" "audits the failed stack deploy with commit and correlation"

echo "- a manual stable flag does not delete the checked-out broker"
GOAT_IT_DEPLOY_BROKER_STABLE=1 GOAT_IT_DEPLOY_BROKER_REPO="${ROOT}" run timeout 5 "${BROKER}" "${SHA_A}" preproduction stack
assert_nonzero "${STATUS}" "refuses an inconsistent stable state"
assert_file "${BROKER}" "keeps the checked-out broker script"

echo "- the stable copy is removed after a run"
mkdir -p "${SANDBOX}/tmp"
run env TMPDIR="${SANDBOX}/tmp" timeout 20 "${BROKER}" "${SHA_A}" preproduction stack
assert_status 0 "${STATUS}" "runs from a stable copy"
assert_status "" "$(find "${SANDBOX}/tmp" -maxdepth 1 -name 'goat-it-deploy-broker.*' -print -quit)" "removes the stable broker copy"

echo "- the broker flag does not bypass the backup lock"
mkdir -p "${SANDBOX}/backups/preproduction"
( exec 9> "${SANDBOX}/backups/preproduction/.backup.lock"; flock 9; sleep 5 ) &
HOLDER=$!
sleep 0.5
export GOAT_IT_BACKUP_DIR="${SANDBOX}/backups"
GOAT_IT_DEPLOY_LOCK_TIMEOUT=1 FAKE_STACK_BACKUP=1 run timeout 20 "${BROKER}" "${SHA_A}" preproduction stack
unset GOAT_IT_BACKUP_DIR
assert_nonzero "${STATUS}" "waits for the backup lock under the broker"
assert_contains "${OUT}" "Timed out after 1s" "reports the backup lock timeout"
kill "${HOLDER}" 2>/dev/null || true
wait "${HOLDER}" 2>/dev/null || true

finish_tests
