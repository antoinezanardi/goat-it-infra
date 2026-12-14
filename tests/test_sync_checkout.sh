#!/usr/bin/env bash
# shellcheck source=lib.sh
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

new_sandbox
export HOME="${SANDBOX}/home"
mkdir -p "${HOME}"
git config --global user.email test@example.invalid
git config --global user.name test
git config --global init.defaultBranch main
git config --global protocol.file.allow always

SYNC="${REPO}/scripts/sync-checkout.sh"
ORIGIN="${SANDBOX}/origin.git"
WORK="${SANDBOX}/work"
export GOAT_IT_INFRA_ROOT="${SANDBOX}/checkout"
# The test origin is a local bare repository; the deployment allow-list is for the VPS.
export GOAT_IT_EXPECTED_ORIGIN="${ORIGIN}"

git init -q --bare "${ORIGIN}"
git clone -q "${ORIGIN}" "${WORK}" 2> /dev/null
commit() { (cd "${WORK}" && echo "$1" > file && git add file && git commit -q -m "$1" && git rev-parse HEAD); }
C1="$(commit one)"
C2="$(commit two)"
(cd "${WORK}" && git push -q origin main)
git clone -q "${ORIGIN}" "${GOAT_IT_INFRA_ROOT}"
(cd "${WORK}" && git checkout -q -b feature && echo side > side && git add side && git commit -q -m side && git push -q origin feature)
FEATURE="$(cd "${WORK}" && git rev-parse HEAD)"
C3="$(cd "${WORK}" && git checkout -q main && commit three)"
(cd "${WORK}" && git push -q origin main)
head_of_checkout() { git -C "${GOAT_IT_INFRA_ROOT}" rev-parse HEAD; }

echo "- sync-checkout"
GOAT_IT_ALLOW_PATH_OVERRIDES=0 run "${SYNC}"
assert_nonzero "${STATUS}" "refuses a path override without the explicit flag"
assert_contains "${OUT}" "not allowed here" "explains the path override refusal"
export GOAT_IT_EXPECTED_ORIGIN="${SANDBOX}/other.git"
run "${SYNC}"
assert_nonzero "${STATUS}" "refuses an unexpected origin"
assert_contains "${OUT}" "not the expected Goat It repository" "explains the origin refusal"
assert_contains "$(cat "${GOAT_IT_STATE_DIR}/deploy-history.log")" "sync-checkout REJECTED reason=unexpected-origin" "audits the origin refusal"
export GOAT_IT_EXPECTED_ORIGIN="${ORIGIN}"
run "${SYNC}"
assert_status 0 "${STATUS}" "syncs to the tip without arguments"
assert_status "${C3}" "$(head_of_checkout)" "checkout is at the tip of main"
run "${SYNC}" "${C2}"
assert_status "${C2}" "$(head_of_checkout)" "deploys an explicit commit that is on main"
run "${SYNC}" --require-tip "${C2}"
assert_nonzero "${STATUS}" "--require-tip refuses a commit behind the tip"
assert_contains "${OUT}" "not the tip" "explains why"
assert_contains "$(cat "${GOAT_IT_STATE_DIR}/deploy-history.log")" "sync-checkout REJECTED reason=not-tip commit=${C2}" "audits the tip refusal"
run "${SYNC}" --require-tip "${C3}"
assert_status 0 "${STATUS}" "--require-tip accepts the tip"
run "${SYNC}" "${FEATURE}"
assert_nonzero "${STATUS}" "refuses a commit that is not on main"
assert_contains "${OUT}" "not on origin/main" "explains why"
assert_contains "$(cat "${GOAT_IT_STATE_DIR}/deploy-history.log")" "sync-checkout REJECTED reason=not-on-main commit=${FEATURE}" "audits the not-on-main refusal"
run "${SYNC}" "not-a-sha"
assert_status 2 "${STATUS}" "rejects a malformed SHA"
assert_contains "$(cat "${GOAT_IT_STATE_DIR}/deploy-history.log")" "sync-checkout REJECTED reason=invalid-sha" "audits the malformed SHA"
run "${SYNC}" "$(printf 'a%.0s' {1..40})"
assert_nonzero "${STATUS}" "rejects an unknown SHA"
assert_contains "$(cat "${GOAT_IT_STATE_DIR}/deploy-history.log")" "sync-checkout REJECTED reason=unknown-commit commit=$(printf 'a%.0s' {1..40})" "audits the unknown commit"

echo "- sync-checkout pins the SSH origin host"
export GOAT_IT_EXPECTED_ORIGIN=""
HOST_FILE="${GOAT_IT_SECRETS_DIR}/infra-origin.host"
(cd "${GOAT_IT_INFRA_ROOT}" && git remote set-url origin git@allowed.example.invalid:antoinezanardi/goat-it-infra.git)
rm -f "${HOST_FILE}"
run "${SYNC}"
assert_nonzero "${STATUS}" "refuses an SSH origin without the host allow-list file"
assert_contains "${OUT}" "not the approved Goat It host" "explains the missing host allow-list"
assert_contains "$(cat "${GOAT_IT_STATE_DIR}/deploy-history.log")" "sync-checkout REJECTED reason=unexpected-origin-host" "audits the missing host allow-list"
printf 'other.example.invalid\n' > "${HOST_FILE}"
chmod 600 "${HOST_FILE}"
run "${SYNC}"
assert_nonzero "${STATUS}" "refuses an SSH host that is not allow-listed"
assert_contains "${OUT}" "not the approved Goat It host" "explains the host mismatch"
printf 'allowed.example.invalid\n' > "${HOST_FILE}"
chmod 644 "${HOST_FILE}"
run "${SYNC}"
assert_nonzero "${STATUS}" "refuses an insecure host allow-list mode"
assert_contains "${OUT}" "not the approved Goat It host" "explains the insecure host allow-list"
chmod 600 "${HOST_FILE}"
export GIT_SSH_COMMAND=/bin/false
run "${SYNC}"
unset GIT_SSH_COMMAND
assert_nonzero "${STATUS}" "passes the host guard and fails at the fetch"
assert_contains "${OUT}" "git fetch failed" "reports the fetch failure after the host guard"
(cd "${GOAT_IT_INFRA_ROOT}" && git remote set-url origin ssh://git@allowed.example.invalid/antoinezanardi/goat-it-infra.git)
export GIT_SSH_COMMAND=/bin/false
run "${SYNC}"
unset GIT_SSH_COMMAND
assert_nonzero "${STATUS}" "passes the host guard for an ssh:// origin"
assert_contains "${OUT}" "git fetch failed" "reports the fetch failure for an ssh:// origin"
(cd "${GOAT_IT_INFRA_ROOT}" && git remote set-url origin git@allowed.example.invalid:antoinezanardi/goat-it-infra.git)
printf 'allowed.example.invalid\r\n' > "${HOST_FILE}"
chmod 600 "${HOST_FILE}"
export GIT_SSH_COMMAND=/bin/false
run "${SYNC}"
unset GIT_SSH_COMMAND
assert_nonzero "${STATUS}" "strips a CR from the host allow-list"
assert_contains "${OUT}" "git fetch failed" "reports the fetch failure after the CR strip"
: "${C1}"

finish_tests
