#!/usr/bin/env bash
# Shared helpers for the Goat It infrastructure scripts. Source this file; do not execute it.
#
# It is the single place that knows the per-environment constants (ports, container names,
# Compose files, vhosts). scripts/check-consistency.sh verifies them against Compose and Nginx.
# shellcheck disable=SC2034  # variables are consumed by the scripts that source this file

# Secrets, backups and state files rely on this mode. The library is for scripts only: sourcing it
# in an interactive shell would change that shell's umask.
umask 077

GOAT_IT_LIB_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT_DIR="$(cd -- "${GOAT_IT_LIB_DIR}/.." && pwd)"
REPO_ROOT="$(cd -- "${SCRIPT_DIR}/.." && pwd)"
readonly DEFAULT_SECRETS_DIR="/home/debian/goat-it-secrets"
readonly DEFAULT_STATE_DIR="/home/debian/goat-it-state"
readonly DEFAULT_INFRA_ROOT="/home/debian/goat-it-infra"
readonly DEFAULT_BACKUP_DIR="/home/debian/backups/goat-it"
SECRETS_DIR="${GOAT_IT_SECRETS_DIR:-${DEFAULT_SECRETS_DIR}}"
STATE_DIR="${GOAT_IT_STATE_DIR:-${DEFAULT_STATE_DIR}}"

readonly PLACEHOLDER_PATTERN='CHANGE_ME|changeme|replace-with|examplePublicKey|sentry\.invalid|(^|=)v0\.0\.0[[:space:]]*$'
readonly PRODUCTION_TAG_PATTERN='^v[0-9]+\.[0-9]+\.[0-9]+$'
# Mirrors the API's APP_ENV_SCHEMA (goat-it-api src/infrastructure/api/auth/constants).
readonly API_KEY_HMAC_SECRET_MIN_LENGTH=32
readonly API_KEY_MIN_LENGTH=24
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

# Refuses a non-default state, secrets, checkout or backup path unless the test harness or a
# planned migration explicitly allows it. Splitting the state directory silently splits the lock
# and the audit trail, so the default is a hard requirement. The refusal is written to the default
# state directory, never to the untrusted override it is refusing.
refuse_path_overrides() {
  local name value default allowed="${GOAT_IT_ALLOW_PATH_OVERRIDES:-0}" audit_file
  for name in GOAT_IT_STATE_DIR GOAT_IT_SECRETS_DIR GOAT_IT_INFRA_ROOT GOAT_IT_BACKUP_DIR; do
    value="${!name:-}"
    [[ -n "${value}" ]] || continue
    case "${name}" in
      GOAT_IT_STATE_DIR) default="${DEFAULT_STATE_DIR}" ;;
      GOAT_IT_SECRETS_DIR) default="${DEFAULT_SECRETS_DIR}" ;;
      GOAT_IT_INFRA_ROOT) default="${DEFAULT_INFRA_ROOT}" ;;
      GOAT_IT_BACKUP_DIR) default="${DEFAULT_BACKUP_DIR}" ;;
    esac
    [[ "${value}" == "${default}" ]] && continue
    if [[ "${allowed}" != "1" ]]; then
      audit_file="${DEFAULT_STATE_DIR}/deploy-history.log"
      if [[ -d "${DEFAULT_STATE_DIR}" ]]; then
        printf '%s user=%s REJECTED env=%s reason=path-override key=%s\n' \
          "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$(id -un)" "${ENVIRONMENT:-unknown}" "${name}" \
          >> "${audit_file}" 2>/dev/null || true
      fi
      syslog_note "path-override refused key=${name}"
      die "${name} is not allowed here; set GOAT_IT_ALLOW_PATH_OVERRIDES=1 only for the test harness or a planned migration"
    fi
    syslog_note "path-override allowed key=${name}"
  done
}

# Sets every per-environment variable used by the scripts. Does not touch the filesystem.
load_environment() {
  refuse_path_overrides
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
      CORS_ORIGIN="https://goat-it.fr"
      # The edge network carries the web apps, the API and the loopback-published ports; its
      # gateway is the peer the API trusts (TRUST_PROXY). The backend network is internal and
      # carries only the API and MongoDB.
      EDGE_NETWORK_NAME="goat-it-production-edge"
      EDGE_SUBNET="172.21.0.0/16"
      EDGE_GATEWAY="172.21.0.1"
      BACKEND_NETWORK_NAME="goat-it-production-backend"
      BACKEND_SUBNET="172.23.0.0/24"
      BACKEND_GATEWAY="172.23.0.1"
      TRUST_PROXY="${EDGE_GATEWAY}"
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
      CORS_ORIGIN="https://staging.goat-it.fr"
      EDGE_NETWORK_NAME="goat-it-preproduction-edge"
      EDGE_SUBNET="172.22.0.0/16"
      EDGE_GATEWAY="172.22.0.1"
      BACKEND_NETWORK_NAME="goat-it-preproduction-backend"
      BACKEND_SUBNET="172.24.0.0/24"
      BACKEND_GATEWAY="172.24.0.1"
      TRUST_PROXY="${EDGE_GATEWAY}"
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

file_size() {
  stat -c '%s' "$1" 2>/dev/null || stat -f '%z' "$1"
}

# Resolves a path, following symlinks. Returns non-zero when the path does not exist.
real_path() {
  realpath -e "$1" 2>/dev/null || readlink -f "$1" 2>/dev/null
}

# Read-only validation shared by require_secret_file and the nightly audit. Prints a reason on
# failure (missing-or-unreadable, symlink, unresolvable, outside-root, mode=<mode>, owner=<owner>,
# directory-mode=<mode>, directory-owner=<owner>, directory-mode-unreadable) and never opens the
# file, so a read-only caller can report mode and owner without contents or an audit-history write.
# The optional root is the trusted directory the file must resolve inside (the secrets directory);
# every directory from the file up to and including that root must be owned by the caller or root
# and must not be writable by group or other.
secret_file_problem() {
  local file="$1" root="${2:-}" mode owner dir_mode dir_owner dir resolved root_resolved
  [[ -f "${file}" && -r "${file}" ]] || {
    printf 'missing-or-unreadable'
    return 1
  }
  [[ ! -L "${file}" ]] || {
    printf 'symlink'
    return 1
  }
  resolved="$(real_path "${file}")" || {
    printf 'unresolvable'
    return 1
  }
  [[ -n "${root}" ]] || root="$(dirname -- "${file}")"
  root_resolved="$(real_path "${root}")" || {
    printf 'unresolvable-root'
    return 1
  }
  if [[ "${resolved}" != "${root_resolved}" && "${resolved}" != "${root_resolved}/"* ]]; then
    printf 'outside-root'
    return 1
  fi
  mode="$(file_mode "${resolved}")"
  if [[ "${mode}" != "600" && "${mode}" != "400" ]]; then
    printf 'mode=%s' "${mode}"
    return 1
  fi
  owner="$(file_owner "${resolved}")"
  if [[ "${owner}" != "$(id -un)" ]]; then
    printf 'owner=%s' "${owner}"
    return 1
  fi
  # The helper runs in a conditional, where errexit is suppressed: fail closed explicitly when the
  # directory metadata cannot be read or is not a valid mode.
  dir="$(dirname -- "${resolved}")"
  while :; do
    if ! dir_mode="$(file_mode "${dir}")" || [[ ! "${dir_mode}" =~ ^[0-7]{3,4}$ ]]; then
      printf 'directory-mode-unreadable'
      return 1
    fi
    if (( (8#${dir_mode}) & 8#022 )); then
      printf 'directory-mode=%s' "${dir_mode}"
      return 1
    fi
    dir_owner="$(file_owner "${dir}")"
    if [[ "${dir_owner}" != "$(id -un)" && "${dir_owner}" != "root" ]]; then
      printf 'directory-owner=%s' "${dir_owner}"
      return 1
    fi
    [[ "${dir}" == "${root_resolved}" ]] && break
    dir="$(dirname -- "${dir}")"
  done
}

# Fail closed: the secrets file must resolve to a regular file, mode 600/400, owned by the caller,
# inside a trusted directory whose chain group/other cannot write to.
require_secret_file() {
  local file="$1" root="${2:-}" problem basename
  basename="$(basename -- "${file}")"
  if problem="$(secret_file_problem "${file}" "${root}")"; then
    return 0
  fi
  reject_audit "insecure-secrets" "file=${basename} detail=${problem%%=*}"
  case "${problem}" in
    missing-or-unreadable) die "Missing or unreadable environment file: ${file}" ;;
    symlink) die "Refusing to read a symlinked environment file: ${file}" ;;
    unresolvable | unresolvable-root) die "Refusing to use an environment file whose real path cannot be resolved: ${file}" ;;
    outside-root) die "${file} resolves outside its trusted secrets directory" ;;
    mode=*) die "${file} has mode ${problem#mode=}; expected 600 (run: chmod 600 ${file})" ;;
    owner=*) die "${file} is owned by ${problem#owner=}; expected $(id -un)" ;;
    directory-mode=*) die "$(dirname -- "${file}") has mode ${problem#directory-mode=}; group/other must not be able to write (use 700)" ;;
    directory-owner=*) die "$(dirname -- "${file}") is owned by ${problem#directory-owner=}; expected $(id -un) or root" ;;
    *) die "${file} is not usable as a secret file (${problem})" ;;
  esac
}

# Returns the content of a quoted env-file value. The closing quote is the first unescaped one, so
# Compose's documented \" and \' escapes do not terminate the value; escapes stay as written.
quoted_env_value() { # value quote
  local value="$1" quote="$2" content="" char escaped=0 i
  for ((i = 1; i < ${#value}; i++)); do
    char="${value:i:1}"
    if (( escaped )); then
      content+="${char}"
      escaped=0
    elif [[ "${char}" == "\\" ]]; then
      content+="${char}"
      escaped=1
    elif [[ "${char}" == "${quote}" ]]; then
      printf '%s' "${content}"
      return 0
    else
      content+="${char}"
    fi
  done
  return 1
}

# Trims an env-file value, drops an inline comment and strips one pair of matching quotes. Compose
# only starts an inline comment at a space before `#`, and in a quoted value the comment must follow
# the closing quote, so a quoted `#` stays part of the value. Never used to execute the file.
env_value_clean() {
  local value="$1" quoted
  value="${value%$'\r'}"
  value="${value#"${value%%[![:space:]]*}"}"
  value="${value%"${value##*[![:space:]]}"}"
  if [[ "${value}" == \"* ]]; then
    quoted="$(quoted_env_value "${value}" '"')" || quoted="${value}"
    value="${quoted}"
  elif [[ "${value}" == \'* ]]; then
    quoted="$(quoted_env_value "${value}" "'")" || quoted="${value}"
    value="${quoted}"
  elif [[ "${value}" == \#* ]]; then
    value=""
  else
    value="${value%%[[:space:]]#*}"
    value="${value%"${value##*[![:space:]]}"}"
  fi
  printf '%s' "${value}"
}

# Reads the last KEY=value line of an env file without sourcing it. Supports `export KEY=value`;
# the value is cleaned but never printed by the callers.
env_file_value() {
  local file="$1" key="$2" line value=""
  while IFS= read -r line || [[ -n "${line}" ]]; do
    line="${line%$'\r'}"
    if [[ "${line}" =~ ^[[:space:]]*(export[[:space:]]+)?${key}=(.*)$ ]]; then
      value="${BASH_REMATCH[2]}"
    fi
  done < "${file}"
  env_value_clean "${value}"
}

# Never prints values, only variable names. Handles quoted empty values, `export KEY=`, a value
# followed by a comment, and quoted placeholders such as API_TAG="v0.0.0". Pass `allow-empty` for
# the optional backup settings file, where a blank optional URL is legitimate.
refuse_placeholders() {
  local file="$1" allow_empty="${2:-}" line key value keys="" empty_keys="" pattern_lower="${PLACEHOLDER_PATTERN,,}"
  while IFS= read -r line || [[ -n "${line}" ]]; do
    line="${line%$'\r'}"
    [[ -z "${line}" || "${line}" =~ ^[[:space:]]*# ]] && continue
    [[ "${line}" =~ ^[[:space:]]*(export[[:space:]]+)?([A-Za-z_][A-Za-z0-9_]*)=(.*)$ ]] || continue
    key="${BASH_REMATCH[2]}"
    value="$(env_value_clean "${BASH_REMATCH[3]}")"
    if [[ -z "${value}" ]]; then
      [[ "${allow_empty}" == "allow-empty" ]] && continue
      empty_keys+="${key}"$'\n'
    elif [[ "${value,,}" =~ ${pattern_lower} ]]; then
      keys+="${key}"$'\n'
    fi
  done < "${file}"

  keys="$(printf '%s' "${keys}" | sort -u | tr '\n' ' ')"
  if [[ -n "${keys// /}" ]]; then
    reject_audit "placeholder" "keys=${keys% }"
    die "${file} still contains example placeholder values for: ${keys}"
  fi
  empty_keys="$(printf '%s' "${empty_keys}" | sort -u | tr '\n' ' ')"
  if [[ -n "${empty_keys// /}" ]]; then
    reject_audit "empty-value" "keys=${empty_keys% }"
    die "${file} has empty values for: ${empty_keys}"
  fi
}

# Fail early instead of letting the API reject a weak or shared key at boot. The values never
# reach the audit log or the terminal. Compose interpolates unquoted and double-quoted env-file
# values, so an expression like ${GAME_API_KEY} would expand after this check: refuse it.
validate_api_keys() {
  local file="$1" hmac admin game entry
  hmac="$(env_file_value "${file}" API_KEY_HMAC_SECRET)"
  admin="$(env_file_value "${file}" ADMIN_API_KEY)"
  game="$(env_file_value "${file}" GAME_API_KEY)"

  for entry in "API_KEY_HMAC_SECRET=${hmac}" "ADMIN_API_KEY=${admin}" "GAME_API_KEY=${game}"; do
    if [[ "${entry#*=}" == *'$'* ]]; then
      reject_audit "api-key-not-literal" "key=${entry%%=*}"
      die "${entry%%=*} must be a literal value: Compose interpolates unquoted and double-quoted env-file values (docs/runbook.md)"
    fi
  done
  if (( ${#hmac} < API_KEY_HMAC_SECRET_MIN_LENGTH )); then
    reject_audit "weak-api-key" "key=API_KEY_HMAC_SECRET"
    die "API_KEY_HMAC_SECRET must be at least ${API_KEY_HMAC_SECRET_MIN_LENGTH} characters (README.md)"
  fi
  if (( ${#admin} < API_KEY_MIN_LENGTH )); then
    reject_audit "weak-api-key" "key=ADMIN_API_KEY"
    die "ADMIN_API_KEY must be at least ${API_KEY_MIN_LENGTH} characters (README.md)"
  fi
  if (( ${#game} < API_KEY_MIN_LENGTH )); then
    reject_audit "weak-api-key" "key=GAME_API_KEY"
    die "GAME_API_KEY must be at least ${API_KEY_MIN_LENGTH} characters (README.md)"
  fi
  if [[ "${admin}" == "${game}" ]]; then
    reject_audit "equal-api-keys" "keys=ADMIN_API_KEY,GAME_API_KEY"
    die "ADMIN_API_KEY and GAME_API_KEY must differ (README.md)"
  fi
}

# The API accepts one origin or "*"; this stack uses the environment's public website origin.
validate_cors_origin() {
  local file="$1" origin
  origin="$(env_file_value "${file}" CORS_ORIGIN)"
  if [[ "${origin}" != "${CORS_ORIGIN}" ]]; then
    reject_audit "invalid-cors-origin" "key=CORS_ORIGIN"
    die "CORS_ORIGIN must be ${CORS_ORIGIN} in ${ENVIRONMENT} (README.md)"
  fi
}

# Validates the MongoDB root and application credentials without printing their values. Secrets
# must be literal because Compose interpolates unquoted and double-quoted env-file values; the
# restricted character set also keeps them safe for the URI, YAML config and read-only secret files.
validate_mongodb_credentials() {
  local file="$1" root_user root_password app_user app_password entry
  root_user="$(env_file_value "${file}" MONGODB_ROOT_USERNAME)"
  root_password="$(env_file_value "${file}" MONGODB_ROOT_PASSWORD)"
  app_user="$(env_file_value "${file}" MONGODB_USERNAME)"
  app_password="$(env_file_value "${file}" MONGODB_PASSWORD)"

  for entry in "MONGODB_ROOT_USERNAME=${root_user}" "MONGODB_ROOT_PASSWORD=${root_password}" \
    "MONGODB_USERNAME=${app_user}" "MONGODB_PASSWORD=${app_password}"; do
    if [[ "${entry#*=}" == *'$'* ]]; then
      reject_audit "mongodb-credential-not-literal" "key=${entry%%=*}"
      die "${entry%%=*} must be a literal value: Compose interpolates env-file values (docs/runbook.md)"
    fi
  done
  if [[ ! "${root_user}" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$ ]]; then
    reject_audit "invalid-mongodb-username" "key=MONGODB_ROOT_USERNAME"
    die "MONGODB_ROOT_USERNAME must use letters, digits, dots, underscores or hyphens (1-64 characters)"
  fi
  if [[ ! "${app_user}" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$ ]]; then
    reject_audit "invalid-mongodb-username" "key=MONGODB_USERNAME"
    die "MONGODB_USERNAME must use letters, digits, dots, underscores or hyphens (1-64 characters)"
  fi
  if [[ "${root_user}" == "${app_user}" ]]; then
    reject_audit "equal-mongodb-users" "keys=MONGODB_ROOT_USERNAME,MONGODB_USERNAME"
    die "MONGODB_ROOT_USERNAME and MONGODB_USERNAME must differ"
  fi
  if [[ ! "${root_password}" =~ ^[A-Za-z0-9._~+/=-]{32,}$ ]]; then
    reject_audit "weak-mongodb-credential" "key=MONGODB_ROOT_PASSWORD"
    die "MONGODB_ROOT_PASSWORD must be at least 32 literal characters from letters, digits, . _ ~ + / = or -"
  fi
  if [[ ! "${app_password}" =~ ^[A-Za-z0-9._~+/=-]{32,}$ ]]; then
    reject_audit "weak-mongodb-credential" "key=MONGODB_PASSWORD"
    die "MONGODB_PASSWORD must be at least 32 literal characters from letters, digits, . _ ~ + / = or -"
  fi
  if [[ "${root_password}" == "${app_password}" ]]; then
    reject_audit "equal-mongodb-passwords" "keys=MONGODB_ROOT_PASSWORD,MONGODB_PASSWORD"
    die "MONGODB_ROOT_PASSWORD and MONGODB_PASSWORD must differ"
  fi
}

# Returns the MongoDB root credentials from the environment file to a command through the process
# environment. Only variable names appear in the Docker CLI arguments; values never reach argv,
# audit lines or output. Callers must have validated the environment file first.
mongodb_root_docker_exec() {
  local root_user root_password
  root_user="$(env_file_value "${ENV_FILE}" MONGODB_ROOT_USERNAME)"
  root_password="$(env_file_value "${ENV_FILE}" MONGODB_ROOT_PASSWORD)"
  (
    export MONGODB_ROOT_USERNAME="${root_user}" MONGODB_ROOT_PASSWORD="${root_password}"
    exec docker exec -e MONGODB_ROOT_USERNAME -e MONGODB_ROOT_PASSWORD "$@"
  )
}

# Reports whether the running MongoDB container was started with access control: 0 when enabled,
# 1 when disabled, 2 when Docker cannot inspect it.
mongodb_auth_enabled() {
  local command
  if ! command="$(docker inspect --format '{{json .Config.Cmd}}' "${MONGO_CONTAINER}" 2> /dev/null)"; then
    return 2
  fi
  if jq -e 'type == "array" and any(.[]; type == "string" and (. == "--auth" or . == "--auth=true" or . == "--keyFile" or startswith("--keyFile=")))' <<< "${command}" > /dev/null 2>&1; then
    return 0
  fi
  return 1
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
  local backup_root
  if [[ "${BACKUP_ENV_FILE}" == "${SECRETS_DIR}/"* ]]; then
    backup_root="${SECRETS_DIR}"
  else
    backup_root="$(dirname -- "${BACKUP_ENV_FILE}")"
  fi
  if [[ -n "${GOAT_IT_BACKUP_ENV_FILE:-}" ]]; then
    [[ -r "${BACKUP_ENV_FILE}" ]] || die "GOAT_IT_BACKUP_ENV_FILE is not readable: ${BACKUP_ENV_FILE}"
    require_secret_file "${BACKUP_ENV_FILE}" "${backup_root}"
    refuse_placeholders "${BACKUP_ENV_FILE}" allow-empty
    load_backup_env_file "${BACKUP_ENV_FILE}"
  elif [[ -e "${BACKUP_ENV_FILE}" ]]; then
    require_secret_file "${BACKUP_ENV_FILE}" "${backup_root}"
    refuse_placeholders "${BACKUP_ENV_FILE}" allow-empty
    load_backup_env_file "${BACKUP_ENV_FILE}"
  fi
}

ensure_state_dir() {
  install -d -m 700 "${STATE_DIR}" || die "Cannot create the state directory: ${STATE_DIR}"
  # install -d does not tighten an existing directory.
  chmod 700 "${STATE_DIR}" || die "Cannot restrict the state directory: ${STATE_DIR}"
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

  # Open the file once with `: >>` so an unwritable lock path produces a reachable error: bash
  # exits immediately when `exec` itself fails, even inside a `||`, so the message after `exec 9>`
  # would never run.
  if ! : >> "${lock_file}" 2>/dev/null; then
    die "Cannot open lock file ${lock_file}"
  fi
  exec 9>"${lock_file}"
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

# Holds the per-environment backup lock while a migration runs, on a descriptor of its own:
# acquire_lock reuses descriptor 9, so calling it again in this process would close the deploy lock
# the caller already holds. backup-mongodb.sh takes the same lock for its metadata sample and dump,
# so a backup can no longer record a migration the archive does not contain, or the reverse. The
# backup must run first: it takes and releases this same lock. Returns 1 on timeout so the caller can
# audit the failure with its own step; every other failure is fatal.
acquire_backup_lock() {
  local root="${GOAT_IT_BACKUP_DIR:-${DEFAULT_BACKUP_DIR}}" dir lock_file timeout="${GOAT_IT_DEPLOY_LOCK_TIMEOUT:-600}"
  dir="${root}/${ENVIRONMENT}"
  lock_file="${dir}/.backup.lock"
  command -v flock >/dev/null 2>&1 || die "flock is required"
  [[ "${timeout}" =~ ^[1-9][0-9]*$ ]] || die "GOAT_IT_DEPLOY_LOCK_TIMEOUT must be a positive integer"
  install -d -m 700 "${root}" "${dir}" || die "Cannot create the backup directory: ${dir}"
  # install -d does not tighten an existing directory.
  chmod 700 "${root}" "${dir}" || die "Cannot restrict the backup directory: ${dir}"
  # Open the file first so an unwritable lock path produces a reachable error.
  if ! : >> "${lock_file}" 2>/dev/null; then
    die "Cannot open the backup lock file ${lock_file}"
  fi
  exec 7>"${lock_file}"
  if ! flock -n 7; then
    echo "Waiting for ${lock_file} (up to ${timeout}s)..." >&2
    if ! flock -w "${timeout}" 7; then
      exec 7>&-
      return 1
    fi
  fi
  return 0
}

release_backup_lock() {
  exec 7>&-
}

syslog_note() {
  if command -v logger >/dev/null 2>&1; then
    logger -t goat-it-infra -- "$*" || true
  fi
}

readonly AUDIT_LOG_MAX_BYTES_DEFAULT=$((5 * 1024 * 1024))
readonly AUDIT_LOG_GENERATIONS=5

# Rotates the deployment history before an append when it reaches the threshold. Every audit() call
# reopens the file, so a rename is safe for writers; the rotation lock only serialises rotators.
# Rotation is best-effort: a failure leaves the current log in place instead of blocking the audit.
rotate_audit_log() {
  local log="$1" max="${GOAT_IT_AUDIT_LOG_MAX_BYTES:-${AUDIT_LOG_MAX_BYTES_DEFAULT}}" size generation
  [[ "${max}" =~ ^[1-9][0-9]*$ ]] || die "GOAT_IT_AUDIT_LOG_MAX_BYTES must be a positive integer"
  [[ -f "${log}" ]] || return 0
  command -v flock >/dev/null 2>&1 || return 0
  size="$(file_size "${log}" 2>/dev/null || printf '0')"
  [[ "${size}" =~ ^[0-9]+$ ]] || return 0
  (( size >= max )) || return 0
  # exec exits the shell on a redirection failure even inside `||`; create the file first so the
  # rotation stays best-effort.
  if ! : >> "${STATE_DIR}/deploy-history.lock" 2>/dev/null; then
    return 0
  fi
  exec 8>"${STATE_DIR}/deploy-history.lock"
  if ! flock -n 8; then
    exec 8>&-
    return 0
  fi
  # Re-read the size under the lock: a second writer can see an oversized log, wait for the first
  # rotator and then rotate the freshly recreated small log again, which pushes the old evidence
  # from .1 to .2 that audit_tail does not read.
  size="$(file_size "${log}" 2>/dev/null || printf '0')"
  if ! [[ "${size}" =~ ^[0-9]+$ ]] || (( size < max )); then
    exec 8>&-
    return 0
  fi
  for ((generation = AUDIT_LOG_GENERATIONS - 1; generation >= 1; generation--)); do
    [[ -e "${log}.${generation}" ]] || continue
    if ! mv -f "${log}.${generation}" "${log}.$((generation + 1))"; then
      exec 8>&-
      return 0
    fi
  done
  if ! mv -f "${log}" "${log}.1"; then
    exec 8>&-
    return 0
  fi
  exec 8>&-
}

# Append-only deployment history: who, when, what. Contains no secrets. Newlines and control
# characters are replaced so a malformed value cannot forge a second history line.
audit() {
  local message="$*" log
  ensure_state_dir
  message="${message//$'\n'/ }"
  message="${message//$'\r'/ }"
  message="${message//[[:cntrl:]]/ }"
  log="${STATE_DIR}/deploy-history.log"
  rotate_audit_log "${log}"
  printf '%s user=%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$(id -un)" "${message}" >> "${log}"
  syslog_note "${message}"
}

# Prints the last N deployment-history lines across the current file and the newest rotation, so a
# deploy summary taken just after a rotation still sees its broker segment.
audit_tail() {
  local tail_lines="${1:-400}" log="${STATE_DIR}/deploy-history.log"
  [[ "${tail_lines}" =~ ^[1-9][0-9]*$ ]] || die "audit_tail: invalid line count"
  if [[ -f "${log}.1" && -f "${log}" ]]; then
    cat -- "${log}.1" "${log}" 2>/dev/null | tail -n "${tail_lines}"
  elif [[ -f "${log}.1" ]]; then
    # A rotation can leave .1 without the current file; tail the rotated log alone.
    tail -n "${tail_lines}" -- "${log}.1"
  elif [[ -f "${log}" ]]; then
    tail -n "${tail_lines}" -- "${log}"
  fi
}

# Builds the Compose command. The state file (deployed image tags) overrides the secrets file, and
# the secrets file is the only source of the environment values: a variable exported by the caller
# would win over --env-file during interpolation. The image tag of an explicit service deploy is
# the single intended exception and is passed as the argument.
build_compose_command() { # [tag variable exported by an explicit service deploy]
  local preserve="${1:-}" key line
  local -a unset_args=()
  while IFS= read -r line || [[ -n "${line}" ]]; do
    line="${line%$'\r'}"
    if [[ "${line}" =~ ^[[:space:]]*(export[[:space:]]+)?([A-Za-z_][A-Za-z0-9_]*)= ]]; then
      key="${BASH_REMATCH[2]}"
      if [[ "${key}" != "${preserve}" ]]; then
        unset_args+=(-u "${key}")
      fi
    fi
  done < "${ENV_FILE}"
  COMPOSE=(env "${unset_args[@]}" docker compose --env-file "${ENV_FILE}")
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

# Prints the repository part of an image reference, dropping any tag and digest. A tag is the last
# colon only when it appears after the last slash, so a registry port (registry:5000/repo) is kept.
repo_from_image() {
  local ref="$1" without_digest="${1%@*}" last_segment
  last_segment="${without_digest##*/}"
  if [[ "${last_segment}" == *:* ]]; then
    without_digest="${without_digest%:*}"
  fi
  printf '%s' "${without_digest}"
}

# Prints the registry manifest digest of an image, matching the repository part.
# Example: antoinezanardi/goat-it-api@sha256:... -> sha256:...
image_manifest_digest() {
  local image="$1" repo line digest=""
  repo="$(repo_from_image "${image}")"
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
# reference has no tag. A registry port alone is not a tag.
image_tag_from_reference() {
  local ref="$1" without_digest last_segment
  without_digest="${ref%%@*}"
  last_segment="${without_digest##*/}"
  [[ "${last_segment}" == *:* ]] || return 1
  printf '%s' "${last_segment##*:}"
}

# Identity of an image for a change comparison: repository plus registry digest when pinned,
# otherwise the full reference.
image_identity() {
  local ref="$1" repo
  repo="$(repo_from_image "${ref}")"
  if [[ "${ref}" == *"@"* ]]; then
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

# Recreates the running MongoDB container alone when it is still attached to a legacy network.
# migrate_api takes the verified backup first, then starts a one-off API container on the current
# edge/backend networks. On the first deploy after a network split the old MongoDB container would
# share no network with it, so this recreates MongoDB on the current layout before the migrations.
# The data volume is preserved; `up --wait` ensures the recreated container is healthy.
ensure_mongodb_backend_network() {
  local timeout="${GOAT_IT_DEPLOY_FIRST_BOOT_TIMEOUT:-120}" networks
  [[ "${timeout}" =~ ^[1-9][0-9]*$ ]] || die "GOAT_IT_DEPLOY_FIRST_BOOT_TIMEOUT must be a positive integer"
  if ! networks="$(docker inspect --format '{{json .NetworkSettings.Networks}}' "${MONGO_CONTAINER}" 2> /dev/null)"; then
    # No running container (first boot) or not inspectable: migrate_api's own health check decides.
    return 0
  fi
  if jq -e --arg network "${BACKEND_NETWORK_NAME}" 'has($network)' <<< "${networks}" > /dev/null 2>&1; then
    return 0
  fi
  audit "network-migration mongodb env=${ENVIRONMENT} target=${BACKEND_NETWORK_NAME}"
  echo "MongoDB is not attached to ${BACKEND_NETWORK_NAME}; recreating it after the verified backup and before the migrations..."
  if ! "${COMPOSE[@]}" up -d --no-deps --wait --wait-timeout "${timeout}" mongodb; then
    audit "network-migration FAILED env=${ENVIRONMENT} target=${BACKEND_NETWORK_NAME}"
    die "Cannot reattach MongoDB to ${BACKEND_NETWORK_NAME}; the API was not recreated"
  fi
}

# Refuses an authentication migration when the running unauthenticated MongoDB does not hold the
# configured root and application users, or when their stored passwords do not match the env file,
# so recreating it with --auth cannot lock out the API or make the healthcheck fail. Expects the
# environment file to be validated.
require_mongodb_users_for_auth_migration() {
  local root_user root_password app_user app_password output status=0 result
  root_user="$(env_file_value "${ENV_FILE}" MONGODB_ROOT_USERNAME)"
  root_password="$(env_file_value "${ENV_FILE}" MONGODB_ROOT_PASSWORD)"
  app_user="$(env_file_value "${ENV_FILE}" MONGODB_USERNAME)"
  app_password="$(env_file_value "${ENV_FILE}" MONGODB_PASSWORD)"
  output="$(
    (
      export MONGODB_ROOT_USERNAME="${root_user}" MONGODB_ROOT_PASSWORD="${root_password}"
      export MONGODB_USERNAME="${app_user}" MONGODB_PASSWORD="${app_password}"
      exec docker exec -e MONGODB_ROOT_USERNAME -e MONGODB_ROOT_PASSWORD \
        -e MONGODB_USERNAME -e MONGODB_PASSWORD "${MONGO_CONTAINER}" \
        mongosh --nodb --quiet --eval '
          const admin = connect("mongodb://127.0.0.1:27017/admin");
          const adminDb = admin.getSiblingDB("admin");
          const appDb = admin.getSiblingDB("goat-it");
          const rootName = process.env.MONGODB_ROOT_USERNAME;
          const rootPass = process.env.MONGODB_ROOT_PASSWORD;
          const appName = process.env.MONGODB_USERNAME;
          const appPass = process.env.MONGODB_PASSWORD;
          if (!adminDb.getUser(rootName) || !appDb.getUser(appName)) {
            print("missing");
            quit(1);
          }
          function credentialsState(database, user, pass) {
            let connection;
            try {
              connection = connect("mongodb://127.0.0.1:27017/" + database);
            } catch (error) {
              return "verify-error";
            }
            try {
              const result = connection.getSiblingDB(database).auth(user, pass);
              if (result === 1 || (result && result.ok === 1)) {
                return "ok";
              }
              return "mismatch";
            } catch (error) {
              if (error && (error.codeName === "AuthenticationFailed" || /authentication failed/i.test(String(error)))) {
                return "mismatch";
              }
              return "verify-error";
            }
          }
          const rootState = credentialsState("admin", rootName, rootPass);
          const appState = credentialsState("goat-it", appName, appPass);
          if (rootState === "verify-error" || appState === "verify-error") {
            print("unverified");
            quit(1);
          }
          if (rootState === "mismatch") {
            print("root-password-mismatch");
            quit(1);
          }
          if (appState === "mismatch") {
            print("app-password-mismatch");
            quit(1);
          }
          print("ready");
        ' 2>&1
    )
  )" || status=$?
  result="$(printf '%s\n' "${output}" | tail -n 1)"
  if [[ "${status}" -eq 0 && "${result}" == "ready" ]]; then
    return 0
  fi
  case "${result}" in
    missing)
      audit "auth-migration refused env=${ENVIRONMENT} reason=users-missing"
      die "MongoDB does not contain the configured root and application users; run scripts/prepare-mongodb-auth.sh ${ENVIRONMENT} before deploying (docs/runbook.md)."
      ;;
    root-password-mismatch | app-password-mismatch)
      audit "auth-migration refused env=${ENVIRONMENT} reason=credentials-mismatch"
      die "MongoDB credentials in ${ENV_FILE} do not match the stored users on ${MONGO_CONTAINER}; align the env file with the users prepared on the unauthenticated instance before deploying (docs/runbook.md)."
      ;;
    *)
      audit "auth-migration refused env=${ENVIRONMENT} reason=users-unverified"
      die "Cannot verify the configured MongoDB users on ${MONGO_CONTAINER}; the API was not recreated."
      ;;
  esac
}

# Recreates the running MongoDB container once on the current Compose definition when the container
# is not yet started with --auth. The caller takes the verified backup first and has already
# verified that the configured users exist on the unauthenticated instance.
ensure_mongodb_auth() {
  local timeout="${GOAT_IT_DEPLOY_FIRST_BOOT_TIMEOUT:-120}" auth_status=0
  [[ "${timeout}" =~ ^[1-9][0-9]*$ ]] || die "GOAT_IT_DEPLOY_FIRST_BOOT_TIMEOUT must be a positive integer"
  mongodb_auth_enabled || auth_status=$?
  case "${auth_status}" in
    0)
      return 0
      ;;
    1)
      ;;
    *)
      audit "auth-migration FAILED env=${ENVIRONMENT} target=scram reason=inspect-failed"
      die "Cannot inspect the MongoDB authentication state on ${MONGO_CONTAINER}; the API was not recreated"
      ;;
  esac
  audit "auth-migration mongodb env=${ENVIRONMENT} target=scram"
  echo "MongoDB is not running with authentication; recreating it after the verified backup and before the migrations..."
  if ! "${COMPOSE[@]}" up -d --no-deps --wait --wait-timeout "${timeout}" mongodb; then
    audit "auth-migration FAILED env=${ENVIRONMENT} target=scram"
    die "Cannot enable MongoDB authentication on ${MONGO_CONTAINER}; the API was not recreated"
  fi
}

# Provisions the application user when an authenticated MongoDB lacks it, for example after a
# first-boot deploy whose provisioning failed. An existing application user is left untouched so
# ordinary deploys preserve its credentials.
ensure_mongodb_configured_app_user() {
  local root_user root_password app_user output status=0 result
  root_user="$(env_file_value "${ENV_FILE}" MONGODB_ROOT_USERNAME)"
  root_password="$(env_file_value "${ENV_FILE}" MONGODB_ROOT_PASSWORD)"
  app_user="$(env_file_value "${ENV_FILE}" MONGODB_USERNAME)"
  output="$(
    (
      export MONGODB_ROOT_USERNAME="${root_user}" MONGODB_ROOT_PASSWORD="${root_password}"
      export MONGODB_USERNAME="${app_user}"
      exec docker exec -e MONGODB_ROOT_USERNAME -e MONGODB_ROOT_PASSWORD \
        -e MONGODB_USERNAME "${MONGO_CONTAINER}" \
        mongosh --nodb --quiet --eval '
          const uri = "mongodb://" + encodeURIComponent(process.env.MONGODB_ROOT_USERNAME) + ":" + encodeURIComponent(process.env.MONGODB_ROOT_PASSWORD) + "@127.0.0.1:27017/admin?authSource=admin";
          const admin = connect(uri);
          const app = admin.getSiblingDB("goat-it").getUser(process.env.MONGODB_USERNAME);
          print(app ? "app-present" : "app-missing");
        ' 2>&1
    )
  )" || status=$?
  result="$(printf '%s\n' "${output}" | tail -n 1)"
  if [[ "${status}" -ne 0 ]]; then
    return 1
  fi
  case "${result}" in
    app-present)
      return 0
      ;;
    app-missing)
      "${SCRIPT_DIR}/ensure-mongodb-app-user.sh" "${ENVIRONMENT}" --lock-held
      ;;
    *)
      return 1
      ;;
  esac
}

# A service deploy recreates one container on the current Compose networks. If the running API is
# still on the legacy single network, the stack deploy has not applied the split yet: recreating one
# service would leave the stack split across two networks. Refuse until a stack deploy fixes it.
# An inspection that fails or an API container that is absent is not a valid layout either: docker
# inspect cannot tell a transient failure from a missing container, so the absent case is confirmed
# with docker ps first. Only a readable API network layout may pass.
require_service_network_layout() {
  local networks containers
  if ! networks="$(docker inspect --format '{{json .NetworkSettings.Networks}}' "${API_CONTAINER}" 2> /dev/null)"; then
    if ! containers="$(docker ps -a --format '{{.Names}}' 2> /dev/null)"; then
      audit "network-layout refused env=${ENVIRONMENT} reason=docker-unavailable"
      die "Cannot inspect Docker while checking the ${API_CONTAINER} network layout; the service was not recreated."
    fi
    if ! grep -Fxq "${API_CONTAINER}" <<< "${containers}"; then
      audit "network-layout refused env=${ENVIRONMENT} reason=api-container-absent"
      die "The API container ${API_CONTAINER} does not exist; run deploy-stack.sh so the whole stack joins the edge/backend layout before a service deploy."
    fi
    audit "network-layout refused env=${ENVIRONMENT} reason=api-inspect-failed"
    die "Cannot read the ${API_CONTAINER} network layout; the service was not recreated."
  fi
  if jq -e --arg network "${EDGE_NETWORK_NAME}" 'has($network)' <<< "${networks}" > /dev/null 2>&1; then
    return 0
  fi
  audit "network-layout refused env=${ENVIRONMENT} reason=legacy-api-network"
  die "The running API is not attached to ${EDGE_NETWORK_NAME}; run deploy-stack.sh to apply the edge/backend layout before a service deploy."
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

  # Verify the users before the backup or the container recreation can change anything. An
  # authenticated container provisions a missing application user and leaves an existing user
  # untouched; an unreadable state fails closed.
  local mongo_auth_status=0
  mongodb_auth_enabled || mongo_auth_status=$?
  case "${mongo_auth_status}" in
    0)
      if ! ensure_mongodb_configured_app_user; then
        audit "migrate FAILED env=${ENVIRONMENT} image=${api_image} step=app-user"
        die "Cannot verify or provision the MongoDB application user on ${MONGO_CONTAINER}; the API was not recreated"
      fi
      ;;
    1)
      if ! require_mongodb_users_for_auth_migration; then
        exit 1
      fi
      ;;
    *)
      audit "migrate FAILED env=${ENVIRONMENT} image=${api_image} step=auth-inspect"
      die "Cannot inspect the MongoDB authentication state on ${MONGO_CONTAINER}; the API was not recreated"
      ;;
  esac

  if ! "${SCRIPT_DIR}/backup-mongodb.sh" "${ENVIRONMENT}"; then
    audit "migrate FAILED env=${ENVIRONMENT} image=${api_image} step=backup"
    die "MongoDB backup failed; the API was not recreated"
  fi

  # Hold the per-environment backup lock from here through the migration: backup-mongodb.sh takes
  # the same lock for its metadata sample and dump, so no backup can sample the migration state on
  # one side of the migration and dump on the other. Taking it before the reattachment below also
  # keeps a cron backup from being interrupted by the one-time MongoDB recreation.
  if ! acquire_backup_lock; then
    audit "migrate FAILED env=${ENVIRONMENT} image=${api_image} step=backup-lock"
    die "Timed out waiting for the per-environment backup lock to run the API migrations; another backup is still running. Retry when it finishes or raise GOAT_IT_DEPLOY_LOCK_TIMEOUT"
  fi

  # The backup above reads the running MongoDB on its current layout. Only then reattach it to the
  # backend and enable authentication, so the one-off API container below can authenticate on the
  # new layout.
  ensure_mongodb_backend_network
  ensure_mongodb_auth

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
  release_backup_lock
  audit "migrate ok env=${ENVIRONMENT} image=${api_image} applied=${MIGRATIONS_APPLIED}"
}

current_commit() {
  git -C "${REPO_ROOT}" rev-parse --short=12 HEAD 2>/dev/null || echo unknown
}
