#!/usr/bin/env bash
# shellcheck source=lib.sh
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

new_sandbox
PREFLIGHT="${REPO}/scripts/check-network-subnets.sh"
NETWORK_CONFIG="${SANDBOX}/networks.tsv"
AUDIT_LOG="${GOAT_IT_STATE_DIR}/deploy-history.log"

reset_networks() {
  : > "${NETWORK_CONFIG}"
  export FAKE_NETWORK_CONFIG_FILE="${NETWORK_CONFIG}"
  export FAKE_NETWORK_NAMES=""
  unset FAKE_DOCKER_NETWORK_LIST_FAIL FAKE_DOCKER_NETWORK_INSPECT_FAIL FAKE_MONGO_NETWORKS 2> /dev/null || true
}

add_network() { # name json
  printf '%s\t%s\n' "$1" "$2" >> "${NETWORK_CONFIG}"
  if [[ -n "${FAKE_NETWORK_NAMES}" ]]; then
    FAKE_NETWORK_NAMES+=" $1"
  else
    FAKE_NETWORK_NAMES="$1"
  fi
  export FAKE_NETWORK_NAMES
}

echo "- clean host"
reset_networks
add_network bridge '[{"Subnet":"172.17.0.0/16","Gateway":"172.17.0.1"}]'
add_network production_default '[{"Subnet":"172.20.0.0/16","Gateway":"172.20.0.1"}]'
run "${PREFLIGHT}" production
assert_status 0 "${STATUS}" "accepts a host without a collision"
assert_contains "${OUT}" "are free" "reports the subnets as free"
run "${PREFLIGHT}" preproduction
assert_status 0 "${STATUS}" "accepts the other environment's distinct subnets"

echo "- own networks match the constants"
reset_networks
add_network bridge '[{"Subnet":"172.17.0.0/16","Gateway":"172.17.0.1"}]'
add_network goat-it-production-edge '[{"Subnet":"172.21.0.0/16","Gateway":"172.21.0.1"}]'
add_network goat-it-production-backend '[{"Subnet":"172.23.0.0/24","Gateway":"172.23.0.1"}]'
run "${PREFLIGHT}" production
assert_status 0 "${STATUS}" "accepts its own networks when they match"

echo "- IPv6 and dual-stack networks"
reset_networks
add_network other-ipv6 '[{"Subnet":"fd00::/64","Gateway":"fd00::1"}]'
run "${PREFLIGHT}" production
assert_status 0 "${STATUS}" "ignores an IPv6-only network"
reset_networks
add_network goat-it-production-edge '[{"Subnet":"172.21.0.0/16","Gateway":"172.21.0.1"},{"Subnet":"fd00:21::/64","Gateway":"fd00:21::1"}]'
run "${PREFLIGHT}" production
assert_status 0 "${STATUS}" "finds the IPv4 subnet in a dual-stack own network"

echo "- a legacy MongoDB network is reported"
reset_networks
FAKE_MONGO_NETWORKS='{"goat-it-network-production":{}}' run "${PREFLIGHT}" production
assert_status 0 "${STATUS}" "accepts the legacy MongoDB network with a notice"
assert_contains "${OUT}" "will be reattached to goat-it-production-backend" "announces the one-time reattachment"

echo "- another network overlaps the edge"
reset_networks
add_network production_default '[{"Subnet":"172.21.0.0/24","Gateway":"172.21.0.1"}]'
run "${PREFLIGHT}" production
assert_nonzero "${STATUS}" "refuses an overlapping subnet"
assert_contains "${OUT}" "overlaps" "explains the overlap"
assert_contains "$(cat "${AUDIT_LOG}")" "REJECTED env=production reason=network-subnet-collision" "audits the collision refusal"

echo "- another network overlaps the backend"
reset_networks
add_network production_default '[{"Subnet":"172.23.0.0/24","Gateway":"172.23.0.1"}]'
run "${PREFLIGHT}" production
assert_nonzero "${STATUS}" "refuses an overlapping backend subnet"
assert_contains "${OUT}" "overlaps" "explains the backend overlap"

echo "- the other project's /16 is detected"
reset_networks
add_network production_default '[{"Subnet":"172.20.0.0/16","Gateway":"172.20.0.1"}]'
run "${PREFLIGHT}" preproduction
assert_status 0 "${STATUS}" "does not reject an unrelated /16"
add_network preproduction-other '[{"Subnet":"172.22.0.0/24","Gateway":"172.22.0.1"}]'
run "${PREFLIGHT}" preproduction
assert_nonzero "${STATUS}" "refuses a subnet inside the preproduction edge"

echo "- a stale Goat It network is refused"
reset_networks
add_network goat-it-production-edge '[{"Subnet":"172.25.0.0/16","Gateway":"172.25.0.1"}]'
run "${PREFLIGHT}" production
assert_nonzero "${STATUS}" "refuses a stale edge subnet"
assert_contains "${OUT}" "remove the stale network" "tells the operator to remove it"
assert_contains "$(cat "${AUDIT_LOG}")" "REJECTED env=production reason=network-subnet-mismatch" "audits the stale network"

echo "- Docker failures fail closed"
reset_networks
FAKE_DOCKER_NETWORK_LIST_FAIL=1 run "${PREFLIGHT}" production
assert_nonzero "${STATUS}" "fails when Docker networks cannot be listed"
assert_contains "${OUT}" "Cannot list Docker networks" "reports the list failure"
reset_networks
add_network production_default '[{"Subnet":"172.20.0.0/16","Gateway":"172.20.0.1"}]'
FAKE_DOCKER_NETWORK_INSPECT_FAIL=1 run "${PREFLIGHT}" production
assert_nonzero "${STATUS}" "fails when a network cannot be inspected"
assert_contains "${OUT}" "Cannot inspect Docker network" "reports the inspect failure"

echo "- invalid arguments"
run "${PREFLIGHT}"
assert_status 2 "${STATUS}" "requires an environment"
run "${PREFLIGHT}" staging
assert_status 2 "${STATUS}" "rejects an unknown environment"

finish_tests
