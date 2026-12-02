#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
readonly SCRIPT_DIR
REPO_ROOT="$(cd -- "$SCRIPT_DIR/.." && pwd)"
readonly REPO_ROOT
SECRETS_DIR="${GOAT_IT_SECRETS_DIR:-/home/debian/goat-it-secrets}"
readonly SECRETS_DIR

usage() {
  echo "Usage: $0 <production|preproduction>" >&2
}

ENVIRONMENT="${1:-}"
if [[ -z "$ENVIRONMENT" ]]; then
  usage
  exit 2
fi
if [[ $# -gt 1 ]]; then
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

COMPOSE=(docker compose --env-file "$ENV_FILE" -f "$COMPOSE_FILE" -p "$PROJECT_NAME")

"${COMPOSE[@]}" config -q
"${COMPOSE[@]}" up -d --remove-orphans
"${COMPOSE[@]}" ps
"$SCRIPT_DIR/health-check.sh" "$ENVIRONMENT"
