#!/usr/bin/env bash
set -euo pipefail

# shellcheck source=lib/common.sh
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/lib/common.sh"

usage() {
  echo "Usage: $0 [--require-tip] [<commit-sha>]" >&2
  echo "  Without a SHA, resets the checkout to the tip of origin/main." >&2
  echo "  With a SHA, the commit must already be on origin/main." >&2
  echo "  --require-tip additionally refuses a SHA that is not the current tip." >&2
}

reject_sync() {
  local reason="$1" commit="${2:-}"
  audit "sync-checkout REJECTED reason=${reason}${commit:+ commit=${commit}}"
}

REQUIRE_TIP=0
SHA=""
for arg in "$@"; do
  case "${arg}" in
    --require-tip) REQUIRE_TIP=1 ;;
    -*)
      reject_sync "invalid-arguments"
      usage
      exit 2
      ;;
    *)
      if [[ -n "${SHA}" ]]; then
        reject_sync "invalid-arguments"
        usage
        exit 2
      fi
      SHA="${arg}"
      ;;
  esac
done
if [[ -n "${SHA}" && ! "${SHA}" =~ ^[0-9a-f]{40}$ ]]; then
  reject_sync "invalid-sha"
  usage_error "Invalid commit SHA (expected 40 lowercase hex characters)"
fi
if [[ "${REQUIRE_TIP}" -eq 1 && -z "${SHA}" ]]; then
  reject_sync "invalid-arguments"
  usage_error "--require-tip needs a commit SHA"
fi

CHECKOUT_ROOT="${GOAT_IT_INFRA_ROOT:-/home/debian/goat-it-infra}"
readonly CHECKOUT_ROOT
[[ -d "${CHECKOUT_ROOT}/.git" ]] || {
  reject_sync "not-a-checkout"
  die "Not a Git checkout: ${CHECKOUT_ROOT}"
}

ensure_state_dir
acquire_lock "${STATE_DIR}/deploy.lock" "sync-checkout"

cd "${CHECKOUT_ROOT}"
git fetch --prune origin
TIP="$(git rev-parse 'origin/main^{commit}')"

if [[ -z "${SHA}" ]]; then
  TARGET="${TIP}"
else
  git cat-file -e "${SHA}^{commit}" 2>/dev/null || {
    reject_sync "unknown-commit" "${SHA}"
    die "Commit ${SHA} is unknown to origin"
  }
  git merge-base --is-ancestor "${SHA}" "${TIP}" || {
    reject_sync "not-on-main" "${SHA}"
    die "Commit ${SHA} is not on origin/main; refusing to deploy it"
  }
  if [[ "${REQUIRE_TIP}" -eq 1 && "${SHA}" != "${TIP}" ]]; then
    reject_sync "not-tip" "${SHA}"
    die "Commit ${SHA} is not the tip of origin/main (${TIP}); main moved, re-run from the latest commit"
  fi
  TARGET="${SHA}"
fi

git reset --hard "${TARGET}"
git --no-pager log -1 --oneline
audit "sync-checkout commit=${TARGET}"
