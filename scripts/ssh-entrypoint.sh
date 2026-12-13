#!/usr/bin/env bash
set -euo pipefail

# Forced-command dispatcher for the CI deploy key. sshd runs this script through the login shell
# (`restrict,command="..."` in authorized_keys) and exposes the command the client asked for in
# SSH_ORIGINAL_COMMAND. That string is data: it is parsed into an argument array and exec'd, never
# evaluated. Anything outside the allowed operations is refused and recorded in the deploy history.
#
# Structured operations (what the workflows send):
#   deploy <40-hex-sha> <production|preproduction> stack --correlation <id>
#   deploy <40-hex-sha> <production|preproduction> service <api|web-admin|web-game> [<tag>] --correlation <id>
#   audit [--simulate-failure|--simulate-warning|--simulate-abort]
#   audit-tail
#
# The exact legacy commands are accepted only while the workflows move to the structured form, so
# the key can be restricted before the new action ships. Remove the `legacy` branch once the first
# structured preproduction deploy and nightly audit have passed.

INFRA_ROOT="${GOAT_IT_INFRA_ROOT:-/home/debian/goat-it-infra}"
if [[ "${INFRA_ROOT}" != "/home/debian/goat-it-infra" ]]; then
  [[ "${GOAT_IT_ALLOW_PATH_OVERRIDES:-0}" == "1" ]] || {
    echo "ssh-entrypoint: refusing a non-default infrastructure root" >&2
    exit 2
  }
fi
readonly INFRA_ROOT

# shellcheck source=/dev/null
source "${INFRA_ROOT}/scripts/lib/common.sh"

# The dispatcher is normally invoked by sshd, which forwards no arbitrary environment. Refuse a
# non-default state/secrets/backup path anyway so a manual run cannot split the audit trail. The
# stable copy is installed before the merge, when the checkout still has the previous library, so
# the guard is optional.
if declare -F refuse_path_overrides >/dev/null 2>&1; then
  refuse_path_overrides
fi

readonly BROKER="${INFRA_ROOT}/scripts/deploy-broker.sh"
readonly AUDIT_SCRIPT="${INFRA_ROOT}/scripts/operations-audit.sh"
readonly SHA_PATTERN='^[0-9a-f]{40}$'
readonly TAG_PATTERN='^[A-Za-z0-9_][A-Za-z0-9._-]{0,127}$'
readonly CORRELATION_PATTERN='^[A-Za-z0-9._/-]{1,160}$'
readonly AUDIT_TAIL_LINES=400
CORRELATION_ID="unknown"

# Self-contained so the stable copy also works before the checkout has the new audit_tail helper.
print_audit_tail() {
  local tail_lines="${1:-${AUDIT_TAIL_LINES}}" log="${STATE_DIR}/deploy-history.log"
  [[ "${tail_lines}" =~ ^[1-9][0-9]*$ ]] || reject "invalid-arguments"
  if [[ -f "${log}.1" && -f "${log}" ]]; then
    cat -- "${log}.1" "${log}" 2>/dev/null | tail -n "${tail_lines}"
  elif [[ -f "${log}.1" ]]; then
    # A rotation can leave .1 without the current file; tail the rotated log alone.
    tail -n "${tail_lines}" -- "${log}.1"
  elif [[ -f "${log}" ]]; then
    tail -n "${tail_lines}" -- "${log}"
  fi
}

reject() { # reason
  local reason="$1"
  # Never record the rejected command: it is client-controlled and could carry a newline or a value.
  audit "ssh-entrypoint REJECTED reason=${reason}" || syslog_note "ssh-entrypoint REJECTED reason=${reason}"
  echo "SSH command rejected (${reason})" >&2
  exit 2
}

reject_arguments() {
  reject "invalid-arguments"
}

# Validates the broker arguments after the optional --require-tip and execs the broker. The same
# grammar is used by the structured and legacy forms.
run_broker() {
  local sha="$1" environment="$2" kind="$3" service="${4:-}" tag="${5:-}" require_tip="${6:-0}"
  local -a broker_args=()

  [[ "${sha}" =~ ${SHA_PATTERN} ]] || reject "invalid-sha"
  load_environment "${environment}" || reject "invalid-environment"
  case "${kind}" in
    stack)
      [[ -z "${service}" && -z "${tag}" ]] || reject_arguments
      ;;
    service)
      case "${service}" in
        api | web-admin | web-game) ;;
        *) reject "invalid-service" ;;
      esac
      [[ -z "${tag}" || "${tag}" =~ ${TAG_PATTERN} ]] || reject "invalid-tag"
      ;;
    *) reject "invalid-kind" ;;
  esac

  # A production deploy must vouch for the tip of main; the broker enforces this again.
  if [[ "${environment}" == "production" ]]; then
    require_tip=1
  fi
  if [[ "${require_tip}" == "1" ]]; then
    broker_args+=(--require-tip)
  fi
  broker_args+=("${sha}" "${environment}" "${kind}")
  [[ -n "${service}" ]] && broker_args+=("${service}")
  [[ -n "${tag}" ]] && broker_args+=("${tag}")
  export GOAT_IT_DEPLOY_CORRELATION_ID="${CORRELATION_ID}"
  exec "${BROKER}" "${broker_args[@]}"
}

deploy_structured() { # sha environment kind [service] [tag] --correlation id
  [[ $# -ge 3 ]] || reject_arguments
  local sha="$1" environment="$2" kind="$3" correlation="" service="" tag=""
  shift 3
  [[ "${sha}" =~ ${SHA_PATTERN} ]] || reject "invalid-sha"
  case "${kind}" in
    stack)
      [[ $# -eq 2 && "$1" == "--correlation" ]] || reject_arguments
      correlation="$2"
      ;;
    service)
      [[ $# -ge 2 ]] || reject_arguments
      service="$1"
      shift
      if [[ "${1:-}" != "--correlation" ]]; then
        tag="$1"
        shift
      fi
      [[ $# -eq 2 && "$1" == "--correlation" ]] || reject_arguments
      correlation="$2"
      ;;
    *) reject "invalid-kind" ;;
  esac
  [[ "${correlation}" =~ ${CORRELATION_PATTERN} ]] || reject "invalid-correlation"
  CORRELATION_ID="${correlation}"
  run_broker "${sha}" "${environment}" "${kind}" "${service}" "${tag}" 0
}

audit_structured() {
  local -a audit_args=()
  local argument
  for argument in "$@"; do
    case "${argument}" in
      --simulate-failure | --simulate-warning | --simulate-abort) audit_args+=("${argument}") ;;
      *) reject "invalid-audit-argument" ;;
    esac
  done
  exec "${AUDIT_SCRIPT}" "${audit_args[@]}"
}

run_legacy() { # the exact commands the previous action sent
  local -a tokens=("$@")
  CORRELATION_ID="unknown"

  if [[ "${tokens[0]}" == GOAT_IT_DEPLOY_CORRELATION_ID=* ]]; then
    CORRELATION_ID="${tokens[0]#*=}"
    CORRELATION_ID="${CORRELATION_ID#\'}"
    CORRELATION_ID="${CORRELATION_ID%\'}"
    CORRELATION_ID="${CORRELATION_ID#\"}"
    CORRELATION_ID="${CORRELATION_ID%\"}"
    [[ "${CORRELATION_ID}" =~ ${CORRELATION_PATTERN} ]] || reject "invalid-correlation"
    tokens=("${tokens[@]:1}")
  fi

  case "${tokens[0]:-}" in
    "${BROKER}")
      tokens=("${tokens[@]:1}")
      local require_tip=0
      if [[ "${tokens[0]:-}" == "--require-tip" ]]; then
        require_tip=1
        tokens=("${tokens[@]:1}")
      fi
      [[ ${#tokens[@]} -ge 3 && ${#tokens[@]} -le 5 ]] || reject_arguments
      local sha="${tokens[0]}" environment="${tokens[1]}" kind="${tokens[2]}" service="" tag=""
      if [[ "${kind}" == "service" ]]; then
        [[ ${#tokens[@]} -ge 4 && ${#tokens[@]} -le 5 ]] || reject_arguments
        service="${tokens[3]}"
        [[ ${#tokens[@]} -eq 5 ]] && tag="${tokens[4]}"
      else
        [[ "${kind}" == "stack" && ${#tokens[@]} -eq 3 ]] || reject_arguments
      fi
      run_broker "${sha}" "${environment}" "${kind}" "${service}" "${tag}" "${require_tip}"
      ;;
    "${AUDIT_SCRIPT}")
      audit_structured "${tokens[@]:1}"
      ;;
    tail)
      [[ ${#tokens[@]} -eq 4 && "${tokens[1]}" == "-n" && "${tokens[2]}" == "400" \
        && "${tokens[3]}" == "${STATE_DIR}/deploy-history.log" ]] || reject_arguments
      print_audit_tail "${AUDIT_TAIL_LINES}"
      ;;
    *)
      reject "command-not-allowed"
      ;;
  esac
}

if [[ -n "${SSH_ORIGINAL_COMMAND:-}" ]]; then
  case "${SSH_ORIGINAL_COMMAND}" in
    *$'\n'* | *$'\r'*) reject "invalid-command" ;;
  esac
  read -r -a ARGS <<< "${SSH_ORIGINAL_COMMAND}"
else
  ARGS=()
fi
[[ ${#ARGS[@]} -gt 0 ]] || reject "empty-command"

case "${ARGS[0]}" in
  deploy) deploy_structured "${ARGS[@]:1}" ;;
  audit) audit_structured "${ARGS[@]:1}" ;;
  audit-tail)
    [[ ${#ARGS[@]} -eq 1 ]] || reject_arguments
    print_audit_tail "${AUDIT_TAIL_LINES}"
    ;;
  /* | GOAT_IT_DEPLOY_CORRELATION_ID=* | tail) run_legacy "${ARGS[@]}" ;;
  *) reject "command-not-allowed" ;;
esac
