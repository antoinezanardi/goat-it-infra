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
run "${SYNC}"
assert_status 0 "${STATUS}" "syncs to the tip without arguments"
assert_status "${C3}" "$(head_of_checkout)" "checkout is at the tip of main"
run "${SYNC}" "${C2}"
assert_status "${C2}" "$(head_of_checkout)" "deploys an explicit commit that is on main"
run "${SYNC}" --require-tip "${C2}"
assert_nonzero "${STATUS}" "--require-tip refuses a commit behind the tip"
assert_contains "${OUT}" "not the tip" "explains why"
run "${SYNC}" --require-tip "${C3}"
assert_status 0 "${STATUS}" "--require-tip accepts the tip"
run "${SYNC}" "${FEATURE}"
assert_nonzero "${STATUS}" "refuses a commit that is not on main"
assert_contains "${OUT}" "not on origin/main" "explains why"
run "${SYNC}" "not-a-sha"
assert_status 2 "${STATUS}" "rejects a malformed SHA"
run "${SYNC}" "$(printf 'a%.0s' {1..40})"
assert_nonzero "${STATUS}" "rejects an unknown SHA"
: "${C1}"

finish_tests
