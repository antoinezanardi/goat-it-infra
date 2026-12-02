#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
readonly SCRIPT_DIR
REPO_ROOT="$(cd -- "$SCRIPT_DIR/.." && pwd)"
readonly REPO_ROOT
SECRETS_DIR="${GOAT_IT_SECRETS_DIR:-/home/debian/goat-it-secrets}"
readonly SECRETS_DIR

usage() {
  echo "Usage: $0 <production|preproduction> <api|web-admin|web-game> [image-tag]" >&2
}

ENVIRONMENT="${1:-}"
SERVICE="${2:-}"
TAG="${3:-}"
if [[ -z "$ENVIRONMENT" || -z "$SERVICE" ]]; then
  usage
  exit 2
fi
if [[ $# -gt 3 ]]; then
  usage
  exit 2
fi

case "$ENVIRONMENT" in
  production)
    PROJECT_NAME="goat-it-production"
    COMPOSE_FILE="$REPO_ROOT/compose/production/docker-compose.yml"
    ENV_FILE="$SECRETS_DIR/production.env"
    ;;
  preproduction)
    PROJECT_NAME="goat-it-preproduction"
    COMPOSE_FILE="$REPO_ROOT/compose/preproduction/docker-compose.yml"
    ENV_FILE="$SECRETS_DIR/preproduction.env"
    ;;
  *)
    usage
    exit 2
    ;;
esac

case "$SERVICE" in
  api | web-admin | web-game) ;;
  *)
    echo "Unsupported service: $SERVICE" >&2
    usage
    exit 2
    ;;
esac

if [[ -n "$TAG" && ! "$TAG" =~ ^[A-Za-z0-9._-]+$ ]]; then
  echo "Invalid image tag: $TAG" >&2
  exit 2
fi

if [[ ! -f "$COMPOSE_FILE" ]]; then
  echo "Missing Compose file: $COMPOSE_FILE" >&2
  exit 1
fi
if [[ ! -r "$ENV_FILE" ]]; then
  echo "Missing or unreadable environment file: $ENV_FILE" >&2
  exit 1
fi

PERMISSIONS="$(stat -c '%a' "$ENV_FILE")"
if [[ "$PERMISSIONS" != "600" && "$PERMISSIONS" != "400" ]]; then
  echo "Warning: $ENV_FILE has permissions $PERMISSIONS; expected 600." >&2
fi

if [[ -n "$TAG" ]]; then
  case "$SERVICE" in
    api) export API_TAG="$TAG" ;;
    web-admin) export WEB_ADMIN_TAG="$TAG" ;;
    web-game) export WEB_GAME_TAG="$TAG" ;;
  esac
fi

COMPOSE=(docker compose --env-file "$ENV_FILE" -f "$COMPOSE_FILE" -p "$PROJECT_NAME")

"${COMPOSE[@]}" config -q
"${COMPOSE[@]}" pull "$SERVICE"
"${COMPOSE[@]}" up -d --no-deps "$SERVICE"
"$SCRIPT_DIR/health-check.sh" "$ENVIRONMENT" "$SERVICE"
