#!/usr/bin/env bash
# shellcheck source=lib.sh
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

new_sandbox
ENTRYPOINT="${REPO}/scripts/ssh-entrypoint.sh"
ENTRYPOINT_REPO="${SANDBOX}/entrypoint-repo"
ENTRYPOINT_STATE="${SANDBOX}/entrypoint-state"
ENTRYPOINT_SECRETS="${SANDBOX}/entrypoint-secrets"

mkdir -p "${ENTRYPOINT_REPO}/scripts/lib" "${ENTRYPOINT_STATE}" "${ENTRYPOINT_SECRETS}"
cp "${REPO}/scripts/lib/common.sh" "${ENTRYPOINT_REPO}/scripts/lib/common.sh"

cat > "${ENTRYPOINT_REPO}/scripts/deploy-broker.sh" <<'FAKE'
#!/usr/bin/env bash
printf 'broker %s correlation=%s\n' "$*" "${GOAT_IT_DEPLOY_CORRELATION_ID:-unset}"
FAKE

cat > "${ENTRYPOINT_REPO}/scripts/operations-audit.sh" <<'FAKE'
#!/usr/bin/env bash
printf 'audit %s\n' "$*"
FAKE

chmod +x "${ENTRYPOINT_REPO}/scripts/deploy-broker.sh" \
  "${ENTRYPOINT_REPO}/scripts/operations-audit.sh"

export GOAT_IT_INFRA_ROOT="${ENTRYPOINT_REPO}"
export GOAT_IT_STATE_DIR="${ENTRYPOINT_STATE}"
export GOAT_IT_SECRETS_DIR="${ENTRYPOINT_SECRETS}"

BROKER="${ENTRYPOINT_REPO}/scripts/deploy-broker.sh"
AUDIT_SCRIPT="${ENTRYPOINT_REPO}/scripts/operations-audit.sh"
LOG="${ENTRYPOINT_STATE}/deploy-history.log"
SHA="$(printf 'a%.0s' {1..40})"
OTHER_SHA="$(printf 'b%.0s' {1..40})"

history() {
  cat "${LOG}" 2> /dev/null || true
}

run_entrypoint() { # original command
  run env SSH_ORIGINAL_COMMAND="$1" "${ENTRYPOINT}"
}

printf 'old rotation line\n' > "${LOG}.1"
printf 'current line\n' > "${LOG}"

echo "- structured deploy commands"
run_entrypoint "deploy ${SHA} preproduction stack --correlation test-stack"
assert_status 0 "${STATUS}" "runs a structured stack deploy"
assert_contains "${OUT}" "broker ${SHA} preproduction stack correlation=test-stack" "passes the stack arguments and correlation"

run_entrypoint "deploy ${OTHER_SHA} production stack --correlation test-prod"
assert_status 0 "${STATUS}" "runs a structured production stack deploy"
assert_contains "${OUT}" "broker --require-tip ${OTHER_SHA} production stack correlation=test-prod" "adds --require-tip for production"

run_entrypoint "deploy ${SHA} production service api v1.2.3 --correlation test-service"
assert_status 0 "${STATUS}" "runs a structured service deploy"
assert_contains "${OUT}" "broker --require-tip ${SHA} production service api v1.2.3 correlation=test-service" "passes the service, tag and requirement"

run_entrypoint "deploy ${SHA} preproduction service web-game --correlation test-no-tag"
assert_status 0 "${STATUS}" "runs a service deploy without a tag"
assert_contains "${OUT}" "broker ${SHA} preproduction service web-game correlation=test-no-tag" "omits an absent tag"

echo "- audit commands"
run_entrypoint "audit --simulate-warning"
assert_status 0 "${STATUS}" "runs the audit with a simulate flag"
assert_contains "${OUT}" "audit --simulate-warning" "passes the audit flag"

run_entrypoint "audit"
assert_status 0 "${STATUS}" "runs the audit without flags"
assert_contains "${OUT}" "audit " "passes an empty flag set"

run_entrypoint "audit-tail"
assert_status 0 "${STATUS}" "runs audit-tail"
assert_contains "${OUT}" "old rotation line" "reads the previous rotation"
assert_contains "${OUT}" "current line" "reads the current history"

echo "- legacy commands while the old action is live"
run_entrypoint "GOAT_IT_DEPLOY_CORRELATION_ID='legacy-1' ${BROKER} ${SHA} preproduction stack"
assert_status 0 "${STATUS}" "runs the legacy broker command"
assert_contains "${OUT}" "broker ${SHA} preproduction stack correlation=legacy-1" "keeps the legacy correlation"

run_entrypoint "GOAT_IT_DEPLOY_CORRELATION_ID='legacy-2' ${BROKER} --require-tip ${SHA} production service api v1.2.3"
assert_status 0 "${STATUS}" "runs the legacy production service command"
assert_contains "${OUT}" "broker --require-tip ${SHA} production service api v1.2.3 correlation=legacy-2" "keeps the legacy service arguments"

run_entrypoint "${AUDIT_SCRIPT} --simulate-failure"
assert_status 0 "${STATUS}" "runs the legacy audit command"
assert_contains "${OUT}" "audit --simulate-failure" "keeps the legacy audit flag"

run_entrypoint "tail -n 400 ${LOG}"
assert_status 0 "${STATUS}" "runs the legacy audit tail"
assert_contains "${OUT}" "current line" "reads the legacy tail"

echo "- audit-tail tolerates a missing current log"
rm -f "${LOG}"
run_entrypoint "audit-tail"
assert_status 0 "${STATUS}" "audit-tail succeeds while the current log is absent"
assert_contains "${OUT}" "old rotation line" "reads the previous rotation"

echo "- rejected commands"
reject_case() { # command reason description
  run_entrypoint "$1"
  assert_status 2 "${STATUS}" "$3"
  assert_contains "${OUT}" "SSH command rejected" "explains the refusal: $3"
  assert_contains "$(history)" "ssh-entrypoint REJECTED reason=$2" "audits the refusal: $3"
}

reject_case "id" "command-not-allowed" "rejects an arbitrary command"
reject_case "deploy" "invalid-arguments" "rejects a deploy without arguments"
reject_case "deploy ${SHA} production" "invalid-arguments" "rejects a deploy without a kind"
reject_case "${SHA}" "command-not-allowed" "rejects a bare argument"
reject_case "deploy ${SHA} production stack" "invalid-arguments" "rejects a missing correlation"
reject_case "deploy not-a-sha production stack --correlation test" "invalid-sha" "rejects a malformed SHA"
reject_case "deploy ${SHA} staging stack --correlation test" "invalid-environment" "rejects an unknown environment"
reject_case "deploy ${SHA} production database --correlation test" "invalid-kind" "rejects an unknown kind"
reject_case "deploy ${SHA} production service database --correlation test" "invalid-service" "rejects an unknown service"
reject_case "deploy ${SHA} production service api 'bad' --correlation test" "invalid-tag" "rejects an unsafe tag"
reject_case "deploy ${SHA} production stack --correlation bad:id" "invalid-correlation" "rejects an unsafe correlation id"
reject_case "deploy ${SHA} production stack --correlation test;id" "invalid-correlation" "rejects a shell metacharacter"
reject_case "audit --unknown" "invalid-audit-argument" "rejects an unknown audit flag"
reject_case "audit-tail extra" "invalid-arguments" "rejects extra audit-tail arguments"
reject_case "deploy ${SHA} production stack --correlation test
id" "invalid-command" "rejects a newline in the original command"
reject_case "/home/debian/goat-it-infra/scripts/deploy-broker.sh ${SHA} production stack" "command-not-allowed" "rejects a broker path outside the checkout"
reject_case "tail -n 10 ${LOG}" "invalid-arguments" "rejects a different tail"

echo "- the dispatcher refuses a non-default root without the test flag"
GOAT_IT_ALLOW_PATH_OVERRIDES=0 GOAT_IT_STATE_DIR='' GOAT_IT_SECRETS_DIR='' run_entrypoint "audit-tail"
assert_nonzero "${STATUS}" "refuses the root override without the flag"
assert_contains "${OUT}" "refusing a non-default infrastructure root" "explains the root refusal"

finish_tests
