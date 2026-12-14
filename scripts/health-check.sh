#!/usr/bin/env bash
set -euo pipefail

# shellcheck source=lib/common.sh
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/lib/common.sh"

readonly MAX_ATTEMPTS=10
RETRY_DELAY_SECONDS="${GOAT_IT_HEALTH_RETRY_DELAY:-3}"
if [[ ! "${RETRY_DELAY_SECONDS}" =~ ^[0-9]+$ ]]; then
  echo "GOAT_IT_HEALTH_RETRY_DELAY must be a non-negative integer" >&2
  exit 2
fi
readonly RETRY_DELAY_SECONDS

usage() {
  echo "Usage: $0 <production|preproduction> [api|web-admin|web-game|all]" >&2
}

ENVIRONMENT_ARG="${1:-}"
SERVICE="${2:-all}"
if [[ -z "${ENVIRONMENT_ARG}" || $# -gt 2 ]]; then
  usage
  exit 2
fi
load_environment "${ENVIRONMENT_ARG}" || { usage; exit 2; }

API_URL="http://127.0.0.1:${API_PORT}/health"
WEB_ADMIN_URL="http://127.0.0.1:${WEB_ADMIN_PORT}/"
WEB_GAME_URL="http://127.0.0.1:${WEB_GAME_PORT}/healthz"

check_url() {
  local name="$1"
  local url="$2"
  local attempt

  for ((attempt = 1; attempt <= MAX_ATTEMPTS; attempt++)); do
    if curl --fail --silent --show-error --location --max-time 5 --output /dev/null "${url}" 9>&-; then
      echo "${name} is healthy (${url})"
      return 0
    fi
    echo "${name} not ready yet (attempt ${attempt}/${MAX_ATTEMPTS}): ${url}" >&2
    sleep "${RETRY_DELAY_SECONDS}"
  done

  echo "${name} failed its health check: ${url}" >&2
  return 1
}

case "${SERVICE}" in
  api)
    check_url "api" "${API_URL}"
    ;;
  web-admin)
    check_url "web-admin" "${WEB_ADMIN_URL}"
    ;;
  web-game)
    check_url "web-game" "${WEB_GAME_URL}"
    ;;
  all)
    check_url "api" "${API_URL}"
    check_url "web-admin" "${WEB_ADMIN_URL}"
    check_url "web-game" "${WEB_GAME_URL}"
    ;;
  *)
    echo "Unsupported service: ${SERVICE}" >&2
    usage
    exit 2
    ;;
esac
