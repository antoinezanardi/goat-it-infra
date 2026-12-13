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

refuse_path_overrides

CHECKOUT_ROOT="${GOAT_IT_INFRA_ROOT:-/home/debian/goat-it-infra}"
readonly CHECKOUT_ROOT
[[ -d "${CHECKOUT_ROOT}/.git" ]] || {
  reject_sync "not-a-checkout"
  die "Not a Git checkout: ${CHECKOUT_ROOT}"
}

# The checkout may hold the deploy key and the root-owned controller calls it: only the reviewed
# Goat It repository may be fetched. The host is pinned too: HTTPS must be github.com, and an SSH
# host must match the host-local file under the secrets directory. The alias is deliberately not
# stored in this repository. The test harness overrides the whole origin.
readonly EXPECTED_ORIGIN_PATTERN='^(git@[A-Za-z0-9._-]+:|ssh://git@[A-Za-z0-9._-]+/|https://github\.com/)antoinezanardi/goat-it-infra(\.git)?$'
readonly ORIGIN_HOST_FILE="${SECRETS_DIR}/infra-origin.host"
origin_url="$(git -C "${CHECKOUT_ROOT}" remote get-url origin 2>/dev/null || true)"
if [[ -n "${GOAT_IT_EXPECTED_ORIGIN:-}" ]]; then
  [[ "${GOAT_IT_ALLOW_PATH_OVERRIDES:-0}" == "1" ]] || {
    reject_sync "unexpected-origin"
    die "GOAT_IT_EXPECTED_ORIGIN requires GOAT_IT_ALLOW_PATH_OVERRIDES=1"
  }
  [[ "${origin_url}" == "${GOAT_IT_EXPECTED_ORIGIN}" ]] || {
    reject_sync "unexpected-origin"
    die "The origin remote is not the expected Goat It repository"
  }
elif [[ ! "${origin_url}" =~ ${EXPECTED_ORIGIN_PATTERN} ]]; then
  reject_sync "unexpected-origin"
  die "The origin remote is not the expected Goat It repository"
elif [[ "${origin_url}" != https://github.com/* ]]; then
  origin_host=""
  if [[ "${origin_url}" =~ ^git@([A-Za-z0-9._-]+): ]]; then
    origin_host="${BASH_REMATCH[1]}"
  elif [[ "${origin_url}" =~ ^ssh://git@([A-Za-z0-9._-]+)/ ]]; then
    origin_host="${BASH_REMATCH[1]}"
  fi
  allowed_host=""
  problem="$(secret_file_problem "${ORIGIN_HOST_FILE}" "${SECRETS_DIR}" 2>/dev/null || true)"
  if [[ -z "${problem}" ]]; then
    allowed_host="$(head -n 1 -- "${ORIGIN_HOST_FILE}" 2>/dev/null || true)"
    allowed_host="${allowed_host%$'\r'}"
  fi
  [[ "${allowed_host}" =~ ^[A-Za-z0-9._-]+$ ]] || allowed_host=""
  if [[ -z "${origin_host}" || -z "${allowed_host}" || "${origin_host}" != "${allowed_host}" ]]; then
    reject_sync "unexpected-origin-host"
    die "The origin remote host is not the approved Goat It host (${ORIGIN_HOST_FILE})"
  fi
fi

ensure_state_dir
acquire_lock "${STATE_DIR}/deploy.lock" "sync-checkout"

cd "${CHECKOUT_ROOT}"
# Bound the fetch while the deploy lock is held: git has no timeout of its own, and a credential
# prompt or a stalled network would block every queued deploy.
export GIT_TERMINAL_PROMPT=0
if ! timeout 120 env GIT_SSH_COMMAND="${GIT_SSH_COMMAND:-ssh -o BatchMode=yes -o ConnectTimeout=15}" \
  git fetch --prune origin; then
  reject_sync "fetch-failed"
  die "git fetch failed or timed out"
fi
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
