#!/usr/bin/env bash
# Minimal assertion helpers for the script tests. Source this file.
# shellcheck disable=SC2034  # REPO, OUT and STATUS are consumed by the test files that source this one
set -u

if [[ "${GOAT_IT_TESTS_IN_CONTAINER:-0}" != "1" ]]; then
  echo "Refusing to run: these tests modify the machine. Use tests/run.sh." >&2
  exit 1
fi

# Tests intentionally use temporary state, secrets, backup and checkout paths.
export GOAT_IT_ALLOW_PATH_OVERRIDES=1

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
flattened="${*//$'\n'/ }"
printf 'docker %s\n' "${flattened}" >> "${FAKE_DOCKER_LOG}"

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

# Resolve the image tags exactly as Compose would: shell environment first, then the --env-file
# files in order (later files override earlier ones, which is how the state file wins).
declare -A file_tags=()
args=("$@")
for ((i = 0; i < ${#args[@]}; i++)); do
  if [[ "${args[i]}" == "--env-file" ]]; then
    file="${args[i + 1]}"
    if [[ -r "${file}" ]]; then
      while IFS='=' read -r key value || [[ -n "${key:-}" ]]; do
        case "${key}" in
          API_TAG | WEB_ADMIN_TAG | WEB_GAME_TAG) file_tags["${key}"]="${value}" ;;
        esac
      done < "${file}"
    fi
  fi
done
for key in API_TAG WEB_ADMIN_TAG WEB_GAME_TAG; do
  if [[ -z "${!key:-}" && -n "${file_tags[${key}]:-}" ]]; then
    export "${key}=${file_tags[${key}]}"
  fi
done

# Record the tag Compose would create when FAKE_TRACK_IMAGES is on, so a rollback can be followed
# by another failed deploy that sees the digest-pinned reference.
if [[ "$1" == "compose" && "$*" == *" up -d --no-deps "* && "${FAKE_TRACK_IMAGES:-0}" == "1" ]]; then
  service="${!#}"
  case "${service}" in
    api) tag="${API_TAG:-}" ;;
    web-admin) tag="${WEB_ADMIN_TAG:-}" ;;
    web-game) tag="${WEB_GAME_TAG:-}" ;;
    *) tag="" ;;
  esac
  if [[ -n "${tag}" ]]; then
    printf 'antoinezanardi/goat-it-%s:%s' "${service}" "${tag}" > "${SANDBOX}/running-${service}"
  fi
fi

# A first-boot stack deploy starts MongoDB alone before the full stack. Make the fake container
# appear after that command so the follow-up migrate_api call exercises the real first-boot path.
if [[ "$1" == "compose" && "$*" == *" up -d --no-deps "* && "${!#}" == "mongodb" ]]; then
  if [[ "${FAKE_NO_MONGO_CONTAINER:-0}" == "1" ]]; then
    : > "${SANDBOX}/mongo-started"
  fi
  : > "${SANDBOX}/mongo-auth-enabled"
fi

# docker ps used to distinguish an absent container from an inspect failure.
if [[ "$1" == "ps" && "$*" == *"--filter"* ]]; then
  [[ "${FAKE_DOCKER_PS_FAIL:-0}" == "1" ]] && exit 1
  if [[ "$*" == *"goat-it-mongodb-"* ]]; then
    if [[ "${FAKE_NO_MONGO_CONTAINER:-0}" != "1" || -e "${SANDBOX}/mongo-started" ]]; then
      echo "${FAKE_MONGO_NAME:-goat-it-mongodb-production}"
    fi
  fi
  exit 0
fi

# docker ps used to check presence by exact container name (one name per line, no leading slash).
if [[ "$1" == "ps" ]]; then
  [[ "${FAKE_DOCKER_PS_FAIL:-0}" == "1" ]] && exit 1
  for name in ${FAKE_DOCKER_PS_NAMES:-}; do
    echo "${name}"
  done
  exit 0
fi

# compose ps -q <service>
if [[ "$1" == "compose" && "$*" == *" ps -q "* ]]; then
  if [[ "$*" == *" ps -q mongodb" && "${FAKE_NO_MONGO_CONTAINER:-0}" == "1" && ! -e "${SANDBOX}/mongo-started" ]]; then
    exit 0
  fi
  echo "cid-${!#}"
  exit 0
fi

if [[ "$1" == "compose" && "$*" == *"config --images"* ]]; then
  echo "antoinezanardi/goat-it-web-admin:${WEB_ADMIN_TAG:-v1.0.0}"
  echo "antoinezanardi/goat-it-web-game:${WEB_GAME_TAG:-v1.0.0}"
  echo "antoinezanardi/goat-it-api:${API_TAG:-v1.0.0}"
  echo "${FAKE_COMPOSE_MONGO_IMAGE:-mongo:9.0.9@sha256:798193aa1672bb8afd04afd2d1cca5db88e9f2f4a269215e984fbb9ecebcdee5}"
  exit 0
fi

# migrate-mongo status: migrate-mongo prints PENDING in the Applied At column.
if [[ "$1" == "compose" && "$*" == *"migrate-mongo status"* ]]; then
  if [[ "${FAKE_MIGRATION_STATUS_MALFORMED:-0}" == "1" ]]; then
    echo "unexpected migrate-mongo output"
    exit 0
  fi
  echo "┌──────────┬────────────┬─────────────────┐"
  echo "│ Filename │ Applied At │ Migration block │"
  echo "├──────────┼────────────┼─────────────────┤"
  for ((i = 1; i <= ${FAKE_MIGRATION_PENDING:-0}; i++)); do
    printf '│ 2026010100000%d-pending.ts │ PENDING │ │\n' "${i}"
  done
  echo "└──────────┴────────────┴─────────────────┘"
  exit 0
fi

# Record whether the API migration holds the per-environment backup lock. A fresh open conflicts with
# the caller's lock, so the probe says held while the migration runs.
if [[ "$1" == "compose" && "$*" == *"migrate-mongo up"* && -n "${FAKE_CHECK_BACKUP_LOCK:-}" ]]; then
  if flock -n "${FAKE_CHECK_BACKUP_LOCK}" true; then
    echo "backup-lock-free" >> "${FAKE_DOCKER_LOG}"
  else
    echo "backup-lock-held" >> "${FAKE_DOCKER_LOG}"
  fi
  exit 0
fi

if [[ "$1" == "inspect" && "$*" == *"Config.Cmd"* ]]; then
  if [[ "$*" == *"goat-it-mongodb-"* ]]; then
    if [[ "${FAKE_MONGO_INSPECT_FAIL:-0}" == "1" || "${FAKE_MONGO_AUTH_INSPECT_FAIL:-0}" == "1" ]]; then
      exit 1
    fi
    if [[ "${FAKE_NO_MONGO_CONTAINER:-0}" == "1" && ! -e "${SANDBOX}/mongo-started" ]]; then
      exit 1
    fi
    if [[ "${FAKE_MONGO_AUTH_DISABLED:-0}" == "1" && ! -e "${SANDBOX}/mongo-auth-enabled" ]]; then
      echo '["--wiredTigerCacheSizeGB","0.6"]'
    else
      echo '["--wiredTigerCacheSizeGB","0.6","--auth"]'
    fi
    exit 0
  fi
  echo '["--wiredTigerCacheSizeGB","0.6","--auth"]'
  exit 0
fi
if [[ "$1" == "inspect" && "$*" == *"State.Running"* ]]; then
  if [[ "$*" == *"goat-it-api-"* && "${FAKE_API_STATE_INSPECT_FAIL:-0}" == "1" ]]; then
    exit 1
  fi
  if [[ "$*" == *"goat-it-api-"* && "${FAKE_API_RUNNING:-0}" == "1" ]]; then
    echo "true"
  else
    echo "false"
  fi
  exit 0
fi
if [[ "$1" == "inspect" && "$*" == *".NetworkSettings.Networks"* ]]; then
  default_api_networks='{"goat-it-production-edge":{},"goat-it-preproduction-edge":{}}'
  default_mongo_networks='{"goat-it-production-backend":{},"goat-it-preproduction-backend":{}}'
  if [[ "$*" == *"goat-it-api-"* || "$*" == *"cid-api"* ]]; then
    [[ "${FAKE_API_INSPECT_FAIL:-0}" == "1" ]] && exit 1
    echo "${FAKE_API_NETWORKS:-${default_api_networks}}"
    exit 0
  fi
  if [[ "$*" == *"goat-it-mongodb-"* ]]; then
    if [[ "${FAKE_NO_MONGO_CONTAINER:-0}" == "1" && ! -e "${SANDBOX}/mongo-started" ]]; then
      exit 1
    fi
    echo "${FAKE_MONGO_NETWORKS:-${default_mongo_networks}}"
    exit 0
  fi
  echo '{}'
  exit 0
fi
if [[ "$1" == "inspect" && "$*" == *"State.Health.Status"* ]]; then
  if [[ "$*" == *"goat-it-mongodb-"* && "${FAKE_MONGO_INSPECT_FAIL:-0}" == "1" ]]; then
    exit 1
  fi
  if [[ "$*" == *"goat-it-mongodb-"* && "${FAKE_NO_MONGO_CONTAINER:-0}" == "1" && ! -e "${SANDBOX}/mongo-started" ]]; then
    exit 1
  fi
  echo "healthy"
  exit 0
fi

# docker inspect --format ... <container>
if [[ "$1" == "inspect" ]]; then
  container="${!#}"
  case "${container}" in
    goat-it-mongodb-* | cid-mongodb)
      [[ "${FAKE_MONGO_INSPECT_FAIL:-0}" == "1" ]] && exit 1
      if [[ "${FAKE_NO_MONGO_CONTAINER:-0}" == "1" && ! -e "${SANDBOX}/mongo-started" ]]; then
        exit 1
      fi
      image="${FAKE_MONGO_IMAGE:-mongo:9.0.9@sha256:798193aa1672bb8afd04afd2d1cca5db88e9f2f4a269215e984fbb9ecebcdee5}"
      image_id="sha256:$(printf 'd%.0s' {1..64})"
      ;;
    cid-web-admin)
      image="antoinezanardi/goat-it-web-admin:v1.0.0"
      image_id="sha256:$(printf 'f%.0s' {1..64})"
      ;;
    cid-web-game)
      image="antoinezanardi/goat-it-web-game:v1.0.0"
      image_id="sha256:$(printf '1%.0s' {1..64})"
      ;;
    *)
      image="antoinezanardi/goat-it-api:v1.0.0"
      image_id="sha256:$(printf 'e%.0s' {1..64})"
      ;;
  esac
  if [[ "${FAKE_TRACK_IMAGES:-0}" == "1" && "${container}" == cid-* ]]; then
    service="${container#cid-}"
    if [[ -f "${SANDBOX}/running-${service}" ]]; then
      image="$(cat "${SANDBOX}/running-${service}")"
    fi
  fi
  if [[ "$*" == *"Config.Image}}@"* ]]; then
    echo "${image}@sha256:$(printf 'd%.0s' {1..64})"
  elif [[ "$*" == *"Config.Image"* ]]; then
    echo "${image}"
  elif [[ "$*" == *"{{.Image}}"* ]]; then
    echo "${image_id}"
  fi
  exit 0
fi

# docker image inspect <ref> --format ...
if [[ "$1" == "image" && "$2" == "inspect" ]]; then
  [[ "${FAKE_DOCKER_IMAGE_INSPECT_FAIL:-0}" == "1" ]] && exit 1
  ref="$3"
  case "${ref}" in
    *goat-it-web-admin*) digest="$(printf 'b%.0s' {1..64})" ;;
    *goat-it-web-game*) digest="$(printf 'c%.0s' {1..64})" ;;
    sha256:ffff*) digest="$(printf 'b%.0s' {1..64})" ;;
    sha256:1111*) digest="$(printf 'c%.0s' {1..64})" ;;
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
if [[ "$1" == "exec" && "$*" == *mongosh* ]]; then
  [[ "${FAKE_MONGOSH_MODE:-ok}" == "fail" ]] && {
    echo "fake mongosh: forced failure" >&2
    exit 1
  }
  if [[ "$*" == *"getUsers().map("* ]]; then
    echo "fake mongosh: TypeError: getUsers().map is not a function" >&2
    exit 1
  fi
  if [[ "$*" == *"const rootRoles = [{ role: \"root\", db: \"admin\" }]"* ]]; then
    [[ "${FAKE_MONGODB_USER_CREATE_FAIL:-0}" == "1" ]] && {
      echo "fake mongosh: forced user creation failure" >&2
      exit 1
    }
    echo "ready"
    exit 0
  fi
  if [[ "$*" == *"print(\"partial\")"* ]]; then
    if [[ "${FAKE_MONGODB_USERS_PRESENT:-0}" == "1" ]]; then
      echo "complete"
    elif [[ "${FAKE_MONGODB_USERS_PARTIAL:-0}" == "1" ]]; then
      echo "partial"
    elif [[ "${FAKE_MONGODB_USERS_FOREIGN:-0}" == "1" ]]; then
      echo "foreign"
    else
      echo "empty"
    fi
    exit 0
  fi
  if [[ "$*" == *"print(\"ready\")"* ]]; then
    if [[ "${FAKE_MONGODB_USERS_MISSING:-0}" == "1" ]]; then
      echo "missing"
      exit 1
    fi
    if [[ "${FAKE_MONGODB_USERS_ROOT_PASSWORD_MISMATCH:-0}" == "1" ]]; then
      echo "root-password-mismatch"
      exit 1
    fi
    if [[ "${FAKE_MONGODB_USERS_APP_PASSWORD_MISMATCH:-0}" == "1" ]]; then
      echo "app-password-mismatch"
      exit 1
    fi
    if [[ "${FAKE_MONGODB_USERS_UNVERIFIED:-0}" == "1" ]]; then
      echo "unverified"
      exit 1
    fi
    echo "ready"
    exit 0
  fi
  if [[ "$*" == *"app-present"* ]]; then
    if [[ "${FAKE_MONGODB_APP_USER_MISSING:-0}" == "1" ]]; then
      echo "app-missing"
    else
      echo "app-present"
    fi
    exit 0
  fi
  if [[ "$*" == *"print(\"updated\")"* ]]; then
    [[ "${FAKE_MONGODB_APP_USER_FAIL:-0}" == "1" ]] && {
      echo "fake mongosh: forced app user failure" >&2
      exit 1
    }
    echo "${FAKE_MONGODB_APP_USER_ACTION:-created}"
    exit 0
  fi
  if [[ "$*" == *"adminCommand"* ]]; then
    echo "1"
    exit 0
  fi
  if [[ "$*" == *"goat-it-restore-test"* ]]; then
    [[ "${FAKE_RESTORE_MONGO_MODE:-ok}" == "fail" ]] && {
      echo "fake mongosh: forced metadata failure" >&2
      exit 1
    }
    default_restore_metadata='{"collections":{"questions":3,"migration_changelog":1},"migration":{"fileName":"20260101000000-init.ts","appliedAt":{"$date":"2026-01-01T00:00:00.000Z"},"migrationBlock":1}}'
    printf '%s\n' "${FAKE_RESTORE_METADATA:-${default_restore_metadata}}"
    exit 0
  fi
  default_metadata='{"collections":{"questions":3,"migration_changelog":1},"migration":{"fileName":"20260101000000-init.ts","appliedAt":{"$date":"2026-01-01T00:00:00.000Z"},"migrationBlock":1}}'
  printf '%s\n' "${FAKE_MONGO_METADATA:-${default_metadata}}"
  exit 0
fi
if [[ "$1" == "exec" && "$*" == *mongorestore* ]]; then
  cat > /dev/null
  [[ "${FAKE_MONGORESTORE_MODE:-ok}" == "fail" ]] && {
    echo "fake mongorestore: forced failure" >&2
    exit 1
  }
  # The real tool prefixes the aggregate summary with a local timestamp; FAKE_RESTORE_SUMMARY_PREFIX
  # can be set to an empty string to cover the unprefixed form.
  prefix="${FAKE_RESTORE_SUMMARY_PREFIX-$(date -u +%Y-%m-%dT%H:%M:%S.000-0500) }"
  echo "${prefix}${FAKE_RESTORE_DOCUMENTS:-3} document(s) restored successfully. ${FAKE_RESTORE_FAILED_DOCUMENTS:-0} document(s) failed to restore."
  exit 0
fi
if [[ "$1" == "rm" ]]; then
  [[ "${FAKE_DOCKER_RM_FAIL:-0}" == "1" ]] && exit 1
  exit 0
fi
if [[ "$1" == "run" ]]; then
  echo "cid-restore-test"
  exit 0
fi
if [[ "$1" == "network" && "$2" == "ls" ]]; then
  [[ "${FAKE_DOCKER_NETWORK_LIST_FAIL:-0}" == "1" ]] && exit 1
  printf '%s\n' ${FAKE_NETWORK_NAMES:-}
  exit 0
fi
if [[ "$1" == "network" && "$2" == "inspect" ]]; then
  [[ "${FAKE_DOCKER_NETWORK_INSPECT_FAIL:-0}" == "1" ]] && exit 1
  name="${3:-}"
  if [[ -n "${FAKE_NETWORK_CONFIG_FILE:-}" && -r "${FAKE_NETWORK_CONFIG_FILE}" ]]; then
    while IFS=$'\t' read -r configured_name configured_json; do
      if [[ "${configured_name}" == "${name}" ]]; then
        printf '%s' "${configured_json}"
        exit 0
      fi
    done < "${FAKE_NETWORK_CONFIG_FILE}"
  fi
  echo '[]'
  exit 0
fi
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
# at runtime and have no entropy, so secret scanners have nothing to flag. Production uses a
# release-shaped tag: the deploy scripts refuse latest/develop there.
write_secrets() { # environment [mode]
  local file="${GOAT_IT_SECRETS_DIR}/$1.env" filler tag cors
  filler="$(printf 'x%.0s' {1..40})"
  if [[ "$1" == "production" ]]; then
    tag="v1.0.0"
    cors="https://goat-it.fr"
  else
    tag="develop"
    cors="https://staging.goat-it.fr"
  fi
  cat > "${file}" <<ENV
API_TAG=${tag}
WEB_ADMIN_TAG=${tag}
WEB_GAME_TAG=${tag}
CORS_ORIGIN=${cors}
API_KEY_HMAC_SECRET=${filler}
ADMIN_API_KEY=${filler:0:30}a
GAME_API_KEY=${filler:0:30}b
MONGODB_ROOT_USERNAME=goat-it-root
MONGODB_ROOT_PASSWORD=${filler}
MONGODB_USERNAME=goat-it-app
MONGODB_PASSWORD=${filler:0:39}z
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
