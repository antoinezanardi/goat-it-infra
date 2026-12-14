#!/usr/bin/env bash
set -euo pipefail

# CI guard: env/*.env.example files hold no secrets, carry the environment's public CORS origin, and
# list exactly the variables the Compose stacks require. Run from anywhere; prints variable names,
# never values.

# shellcheck source=lib/common.sh
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/lib/common.sh"

STATUS=0
fail() {
  echo "::error file=$1::$2"
  STATUS=1
}

secret_placeholder() {
  case "$1" in
    API_KEY_HMAC_SECRET | ADMIN_API_KEY | GAME_API_KEY | MONGODB_ROOT_USERNAME | MONGODB_ROOT_PASSWORD | MONGODB_USERNAME | MONGODB_PASSWORD) echo "CHANGE_ME" ;;
    SENTRY_DSN | NUXT_PUBLIC_SENTRY_DSN) echo "https://CHANGE_ME@sentry.invalid/0" ;;
    *) return 1 ;;
  esac
}

# Variables the Compose files reference in any interpolation form: ${VAR}, ${VAR:?},
# ${VAR:-...}, ${VAR:+...}, plus top-level secret environments (`environment: VAR`). Commented
# lines are ignored.
required_variables() {
  {
    sed -E 's/[[:space:]]+#.*$//' "${REPO_ROOT}"/compose/*/docker-compose.yml \
      | grep -v '^[[:space:]]*#' \
      | grep -o -E '\$\{[A-Z_][A-Z0-9_]*[^}]*\}' \
      | sed -E 's/^\$\{([A-Z_][A-Z0-9_]*).*/\1/' || true
    sed -E 's/[[:space:]]+#.*$//' "${REPO_ROOT}"/compose/*/docker-compose.yml \
      | grep -v '^[[:space:]]*#' \
      | awk '
        /^secrets:/ { in_secrets = 1; next }
        /^[^[:space:]]/ { in_secrets = 0 }
        in_secrets && /^[[:space:]]+environment:[[:space:]]*[A-Z_][A-Z0-9_]*[[:space:]]*$/ {
          line = $0
          sub(/^[[:space:]]+environment:[[:space:]]*/, "", line)
          sub(/[[:space:]]+$/, "", line)
          print line
        }
      '
  } | sort -u
}

for environment in production preproduction; do
  example="env/${environment}.env.example"
  [[ -f "${REPO_ROOT}/${example}" ]] || { fail "${example}" "Missing example file."; continue; }
  load_environment "${environment}"

  keys=""
  while IFS= read -r line; do
    [[ -z "${line}" || "${line}" =~ ^[[:space:]]*# ]] && continue
    if [[ ! "${line}" =~ ^([A-Z_][A-Z0-9_]*)=(.*)$ ]]; then
      fail "${example}" "Unparseable line (expected KEY=VALUE)."
      continue
    fi
    key="${BASH_REMATCH[1]}"
    value="${BASH_REMATCH[2]}"
    keys+="${key}"$'\n'
    if [[ "${key}" == *_TAG ]]; then
      if [[ "${environment}" == "production" ]]; then
        [[ "${value}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail "${example}" "${key} must be a vX.Y.Z release tag in production."
      else
        [[ "${value}" =~ ^[A-Za-z0-9_][A-Za-z0-9._-]{0,127}$ ]] || fail "${example}" "${key} must be an image tag."
      fi
    elif [[ "${key}" == "CORS_ORIGIN" ]]; then
      [[ "${value}" == "${CORS_ORIGIN}" ]] || fail "${example}" "${key} must be ${CORS_ORIGIN}."
    elif expected="$(secret_placeholder "${key}")"; then
      [[ "${value}" == "${expected}" ]] || fail "${example}" "${key} must be the placeholder ${expected} (never a real value)."
    else
      fail "${example}" "${key} is not a known variable; update scripts/check-env-examples.sh."
    fi
  done < "${REPO_ROOT}/${example}"

  if ! diff <(printf '%s' "${keys}" | sort -u) <(required_variables) > /dev/null; then
    fail "${example}" "Variables differ from those required by compose/*/docker-compose.yml."
  fi
done

exit "${STATUS}"
