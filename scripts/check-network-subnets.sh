#!/usr/bin/env bash
set -euo pipefail

# shellcheck source=lib/common.sh
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/lib/common.sh"

# Read-only preflight for the shared host: the edge and backend subnets must not overlap any other
# Docker network, including the co-located project. A network this repository already owns is also
# checked against the expected subnet, so a half-finished rename is refused instead of reused.
# The deploy lock is held by the caller; this script never changes a network.

usage() {
  echo "Usage: $0 <production|preproduction>" >&2
}

if [[ $# -ne 1 ]]; then
  usage
  exit 2
fi
load_environment "$1" || { usage; exit 2; }

command -v docker >/dev/null 2>&1 || die "docker is required for the network subnet preflight"
command -v jq >/dev/null 2>&1 || die "jq is required for the network subnet preflight"
command -v python3 >/dev/null 2>&1 || die "python3 is required for the network subnet preflight"

subnet_overlaps() { # first second
  python3 -c '
import ipaddress
import sys

first = ipaddress.ip_network(sys.argv[1], strict=False)
second = ipaddress.ip_network(sys.argv[2], strict=False)
if first.version != second.version:
    raise SystemExit(1)
raise SystemExit(0 if first.overlaps(second) else 1)
' "$1" "$2"
}

network_config() { # network-name
  local name="$1" output
  if ! output="$(docker network inspect "${name}" --format '{{json .IPAM.Config}}' 2>&1)"; then
    reject_audit "network-inspect-failed" "network=${name}"
    die "Cannot inspect Docker network ${name}: ${output}"
  fi
  printf '%s' "${output}"
}

if ! listed_networks="$(docker network ls --format '{{.Name}}' 2>&1)"; then
  reject_audit "network-list-failed"
  die "Cannot list Docker networks: ${listed_networks}"
fi

mapfile -t network_names <<< "${listed_networks}"
readonly -a network_names

for name in "${network_names[@]}"; do
  [[ -n "${name}" ]] || continue
  config="$(network_config "${name}")"
  case "${name}" in
    "${EDGE_NETWORK_NAME}")
      expected_subnet="${EDGE_SUBNET}" expected_gateway="${EDGE_GATEWAY}"
      ;;
    "${BACKEND_NETWORK_NAME}")
      expected_subnet="${BACKEND_SUBNET}" expected_gateway="${BACKEND_GATEWAY}"
      ;;
    *)
      while IFS= read -r subnet; do
        [[ -n "${subnet}" ]] || continue
        if subnet_overlaps "${subnet}" "${EDGE_SUBNET}" || subnet_overlaps "${subnet}" "${BACKEND_SUBNET}"; then
          reject_audit "network-subnet-collision" "network=${name}"
          die "Docker network ${name} (${subnet}) overlaps the Goat It ${EDGE_SUBNET} or ${BACKEND_SUBNET} network; choose another subnet or rename the other network."
        fi
      done < <(jq -r '.[]? | .Subnet // empty' <<< "${config}")
      continue
      ;;
  esac

  actual_subnet="$(jq -r --arg subnet "${expected_subnet}" '[.[]? | select(.Subnet == $subnet)][0].Subnet // empty' <<< "${config}")"
  actual_gateway="$(jq -r --arg subnet "${expected_subnet}" '[.[]? | select(.Subnet == $subnet)][0].Gateway // empty' <<< "${config}")"
  if [[ "${actual_subnet}" != "${expected_subnet}" || "${actual_gateway}" != "${expected_gateway}" ]]; then
    reject_audit "network-subnet-mismatch" "network=${name}"
    die "Docker network ${name} is ${actual_subnet:-missing} (gateway ${actual_gateway:-missing}), expected ${expected_subnet} (gateway ${expected_gateway}); remove the stale network before deploying."
  fi
done

if subnet_overlaps "${EDGE_SUBNET}" "${BACKEND_SUBNET}"; then
  reject_audit "network-subnet-overlap-self"
  die "The edge subnet ${EDGE_SUBNET} overlaps the backend subnet ${BACKEND_SUBNET}."
fi

# Report the one-time reattachment that migrate_api performs after its verified backup. This is
# informational: the deploy backs up first, then recreates MongoDB on the backend.
if grep -Fxq "${MONGO_CONTAINER}" < <(docker ps -a --filter "name=${MONGO_CONTAINER}" --format '{{.Names}}' 2> /dev/null); then
  if ! docker inspect --format '{{json .NetworkSettings.Networks}}' "${MONGO_CONTAINER}" 2> /dev/null \
    | jq -e --arg network "${BACKEND_NETWORK_NAME}" 'has($network)' > /dev/null 2>&1; then
    echo "MongoDB will be reattached to ${BACKEND_NETWORK_NAME} after the verified backup."
  fi
fi

echo "Docker subnets for ${ENVIRONMENT} are free (${EDGE_SUBNET}, ${BACKEND_SUBNET})."
