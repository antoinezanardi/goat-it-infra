#!/usr/bin/env bash
# shellcheck source=lib.sh
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

new_sandbox
SCRIPT="${REPO}/scripts/build-deploy-summary.sh"
OUTPUT="${SANDBOX}/deploy-summary.json"
SUMMARY="${SANDBOX}/step-summary.md"

export GITHUB_STEP_SUMMARY="${SUMMARY}"
export OUTPUT_FILE="${OUTPUT}"

reset_summary() {
  : > "${SUMMARY}"
  rm -f "${OUTPUT}"
}

run_summary() {
  run bash "${SCRIPT}"
}

echo "- success summary"
AUDIT_CONTENT="$(cat <<'AUDIT'
2026-12-09T00:00:00Z user=debian deploy-broker queued env=production kind=service target=api commit=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa correlation=test-success
2026-12-09T00:00:01Z user=debian deploy-broker start env=production kind=service target=api commit=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa correlation=test-success
2026-12-09T00:00:02Z user=debian deploy-service start env=production service=api tag=v1.27.2 commit=aaaaaaaaaaaa
2026-12-09T00:00:03Z user=debian migrate ok env=production image=antoinezanardi/goat-it-api:v1.27.2 applied=0
2026-12-09T00:00:04Z user=debian deploy-service ok env=production service=api tag=v1.27.2 digest=sha256:aaaaaaaa
2026-12-09T00:00:05Z user=debian deploy-broker ok env=production kind=service target=api commit=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa correlation=test-success
AUDIT
)"
export AUDIT_CONTENT
export ENVIRONMENT=production
export SERVICE=api
export REQUESTED_TAG=v1.27.2
export CORRELATION_ID=test-success
export BROKER_RESULT=success
export BROKER_RUN_URL=https://example.invalid/run/success
reset_summary
run_summary
assert_status 0 "${STATUS}" "builds the success summary"
assert_contains "$(jq -r '.result' "${OUTPUT}")" "success" "records the success result"
assert_contains "$(jq -r '.deployed_tag' "${OUTPUT}")" "v1.27.2" "records the deployed tag"
assert_contains "$(jq -r '.digest' "${OUTPUT}")" "sha256:aaaaaaaa" "records the digest"
assert_contains "$(jq -r '.migrations_applied' "${OUTPUT}")" "0" "records the migrations"
assert_contains "$(jq -r '.rollback.attempted' "${OUTPUT}")" "false" "records no rollback"
assert_contains "$(cat "${SUMMARY}")" "Deploy summary" "writes the step summary"

echo "- rollback summary"
AUDIT_CONTENT="$(cat <<'AUDIT'
2026-12-09T01:00:00Z user=debian deploy-broker start env=production kind=service target=api commit=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb correlation=test-rollback
2026-12-09T01:00:01Z user=debian deploy-service start env=production service=api tag=v1.27.2 commit=bbbbbbbbbbbb
2026-12-09T01:00:02Z user=debian rollback start env=production service=api failed=antoinezanardi/goat-it-api:v1.27.2@sha256:bad previous=antoinezanardi/goat-it-api:v1.27.1@sha256:good
2026-12-09T01:00:03Z user=debian rollback ok env=production service=api previous=antoinezanardi/goat-it-api:v1.27.1@sha256:good health=pass
2026-12-09T01:00:04Z user=debian deploy-broker FAILED env=production kind=service target=api step=deploy status=1 correlation=test-rollback
AUDIT
)"
export AUDIT_CONTENT
export CORRELATION_ID=test-rollback
export BROKER_RESULT=failure
export BROKER_RUN_URL=https://example.invalid/run/rollback
reset_summary
run_summary
assert_status 0 "${STATUS}" "builds the rollback summary"
assert_contains "$(jq -r '.result' "${OUTPUT}")" "failure" "records the failure result"
assert_contains "$(jq -r '.health' "${OUTPUT}")" "fail" "records the failed health"
assert_contains "$(jq -r '.rollback.attempted' "${OUTPUT}")" "true" "records the rollback attempt"
assert_contains "$(jq -r '.rollback.result' "${OUTPUT}")" "success" "records the rollback result"
assert_contains "$(jq -r '.rollback.failed_ref' "${OUTPUT}")" "v1.27.2@sha256:bad" "records the failed reference"
assert_contains "$(jq -r '.rollback.recovered_tag' "${OUTPUT}")" "v1.27.1" "records the recovered tag"
assert_contains "$(jq -r '.rollback.recovered_digest' "${OUTPUT}")" "sha256:good" "records the recovered digest"

echo "- filters to the caller correlation id"
AUDIT_CONTENT="${AUDIT_CONTENT}"$'\n'"2026-12-09T02:00:00Z user=debian deploy-broker start env=production kind=service target=api commit=cccccccccccccccccccccccccccccccccccccccc correlation=test-other"$'\n'"2026-12-09T02:00:01Z user=debian deploy-broker ok env=production kind=service target=api commit=cccccccccccccccccccccccccccccccccccccccc correlation=test-other"
export AUDIT_CONTENT
reset_summary
run_summary
assert_status 0 "${STATUS}" "builds a filtered summary"
if jq -e '.audit_lines | map(select(contains("test-other"))) | length == 0' "${OUTPUT}" > /dev/null; then
  ok "excludes another correlation segment"
else
  ko "excludes another correlation segment (found test-other)"
fi

echo "- missing audit segment"
export AUDIT_CONTENT=""
export CORRELATION_ID=test-missing
export BROKER_RESULT=failure
export BROKER_RUN_URL=https://example.invalid/run/missing
reset_summary
run_summary
assert_status 0 "${STATUS}" "builds a summary without an audit segment"
assert_contains "$(jq -r '.result' "${OUTPUT}")" "failure" "records the failure result"
assert_contains "$(jq -r '.digest' "${OUTPUT}")" "null" "records no digest"
assert_contains "$(jq -r '.error' "${OUTPUT}")" "broker audit segment not found" "records the missing segment"
if jq -e '.audit_lines | length == 0' "${OUTPUT}" > /dev/null; then
  ok "records an empty audit line list"
else
  ko "records an empty audit line list"
fi

finish_tests
