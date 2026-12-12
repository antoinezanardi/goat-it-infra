#!/usr/bin/env bash
# Shared helpers for the Goat It infrastructure scripts. Source this file; do not execute it.
#
# It is the single place that knows the per-environment constants (ports, container names,
# Compose files, vhosts). scripts/check-consistency.sh verifies them against Compose and Nginx.
# shellcheck disable=SC2034  # variables are consumed by the scripts that source this file

umask 077

GOAT_IT_LIB_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT_DIR="$(cd -- "${GOAT_IT_LIB_DIR}/.." && pwd)"
REPO_ROOT="$(cd -- "${SCRIPT_DIR}/.." && pwd)"
SECRETS_DIR="${GOAT_IT_SECRETS_DIR:-/home/debian/goat-it-secrets}"
STATE_DIR="${GOAT_IT_STATE_DIR:-/home/debian/goat-it-state}"

readonly PLACEHOLDER_PATTERN='CHANGE_ME|changeme|replace-with|examplePublicKey|sentry\.invalid|(^|=)v0\.0\.0[[:space:]]*$'
readonly PRODUCTION_TAG_PATTERN='^v[0-9]+\.[0-9]+\.[0-9]+$'
readonly APP_SERVICES=(api web-admin web-game)

# Nginx files managed by scripts/apply-nginx.sh. A vhost name is also its canonical upstream Host.
readonly NGINX_VHOST_FILES=(
  goat-it.fr
  staging.goat-it.fr
  admin.goat-it.fr
  admin.staging.goat-it.fr
  api.goat-it.fr
  api.staging.goat-it.fr
)
# Shared snippets live in the repository and are installed before the vhosts. They are always
# applied, including with --only: a vhost and its snippets must not drift apart.
readonly NGINX_SNIPPET_FILES=(
  goat-it-tls.conf
  goat-it-security-headers.conf
  goat-it-proxy.conf
)
readonly NGINX_SNIPPET_DIR="/etc/nginx/snippets"

# Set by migrate_api: 0 when no migration was pending, N when N migrations were applied, -1 when
# the status output could not be parsed (an automatic rollback must then be skipped).
MIGRATIONS_APPLIED=0
# Set by migrate_api when the MongoDB container is absent and --allow-first-boot was used. The caller
# starts MongoDB alone and calls migrate_api again so the first backup and migrations still run before
# the rest of the stack is created.
MIGRATIONS_SKIPPED_NO_MONGODB=0

die() {
  echo "Error: $*" >&2
  exit 1
}

usage_error() {
  echo "$*" >&2
  exit 2
}

# Records a refused operation in the deployment history. The rejected value is never passed to this
# helper: reasons and variable names only, so a malformed input cannot forge audit lines.
reject_audit() {
  local reason="$1" detail="${2:-}"
  audit "REJECTED env=${ENVIRONMENT:-unknown} reason=${reason}${detail:+ ${detail}}"
}

# Sets every per-environment variable used by the scripts. Does not touch the filesystem.
load_environment() {
  case "${1:-}" in
    production)
      ENVIRONMENT="production"
      PROJECT_NAME="goat-it-production"
      COMPOSE_FILE="${REPO_ROOT}/compose/production/docker-compose.yml"
      MONGO_CONTAINER="goat-it-mongodb-production"
      API_CONTAINER="goat-it-api-production"
      WEB_ADMIN_CONTAINER="goat-it-web-admin-production"
      WEB_GAME_CONTAINER="goat-it-web-game-production"
      API_PORT=9696
      WEB_ADMIN_PORT=3006
      WEB_GAME_PORT=3007
      VHOST_API="api.goat-it.fr"
      VHOST_WEB_ADMIN="admin.goat-it.fr"
      VHOST_WEB_GAME="goat-it.fr"
      ;;
    preproduction)
      ENVIRONMENT="preproduction"
      PROJECT_NAME="goat-it-preproduction"
      COMPOSE_FILE="${REPO_ROOT}/compose/preproduction/docker-compose.yml"
      MONGO_CONTAINER="goat-it-mongodb-preproduction"
      API_CONTAINER="goat-it-api-preproduction"
      WEB_ADMIN_CONTAINER="goat-it-web-admin-preproduction"
      WEB_GAME_CONTAINER="goat-it-web-game-preproduction"
      API_PORT=9494
      WEB_ADMIN_PORT=3004
      WEB_GAME_PORT=3005
      VHOST_API="api.staging.goat-it.fr"
      VHOST_WEB_ADMIN="admin.staging.goat-it.fr"
      VHOST_WEB_GAME="staging.goat-it.fr"
      ;;
    *)
      return 1
      ;;
  esac
  APP_CONTAINERS=("${API_CONTAINER}" "${WEB_ADMIN_CONTAINER}" "${WEB_GAME_CONTAINER}")
  ENV_FILE="${SECRETS_DIR}/${ENVIRONMENT}.env"
  STATE_FILE="${STATE_DIR}/${ENVIRONMENT}.images.env"
}

file_mode() {
  stat -c '%a' "$1" 2>/dev/null || stat -f '%Lp' "$1"
}

file_owner() {
  stat -c '%U' "$1" 2>/dev/null || stat -f '%Su' "$1"
}

# Fail closed: the secrets file must be a regular file, mode 600/400, owned by the caller,
# inside a directory that group/other cannot write to.
require_secret_file() {
  local file="$1" mode owner dir_mode basename
  basename="$(basename -- "${file}")"
  [[ -f "${file}" && -r "${file}" ]] || {
    reject_audit "insecure-secrets" "file=${basename} detail=missing-or-unreadable"
    die "Missing or unreadable environment file: ${file}"
  }
  [[ ! -L "${file}" ]] || {
    reject_audit "insecure-secrets" "file=${basename} detail=symlink"
    die "Refusing to read a symlinked environment file: ${file}"
  }
  mode="$(file_mode "${file}")"
  if [[ "${mode}" != "600" && "${mode}" != "400" ]]; then
    reject_audit "insecure-secrets" "file=${basename} detail=mode"
    die "${file} has mode ${mode}; expected 600 (run: chmod 600 ${file})"
  fi
  owner="$(file_owner "${file}")"
  if [[ "${owner}" != "$(id -un)" ]]; then
    reject_audit "insecure-secrets" "file=${basename} detail=owner"
    die "${file} is owned by ${owner}; expected $(id -un)"
  fi
  dir_mode="$(file_mode "$(dirname -- "${file}")")"
  if (( (8#${dir_mode}) & 8#022 )); then
    reject_audit "insecure-secrets" "file=${basename} detail=directory-mode"
    die "$(dirname -- "${file}") has mode ${dir_mode}; group/other must not be able to write (use 700)"
  fi
}

# Never prints values, only variable names.
refuse_placeholders() {
  local file="$1" keys
  keys="$(grep -v '^[[:space:]]*#' "${file}" | grep -i -E "${PLACEHOLDER_PATTERN}" | cut -d= -f1 | sort -u | tr '\n' ' ' || true)"
  if [[ -n "${keys}" ]]; then
    reject_audit "placeholder" "keys=${keys% }"
    die "${file} still contains example placeholder values for: ${keys}"
  fi
  keys="$(grep -v '^[[:space:]]*#' "${file}" | grep -E '^[A-Za-z_][A-Za-z0-9_]*=[[:space:]]*$' | cut -d= -f1 | sort -u | tr '\n' ' ' || true)"
  if [[ -n "${keys}" ]]; then
    reject_audit "empty-value" "keys=${keys% }"
    die "${file} has empty values for: ${keys}"
  fi
}

# Optional VPS-only settings file shared by the backup and audit scripts (mode 600/400, outside the
# repository). Loading it means cron, deploy-triggered and manual backups and the nightly audit read
# the same off-site configuration. It never contains secrets that the scripts print.
BACKUP_ENV_FILE="${GOAT_IT_BACKUP_ENV_FILE:-${SECRETS_DIR}/backup.env}"
readonly BACKUP_ENV_KEYS=(
  AGE_RECIPIENT
  GOAT_IT_BACKUP_PING_URL
  GOAT_IT_BACKUP_PING_URL_PREPRODUCTION
  GOAT_IT_BACKUP_PING_URL_PRODUCTION
  GOAT_IT_BACKUP_POST_HOOK
  OFFSITE_PATH
  OFFSITE_RETENTION_DAYS
  RCLONE_CONFIG
)

# Parses allow-listed KEY=VALUE pairs without executing the file.
load_backup_env_file() {
  local file="$1" line key value allowed candidate
  local -a lines=()
  mapfile -t lines < "${file}"
  for line in "${lines[@]}"; do
    line="${line%$'\r'}"
    [[ -z "${line}" || "${line}" == \#* ]] && continue
    [[ "${line}" == *=* ]] || {
      reject_audit "invalid-backup-env" "file=$(basename -- "${file}")"
      die "Invalid line in ${file}: expected KEY=VALUE"
    }
    key="${line%%=*}"
    value="${line#*=}"
    allowed=0
    for candidate in "${BACKUP_ENV_KEYS[@]}"; do
      if [[ "${key}" == "${candidate}" ]]; then
        allowed=1
        break
      fi
    done
    (( allowed )) || {
      reject_audit "unsupported-backup-key" "key=${key}"
      die "Unsupported key '${key}' in ${file}"
    }
    printf -v "${key}" '%s' "${value}"
    export "${key?}"
  done
}

# Loads the settings file when it is configured or present. An explicitly configured but missing file
# is an error; an absent file leaves the off-site settings unset, so backups stay local.
load_backup_env_settings() {
  if [[ -n "${GOAT_IT_BACKUP_ENV_FILE:-}" ]]; then
    [[ -r "${BACKUP_ENV_FILE}" ]] || die "GOAT_IT_BACKUP_ENV_FILE is not readable: ${BACKUP_ENV_FILE}"
    require_secret_file "${BACKUP_ENV_FILE}"
    refuse_placeholders "${BACKUP_ENV_FILE}"
    load_backup_env_file "${BACKUP_ENV_FILE}"
  elif [[ -e "${BACKUP_ENV_FILE}" ]]; then
    require_secret_file "${BACKUP_ENV_FILE}"
    refuse_placeholders "${BACKUP_ENV_FILE}"
    load_backup_env_file "${BACKUP_ENV_FILE}"
  fi
}

ensure_state_dir() {
  install -d -m 700 "${STATE_DIR}"
}

# Serialises operations. A second caller waits up to GOAT_IT_DEPLOY_LOCK_TIMEOUT seconds (default
# 600) instead of failing at once. The optional context is audited and printed; without it (for
# example the backup lock), no deploy-history lines are written.
acquire_lock() {
  local lock_file="$1" context="${2:-}" timeout="${GOAT_IT_DEPLOY_LOCK_TIMEOUT:-600}" start waited
  command -v flock >/dev/null 2>&1 || die "flock is required"
  [[ "${timeout}" =~ ^[1-9][0-9]*$ ]] || die "GOAT_IT_DEPLOY_LOCK_TIMEOUT must be a positive integer"

  # A wrapper that already holds the deploy lock exports this; children must not re-open that one.
  # Other lock files (for example the per-environment backup lock) stay effective under the broker.
  if [[ "${GOAT_IT_DEPLOY_LOCK_HELD:-0}" == "1" && "${lock_file}" == "${STATE_DIR}/deploy.lock" ]]; then
    return 0
  fi

  exec 9>"${lock_file}" || die "Cannot open lock file ${lock_file}"
  start="$(date +%s)"
  if ! flock -n 9; then
    if [[ -n "${context}" ]]; then
      audit "lock waiting context=${context} lock=${lock_file} timeout=${timeout}s"
      echo "Waiting for ${lock_file} (up to ${timeout}s)..." >&2
    fi
    if ! flock -w "${timeout}" 9; then
      waited=$(( $(date +%s) - start ))
      if [[ -n "${context}" ]]; then
        audit "lock timeout context=${context} lock=${lock_file} waited=${waited}s"
      fi
      die "Timed out after ${timeout}s waiting for ${lock_file}; another operation is still running. Retry when it finishes or raise GOAT_IT_DEPLOY_LOCK_TIMEOUT"
    fi
  fi
  waited=$(( $(date +%s) - start ))
  if [[ -n "${context}" ]]; then
    audit "lock acquired context=${context} lock=${lock_file} waited=${waited}s"
    if (( waited > 0 )); then
      echo "Lock acquired after ${waited}s." >&2
    fi
  fi
}

syslog_note() {
  if command -v logger >/dev/null 2>&1; then
    logger -t goat-it-infra -- "$*" || true
  fi
}

# Append-only deployment history: who, when, what. Contains no secrets.
audit() {
  ensure_state_dir
  printf '%s user=%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$(id -un)" "$*" >> "${STATE_DIR}/deploy-history.log"
  syslog_note "$*"
}

# Builds the Compose command. The state file (deployed image tags) overrides the secrets file.
build_compose_command() {
  COMPOSE=(docker compose --env-file "${ENV_FILE}")
  if [[ -f "${STATE_FILE}" ]]; then
    COMPOSE+=(--env-file "${STATE_FILE}")
  fi
  COMPOSE+=(-f "${COMPOSE_FILE}" -p "${PROJECT_NAME}")
}

# Persists a healthy deployed image tag and its registry digest so a later config-only deploy keeps
# both; a production config deploy uses the digest to refuse a moved tag.
record_image_state() {
  local tag_key="$1" tag="$2" digest="${3:-}" digest_key tmp
  digest_key="$(image_digest_key "${tag_key}")" || die "Unsupported image tag variable: ${tag_key}"
  ensure_state_dir
  tmp="$(mktemp "${STATE_DIR}/.images.XXXXXX")"
  if [[ -f "${STATE_FILE}" ]]; then
    grep -v -E "^(${tag_key}|${digest_key})=" "${STATE_FILE}" > "${tmp}" || true
  fi
  printf '%s=%s\n' "${tag_key}" "${tag}" >> "${tmp}"
  [[ -z "${digest}" ]] || printf '%s=%s\n' "${digest_key}" "${digest}" >> "${tmp}"
  chmod 600 "${tmp}"
  mv "${tmp}" "${STATE_FILE}"
}

# Logs the image each container runs. A reference that already carries a digest is not annotated
# twice; a tag-only reference gains the registry manifest digest of the image the container runs,
# resolved through its image ID because a pull can move the tag. Without a registry digest the
# local image ID is logged instead; the line is audit-only and never feeds a rollback.
record_running_images() {
  local label="$1" service id image image_id digest
  for service in "${APP_SERVICES[@]}" mongodb; do
    id="$("${COMPOSE[@]}" ps -q "${service}" 2>/dev/null | head -n 1 || true)"
    [[ -n "${id}" ]] || continue
    image="$(docker inspect --format '{{.Config.Image}}' "${id}" 2>/dev/null || true)"
    if [[ -z "${image}" ]]; then
      image="unknown"
    elif [[ "${image}" != *"@"* ]]; then
      image_id="$(docker inspect --format '{{.Image}}' "${id}" 2>/dev/null || true)"
      digest="$(image_id_manifest_digest "${image_id}" || true)"
      if [[ -n "${digest}" ]]; then
        image="${image}@${digest}"
      else
        image="${image}@${image_id:-unknown}"
      fi
    fi
    audit "${label} env=${ENVIRONMENT} service=${service} image=${image}"
  done
}

# Prints the container ID of a Compose service, or nothing when it is not running.
service_container() {
  "${COMPOSE[@]}" ps -q "$1" 2>/dev/null | head -n 1
}

# Prints the registry manifest digest of an image, matching the repository part.
# Example: antoinezanardi/goat-it-api@sha256:... -> sha256:...
# The repository names used here have no registry port, so stripping the last colon is safe.
image_manifest_digest() {
  local image="$1" repo line digest=""
  repo="${image%@*}"
  repo="${repo%:*}"
  while IFS= read -r line; do
    if [[ "${line}" == "${repo}@"* ]]; then
      digest="${line#*@}"
      break
    fi
  done < <(docker image inspect "${image}" --format '{{range .RepoDigests}}{{println .}}{{end}}' 2>/dev/null)
  printf '%s' "${digest}"
}

# Prints the registry digest of a local image ID, or nothing when the image has no registry digest.
# A container's image ID is stable while a tag can move, so the audit records what actually runs.
image_id_manifest_digest() {
  local id="$1" ref
  [[ -n "${id}" ]] || return 1
  while IFS= read -r ref; do
    [[ "${ref}" == *"@"* ]] || continue
    printf '%s' "${ref##*@}"
    return 0
  done < <(docker image inspect "${id}" --format '{{range .RepoDigests}}{{println .}}{{end}}' 2>/dev/null)
  return 1
}

# Prints the image reference (repo:tag) of the running service, or nothing when there is none.
running_service_image() {
  local service="$1" container image
  container="$(service_container "${service}")"
  [[ -n "${container}" ]] || return 1
  image="$(docker inspect --format '{{.Config.Image}}' "${container}" 2>/dev/null)"
  [[ -n "${image}" ]] || return 1
  printf '%s' "${image}"
}

# Prints the tag part of an image reference (repo:tag or repo:tag@digest), or nothing when the
# reference has no tag.
image_tag_from_reference() {
  local ref="$1" without_digest
  without_digest="${ref%%@*}"
  [[ "${without_digest}" == *:* ]] || return 1
  printf '%s' "${without_digest##*:}"
}

# Identity of an image for a change comparison: repository plus registry digest when pinned,
# otherwise the full reference. The repositories used here have no registry port.
image_identity() {
  local ref="$1" repo
  repo="${ref%@*}"
  if [[ "${ref}" == *"@"* ]]; then
    repo="${repo%:*}"
    printf '%s@%s' "${repo}" "${ref##*@}"
  else
    printf '%s' "${ref}"
  fi
}

# Maps an image tag variable to the matching digest variable recorded in the state file.
image_digest_key() {
  case "$1" in
    API_TAG) printf 'API_DIGEST' ;;
    WEB_ADMIN_TAG) printf 'WEB_ADMIN_DIGEST' ;;
    WEB_GAME_TAG) printf 'WEB_GAME_DIGEST' ;;
    *) return 1 ;;
  esac
}

# Validates the effective tags Compose resolved for production. An explicit tag has already been
# checked by the caller; this catches latest/develop and a stale state or secret value.
validate_production_app_images() {
  local only_service="${1:-}" service image tag
  for service in "${APP_SERVICES[@]}"; do
    [[ -z "${only_service}" || "${service}" == "${only_service}" ]] || continue
    image="$("${COMPOSE[@]}" config --images 2>/dev/null | grep -F "goat-it-${service}:" | head -n 1 || true)"
    [[ -n "${image}" ]] || die "Cannot resolve the ${service} image from Compose"
    tag="$(image_tag_from_reference "${image}")" || {
      reject_audit "production-tag-policy" "service=${service}"
      die "The ${service} image has no tag: ${image}"
    }
    [[ "${tag}" =~ ${PRODUCTION_TAG_PATTERN} ]] || {
      reject_audit "production-tag-policy" "service=${service}"
      die "Production ${service} images must use a vX.Y.Z release tag (docs/runbook.md section 2)"
    }
  done
}

# Refuses a production config deploy when a recorded digest no longer matches the local image for
# the recorded tag. A service deploy records both after a healthy deploy. The audited override is
# for a deliberate image move; a missing local image is refused because Compose would pull it.
verify_production_image_digests() {
  local service tag_key digest_key recorded image current
  [[ -f "${STATE_FILE}" ]] || return 0
  for service in "${APP_SERVICES[@]}"; do
    case "${service}" in
      api) tag_key=API_TAG ;;
      web-admin) tag_key=WEB_ADMIN_TAG ;;
      web-game) tag_key=WEB_GAME_TAG ;;
    esac
    digest_key="$(image_digest_key "${tag_key}")"
    recorded="$(grep -E "^${digest_key}=" "${STATE_FILE}" | tail -n 1 | cut -d= -f2- || true)"
    if [[ -z "${recorded}" ]]; then
      echo "Warning: no recorded digest for ${service}; the image drift check is skipped." >&2
      continue
    fi
    image="$("${COMPOSE[@]}" config --images 2>/dev/null | grep -F "goat-it-${service}:" | head -n 1 || true)"
    [[ -n "${image}" ]] || die "Cannot resolve the ${service} image from Compose"
    current="$(image_manifest_digest "${image}")"
    [[ "${current}" == "${recorded}" ]] && continue
    if [[ "${GOAT_IT_ALLOW_IMAGE_DRIFT:-0}" == "1" ]]; then
      audit "image-digest allowed env=${ENVIRONMENT} service=${service} tag=${tag_key} recorded=${recorded} current=${current:-unresolved}"
      continue
    fi
    audit "image-digest refused env=${ENVIRONMENT} service=${service} tag=${tag_key} recorded=${recorded} current=${current:-unresolved}"
    die "The ${service} image digest does not match the recorded production state (recorded=${recorded}, local=${current:-unresolved}). Deploy the service explicitly with deploy-service.sh, run deploy-stack.sh with --pull, or set GOAT_IT_ALLOW_IMAGE_DRIFT=1 for a deliberate image move."
  done
}

# Applies the API's versioned MongoDB migrations before the API container is recreated.
# The caller must already hold the deploy lock. A verified backup is always taken first.
# Sets MIGRATIONS_APPLIED for the caller: 0 when nothing was pending, N when N migrations were
# applied, -1 when the status output could not be parsed.
#
# With --allow-first-boot, an absent MongoDB container returns early and sets
# MIGRATIONS_SKIPPED_NO_MONGODB=1; the caller starts MongoDB alone and calls migrate_api again so the
# first backup and migrations still run before the rest of the stack is created. An existing but
# unhealthy container still stops the deploy, and a service deploy never takes the first-boot path.
migrate_api() {
  local allow_first_boot=0 api_image mongo_health status_output pending containers
  MIGRATIONS_SKIPPED_NO_MONGODB=0
  case "${1:-}" in
    "" | --service)
      ;;
    --allow-first-boot)
      allow_first_boot=1
      ;;
    *)
      die "migrate_api: unsupported argument: ${1}"
      ;;
  esac

  api_image="$("${COMPOSE[@]}" config --images 2>/dev/null | grep -F 'goat-it-api' | head -n 1 || true)"
  [[ -n "${api_image}" ]] || die "Cannot resolve the target API image from Compose"

  audit "migrate start env=${ENVIRONMENT} image=${api_image}"

  if ! mongo_health="$(docker inspect --format '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' "${MONGO_CONTAINER}" 2>/dev/null)"; then
    if ! containers="$(docker ps -a --filter "name=${MONGO_CONTAINER}" --format '{{.Names}}' 2>/dev/null)"; then
      audit "migrate FAILED env=${ENVIRONMENT} image=${api_image} step=mongo-inspect"
      die "Cannot inspect Docker while checking MongoDB; the API was not recreated"
    fi
    if ! grep -Fxq "${MONGO_CONTAINER}" <<< "${containers}"; then
      if [[ "${allow_first_boot}" -eq 1 ]]; then
        audit "migrate skipped env=${ENVIRONMENT} reason=no-mongodb-container"
        MIGRATIONS_SKIPPED_NO_MONGODB=1
        return 0
      fi
      audit "migrate refused env=${ENVIRONMENT} reason=no-mongodb-container"
      die "MongoDB container ${MONGO_CONTAINER} does not exist; run deploy-stack.sh so MongoDB and the API are created together."
    fi
    audit "migrate FAILED env=${ENVIRONMENT} image=${api_image} step=mongo-inspect"
    die "Cannot inspect MongoDB container ${MONGO_CONTAINER}; the API was not recreated"
  fi
  if [[ "${mongo_health}" != "healthy" ]]; then
    audit "migrate FAILED env=${ENVIRONMENT} image=${api_image} step=mongo-health"
    die "MongoDB container ${MONGO_CONTAINER} is not healthy (status: ${mongo_health:-unknown}); the API was not recreated"
  fi

  if ! "${SCRIPT_DIR}/backup-mongodb.sh" "${ENVIRONMENT}"; then
    audit "migrate FAILED env=${ENVIRONMENT} image=${api_image} step=backup"
    die "MongoDB backup failed; the API was not recreated"
  fi

  echo "Checking API migrations for ${ENVIRONMENT} (${api_image})..."
  if ! status_output="$("${COMPOSE[@]}" run --rm --no-deps api sh -c \
    './node_modules/.bin/migrate-mongo status --file configs/migrations/migrate-mongo.config.mjs')"; then
    audit "migrate FAILED env=${ENVIRONMENT} image=${api_image} step=status"
    die "MongoDB migration status failed; the API was not recreated"
  fi
  printf '%s\n' "${status_output}"

  # migrate-mongo reports unapplied files as "PENDING" in the Applied At column.
  MIGRATIONS_APPLIED=-1
  if [[ "${status_output}" == *"Filename"* && "${status_output}" == *"Applied At"* ]]; then
    pending="$(grep -c 'PENDING' <<< "${status_output}" || true)"
    pending="${pending:-0}"
    if [[ "${pending}" =~ ^[0-9]+$ ]]; then
      MIGRATIONS_APPLIED="${pending}"
    fi
  else
    echo "Warning: could not parse migrate-mongo status; automatic rollback will be skipped." >&2
  fi

  echo "Applying API migrations for ${ENVIRONMENT} (${api_image})..."
  if ! "${COMPOSE[@]}" run --rm --no-deps api sh -c \
    './node_modules/.bin/migrate-mongo up --file configs/migrations/migrate-mongo.config.mjs'; then
    audit "migrate FAILED env=${ENVIRONMENT} image=${api_image} step=migrate"
    die "API migrations failed; the previous API container was left running"
  fi
  audit "migrate ok env=${ENVIRONMENT} image=${api_image} applied=${MIGRATIONS_APPLIED}"
}

current_commit() {
  git -C "${REPO_ROOT}" rev-parse --short=12 HEAD 2>/dev/null || echo unknown
}
