#!/usr/bin/env bash
# Minimal assertion helpers for the script tests. Source this file.
# shellcheck disable=SC2034  # REPO, OUT and STATUS are consumed by the test files that source this one
set -u

if [[ "${GOAT_IT_TESTS_IN_CONTAINER:-0}" != "1" ]]; then
  echo "Refusing to run: these tests modify the machine. Use tests/run.sh." >&2
  exit 1
fi

REPO="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
FAILURES=0

ok() { echo "  ok   - $1"; }
ko() { echo "  FAIL - $1"; FAILURES=$((FAILURES + 1)); }

assert_status() { # expected actual description
  if [[ "$1" == "$2" ]]; then ok "$3"; else ko "$3 (expected status $1, got $2)"; fi
}
assert_nonzero() { # actual description
  if [[ "$1" != "0" ]]; then ok "$2"; else ko "$2 (expected a failure, got status 0)"; fi
}
assert_before() { # first second description
  local first_line second_line
  first_line="$(grep -n -F "$1" "${FAKE_DOCKER_LOG}" 2>/dev/null | head -n 1 | cut -d: -f1)"
  second_line="$(grep -n -F "$2" "${FAKE_DOCKER_LOG}" 2>/dev/null | head -n 1 | cut -d: -f1)"
  if [[ -n "${first_line}" && -n "${second_line}" && "${first_line}" -lt "${second_line}" ]]; then
    ok "$3"
  else
    ko "$3 (expected '$1' before '$2')"
  fi
}
assert_contains() { # haystack needle description
  if [[ "$1" == *"$2"* ]]; then ok "$3"; else ko "$3 (missing: $2)"; fi
}
assert_not_contains() { # haystack needle description
  if [[ "$1" != *"$2"* ]]; then ok "$3"; else ko "$3 (unexpected: $2)"; fi
}
assert_file() { # path description
  if [[ -e "$1" ]]; then ok "$2"; else ko "$2 (missing file $1)"; fi
}
assert_symlink() { # path description
  if [[ -L "$1" ]]; then ok "$2"; else ko "$2 (not a symlink: $1)"; fi
}
first_file() { # glob-dir pattern
  find "$1" -maxdepth 1 -name "$2" -print -quit 2> /dev/null
}
assert_no_file() { # path description
  if [[ ! -e "$1" ]]; then ok "$2"; else ko "$2 (unexpected file $1)"; fi
}

# Runs a command, capturing combined output in $OUT and the exit status in $STATUS.
run() {
  OUT="$("$@" 2>&1)" && STATUS=0 || STATUS=$?
}

new_sandbox() {
  SANDBOX="$(mktemp -d)"
  export SANDBOX
  mkdir -p "${SANDBOX}/bin"
  export PATH="${SANDBOX}/bin:${PATH}"
  export FAKE_DOCKER_LOG="${SANDBOX}/docker.log"
  : > "${FAKE_DOCKER_LOG}"

  cat > "${SANDBOX}/bin/docker" <<'FAKE'
#!/usr/bin/env bash
echo "docker $*" >> "${FAKE_DOCKER_LOG}"

fail_on="${FAKE_DOCKER_FAIL_ON:-__never__}"
if [[ "${fail_on}" != "__never__" && "$*" == *"${fail_on}"* ]]; then
  if [[ "${FAKE_DOCKER_FAIL_ONCE:-0}" == "1" ]]; then
    marker="${SANDBOX}/docker-fail-once"
    if [[ ! -e "${marker}" ]]; then
      : > "${marker}"
      echo "fake docker: forced failure" >&2
      exit 1
    fi
  else
    echo "fake docker: forced failure" >&2
    exit 1
  fi
fi

# compose ps -q <service>
if [[ "$1" == "compose" && "$*" == *" ps -q "* ]]; then
  echo "cid-${!#}"
  exit 0
fi

if [[ "$1" == "compose" && "$*" == *"config --images"* ]]; then
  echo "antoinezanardi/goat-it-web-admin:${WEB_ADMIN_TAG:-v1.0.0}"
  echo "antoinezanardi/goat-it-web-game:${WEB_GAME_TAG:-v1.0.0}"
  echo "antoinezanardi/goat-it-api:${API_TAG:-v1.0.0}"
  exit 0
fi

# migrate-mongo status: migrate-mongo prints PENDING in the Applied At column.
if [[ "$1" == "compose" && "$*" == *"migrate-mongo status"* ]]; then
  echo "┌──────────┬────────────┬─────────────────┐"
  echo "│ Filename │ Applied At │ Migration block │"
  echo "├──────────┼────────────┼─────────────────┤"
  for ((i = 1; i <= ${FAKE_MIGRATION_PENDING:-0}; i++)); do
    printf '│ 2026010100000%d-pending.ts │ PENDING │ │\n' "${i}"
  done
  echo "└──────────┴────────────┴─────────────────┘"
  exit 0
fi

if [[ "$1" == "inspect" && "$*" == *"State.Health.Status"* ]]; then
  echo "healthy"
  exit 0
fi

# docker inspect --format ... <container>
if [[ "$1" == "inspect" ]]; then
  container="${!#}"
  case "${container}" in
    cid-web-admin) image="antoinezanardi/goat-it-web-admin:v1.0.0" ;;
    cid-web-game) image="antoinezanardi/goat-it-web-game:v1.0.0" ;;
    *) image="antoinezanardi/goat-it-api:v1.0.0" ;;
  esac
  if [[ "$*" == *"Config.Image}}@"* ]]; then
    echo "${image}@sha256:$(printf 'd%.0s' {1..64})"
  elif [[ "$*" == *"Config.Image"* ]]; then
    echo "${image}"
  fi
  exit 0
fi

# docker image inspect <ref> --format ...
if [[ "$1" == "image" && "$2" == "inspect" ]]; then
  ref="$3"
  case "${ref}" in
    *goat-it-web-admin*) digest="$(printf 'b%.0s' {1..64})" ;;
    *goat-it-web-game*) digest="$(printf 'c%.0s' {1..64})" ;;
    *) digest="$(printf 'a%.0s' {1..64})" ;;
  esac
  repo="${ref%@*}"
  repo="${repo%:*}"
  echo "${repo}@sha256:${digest}"
  exit 0
fi

if [[ "$1" == "exec" && "$*" == *mongodump* ]]; then
  case "${FAKE_MONGODUMP_MODE:-ok}" in
    ok) printf 'archive-bytes' | gzip -c ;;
    corrupt) printf 'not gzip at all' ;;
    empty) : ;;
  esac
  exit 0
fi
if [[ "$1" == "exec" && "$*" == *mongorestore* ]]; then cat > /dev/null; fi
exit 0
FAKE
  cat > "${SANDBOX}/bin/curl" <<'FAKE'
#!/usr/bin/env bash
echo "curl $*" >> "${FAKE_DOCKER_LOG}"
count_file="${SANDBOX}/curl.count"
count=0
[[ -f "${count_file}" ]] && count="$(cat "${count_file}")"
count=$((count + 1))
echo "${count}" > "${count_file}"
if (( count <= ${FAKE_CURL_FAIL_FIRST_N:-0} )); then
  exit 1
fi
[[ "${FAKE_CURL_FAIL:-0}" != "1" ]]
FAKE
  chmod +x "${SANDBOX}/bin/docker" "${SANDBOX}/bin/curl"

  export GOAT_IT_SECRETS_DIR="${SANDBOX}/secrets"
  export GOAT_IT_STATE_DIR="${SANDBOX}/state"
  export GOAT_IT_BACKUP_DIR="${SANDBOX}/backups"
  export GOAT_IT_HEALTH_RETRY_DELAY=0
  mkdir -m 700 "${GOAT_IT_SECRETS_DIR}" "${GOAT_IT_STATE_DIR}"
}

# Writes a secrets file with non-placeholder dummy values and the given mode. The values are built
# at runtime and have no entropy, so secret scanners have nothing to flag.
write_secrets() { # environment [mode]
  local file="${GOAT_IT_SECRETS_DIR}/$1.env" filler
  filler="$(printf 'x%.0s' {1..40})"
  cat > "${file}" <<ENV
API_TAG=latest
WEB_ADMIN_TAG=latest
WEB_GAME_TAG=latest
API_KEY_HMAC_SECRET=${filler}
ADMIN_API_KEY=${filler:0:30}a
GAME_API_KEY=${filler:0:30}b
SENTRY_DSN=https://dummy@o1.ingest.sentry.io/1
NUXT_PUBLIC_SENTRY_DSN=https://dummy@o1.ingest.sentry.io/2
ENV
  chmod "${2:-600}" "${file}"
}

finish_tests() {
  if [[ "${FAILURES}" -ne 0 ]]; then
    echo "${FAILURES} assertion(s) failed" >&2
    exit 1
  fi
}
