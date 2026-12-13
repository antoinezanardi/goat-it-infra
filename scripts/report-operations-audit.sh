#!/usr/bin/env bash
# shellcheck disable=SC2016  # jq programs keep their $variables in single quotes
set -euo pipefail

# CI helper for .github/workflows/operations-audit.yml: reports one audit run to the ops audit and
# ops warning issues. It runs on the GitHub runner with gh and jq, never on the VPS.
#
# Required environment:
#   GH_TOKEN           token with issues: write (the shepherd App token)
#   GITHUB_REPOSITORY  owner/repo, set by GitHub Actions
#   AUDIT_OUTCOME      success or failure (steps.audit.outcome)
#   RUN_URL            the workflow run URL
# Optional:
#   AUDIT_REPORT       the remote audit stdout; a fallback is used when empty
#   SIMULATED_FAILURE  true/false, shown in the failure issue body
#   SIMULATED_WARNING  true/false, shown in the warning issue body

readonly FAILURE_MARKER='<!-- goat-it-ops-audit -->'
readonly FAILURE_RECOVERY_MARKER='<!-- goat-it-ops-audit:recovery -->'
readonly FAILURE_LABEL='ops audit'
readonly FAILURE_TITLE='Nightly operations audit failed'
readonly WARNING_MARKER='<!-- goat-it-ops-audit:warning -->'
readonly WARNING_RECOVERY_MARKER='<!-- goat-it-ops-audit:warning:recovery -->'
readonly WARNING_NOTIFY_MARKER='<!-- goat-it-ops-audit:warning:notified -->'
readonly WARNING_LABEL='ops warning'
readonly WARNING_TITLE='Nightly operations audit warnings'
readonly MAINTAINER='antoinezanardi'

for variable in GH_TOKEN GITHUB_REPOSITORY AUDIT_OUTCOME RUN_URL; do
  if [[ -z "${!variable:-}" ]]; then
    echo "::error::${variable} is required to report the operations audit."
    exit 1
  fi
done

if [[ ! "${GITHUB_REPOSITORY}" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]]; then
  echo "::error::GITHUB_REPOSITORY must be an owner/repo pair."
  exit 1
fi

repo="${GITHUB_REPOSITORY}"
timestamp="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
report="${AUDIT_REPORT:-}"
if [[ -z "${report//[[:space:]]/}" ]]; then
  report='_The audit produced no report; check the workflow run log._'
fi

# The audit report ends with <!-- goat-it-audit-warnings:N -->. Read the last marker so a marker
# embedded earlier in captured output cannot override the real count. A missing marker means an older
# script produced the report; the ops warning issue must then be left unchanged.
warnings=0
warning_marker_present=0
if marker_count="$(printf '%s\n' "${report}" | sed -n 's/.*<!-- goat-it-audit-warnings:\([0-9][0-9]*\) -->.*/\1/p' | tail -n 1)" \
  && [[ -n "${marker_count}" ]]; then
  warning_marker_present=1
  warnings="${marker_count}"
fi

has_warnings=0
if [[ "${AUDIT_OUTCOME}" == "success" && "${warning_marker_present}" == "1" && "${warnings}" -gt 0 ]]; then
  has_warnings=1
fi

if [[ "${AUDIT_OUTCOME}" != "success" && "${AUDIT_OUTCOME}" != "failure" ]]; then
  echo "The audit outcome is ${AUDIT_OUTCOME}; leaving the audit issues unchanged."
  exit 0
fi

if ! issues="$(gh api --paginate --slurp "repos/${repo}/issues?state=all&sort=updated&direction=desc&per_page=100")"; then
  echo "::error::Could not list the repository issues."
  exit 1
fi

issue_match() { # marker
  printf '%s' "${issues}" | jq -r --arg marker "$1" \
    '(add // []) | map(select((has("pull_request") | not) and ((.body // "") | contains($marker)))) | first // empty | "\(.number)\t\(.state)"'
}

failure_match="$(issue_match "${FAILURE_MARKER}")"
failure_number=""
failure_state=""
if [[ -n "${failure_match}" ]]; then
  failure_number="${failure_match%%$'\t'*}"
  failure_state="${failure_match#*$'\t'}"
fi

warning_match="$(issue_match "${WARNING_MARKER}")"
warning_number=""
warning_state=""
if [[ -n "${warning_match}" ]]; then
  warning_number="${warning_match%%$'\t'*}"
  warning_state="${warning_match#*$'\t'}"
fi

ensure_label() { # label color description
  local label="$1"
  if gh api "repos/${repo}/labels/${label// /%20}" > /dev/null 2>&1 \
    || gh label create "${label}" --repo "${repo}" --color "$2" --description "$3" > /dev/null 2>&1; then
    return 0
  fi
  echo "::warning::Could not create the '${label}' label; the issue is left unlabeled."
  return 1
}

failure_label_ready=0
warning_label_ready=0
if ensure_label "${FAILURE_LABEL}" "bfd4f2" "Nightly operations audit failures"; then
  failure_label_ready=1
fi
if ensure_label "${WARNING_LABEL}" "fbca04" "Nightly operations audit warnings"; then
  warning_label_ready=1
fi

close_issue() { # number state marker text
  local number="$1" state="$2" marker="$3" text="$4" body
  [[ -n "${number}" && "${state}" == "open" ]] || return 0
  body="${marker}
${text}"
  if ! gh issue comment "${number}" --repo "${repo}" --body "${body}" > /dev/null; then
    echo "::error::Could not comment on issue #${number}."
    exit 1
  fi
  if ! gh issue close "${number}" --repo "${repo}" --reason completed > /dev/null; then
    echo "::error::Could not close issue #${number}."
    exit 1
  fi
  echo "Closed issue #${number}."
}

if [[ "${AUDIT_OUTCOME}" == "failure" ]]; then
  body="${FAILURE_MARKER}
## 🩺 Nightly operations audit failed

- **Timestamp:** ${timestamp}
- **Workflow run:** ${RUN_URL}
- **Simulated failure:** ${SIMULATED_FAILURE:-false}

${report}"

  if [[ -n "${failure_number}" ]]; then
    if [[ "${failure_state}" != "open" ]]; then
      if ! gh issue reopen "${failure_number}" --repo "${repo}"; then
        echo "::error::Could not reopen the operations audit issue #${failure_number}."
        exit 1
      fi
      echo "Reopened operations audit issue #${failure_number}."
    fi
    payload="$(jq -c -n --arg body "${body}" '{body: $body}')"
    if ! printf '%s' "${payload}" | gh api --method PATCH "repos/${repo}/issues/${failure_number}" --input - > /dev/null; then
      echo "::error::Could not update the operations audit issue #${failure_number}."
      exit 1
    fi
    if (( failure_label_ready )); then
      if ! printf '{"labels":["%s"]}' "${FAILURE_LABEL}" | gh api --method POST "repos/${repo}/issues/${failure_number}/labels" --input - > /dev/null; then
        echo "::warning::Could not apply the '${FAILURE_LABEL}' label to issue #${failure_number}."
      fi
    fi
    echo "Updated operations audit issue #${failure_number}."
  else
    labels='[]'
    if (( failure_label_ready )); then
      labels="[\"${FAILURE_LABEL}\"]"
    fi
    payload="$(jq -c -n --arg title "${FAILURE_TITLE}" --arg body "${body}" --argjson labels "${labels}" '{title: $title, body: $body, labels: $labels}')"
    created="$(printf '%s' "${payload}" | gh api --method POST "repos/${repo}/issues" --input -)" || {
      echo "::error::Could not create the operations audit issue."
      exit 1
    }
    failure_number="$(printf '%s' "${created}" | jq -r '.number')"
    echo "Created operations audit issue #${failure_number}."
  fi

  close_issue "${warning_number}" "${warning_state}" "" \
    "The nightly operations audit failed; this warning issue is superseded by the failure issue #${failure_number}."
  exit 0
fi

if (( has_warnings )); then
  close_issue "${failure_number}" "${failure_state}" "${FAILURE_RECOVERY_MARKER}" \
    "The nightly operations audit has no failures on ${timestamp}; closing this incident.

- **Workflow run:** ${RUN_URL}"

  body="${WARNING_MARKER}
## 🩺 Nightly operations audit warnings

- **Timestamp:** ${timestamp}
- **Workflow run:** ${RUN_URL}
- **Simulated warning:** ${SIMULATED_WARNING:-false}
- **Maintainer:** @${MAINTAINER}

${report}"

  warning_comment="${WARNING_NOTIFY_MARKER}
@${MAINTAINER} The nightly operations audit reported warnings on ${timestamp}. Review the report above; this issue closes automatically when a run has no warnings.

- **Workflow run:** ${RUN_URL}"

  reopened=0
  if [[ -n "${warning_number}" ]]; then
    if [[ "${warning_state}" != "open" ]]; then
      if ! gh issue reopen "${warning_number}" --repo "${repo}"; then
        echo "::error::Could not reopen the operations audit warning issue #${warning_number}."
        exit 1
      fi
      reopened=1
      echo "Reopened operations audit warning issue #${warning_number}."
    fi
    payload="$(jq -c -n --arg body "${body}" '{body: $body}')"
    if ! printf '%s' "${payload}" | gh api --method PATCH "repos/${repo}/issues/${warning_number}" --input - > /dev/null; then
      echo "::error::Could not update the operations audit warning issue #${warning_number}."
      exit 1
    fi
    if ! gh issue edit "${warning_number}" --repo "${repo}" --add-assignee "${MAINTAINER}" > /dev/null; then
      echo "::error::Could not assign operations audit warning issue #${warning_number}."
      exit 1
    fi
    if (( warning_label_ready )); then
      if ! printf '{"labels":["%s"]}' "${WARNING_LABEL}" | gh api --method POST "repos/${repo}/issues/${warning_number}/labels" --input - > /dev/null; then
        echo "::warning::Could not apply the '${WARNING_LABEL}' label to issue #${warning_number}."
      fi
    fi
    echo "Updated operations audit warning issue #${warning_number}."
  else
    labels='[]'
    if (( warning_label_ready )); then
      labels="$(jq -c -n --arg label_value "${WARNING_LABEL}" '[$label_value]')"
    fi
    payload="$(jq -c -n --arg title "${WARNING_TITLE}" --arg body "${body}" --argjson labels "${labels}" --arg assignee "${MAINTAINER}" \
      '{title: $title, body: $body, labels: $labels, assignees: [$assignee]}')"
    created="$(printf '%s' "${payload}" | gh api --method POST "repos/${repo}/issues" --input -)" || {
      echo "::error::Could not create the operations audit warning issue."
      exit 1
    }
    warning_number="$(printf '%s' "${created}" | jq -r '.number')"
    reopened=1
    echo "Created operations audit warning issue #${warning_number}."
  fi

  # The maintainer tag is retried until a marked comment exists: a failed comment on a previous
  # run left the issue open with reopened=0, so reopened alone cannot carry the notification.
  notified=0
  if (( reopened == 0 )); then
    if ! comments="$(gh api --paginate --slurp "repos/${repo}/issues/${warning_number}/comments?per_page=100")"; then
      echo "::error::Could not list the comments of the operations audit warning issue #${warning_number}."
      exit 1
    fi
    if printf '%s' "${comments}" | jq -e --arg marker "${WARNING_NOTIFY_MARKER}" \
      '(add // []) | any((.body // "") | contains($marker))' > /dev/null; then
      notified=1
    fi
  fi
  if (( reopened || ! notified )); then
    if ! gh issue comment "${warning_number}" --repo "${repo}" --body "${warning_comment}" > /dev/null; then
      echo "::error::Could not comment on the operations audit warning issue #${warning_number}."
      exit 1
    fi
    echo "Commented on operations audit warning issue #${warning_number}."
  fi
  exit 0
fi

close_issue "${failure_number}" "${failure_state}" "${FAILURE_RECOVERY_MARKER}" \
  "The nightly operations audit passed on ${timestamp}; closing this incident.

- **Workflow run:** ${RUN_URL}"

if (( warning_marker_present )); then
  close_issue "${warning_number}" "${warning_state}" "${WARNING_RECOVERY_MARKER}" \
    "The nightly operations audit ran without warnings on ${timestamp}; closing this issue.

- **Workflow run:** ${RUN_URL}"
  echo "The audit passed without warnings and no audit issue requires action."
else
  echo "::warning::The report has no goat-it-audit-warnings marker; leaving the operations audit warning issue unchanged."
fi
