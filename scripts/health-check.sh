#!/usr/bin/env bash
set -euo pipefail

readonly MAX_ATTEMPTS=10
readonly RETRY_DELAY_SECONDS=3

usage() {
  echo "Usage: $0 <production|preproduction> [api|web-admin|web-game|all]" >&2
}

ENVIRONMENT="${1:-}"
SERVICE="${2:-all}"
if [[ -z "$ENVIRONMENT" ]]; then
  usage
  exit 2
fi
if [[ $# -gt 2 ]]; then
  usage
  exit 2
fi

case "$ENVIRONMENT" in
  production)
    API_URL="http://127.0.0.1:9696/health"
    WEB_ADMIN_URL="http://127.0.0.1:3006/"
    WEB_GAME_URL="http://127.0.0.1:3007/healthz"
    ;;
  preproduction)
    API_URL="http://127.0.0.1:9494/health"
    WEB_ADMIN_URL="http://127.0.0.1:3004/"
    WEB_GAME_URL="http://127.0.0.1:3005/healthz"
    ;;
  *)
    usage
    exit 2
    ;;
esac

check_url() {
  local name="$1"
  local url="$2"
  local attempt

  for ((attempt = 1; attempt <= MAX_ATTEMPTS; attempt++)); do
    if curl --fail --silent --show-error --location --max-time 5 --output /dev/null "$url"; then
      echo "$name is healthy ($url)"
      return 0
    fi
    echo "$name not ready yet (attempt $attempt/$MAX_ATTEMPTS): $url" >&2
    sleep "$RETRY_DELAY_SECONDS"
  done

  echo "$name failed its health check: $url" >&2
  return 1
}

case "$SERVICE" in
  api)
    check_url "api" "$API_URL"
    ;;
  web-admin)
    check_url "web-admin" "$WEB_ADMIN_URL"
    ;;
  web-game)
    check_url "web-game" "$WEB_GAME_URL"
    ;;
  all)
    check_url "api" "$API_URL"
    check_url "web-admin" "$WEB_ADMIN_URL"
    check_url "web-game" "$WEB_GAME_URL"
    ;;
  *)
    echo "Unsupported service: $SERVICE" >&2
    usage
    exit 2
    ;;
esac
