#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="${GOAT_IT_INFRA_ROOT:-/home/debian/goat-it-infra}"
readonly REPO_ROOT

if [[ ! -d "$REPO_ROOT/.git" ]]; then
  echo "Not a Git checkout: $REPO_ROOT" >&2
  exit 1
fi

cd "$REPO_ROOT"
git fetch --prune origin
git reset --hard origin/main
git --no-pager log -1 --oneline
