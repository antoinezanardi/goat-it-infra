#!/usr/bin/env bash
set -euo pipefail

# Read-only verifier for the Goat It public DNS zone. It runs on the VPS (bind9-host provides
# `host`) and on a workstation. It never prints a resolved address: failures are posted to a public
# audit issue, and the repository does not carry host addresses. The nightly audit calls it and
# turns its exit status into one check.
#
# Exit 0 when every expected record is consistent, 1 otherwise.

# shellcheck source=lib/common.sh
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/lib/common.sh"

readonly BASE_DOMAIN="goat-it.fr"
readonly CNAME_NAME="www.staging.goat-it.fr"
readonly CNAME_TARGET="staging.goat-it.fr"
readonly DNS_TIMEOUT=5
# The six managed vhosts are the canonical A names; www.goat-it.fr is the only extra A record.
# www.staging is a CNAME to staging, which is already in the managed list.
readonly A_NAMES=("${NGINX_VHOST_FILES[@]}" "www.goat-it.fr")

DNS_FAILED=0

dns_ok() { printf 'ok %s\n' "$*"; }
dns_fail() {
  DNS_FAILED=1
  printf 'fail %s\n' "$*"
}

host_query() { # type name
  host -W "${DNS_TIMEOUT}" -t "$1" "$2" 2>&1
}

check_a_records() {
  local name output address reference="" failed=0
  local -a addresses=() mismatched=()
  for name in "${A_NAMES[@]}"; do
    if ! output="$(host_query A "${name}")"; then
      dns_fail "A ${name}: query failed"
      failed=1
      continue
    fi
    addresses=()
    while IFS= read -r address; do
      [[ -n "${address}" ]] && addresses+=("${address}")
    done < <(printf '%s\n' "${output}" | sed -n 's/.* has address \([^[:space:]]*\)$/\1/p')
    if (( ${#addresses[@]} == 0 )); then
      dns_fail "A ${name}: no address in the answer"
      failed=1
      continue
    fi
    if (( ${#addresses[@]} > 1 )); then
      dns_fail "A ${name}: more than one address is published"
      failed=1
      continue
    fi
    if [[ -z "${reference}" ]]; then
      reference="${addresses[0]}"
    elif [[ "${addresses[0]}" != "${reference}" ]]; then
      mismatched+=("${name}")
    fi
  done
  if (( ${#mismatched[@]} > 0 )); then
    dns_fail "A consistency: names disagree (${mismatched[*]})"
    failed=1
  fi
  if (( failed == 0 )); then
    dns_ok "A records agree across ${#A_NAMES[@]} names"
  fi
}

check_cname() {
  local output
  if ! output="$(host_query CNAME "${CNAME_NAME}")"; then
    dns_fail "CNAME ${CNAME_NAME}: query failed"
    return 0
  fi
  if [[ "${output}" == *"is an alias for ${CNAME_TARGET}"* ]]; then
    dns_ok "CNAME ${CNAME_NAME} -> ${CNAME_TARGET}"
  else
    dns_fail "CNAME ${CNAME_NAME}: expected an alias to ${CNAME_TARGET}"
  fi
}

check_no_aaaa() {
  local name output failed=0
  for name in "${A_NAMES[@]}" "${CNAME_NAME}"; do
    if ! output="$(host_query AAAA "${name}")"; then
      dns_fail "AAAA ${name}: query failed"
      failed=1
      continue
    fi
    if [[ "${output}" == *"has IPv6 address"* ]]; then
      dns_fail "AAAA ${name}: an IPv6 address is published but the host has no IPv6"
      failed=1
    fi
  done
  if (( failed == 0 )); then
    dns_ok "no unexpected AAAA record"
  fi
}

check_caa() {
  local output line value foreign="" has_letsencrypt=0
  if ! output="$(host_query CAA "${BASE_DOMAIN}")"; then
    dns_fail "CAA ${BASE_DOMAIN}: query failed"
    return 0
  fi
  if [[ "${output}" == *"has no CAA record"* ]]; then
    dns_fail "CAA ${BASE_DOMAIN}: no CAA record"
    return 0
  fi
  while IFS= read -r line; do
    if [[ "${line}" =~ (^|[[:space:]])issue[[:space:]]+\"?([^\"[:space:]]+) ]]; then
      value="${BASH_REMATCH[2]}"
      if [[ "${value%%;*}" == "letsencrypt.org" ]]; then
        has_letsencrypt=1
      else
        foreign+="${value} "
      fi
    fi
  done <<< "${output}"
  if [[ -n "${foreign}" ]]; then
    dns_fail "CAA ${BASE_DOMAIN}: an issue record names another CA (${foreign% })"
  elif (( has_letsencrypt == 0 )); then
    dns_fail "CAA ${BASE_DOMAIN}: no issue record names letsencrypt.org"
  else
    dns_ok "CAA ${BASE_DOMAIN} allows letsencrypt.org only"
  fi
}

check_required_record() { # type name pattern label
  local type="$1" name="$2" pattern="$3" label="$4" output
  if ! output="$(host_query "${type}" "${name}")"; then
    dns_fail "${label} ${name}: query failed"
    return 0
  fi
  if [[ "${output}" == *"has no ${type} record"* ]]; then
    dns_fail "${label} ${name}: no ${type} record"
    return 0
  fi
  if ! grep -qE "${pattern}" <<< "${output}"; then
    dns_fail "${label} ${name}: the answer does not match the expectation"
    return 0
  fi
  dns_ok "${label} ${name}"
}

check_a_records
check_cname
check_no_aaaa
check_required_record DS "${BASE_DOMAIN}" 'has DS record' DS
check_caa
check_required_record MX "${BASE_DOMAIN}" 'mail is handled by' MX
check_required_record TXT "${BASE_DOMAIN}" 'v=spf1' SPF
check_required_record TXT "_dmarc.${BASE_DOMAIN}" 'v=DMARC1' DMARC

if (( DNS_FAILED > 0 )); then
  exit 1
fi
