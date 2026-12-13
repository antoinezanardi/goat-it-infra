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
  local output line target=""
  if ! output="$(host_query CNAME "${CNAME_NAME}")"; then
    dns_fail "CNAME ${CNAME_NAME}: query failed"
    return 0
  fi
  # `host` prints the owner without a trailing dot and the fully qualified target with one; compare
  # the complete target so a longer name such as staging.goat-it.fr.example.net. is not accepted.
  while IFS= read -r line; do
    if [[ "${line}" == "${CNAME_NAME} is an alias for "* ]]; then
      target="${line#"${CNAME_NAME} is an alias for "}"
      target="${target%.}"
      break
    fi
  done <<< "${output}"
  if [[ "${target}" == "${CNAME_TARGET}" ]]; then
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
  local output line flags tag issuer foreign="" critical="" has_issue=0
  if ! output="$(host_query CAA "${BASE_DOMAIN}")"; then
    dns_fail "CAA ${BASE_DOMAIN}: query failed"
    return 0
  fi
  if [[ "${output}" == *"has no CAA record"* ]]; then
    dns_fail "CAA ${BASE_DOMAIN}: no CAA record"
    return 0
  fi
  while IFS= read -r line; do
    # host prints "has CAA record <flags> <tag> \"<value>\"". The value may be empty or carry
    # ;parameters, so it is optional in the match: a critical property must be caught either way.
    if [[ "${line}" =~ has[[:space:]]+CAA[[:space:]]+record[[:space:]]+([0-9]+)[[:space:]]+([A-Za-z0-9-]+)([[:space:]]+\"?([^\"[:space:]]*))? ]]; then
      flags="${BASH_REMATCH[1]}"
      # RFC 8659 4.1: matching of tags is case insensitive and host preserves the stored case.
      tag="$(printf '%s' "${BASH_REMATCH[2]}" | tr '[:upper:]' '[:lower:]')"
      issuer="${BASH_REMATCH[4]:-}"
      issuer="${issuer%%;*}"
      # RFC 8659 4.1: a critical property the verifier does not implement blocks issuance.
      if (( (10#${flags}) & 128 )); then
        case "${tag}" in
          issue | issuewild | iodef) ;;
          *) critical+="${tag} " ;;
        esac
      fi
      case "${tag}" in
        issue)
          if [[ "${issuer}" == "letsencrypt.org" ]]; then
            has_issue=1
          elif [[ -n "${issuer}" ]]; then
            foreign+="issue ${issuer} "
          fi
          ;;
        issuewild)
          if [[ -n "${issuer}" && "${issuer}" != "letsencrypt.org" ]]; then
            foreign+="issuewild ${issuer} "
          fi
          ;;
      esac
    fi
  done <<< "${output}"
  if [[ -n "${foreign}" ]]; then
    dns_fail "CAA ${BASE_DOMAIN}: a record names another CA (${foreign% })"
  elif [[ -n "${critical}" ]]; then
    dns_fail "CAA ${BASE_DOMAIN}: a critical property is not understood (${critical% })"
  elif (( has_issue == 0 )); then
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
