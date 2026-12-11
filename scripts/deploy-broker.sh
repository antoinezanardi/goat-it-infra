#!/usr/bin/env bash
set -euo pipefail

# The wrapper lives in the checkout, but sync-checkout.sh resets that checkout. Re-exec from a
# stable copy so the running script cannot be replaced under bash.
if [[ "${GOAT_IT_DEPLOY_BROKER_STABLE:-0}" != "1" ]]; then
  repo="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
  stable="$(mktemp "${TMPDIR:-/tmp}/goat-it-deploy-broker.XXXXXX")"
  cp -- "$0" "${stable}"
  chmod 700 "${stable}"
  trap 'rm -f "${stable}"' EXIT
  export GOAT_IT_DEPLOY_BROKER_STABLE=1
  export GOAT_IT_DEPLOY_BROKER_STABLE_FILE="${stable}"
  export GOAT_IT_DEPLOY_BROKER_REPO="${repo}"
  exec bash "${stable}" "$@"
fi

# Only the copy created by the wrapper above may delete itself. A manual GOAT_IT_DEPLOY_BROKER_STABLE=1
# must never remove the checked-out script.
if [[ -z "${GOAT_IT_DEPLOY_BROKER_STABLE_FILE:-}" || "$0" != "${GOAT_IT_DEPLOY_BROKER_STABLE_FILE}" ]]; then
  echo "Refusing to run: GOAT_IT_DEPLOY_BROKER_STABLE=1 is set but this is not the wrapper's stable copy." >&2
  exit 1
fi
case "$0" in
  "${TMPDIR:-/tmp}"/goat-it-deploy-broker.*) ;;
  *)
    echo "Refusing to run: the stable broker copy is outside ${TMPDIR:-/tmp}." >&2
    exit 1
    ;;
esac
trap 'rm -f "$0"' EXIT

[[ -n "${GOAT_IT_DEPLOY_BROKER_REPO:-}" ]] || { echo "Missing GOAT_IT_DEPLOY_BROKER_REPO" >&2; exit 1; }

# shellcheck source=/dev/null
source "${GOAT_IT_DEPLOY_BROKER_REPO}/scripts/lib/common.sh"
ensure_state_dir

CORRELATION_ID="${GOAT_IT_DEPLOY_CORRELATION_ID:-unknown}"
if [[ ! "${CORRELATION_ID}" =~ ^[A-Za-z0-9._/-]{1,160}$ ]]; then
  # Never log the rejected value: a newline could forge a later audit segment.
  CORRELATION_ID=""
  audit "deploy-broker REJECTED env=unknown kind=unknown reason=invalid-correlation"
  echo "Invalid correlation id: expected 1-160 characters from A-Z a-z 0-9 . _ / -" >&2
  exit 2
fi

usage() {
  cat >&2 <<'EOF'
Usage:
  deploy-broker.sh [--require-tip] <sha> <production|preproduction> stack
  deploy-broker.sh [--require-tip] <sha> <production|preproduction> service <api|web-admin|web-game> [tag]
EOF
}

KIND=""
SERVICE=""
TAG=""
reject_broker() {
  local reason="$1" kind_display="unknown"
  case "${KIND:-}" in
    stack | service) kind_display="${KIND}" ;;
  esac
  audit "deploy-broker REJECTED env=${ENVIRONMENT:-unknown} kind=${kind_display} reason=${reason} correlation=${CORRELATION_ID}"
  echo "Deploy rejected: ${reason}" >&2
  exit 2
}

REQUIRE_TIP=0
POSITIONAL=()
for arg in "$@"; do
  case "${arg}" in
    --require-tip) REQUIRE_TIP=1 ;;
    -*)
      usage
      reject_broker "invalid-arguments"
      ;;
    *) POSITIONAL+=("${arg}") ;;
  esac
done

if [[ ${#POSITIONAL[@]} -lt 3 ]]; then
  usage
  reject_broker "invalid-arguments"
fi
SHA="${POSITIONAL[0]}"
ENVIRONMENT_ARG="${POSITIONAL[1]}"
KIND="${POSITIONAL[2]}"
[[ "${SHA}" =~ ^[0-9a-f]{40}$ ]] || reject_broker "invalid-sha"
load_environment "${ENVIRONMENT_ARG}" || reject_broker "invalid-environment"

case "${KIND}" in
  stack)
    [[ ${#POSITIONAL[@]} -eq 3 ]] || reject_broker "invalid-arguments"
    ;;
  service)
    [[ ${#POSITIONAL[@]} -ge 4 && ${#POSITIONAL[@]} -le 5 ]] || reject_broker "invalid-arguments"
    SERVICE="${POSITIONAL[3]}"
    TAG="${POSITIONAL[4]:-}"
    case "${SERVICE}" in
      api | web-admin | web-game) ;;
      *) reject_broker "invalid-service" ;;
    esac
    if [[ -n "${TAG}" && ! "${TAG}" =~ ^[A-Za-z0-9_][A-Za-z0-9._-]{0,127}$ ]]; then
      reject_broker "invalid-tag"
    fi
    if [[ "${ENVIRONMENT}" == "production" && -n "${TAG}" && ! "${TAG}" =~ ${PRODUCTION_TAG_PATTERN} ]]; then
      reject_broker "production-tag-policy"
    fi
    ;;
  *)
    reject_broker "invalid-kind"
    ;;
esac

# Production deploys must vouch for the exact tip of main. The escape hatch exists for an explicit,
# audited break-glass and must never be the default.
if [[ "${ENVIRONMENT}" == "production" && "${REQUIRE_TIP}" -ne 1 ]]; then
  if [[ "${GOAT_IT_DEPLOY_ALLOW_NON_TIP:-0}" == "1" ]]; then
    audit "deploy-broker require-tip bypassed env=production commit=${SHA} correlation=${CORRELATION_ID}"
  else
    reject_broker "require-tip"
  fi
fi

unset GOAT_IT_DEPLOY_LOCK_HELD
audit "deploy-broker queued env=${ENVIRONMENT} kind=${KIND} target=${SERVICE:-stack} commit=${SHA} correlation=${CORRELATION_ID}"
acquire_lock "${STATE_DIR}/deploy.lock" "deploy-broker"
export GOAT_IT_DEPLOY_LOCK_HELD=1
audit "deploy-broker start env=${ENVIRONMENT} kind=${KIND} target=${SERVICE:-stack} commit=${SHA} correlation=${CORRELATION_ID}"

# Hand the deploy-lock descriptor to every direct worker and keep it open there: the kernel keeps
# the lock even when the broker is killed while a worker still runs. The workers skip re-acquiring
# it through the exported flag, and the deploy scripts close the descriptor for external hooks.
sync_args=("${SHA}")
if [[ "${REQUIRE_TIP}" -eq 1 ]]; then
  sync_args=(--require-tip "${SHA}")
fi
if "${SCRIPT_DIR}/sync-checkout.sh" "${sync_args[@]}"; then
  :
else
  status=$?
  audit "deploy-broker FAILED env=${ENVIRONMENT} kind=${KIND} target=${SERVICE:-stack} step=sync status=${status} commit=${SHA} correlation=${CORRELATION_ID}"
  exit "${status}"
fi

if [[ "${KIND}" == "stack" ]]; then
  if "${SCRIPT_DIR}/deploy-stack.sh" "${ENVIRONMENT}"; then
    :
  else
    status=$?
    audit "deploy-broker FAILED env=${ENVIRONMENT} kind=${KIND} target=stack step=deploy status=${status} commit=${SHA} correlation=${CORRELATION_ID}"
    exit "${status}"
  fi
else
  deploy_args=("${ENVIRONMENT}" "${SERVICE}")
  if [[ -n "${TAG}" ]]; then
    deploy_args+=("${TAG}")
  fi
  if "${SCRIPT_DIR}/deploy-service.sh" "${deploy_args[@]}"; then
    :
  else
    status=$?
    audit "deploy-broker FAILED env=${ENVIRONMENT} kind=${KIND} target=${SERVICE} step=deploy status=${status} commit=${SHA} correlation=${CORRELATION_ID}"
    exit "${status}"
  fi
fi

audit "deploy-broker ok env=${ENVIRONMENT} kind=${KIND} target=${SERVICE:-stack} commit=${SHA} correlation=${CORRELATION_ID}"
