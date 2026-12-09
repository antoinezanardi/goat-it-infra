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
  GOAT_IT_DEPLOY_BROKER_STABLE=1 GOAT_IT_DEPLOY_BROKER_REPO="${repo}" exec bash "${stable}" "$@"
fi
trap 'rm -f "$0"' EXIT

[[ -n "${GOAT_IT_DEPLOY_BROKER_REPO:-}" ]] || { echo "Missing GOAT_IT_DEPLOY_BROKER_REPO" >&2; exit 1; }

# shellcheck source=/dev/null
source "${GOAT_IT_DEPLOY_BROKER_REPO}/scripts/lib/common.sh"

CORRELATION_ID="${GOAT_IT_DEPLOY_CORRELATION_ID:-unknown}"

usage() {
  cat >&2 <<'EOF'
Usage:
  deploy-broker.sh [--require-tip] <sha> <production|preproduction> stack
  deploy-broker.sh [--require-tip] <sha> <production|preproduction> service <api|web-admin|web-game> [tag]
EOF
}

REQUIRE_TIP=0
POSITIONAL=()
for arg in "$@"; do
  case "${arg}" in
    --require-tip) REQUIRE_TIP=1 ;;
    -*) usage; exit 2 ;;
    *) POSITIONAL+=("${arg}") ;;
  esac
done

[[ ${#POSITIONAL[@]} -ge 3 ]] || { usage; exit 2; }
SHA="${POSITIONAL[0]}"
ENVIRONMENT_ARG="${POSITIONAL[1]}"
KIND="${POSITIONAL[2]}"
[[ "${SHA}" =~ ^[0-9a-f]{40}$ ]] || usage_error "Invalid commit SHA (expected 40 lowercase hex characters)"
load_environment "${ENVIRONMENT_ARG}" || { usage; exit 2; }
ensure_state_dir

SERVICE=""
TAG=""
case "${KIND}" in
  stack)
    [[ ${#POSITIONAL[@]} -eq 3 ]] || { usage; exit 2; }
    ;;
  service)
    [[ ${#POSITIONAL[@]} -ge 4 && ${#POSITIONAL[@]} -le 5 ]] || { usage; exit 2; }
    SERVICE="${POSITIONAL[3]}"
    TAG="${POSITIONAL[4]:-}"
    case "${SERVICE}" in
      api | web-admin | web-game) ;;
      *) usage_error "Unsupported service: ${SERVICE}" ;;
    esac
    if [[ -n "${TAG}" && ! "${TAG}" =~ ^[A-Za-z0-9_][A-Za-z0-9._-]{0,127}$ ]]; then
      usage_error "Invalid image tag: ${TAG}"
    fi
    ;;
  *)
    usage
    exit 2
    ;;
esac

unset GOAT_IT_DEPLOY_LOCK_HELD
audit "deploy-broker queued env=${ENVIRONMENT} kind=${KIND} target=${SERVICE:-stack} commit=${SHA} correlation=${CORRELATION_ID}"
acquire_lock "${STATE_DIR}/deploy.lock" "deploy-broker"
export GOAT_IT_DEPLOY_LOCK_HELD=1
audit "deploy-broker start env=${ENVIRONMENT} kind=${KIND} target=${SERVICE:-stack} commit=${SHA} correlation=${CORRELATION_ID}"

sync_args=("${SHA}")
if [[ "${REQUIRE_TIP}" -eq 1 ]]; then
  sync_args=(--require-tip "${SHA}")
fi
if "${SCRIPT_DIR}/sync-checkout.sh" "${sync_args[@]}"; then
  :
else
  status=$?
  audit "deploy-broker FAILED env=${ENVIRONMENT} kind=${KIND} target=${SERVICE:-stack} step=sync status=${status} correlation=${CORRELATION_ID}"
  exit "${status}"
fi

if [[ "${KIND}" == "stack" ]]; then
  if "${SCRIPT_DIR}/deploy-stack.sh" "${ENVIRONMENT}"; then
    :
  else
    status=$?
    audit "deploy-broker FAILED env=${ENVIRONMENT} kind=${KIND} target=stack step=deploy status=${status}"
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
    audit "deploy-broker FAILED env=${ENVIRONMENT} kind=${KIND} target=${SERVICE} step=deploy status=${status} correlation=${CORRELATION_ID}"
    exit "${status}"
  fi
fi

audit "deploy-broker ok env=${ENVIRONMENT} kind=${KIND} target=${SERVICE:-stack} commit=${SHA} correlation=${CORRELATION_ID}"
