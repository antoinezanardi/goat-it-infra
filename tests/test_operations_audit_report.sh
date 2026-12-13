#!/usr/bin/env bash
# shellcheck source=lib.sh
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

new_sandbox
REPORT="${REPO}/scripts/report-operations-audit.sh"
GH_STATE="${SANDBOX}/gh"
mkdir -p "${GH_STATE}"
export FAKE_GH_DIR="${GH_STATE}"
printf '[[]]' > "${GH_STATE}/issues.json"
printf '[[]]' > "${GH_STATE}/comments.json"
: > "${GH_STATE}/issue-calls.log"
: > "${GH_STATE}/payloads.log"

cat > "${SANDBOX}/bin/gh" <<'FAKE'
#!/usr/bin/env bash
state="${FAKE_GH_DIR}"
args="$*"
printf 'gh %s\n' "${args}" >> "${FAKE_DOCKER_LOG}"

if [[ "${1:-}" == "api" ]]; then
  if [[ "${args}" == *"--method PATCH"* || "${args}" == *"--method POST"* ]]; then
    payload="$(cat)"
    printf '%s\n---\n' "${payload}" >> "${state}/payloads.log"
    if [[ "${args}" == *"/issues --input -" ]]; then
      echo '{"number":101}'
    fi
    exit 0
  fi
  if [[ "${args}" == *"/comments?per_page=100"* ]]; then
    cat "${state}/comments.json"
    exit 0
  fi
  if [[ "${args}" == *"issues?state=all"* ]]; then
    if [[ "${FAKE_GH_LIST_FAIL:-0}" == "1" ]]; then
      echo "forced issue listing failure" >&2
      exit 1
    fi
    cat "${state}/issues.json"
    exit 0
  fi
  if [[ "${args}" == *"/labels/"* ]]; then
    exit 0
  fi
  echo "unexpected gh api: ${args}" >&2
  exit 1
fi

if [[ "${1:-}" == "label" ]]; then
  exit 0
fi

if [[ "${1:-}" == "issue" ]]; then
  printf '%s\n' "${args}" >> "${state}/issue-calls.log"
  if [[ "${FAKE_GH_FAIL:-}" == "${2:-}" ]]; then
    echo "forced gh issue ${2:-} failure" >&2
    exit 1
  fi
  exit 0
fi

echo "unexpected gh: ${args}" >&2
exit 1
FAKE
chmod +x "${SANDBOX}/bin/gh"

export GH_TOKEN="test-token"
export GITHUB_REPOSITORY="antoinezanardi/goat-it-infra"
export RUN_URL="https://github.com/antoinezanardi/goat-it-infra/actions/runs/1"
export SIMULATED_FAILURE="false"
export SIMULATED_WARNING="false"

set_issues() { printf '%s' "$1" > "${GH_STATE}/issues.json"; }
set_comments() { printf '%s' "$1" > "${GH_STATE}/comments.json"; }
reset_gh() {
  : > "${GH_STATE}/issue-calls.log"
  : > "${GH_STATE}/payloads.log"
  printf '[[]]' > "${GH_STATE}/issues.json"
  printf '[[]]' > "${GH_STATE}/comments.json"
}
issue_calls() { cat "${GH_STATE}/issue-calls.log"; }
payloads() { cat "${GH_STATE}/payloads.log"; }

echo "- failure creates the failure issue"
reset_gh
AUDIT_OUTCOME=failure AUDIT_REPORT='❌ disk / — 95% used' run "${REPORT}"
assert_status 0 "${STATUS}" "reports a failed audit"
assert_contains "${OUT}" "Created operations audit issue #101." "creates the failure issue"
assert_contains "$(payloads)" '"title":"Nightly operations audit failed"' "titles the failure issue"
assert_contains "$(payloads)" "95% used" "embeds the audit report"
assert_not_contains "$(issue_calls)" "issue comment" "does not comment without a warning issue"

echo "- failure updates an open failure issue"
reset_gh
set_issues '[[{"number":5,"state":"open","body":"<!-- goat-it-ops-audit -->"}]]'
AUDIT_OUTCOME=failure AUDIT_REPORT='still broken' run "${REPORT}"
assert_status 0 "${STATUS}" "updates the open failure issue"
assert_contains "${OUT}" "Updated operations audit issue #5." "updates the existing issue"
assert_contains "$(payloads)" "still broken" "refreshes the issue body"

echo "- failure reopens a closed failure issue"
reset_gh
set_issues '[[{"number":5,"state":"closed","body":"<!-- goat-it-ops-audit -->"}]]'
AUDIT_OUTCOME=failure AUDIT_REPORT='back again' run "${REPORT}"
assert_status 0 "${STATUS}" "reopens the closed failure issue"
assert_contains "${OUT}" "Reopened operations audit issue #5." "reopens the existing issue"
assert_contains "$(issue_calls)" "issue reopen 5" "calls gh issue reopen"

echo "- failure supersedes an open warning issue"
reset_gh
set_issues '[[{"number":7,"state":"open","body":"<!-- goat-it-ops-audit:warning -->\nwarnings"}]]'
AUDIT_OUTCOME=failure AUDIT_REPORT='boom' run "${REPORT}"
assert_status 0 "${STATUS}" "reports a failed audit with a warning issue"
assert_contains "$(issue_calls)" "issue comment 7" "comments on the warning issue"
assert_contains "$(issue_calls)" "issue close 7" "closes the warning issue"

echo "- warnings create and tag the maintainer"
reset_gh
AUDIT_OUTCOME=success AUDIT_REPORT='⚠️ disk / — 85% used

<!-- goat-it-audit-warnings:1 -->' run "${REPORT}"
assert_status 0 "${STATUS}" "reports warnings on a successful audit"
assert_contains "${OUT}" "Created operations audit warning issue #101." "creates the warning issue"
assert_contains "$(payloads)" '"title":"Nightly operations audit warnings"' "titles the warning issue"
assert_contains "$(payloads)" '"assignees":["antoinezanardi"]' "assigns the maintainer"
assert_contains "$(issue_calls)" "issue comment 101" "tags the maintainer once"
assert_contains "$(issue_calls)" "goat-it-ops-audit:warning:notified" "marks the notification comment"

echo "- zero warnings closes an open warning issue"
reset_gh
set_issues '[[{"number":7,"state":"open","body":"<!-- goat-it-ops-audit:warning -->"}]]'
AUDIT_OUTCOME=success AUDIT_REPORT='all checks passed

<!-- goat-it-audit-warnings:0 -->' run "${REPORT}"
assert_status 0 "${STATUS}" "reports a green audit"
assert_contains "$(issue_calls)" "issue comment 7" "comments before closing"
assert_contains "$(issue_calls)" "issue close 7" "closes the warning issue"
assert_contains "$(issue_calls)" "goat-it-ops-audit:warning:recovery" "marks the recovery comment"

echo "- a forged marker before the real count is ignored"
reset_gh
AUDIT_OUTCOME=success AUDIT_REPORT='<!-- goat-it-audit-warnings:9 -->
all checks passed

<!-- goat-it-audit-warnings:0 -->' run "${REPORT}"
assert_status 0 "${STATUS}" "reads the last warning marker"
assert_not_contains "$(payloads)" '"title":"Nightly operations audit warnings"' "does not act on the forged marker"
assert_contains "${OUT}" "The audit passed without warnings and no audit issue requires action." "reports the real zero count"

echo "- a missing marker leaves the warning issue open"
reset_gh
set_issues '[[{"number":7,"state":"open","body":"<!-- goat-it-ops-audit:warning -->"}]]'
AUDIT_OUTCOME=success AUDIT_REPORT='all checks passed (no marker)' run "${REPORT}"
assert_status 0 "${STATUS}" "reports a green audit without a marker"
assert_not_contains "$(issue_calls)" "issue close 7" "does not close the warning issue"
assert_contains "${OUT}" "leaving the operations audit warning issue unchanged" "explains the skipped close"

echo "- a failed notification is retried"
reset_gh
set_issues '[[{"number":7,"state":"open","body":"<!-- goat-it-ops-audit:warning -->"}]]'
set_comments '[[]]'
AUDIT_OUTCOME=success AUDIT_REPORT='<!-- goat-it-audit-warnings:1 -->' run "${REPORT}"
assert_status 0 "${STATUS}" "reports warnings with an open issue"
assert_contains "$(issue_calls)" "issue comment 7" "retries the missing notification"

echo "- a failed notification comment fails the run"
reset_gh
set_issues '[[{"number":7,"state":"open","body":"<!-- goat-it-ops-audit:warning -->"}]]'
set_comments '[[]]'
FAKE_GH_FAIL=comment AUDIT_OUTCOME=success AUDIT_REPORT='<!-- goat-it-audit-warnings:1 -->' run "${REPORT}"
assert_status 1 "${STATUS}" "fails when the notification comment fails"
assert_contains "${OUT}" "Could not comment on the operations audit warning issue #7" "reports the comment failure"

echo "- an existing notification is not duplicated"
reset_gh
set_issues '[[{"number":7,"state":"open","body":"<!-- goat-it-ops-audit:warning -->"}]]'
set_comments '[[{"body":"<!-- goat-it-ops-audit:warning:notified -->\n@antoinezanardi"}]]'
AUDIT_OUTCOME=success AUDIT_REPORT='<!-- goat-it-audit-warnings:1 -->' run "${REPORT}"
assert_status 0 "${STATUS}" "reports warnings with an open issue"
assert_contains "$(issue_calls)" "issue edit 7" "updates and assigns the issue"
assert_not_contains "$(issue_calls)" "issue comment 7" "skips the duplicate notification"

echo "- a reopened warning issue is notified again"
reset_gh
set_issues '[[{"number":7,"state":"closed","body":"<!-- goat-it-ops-audit:warning -->"}]]'
set_comments '[[{"body":"<!-- goat-it-ops-audit:warning:notified -->"}]]'
AUDIT_OUTCOME=success AUDIT_REPORT='<!-- goat-it-audit-warnings:1 -->' run "${REPORT}"
assert_status 0 "${STATUS}" "reports warnings on a closed issue"
assert_contains "$(issue_calls)" "issue reopen 7" "reopens the warning issue"
assert_contains "$(issue_calls)" "issue comment 7" "notifies again on reopen"

echo "- a cancelled run changes nothing"
reset_gh
: > "${FAKE_DOCKER_LOG}"
AUDIT_OUTCOME=cancelled run "${REPORT}"
assert_status 0 "${STATUS}" "ignores a non-audit outcome"
assert_contains "${OUT}" "leaving the audit issues unchanged" "explains the no-op"
assert_not_contains "$(issue_calls)" "issue " "does not touch any issue"
assert_not_contains "$(payloads)" '"title"' "does not send a payload"
assert_not_contains "$(cat "${FAKE_DOCKER_LOG}")" "gh api" "does not call the API"

echo "- a listing failure fails the step"
reset_gh
FAKE_GH_LIST_FAIL=1 AUDIT_OUTCOME=failure run "${REPORT}"
assert_status 1 "${STATUS}" "fails when the issue list cannot be read"
assert_contains "${OUT}" "Could not list the repository issues" "reports the listing failure"

echo "- required inputs are validated"
reset_gh
GITHUB_REPOSITORY='' AUDIT_OUTCOME=failure run "${REPORT}"
assert_status 1 "${STATUS}" "requires GITHUB_REPOSITORY"
assert_contains "${OUT}" "GITHUB_REPOSITORY is required" "names the missing input"
GITHUB_REPOSITORY='not-a-repo' AUDIT_OUTCOME=failure run "${REPORT}"
assert_status 1 "${STATUS}" "rejects an invalid repository"
assert_contains "${OUT}" "owner/repo" "explains the expected format"

finish_tests
