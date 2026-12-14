#!/usr/bin/env bash
# Description: Build the deploy summary JSON and step summary from the current broker audit segment.
# Usage: CI only, through .github/actions/deploy-summary.
set -euo pipefail

for variable in ENVIRONMENT SERVICE REQUESTED_TAG CORRELATION_ID BROKER_RESULT BROKER_RUN_URL; do
  if [[ -z "${!variable:-}" ]]; then
    echo "::error::${variable} is required to build the deploy summary." >&2
    exit 1
  fi
done

OUTPUT_FILE="${OUTPUT_FILE:-${RUNNER_TEMP:-/tmp}/deploy-summary.json}"
AUDIT_CONTENT="${AUDIT_CONTENT:-}"
readonly CORRELATION_MARKER="correlation=${CORRELATION_ID}"

segment="$(
  printf '%s\n' "${AUDIT_CONTENT}" | awk -v marker="${CORRELATION_MARKER}" '
    {
      exact = 0
      for (field = 1; field <= NF; field++) {
        if ($field == marker) { exact = 1; break }
      }
      if (exact && index($0, "deploy-broker start ") > 0) { in_segment = 1 }
      if (in_segment) { print }
      if (in_segment && exact && ($0 ~ /deploy-broker (ok|FAILED) /)) { in_segment = 0 }
    }
  '
)"

service_ok_line="$(printf '%s\n' "${segment}" | grep -F "deploy-service ok env=${ENVIRONMENT} service=${SERVICE} " | tail -n 1 || true)"
deployed_tag="$(sed -n 's/.* tag=\([^ ]*\).*/\1/p' <<< "${service_ok_line}" | head -n 1)"
digest="$(sed -n 's/.* digest=\([^ ]*\).*/\1/p' <<< "${service_ok_line}" | head -n 1)"

migrate_ok_line="$(printf '%s\n' "${segment}" | grep -F "migrate ok env=${ENVIRONMENT} " | tail -n 1 || true)"
migrations_applied="$(sed -n 's/.* applied=\([^ ]*\).*/\1/p' <<< "${migrate_ok_line}" | head -n 1)"

rollback_start_line="$(printf '%s\n' "${segment}" | grep -F "rollback start env=${ENVIRONMENT} service=${SERVICE} " | tail -n 1 || true)"
rollback_ok_line="$(printf '%s\n' "${segment}" | grep -F "rollback ok env=${ENVIRONMENT} service=${SERVICE} " | tail -n 1 || true)"
rollback_failed_line="$(printf '%s\n' "${segment}" | grep -F "rollback FAILED env=${ENVIRONMENT} service=${SERVICE} " | tail -n 1 || true)"
rollback_skipped_line="$(printf '%s\n' "${segment}" | grep -F "rollback skipped env=${ENVIRONMENT} service=${SERVICE} " | tail -n 1 || true)"

rollback_attempted="false"
rollback_result=""
failed_ref=""
recovered_ref=""
rollback_skipped_reason=""

if [[ -n "${rollback_start_line}" ]]; then
  rollback_attempted="true"
  failed_ref="$(sed -n 's/.* failed=\([^ ]*\).*/\1/p' <<< "${rollback_start_line}" | head -n 1)"
  recovered_ref="$(sed -n 's/.* previous=\([^ ]*\).*/\1/p' <<< "${rollback_start_line}" | head -n 1)"
fi
if [[ -n "${rollback_ok_line}" ]]; then
  rollback_result="success"
  recovered_ref="$(sed -n 's/.* previous=\([^ ]*\).*/\1/p' <<< "${rollback_ok_line}" | head -n 1)"
fi
if [[ -n "${rollback_failed_line}" ]]; then
  rollback_result="failure"
fi
if [[ "${rollback_attempted}" == "true" && -z "${rollback_result}" ]]; then
  rollback_result="failure"
fi
if [[ -n "${rollback_skipped_line}" ]]; then
  rollback_skipped_reason="$(sed -n 's/.* reason=\([^ ]*\).*/\1/p' <<< "${rollback_skipped_line}" | head -n 1)"
fi

recovered_tag=""
recovered_digest=""
if [[ "${recovered_ref}" == *"@"* ]]; then
  recovered_digest="${recovered_ref##*@}"
  recovered_ref_without_digest="${recovered_ref%@*}"
  recovered_tag="${recovered_ref_without_digest##*:}"
fi

result="${BROKER_RESULT}"
if [[ -z "${segment}" ]]; then
  # Without a broker segment there is no evidence of the deploy outcome. Report it as unknown
  # instead of guessing success or failure from the caller's result.
  result="unknown"
  health="unknown"
elif [[ "${result}" != "success" ]]; then
  result="failure"
  health="fail"
else
  health="pass"
fi
if [[ -z "${deployed_tag}" && -n "${segment}" && "${result}" == "success" ]]; then
  deployed_tag="${REQUESTED_TAG}"
fi
if [[ -z "${segment}" ]]; then
  error="broker audit segment not found"
else
  error=""
fi

mkdir -p "$(dirname -- "${OUTPUT_FILE}")"

jq -n \
  --arg generated_at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
  --arg environment "${ENVIRONMENT}" \
  --arg service "${SERVICE}" \
  --arg requested_tag "${REQUESTED_TAG}" \
  --arg correlation_id "${CORRELATION_ID}" \
  --arg broker_result "${BROKER_RESULT}" \
  --arg result "${result}" \
  --arg deployed_tag "${deployed_tag}" \
  --arg digest "${digest}" \
  --arg health "${health}" \
  --arg migrations_applied "${migrations_applied}" \
  --arg rollback_attempted "${rollback_attempted}" \
  --arg rollback_result "${rollback_result}" \
  --arg failed_ref "${failed_ref}" \
  --arg recovered_tag "${recovered_tag}" \
  --arg recovered_digest "${recovered_digest}" \
  --arg rollback_skipped_reason "${rollback_skipped_reason}" \
  --arg audit "${segment}" \
  --arg broker_run_url "${BROKER_RUN_URL}" \
  --arg error "${error}" \
  '{
    generated_at: $generated_at,
    environment: $environment,
    service: $service,
    requested_tag: $requested_tag,
    correlation_id: $correlation_id,
    broker_result: $broker_result,
    result: $result,
    deployed_tag: ($deployed_tag | if . == "" then null else . end),
    digest: ($digest | if . == "" then null else . end),
    health: $health,
    migrations_applied: ($migrations_applied | if . == "" then null elif test("^-?[0-9]+$") then tonumber else null end),
    rollback: {
      attempted: ($rollback_attempted == "true"),
      result: ($rollback_result | if . == "" then null else . end),
      failed_ref: ($failed_ref | if . == "" then null else . end),
      recovered_tag: ($recovered_tag | if . == "" then null else . end),
      recovered_digest: ($recovered_digest | if . == "" then null else . end),
      skipped_reason: ($rollback_skipped_reason | if . == "" then null else . end)
    },
    audit_lines: ($audit | split("\n") | map(select(length > 0))),
    broker_run_url: $broker_run_url,
    error: ($error | if . == "" then null else . end)
  }' > "${OUTPUT_FILE}"

# The step summary is markdown built from audit values. Escape the characters that could break the
# table or close the code fence; the JSON above keeps the raw values for the artifact consumers.
md_safe() {
  local value="$1"
  printf '%s' "${value}" | tr '\n\r' '  ' | tr -d '\000' \
    | sed -e "s/\`/'/g" -e 's/</\&lt;/g' -e 's/>/\&gt;/g' -e 's/|/\\|/g'
}

requested_tag_safe="$(md_safe "${REQUESTED_TAG}")"
result_safe="$(md_safe "${result}")"
deployed_tag_safe="$(md_safe "${deployed_tag}")"
digest_safe="$(md_safe "${digest}")"
health_safe="$(md_safe "${health}")"
migrations_safe="$(md_safe "${migrations_applied}")"
rollback_result_safe="$(md_safe "${rollback_result}")"
rollback_skipped_safe="$(md_safe "${rollback_skipped_reason}")"
recovered_tag_safe="$(md_safe "${recovered_tag}")"
recovered_digest_safe="$(md_safe "${recovered_digest}")"
broker_run_url_safe="$(md_safe "${BROKER_RUN_URL}")"
# shellcheck disable=SC2016  # the backticks are literal sed patterns
segment_safe="$(printf '%s' "${segment}" | tr -d '\r' | sed -e 's/````/``` /g')"

{
  echo "## Deploy summary — $(md_safe "${ENVIRONMENT}")/$(md_safe "${SERVICE}")"
  echo
  echo "| Field | Value |"
  echo "|---|---|"
  echo "| Requested tag | \`${requested_tag_safe}\` |"
  echo "| Result | \`${result_safe}\` |"
  echo "| Deployed tag | \`${deployed_tag_safe}\` |"
  echo "| Digest | \`${digest_safe:-unknown}\` |"
  echo "| Health | \`${health_safe}\` |"
  echo "| Migrations | \`${migrations_safe:-n/a}\` |"
  echo "| Rollback | \`${rollback_attempted}\` result=\`${rollback_result_safe:-none}\` |"
  if [[ -n "${rollback_skipped_safe}" ]]; then
    echo "| Rollback skipped | \`${rollback_skipped_safe}\` |"
  fi
  if [[ -n "${recovered_tag_safe}" ]]; then
    echo "| Recovered | \`${recovered_tag_safe}\` (\`${recovered_digest_safe:-unknown}\`) |"
  fi
  echo "| Broker run | ${broker_run_url_safe} |"
  echo
  echo "<details><summary>Audit lines</summary>"
  echo
  echo '````text'
  printf '%s\n' "${segment_safe}"
  echo '````'
  echo "</details>"
} >> "${GITHUB_STEP_SUMMARY:-/dev/null}"

echo "Deploy summary written to ${OUTPUT_FILE}."
