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
assert_contains "$(jq -r '.deployed_tag' "${OUTPUT}")" "null" "does not claim the failed tag as deployed"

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

echo "- a failed stack segment is bounded"
AUDIT_CONTENT="$(cat <<'AUDIT'
2026-12-09T03:00:00Z user=debian deploy-broker start env=production kind=stack target=stack commit=dddddddddddddddddddddddddddddddddddddddd correlation=test-stack
2026-12-09T03:00:01Z user=debian deploy-stack start env=production commit=dddddddddddd pull=0
2026-12-09T03:00:02Z user=debian deploy-broker FAILED env=production kind=stack target=stack step=deploy status=1 commit=dddddddddddddddddddddddddddddddddddddddd correlation=test-stack
2026-12-09T03:00:03Z user=debian deploy-broker start env=production kind=service target=api commit=eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee correlation=test-next
AUDIT
)"
export AUDIT_CONTENT
export ENVIRONMENT=production
export SERVICE=stack
export REQUESTED_TAG=n/a
export CORRELATION_ID=test-stack
export BROKER_RESULT=failure
export BROKER_RUN_URL=https://example.invalid/run/stack
reset_summary
run_summary
assert_status 0 "${STATUS}" "builds a failed stack summary"
assert_contains "$(cat "${OUTPUT}")" "deploy-broker FAILED env=production kind=stack" "keeps the failed stack line in the segment"
assert_contains "$(jq -r '.result' "${OUTPUT}")" "failure" "records the failed stack result"
if jq -e '.audit_lines | map(select(contains("test-next"))) | length == 0' "${OUTPUT}" > /dev/null; then
  ok "does not leak the next segment into a failed stack summary"
else
  ko "does not leak the next segment into a failed stack summary (found test-next)"
fi

echo "- a correlation id is matched exactly, not as a prefix"
AUDIT_CONTENT="$(cat <<'AUDIT'
2026-12-09T02:30:00Z user=debian deploy-broker start env=production kind=service target=api commit=ffffffffffffffffffffffffffffffffffffffff correlation=test-prefix-10
2026-12-09T02:30:01Z user=debian deploy-service ok env=production service=api tag=v1.0.0 digest=sha256:aaaa correlation=test-prefix-10
2026-12-09T02:30:02Z user=debian deploy-broker ok env=production kind=service target=api commit=ffffffffffffffffffffffffffffffffffffffff correlation=test-prefix-10
2026-12-09T02:31:00Z user=debian deploy-broker start env=production kind=service target=api commit=gggggggggggggggggggggggggggggggggggggggg correlation=test-prefix-1
2026-12-09T02:31:01Z user=debian deploy-service ok env=production service=api tag=v1.0.1 digest=sha256:bbbb correlation=test-prefix-1
2026-12-09T02:31:02Z user=debian deploy-broker ok env=production kind=service target=api commit=gggggggggggggggggggggggggggggggggggggggg correlation=test-prefix-1
AUDIT
)"
export AUDIT_CONTENT
export SERVICE=api
export CORRELATION_ID=test-prefix-1
export REQUESTED_TAG=v1.0.1
export BROKER_RESULT=success
export BROKER_RUN_URL=https://example.invalid/run/prefix
reset_summary
run_summary
assert_status 0 "${STATUS}" "builds a prefix-collision summary"
assert_contains "$(jq -r '.deployed_tag' "${OUTPUT}")" "v1.0.1" "keeps the exact correlation segment"
assert_contains "$(jq -r '.digest' "${OUTPUT}")" "sha256:bbbb" "extracts the digest from the exact segment"
if jq -e '.audit_lines | map(select(contains("test-prefix-10"))) | length == 0' "${OUTPUT}" > /dev/null; then
  ok "does not match a longer correlation id with the same prefix"
else
  ko "does not match a longer correlation id with the same prefix (found test-prefix-10)"
fi

echo "- missing audit segment"
export AUDIT_CONTENT=""
export CORRELATION_ID=test-missing
export BROKER_RESULT=failure
export BROKER_RUN_URL=https://example.invalid/run/missing
reset_summary
run_summary
assert_status 0 "${STATUS}" "builds a summary without an audit segment"
assert_contains "$(jq -r '.result' "${OUTPUT}")" "unknown" "records an unknown result without a segment"
assert_contains "$(jq -r '.health' "${OUTPUT}")" "unknown" "records an unknown health without a segment"
assert_contains "$(jq -r '.deployed_tag' "${OUTPUT}")" "null" "does not claim a deployed tag without a segment"
assert_contains "$(jq -r '.digest' "${OUTPUT}")" "null" "records no digest"
assert_contains "$(jq -r '.error' "${OUTPUT}")" "broker audit segment not found" "records the missing segment"
if jq -e '.audit_lines | length == 0' "${OUTPUT}" > /dev/null; then
  ok "records an empty audit line list"
else
  ko "records an empty audit line list"
fi

echo "- sanitizes markdown values"
AUDIT_CONTENT="$(cat <<'AUDIT'
2026-12-09T04:00:00Z user=debian deploy-broker start env=production kind=service target=api commit=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa correlation=test-sanitize
2026-12-09T04:00:01Z user=debian deploy-service ok env=production service=api tag=v1.2.3 digest=sha256:cccc
2026-12-09T04:00:02Z user=debian deploy-broker ok env=production kind=service target=api commit=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa correlation=test-sanitize
AUDIT
)"
export AUDIT_CONTENT
export ENVIRONMENT=production
export SERVICE=api
export REQUESTED_TAG='v9.9.9` | <b>'
export CORRELATION_ID=test-sanitize
export BROKER_RESULT=success
export BROKER_RUN_URL='https://example.invalid/run/x`y'
reset_summary
run_summary
assert_status 0 "${STATUS}" "builds a summary from unsafe values"
assert_not_contains "$(cat "${SUMMARY}")" "<b>" "escapes angle brackets in the step summary"
assert_not_contains "$(cat "${SUMMARY}")" 'v9.9.9`' "escapes backticks in the requested tag"
assert_not_contains "$(cat "${SUMMARY}")" 'run/x`y' "escapes backticks in the broker URL"
assert_contains "$(jq -r '.requested_tag' "${OUTPUT}")" 'v9.9.9` | <b>' "keeps the raw value in the JSON artifact"

finish_tests
